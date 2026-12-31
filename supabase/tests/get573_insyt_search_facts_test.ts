// GET-573 — insyt_search.match() on request terms + searchable facts, checked on a real Postgres
// (PGlite, in-process; no Docker, no network, no secrets).
//
// Applies the GET-340 reader migration, GET-493 (insyt_derived_attributes) and GET-573 (twice: re-runnable)
// to a minimal stand-in, then asserts the paywall rules the design promises
// (webflow-app-documentation features/social-search/insyt_matching/implementation.md):
//   - free fields: title, tags, abstract, content_type (not "Other"), derived club/league/country;
//   - tiers: player > strong term (more first) > word / Insyter full name > fact-only; matched_on says which;
//   - a fact is NEVER returned in any column (canary), and matches only by exact equality, BY KIND:
//     a player fact only a found player's name, other facts only a strong term — never a free word;
//   - p_facts = false, the per-insyt switch, the account switch and a removal each stop fact matches;
//   - only Insyters with the 'fact-extraction' role have facts that match (20261231120000);
//   - the reader, anon and authenticated can read none of the new tables or the usage view;
//   - the old 4-argument call still works; the usage view counts hits + paid purchases.
//
// Run (from the repo root):  deno test -A supabase/tests/get573_insyt_search_facts_test.ts
// No local Deno?             npx -y deno@2.1.4 test -A supabase/tests/get573_insyt_search_facts_test.ts
import { assert, assertEquals, assertRejects } from 'jsr:@std/assert@1'
import { PGlite } from 'npm:@electric-sql/pglite@0.2.17'

const MIGRATIONS = new URL('../migrations/', import.meta.url)
const read = (f: string) => Deno.readTextFile(new URL(f, MIGRATIONS))
const get340 = await read('20261017220908_get340_insyt_search_reader.sql')
const get493 = await read('20261127130000_get493_insyt_derived_attributes.sql')
const get573 = await read('20261230120000_get573_insyt_search_request_and_facts.sql')
const get573role = await read('20261231120000_get573_facts_by_role.sql')
const get573admin = await read('20261231180000_get573_fact_admin_role.sql')

const U1 = '11111111-1111-1111-1111-111111111111'
const U2 = '22222222-2222-2222-2222-222222222222'
const ROW = (n: number) => `aaaaaaaa-0000-0000-0000-00000000000${n}`
const CANARY = 'Zebrafinch Quillworth'

const STAND_IN = `
create role anon; create role authenticated; create role service_role;
create schema auth; create table auth.users (id uuid primary key);
create table public.users (auth_user_id uuid, profile_image_url text, email text, roles text[] default '{}');
create table public.purchases (buyer_email text, insyt_id text, payment_status text, created_at timestamptz default now(), purchased_at timestamptz);
create table public.social_search_areas (id text primary key, name text, search_terms text[], follow_up_instructions text,
  sort_order int, version int, updated_by text, updated_at timestamptz);
create table public.social_search_area_sources (area_id text, domain text, discovery bool, lookup bool, sort_order int);
create table public.social_search_area_questions (area_id text, id text, question text, options text[], sort_order int);
create table public.social_search_area_prompts (area_id text, key text, prompt text);
create function public.social_search_save_area(p_id text, p_base_version integer, p_name text, p_search_terms text[],
  p_follow_up text, p_sources jsonb, p_questions jsonb, p_prompts jsonb, p_by text) returns integer language sql as 'select 1';
create table public.insyts (id uuid primary key default gen_random_uuid(), insyt_id varchar, title varchar, abstract text,
  sport varchar, content_type varchar, tags text[], published_at timestamptz default now(), price_eur int default 10,
  rating_avg numeric, rating_count int default 0, creator_auth_user_id uuid, creator_display_name text,
  status varchar default 'live', is_hidden bool default false, visibility text default 'public',
  updated_at timestamptz default now(), body_html text);
-- Supabase's default privileges on public: everything to the API roles (the migration must revoke)
alter default privileges in schema public grant all on tables to anon, authenticated;
grant all on all tables in schema public to anon, authenticated;
`

