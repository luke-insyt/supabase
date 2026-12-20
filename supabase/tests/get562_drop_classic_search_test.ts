// GET-562 — the classic-search drop (20261220000100), on a real Postgres (PGlite, in-process; no Docker, no network,
// no secrets). Replays the historic + GET-553 migrations (as get559_social_rollup_test.ts), seeds what the classic
// search left behind through the REAL old save path, applies the drop twice (re-runnable), and asserts
// (requirements S15-AC1/AC2, feature OP-11):
//   - the four classic tables and social_search_areas.follow_up_instructions are gone;
//   - every historic brief cost is a search_cost_items row (kind 'brief', the cheap model, same cost + user price, date);
//   - every clarify round that never became a search is a cost item (kind 'understand', same cost + user price,
//     date; a user gone → null; no user price → cost × 2); a used round adds nothing (its search row has it);
//   - the 'clarify' prompt rows are deleted; the other prompts stay;
//   - social_search_save_area keeps its 23-argument call shape: an older server's call with follow-up text,
//     questions, channels and a clarify prompt still saves (and the clarify prompt is skipped); service_role only;
//   - soft_delete_user no longer touches the dropped table; kept tables (players, budgets, searches) are untouched.
//
// Run (from the supabase repo root):
//   DENO_NO_PACKAGE_JSON=1 npx -y deno@2.1.4 test -A supabase/tests/get562_drop_classic_search_test.ts
import { assert, assertEquals, assertRejects } from 'jsr:@std/assert@1'
import { PGlite } from 'npm:@electric-sql/pglite@0.2.17'
import { pg_trgm } from 'npm:@electric-sql/pglite@0.2.17/contrib/pg_trgm'

const MIGRATIONS = new URL('../migrations/', import.meta.url)
const read = (f: string) => Deno.readTextFile(new URL(f, MIGRATIONS))

const HISTORIC = [
  '20261011215121_social_search_traces.sql',
  '20261011225650_social_search_tokens_by_model.sql',
  '20261014011039_players.sql',
  '20261014020000_social_search_rows_scalar_only.sql',
  '20261014020100_social_search_clarify_reviews_budgets.sql',
  '20261016110426_players_area.sql',
  '20261016111259_social_search_saved_players.sql',
  '20261016114519_social_search_areas.sql',
  '20261016213131_social_search_extra_costs.sql',
  '20261017220908_get340_insyt_search_reader.sql',
  '20261018114553_get340_insyt_reviews.sql',
  '20261018151603_get343_search_enhancements.sql',
  '20261019014314_get345_area_data_sources.sql',
  '20261020120000_get348_deterministic_facts.sql',
  '20261022120000_get355_area_social_channels.sql',
  '20261123140000_get472_area_value_model.sql',
  '20261123150000_get475_user_price.sql',
  '20261123170000_get475_double_user_budgets.sql',
  '20261214120000_get543_x_data_source.sql',
]
const GET553 = [
  '20261218120000_get553_player_posts.sql',
  '20261218120100_get553_player_facts_posts.sql',
  '20261218120200_get553_player_removals.sql',
  '20261218120300_get553_setups_and_areas.sql',
  '20261218120400_get553_costs_quotas.sql',
  '20261218120500_get553_reviews_saved_players.sql',
  '20261218120600_get553_criterion_estimates.sql',
  '20261218120700_get553_functions.sql',
  '20261218120800_get553_gdpr_setups.sql',
]
const historic = await Promise.all(HISTORIC.map(read))
const get553 = await Promise.all(GET553.map(read))
const DROP = await read('20261220000100_get562_drop_classic_search.sql')