const FIXTURES = `
insert into auth.users values ('${U1}'), ('${U2}');
insert into public.users values ('${U2}', null, 'buyer@x.io', '{insyter,fact-extraction}');
insert into public.insyts (id, insyt_id, title, abstract, sport, content_type, tags, rating_avg, creator_auth_user_id, creator_display_name, body_html) values
 ('${ROW(1)}', 'i1', 'Mohamed Salah deep dive', 'Winger analysis', 'Soccer', 'Scouting report', '{}', 4.0, '${U1}', 'Jonas Hansen', '${CANARY} body'),
 ('${ROW(2)}', 'i2', 'Danish second tier left-backs', 'Full-backs to watch', 'Soccer', 'Other', '{left-back}', 3.0, '${U1}', 'Jonas Hansen', ''),
 ('${ROW(3)}', 'i3', 'Scouting list December', 'Ten names', 'Soccer', 'Scouting & Recruitment', '{}', 5.0, '${U2}', 'Anna Berg', '${CANARY} is a left-back'),
 ('${ROW(4)}', 'i4', 'Club culture', 'Nothing', 'Soccer', 'Other', '{}', null, '${U2}', 'Anna Berg', ''),
 ('${ROW(5)}', 'i5', 'Hidden left-back', 'x', 'Soccer', 'Other', '{}', null, '${U2}', 'Anna Berg', ''),
 ('${ROW(6)}', 'i6', 'Basketball left-back', 'x', 'Basketball', 'Other', '{}', null, '${U2}', 'Anna Berg', '');
update public.insyts set is_hidden = true where insyt_id = 'i5';
insert into public.insyt_derived_attributes (insyt_id, country, confidence) values ('${ROW(4)}', 'Denmark', 'inferred');
insert into public.insyt_search_facts (insyt_id, kind, value, source) values
 ('${ROW(3)}', 'player', '${CANARY}', 'extracted'),
 ('${ROW(3)}', 'position', 'Left-back', 'extracted');
`

async function db(): Promise<PGlite> {
  const pg = new PGlite()
  await pg.exec(STAND_IN)
  // the GET-340 area-save replacement needs the full GET-340 table shape; not under test here
  await pg.exec(get340.replace(/^drop function if exists public\.social_search_save_area[\s\S]*?to service_role;\n/m, ''))
  await pg.exec(get493)
  await pg.exec(get573)
  await pg.exec(get573) // re-runnable
  await pg.exec(get573role)
  await pg.exec(get573role) // re-runnable
  await pg.exec(FIXTURES)
  return pg
}

type Row = Record<string, unknown>
async function asRole<T extends Row>(pg: PGlite, role: string, sql: string, params: unknown[] = []) {
  await pg.exec(`set role ${role}`)
  try {
    return (await pg.query<T>(sql, params)).rows
  } finally {
    await pg.exec('reset role')
  }
}
const refused = (pg: PGlite, role: string, sql: string) => assertRejects(() => asRole(pg, role, sql), Error, 'permission denied')

const match = (pg: PGlite, q: { names?: string[]; terms?: string[]; words?: string[]; facts?: boolean }) =>
  asRole<Row>(pg, 'insyt_search_reader', 'select * from insyt_search.match($1::text[], $2::text[], $3::text[], 40, $4::text[], $5::boolean)', [
    q.names ?? [],
    q.terms ?? [],
    ['Soccer'],
    q.words ?? [],
    q.facts ?? true,
  ])
const ids = (rows: Row[]) => rows.map((r) => `${r.insyt_id}:${r.matched_on}`)

Deno.test('AC2: free fields incl. content_type and the derived country; hidden + other sport excluded; tiers ordered', async () => {
  const pg = await db()
  // Denmark is only in i4's derived country; "Danish" + "left-back" both hit i2 (2 strong terms first)
  assertEquals(ids(await match(pg, { terms: ['Danish', 'left-back', 'Denmark'] })).slice(0, 2), ['i2:request', 'i4:request'])
  assertEquals(ids(await match(pg, { terms: ['Scouting report'] })), ['i1:request'])
  const all = ids(await match(pg, { terms: ['left-back'] }))
  assert(!all.some((x) => x.startsWith('i5') || x.startsWith('i6')), 'hidden / other sport never returned')
  await pg.close()
})

Deno.test('player > request; the Insyter matches only by full name, never a player name', async () => {
  const pg = await db()
  const r = await match(pg, { names: ['Mohamed Salah'], terms: ['left-back'] })
  assertEquals(r[0].matched_on, 'player')
  assertEquals(r[0].matched_player, 'Mohamed Salah')
  assertEquals(ids(await match(pg, { words: ['jonas hansen'] })).sort(), ['i1:request', 'i2:request'])
  assertEquals(ids(await match(pg, { names: ['Jonas Hansen'] })), [], 'a found player named like the Insyter is no match')
  await pg.close()
})

Deno.test('AC9: a fact can return an insyt, but no column ever carries it', async () => {
  const pg = await db()
  const r = await match(pg, { names: [CANARY] })
  assertEquals(ids(r), ['i3:facts'])
  assertEquals(r[0].matched_player, null)
  assert(!JSON.stringify(r).toLowerCase().includes('zebrafinch'), 'canary in no returned column')
  await pg.close()
})

Deno.test('AC9: facts are not probe-able — never by free words, and a player fact never by a strong term', async () => {
  const pg = await db()
  assertEquals(ids(await match(pg, { words: [CANARY] })), [])
  assertEquals(ids(await match(pg, { words: ['left-back'] })), ['i2:request'], 'the word left-back hits the free field, not the fact')
  assertEquals(ids(await match(pg, { terms: [CANARY] })), [], 'a name typed as a club/event term does not reveal a player fact')
  assertEquals(ids(await match(pg, { terms: ['Left back'] })), ['i2:request', 'i3:facts'], 'a position fact matches a strong position term')
  await pg.close()
})

Deno.test('AC11: p_facts=false, the per-insyt switch, the account switch and a removal each stop fact matches', async () => {
  const pg = await db()
  assertEquals(ids(await match(pg, { names: [CANARY], facts: false })), [])
  await pg.exec(`insert into public.insyt_search_fact_state (insyt_id, facts_enabled) values ('${ROW(3)}', false)`)
  assertEquals(ids(await match(pg, { names: [CANARY] })), [])
  await pg.exec(`update public.insyt_search_fact_state set facts_enabled = true;
                 insert into public.insyter_search_fact_settings (user_id, facts_enabled) values ('${U2}', false)`)
  assertEquals(ids(await match(pg, { names: [CANARY] })), [])
  await pg.exec(`update public.insyter_search_fact_settings set facts_enabled = true;
                 update public.insyt_search_facts set removed_by_insyter = true where kind = 'player'`)
  assertEquals(ids(await match(pg, { names: [CANARY] })), [])
  await pg.close()
})

Deno.test('the old 4-argument call still works (deploy window)', async () => {
  const pg = await db()
  const r = await asRole<Row>(pg, 'insyt_search_reader', "select * from insyt_search.match(array['Mohamed Salah'], array['left-back'], array['Soccer'], 40)")
  assertEquals(r[0].insyt_id, 'i1')
  await pg.close()
})