const STAND_IN = `
create role anon; create role authenticated; create role service_role;
create schema auth;
create table auth.users (id uuid primary key, email text);
create schema storage;
create table storage.buckets (id text primary key, name text, public boolean, file_size_limit bigint, allowed_mime_types text[]);
create schema extensions;
create extension pg_trgm schema extensions;
create table public.users (id uuid default gen_random_uuid(), auth_user_id uuid unique, profile_image_url varchar);
create table public.insyts (
  id uuid default gen_random_uuid() not null, title varchar(150) not null, abstract text not null,
  content_type varchar, sport varchar, price_eur integer not null, insyt_id varchar, tags text[],
  updated_at timestamptz default now(), is_hidden boolean default false, status varchar, published_at timestamptz,
  rating_avg numeric(3,2), rating_count int not null default 0, creator_auth_user_id uuid,
  creator_display_name varchar, visibility text not null default 'public');
grant usage on schema public to anon, authenticated, service_role;
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant execute on functions to anon, authenticated, service_role;
`
const U1 = '10000000-0000-0000-0000-000000000001'
const S1 = '20000000-0000-0000-0000-000000000001'
const PROMPT = (k: string) => `The ${k} prompt, long enough to pass the length check.`
const PROMPTS = JSON.stringify({ clarify: PROMPT('clarify'), plan: PROMPT('plan'), score: PROMPT('score') })

// the call an older server (still classic-aware) makes: follow-up text, a question, a channel, a clarify prompt
const OLD_SAVE = (base: number) => `
  select public.social_search_save_area(
    'soccer', ${base}, 'Football (soccer)', array['footballer'], 'Ask about height.',
    '[{"domain":"fussball.de","discovery":true,"lookup":false}]'::jsonb,
    '[{"id":"age","question":"Age?","options":["U19","U21"],"kind":"choice"}]'::jsonb,
    '${PROMPTS}'::jsonb, 'old@x.co', null, null, null, null,
    '[{"platform":"x","handle":"WhoScored","enabled":true}]'::jsonb) as v`

// deno-lint-ignore no-explicit-any
const q = async (pg: PGlite, s: string, p: unknown[] = []) => (await pg.query<any>(s, p)).rows

async function db() {
  const pg = new PGlite({ extensions: { pg_trgm } })
  await pg.exec(STAND_IN)
  for (const s of historic) await pg.exec(s)
  for (const s of get553) await pg.exec(s)
  await pg.exec(`insert into auth.users (id, email) values ('${U1}', 'a@x.co');`)
  // the classic state: an area saved the old way, a finished search, a brief cost and a clarify round
  assertEquals((await q(pg, OLD_SAVE(0)))[0].v, 1)
  await pg.exec(`
    insert into public.social_searches (id, auth_user_id, user_email, query, status)
      values ('${S1}', '${U1}', 'a@x.co', 'left backs', 'done');
    insert into public.social_search_extra_costs (auth_user_id, search_id, kind, cost_usd, user_price_usd, created_at)
      values ('${U1}', '${S1}', 'brief', 0.0123, 0.0246, '2026-11-26T10:00:00Z');
    insert into public.social_search_clarify_rounds (id, search_id, auth_user_id, user_email, query)
      values (gen_random_uuid(), '${S1}', '${U1}', 'a@x.co', 'left backs');
    insert into public.social_search_clarify_rounds (id, search_id, auth_user_id, user_email, query, cost_usd, user_price_usd, created_at)
      values (gen_random_uuid(), null, '${U1}', 'a@x.co', 'a striker', 0.0040, 0.0080, '2026-12-01T09:00:00Z'),
             (gen_random_uuid(), null, null, 'gone@x.co', 'a keeper', 0.0030, null, '2026-12-02T09:00:00Z');
    insert into public.social_search_budgets (auth_user_id, user_email, daily_budget_usd) values ('${U1}', 'a@x.co', 10);
  `)
  assertEquals((await q(pg, `select count(*)::int as n from public.social_search_area_questions`))[0].n, 1, 'seeded the old way')
  assertEquals((await q(pg, `select count(*)::int as n from public.social_search_area_channels`))[0].n, 1)
  await pg.exec(DROP)
  await pg.exec(DROP) // re-runnable
  return pg
}

const pg = await db()

Deno.test('S15-AC1: the four classic tables and the follow-up column are dropped', async () => {
  for (const t of ['social_search_clarify_rounds', 'social_search_extra_costs', 'social_search_area_questions', 'social_search_area_channels']) {
    assertEquals((await q(pg, `select to_regclass('public.${t}')::text as r`))[0].r, null, t)
  }
  const cols = await q(pg, `select column_name from information_schema.columns where table_schema='public' and table_name='social_search_areas'`)
  assert(!cols.some((c) => c.column_name === 'follow_up_instructions'))
})

Deno.test('kept: searches, budgets, the area and its prompts; the brief cost became one cost item (once, despite the re-run)', async () => {
  assertEquals((await q(pg, `select count(*)::int as n from public.social_searches`))[0].n, 1)
  assertEquals((await q(pg, `select daily_budget_usd::float as d from public.social_search_budgets`))[0].d, 10)
  const items = await q(pg, `select auth_user_id::text as u, search_id::text as s, kind, source, units::float as units,
    cost_usd::float as cost, user_price_usd::float as price, is_benchmark, created_at::text as at from public.search_cost_items where kind = 'brief'`)
  assertEquals(items.length, 1, 'the second run found no old table and copied nothing')
  assertEquals(items[0], { u: U1, s: S1, kind: 'brief', source: 'model:claude-haiku-5-5', units: 1, cost: 0.0123, price: 0.0246, is_benchmark: false, at: '2026-11-26 10:00:00+00' })
})

Deno.test('history of spend: unused clarify rounds became understand cost items (once); a used round added nothing', async () => {
  const items = await q(pg, `select auth_user_id::text as u, search_id::text as s, kind, source, units::float as units,
    cost_usd::float as cost, user_price_usd::float as price, is_benchmark, created_at::text as at
    from public.search_cost_items where kind = 'understand' order by created_at`)
  assertEquals(items, [
    { u: U1, s: null, kind: 'understand', source: 'model:clarify-round', units: 1, cost: 0.004, price: 0.008, is_benchmark: false, at: '2026-12-01 09:00:00+00' },
    { u: null, s: null, kind: 'understand', source: 'model:clarify-round', units: 1, cost: 0.003, price: 0.006, is_benchmark: false, at: '2026-12-02 09:00:00+00' },
  ])
  assertEquals((await q(pg, `select count(*)::int as n from public.search_cost_items`))[0].n, 3, 'brief + 2 unused rounds')
})

Deno.test('OP-11: the clarify prompt rows are deleted; the others stay', async () => {
  const keys = (await q(pg, `select key from public.social_search_area_prompts order by key`)).map((r) => r.key)
  assertEquals(keys, ['plan', 'score'])
})

Deno.test('social_search_save_area: the old 23-argument call still saves, ignoring follow-up, questions, channels and clarify', async () => {
  assertEquals((await q(pg, OLD_SAVE(1)))[0].v, 2)
  const area = await q(pg, `select version, name from public.social_search_areas where id='soccer'`)
  assertEquals(area[0], { version: 2, name: 'Football (soccer)' })
  assertEquals((await q(pg, `select key from public.social_search_area_prompts order by key`)).map((r) => r.key), ['plan', 'score'])
  assertEquals((await q(pg, `select domain from public.social_search_area_sources`)).map((r) => r.domain), ['fussball.de'])
  assertEquals((await q(pg, OLD_SAVE(1)))[0].v, null, 'a stale base still answers null')
  const sig = await q(pg, `select pg_get_function_identity_arguments(p.oid) as a from pg_proc p where proname='social_search_save_area'`)
  assertEquals(sig.length, 1, 'one signature')
  assert(sig[0].a.startsWith('p_id text, p_base_version integer, p_name text, p_search_terms text[], p_follow_up text'))
  await pg.exec('set role anon')
  try {
    await assertRejects(() => pg.query(OLD_SAVE(2)))
  } finally {
    await pg.exec('reset role')
  }
})

Deno.test('soft_delete_user and save_area no longer name a dropped table', async () => {
  const src = await q(pg, `select proname, prosrc from pg_proc where proname in ('soft_delete_user', 'social_search_save_area')`)
  assertEquals(src.length, 2)
  for (const r of src) assert(!/clarify_rounds|extra_costs|area_questions|area_channels|follow_up_instructions/.test(r.prosrc), r.proname)
  assert(/search_setups/.test(src.find((r) => r.proname === 'soft_delete_user')!.prosrc), 'the GET-553 body otherwise')
})