Deno.test('grants: nobody but the server reads the new tables or the usage view; only the reader runs match', async () => {
  const pg = await db()
  const tables = ['insyt_search_facts', 'insyt_search_fact_state', 'insyter_search_fact_settings', 'insyt_search_fact_feedback', 'insyt_search_fact_hits', 'insyt_search_fact_usage']
  for (const role of ['insyt_search_reader', 'anon', 'authenticated']) {
    for (const t of tables) await refused(pg, role, `select * from public.${t}`)
  }
  for (const role of ['anon', 'authenticated']) await refused(pg, role, "select * from insyt_search.match(array['x y'], null, array['Soccer'])")
  await refused(pg, 'insyt_search_reader', 'select * from insyt_search.eligible')
  await pg.close()
})

Deno.test('AC14: the usage view counts fact searches and paid purchases after them (not refunded)', async () => {
  const pg = await db()
  await pg.exec(`insert into public.insyt_search_fact_hits (search_id, insyt_id, creator_id, searcher_id) values ('s1', 'i3', '${U2}', '${U2}');
                 insert into public.purchases (buyer_email, insyt_id, payment_status) values ('BUYER@x.io', 'i3', 'paid'), ('buyer@x.io', 'i3', 'refunded');`)
  const r = (await pg.query<Row>(`select * from public.insyt_search_fact_usage where creator_id = '${U2}'`)).rows
  assertEquals(r.length, 1)
  assertEquals([Number(r[0].insyts_with_facts), Number(r[0].fact_searches), Number(r[0].purchases_after)], [1, 1, 1])
  await pg.close()
})

Deno.test("facts by role: only an Insyter with 'fact-extraction' has facts that match; taking it away stops them", async () => {
  const pg = await db()
  assertEquals(ids(await match(pg, { names: [CANARY] })), ['i3:facts'])
  await pg.exec(`update public.users set roles = '{insyter,admin}' where auth_user_id = '${U2}'`)
  assertEquals(ids(await match(pg, { names: [CANARY] })), [], 'without the role (admin alone is not it) the fact is silent')
  assertEquals(ids(await match(pg, { terms: ['Scouting list December'] })).length > 0, true, 'the free fields still match')
  await pg.exec(`update public.users set roles = '{fact-extraction}' where auth_user_id = '${U2}'`)
  assertEquals(ids(await match(pg, { names: [CANARY] })), ['i3:facts'], 'ticking it again brings the facts back')
  await pg.close()
})

Deno.test('the migration switches the feature on for exactly one named account, idempotently', async () => {
  const pg = new PGlite()
  await pg.exec(STAND_IN)
  await pg.exec(get340.replace(/^drop function if exists public\.social_search_save_area[\s\S]*?to service_role;\n/m, ''))
  await pg.exec(get493)
  await pg.exec(get573)
  await pg.exec(`insert into public.users (auth_user_id, email, roles) values
    ('${U1}', 'Lukas.Lampe@ll-endeavors.com', '{admin}'), ('${U2}', 'someone@x.io', '{admin}')`)
  await pg.exec(get573role)
  await pg.exec(get573role)
  const r = (await pg.query<Row>('select email, roles from public.users order by email')).rows
  assertEquals(r.map((x) => [x.email, x.roles]), [
    ['Lukas.Lampe@ll-endeavors.com', ['admin', 'fact-extraction']],
    ['someone@x.io', ['admin']],
  ])
  await pg.close()
})

Deno.test('"Searchable facts admin" is switched on for exactly one named account, idempotently', async () => {
  const pg = new PGlite()
  await pg.exec(STAND_IN)
  await pg.exec(`insert into public.users (auth_user_id, email, roles) values
    ('${U1}', 'Lukas.Lampe@ll-endeavors.com', '{admin,fact-extraction}'), ('${U2}', 'someone@x.io', '{admin}')`)
  await pg.exec(get573admin)
  await pg.exec(get573admin)
  const r = (await pg.query<Row>('select email, roles from public.users order by email')).rows
  assertEquals(r.map((x) => [x.email, x.roles]), [
    ['Lukas.Lampe@ll-endeavors.com', ['admin', 'fact-extraction', 'fact-admin']],
    ['someone@x.io', ['admin']],
  ])
  await pg.close()
})
