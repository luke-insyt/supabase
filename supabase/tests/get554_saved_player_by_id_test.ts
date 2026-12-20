// GET-554 — saved_player_upsert_snapshot by player id (20261218121100), on a real Postgres (PGlite,
// in-process; no Docker, no network, no secrets). Replays the same historic + GET-553 migrations as
// get553_social_discovery_data_test.ts, then the fix, and asserts (feature.md §1.3; S5-AC4, S6):
//   - a save by players.id never overwrites a namesake's row (linked to another player or unlinked
//     while another namesake is linked); after phase 2 the two namesakes are two rows;
//   - with no linked namesake, the unlinked classic row of that name is taken over AND linked;
//   - a re-save by id updates its own row (note kept), in any order;
//   - before phase 2 a second namesake raises 23505 'namesake_saved' (never a wrong row);
//   - the classic save (no playerId) is unchanged: the backfilled linked row, else the unlinked row.
//
// Run (from the supabase repo root):
//   DENO_NO_PACKAGE_JSON=1 npx -y deno@2.1.4 test -A supabase/tests/get554_saved_player_by_id_test.ts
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
const FIX = await read('20261218121100_get554_saved_player_by_id.sql')
const historic = await Promise.all(HISTORIC.map(read))
const get553 = await Promise.all(GET553.map(read))

// phase 2 (supabase #79): the REAL migration — the old unique goes, one unlinked row per name stays unique
const PHASE2 = await read('20261218121000_get554_saved_players_drop_old_unique.sql')

const U1 = '10000000-0000-0000-0000-000000000001'
const PX = '30000000-0000-0000-0000-0000000000a1' // "twin name", born 2001
const PY = '30000000-0000-0000-0000-0000000000a2' // "twin name", born 2003
const PZ = '30000000-0000-0000-0000-0000000000a3' // "solo kid"

const STAND_IN = `
create role anon; create role authenticated; create role service_role;
create schema auth;
create table auth.users (id uuid primary key, email text);
create schema storage;
create table storage.buckets (id text primary key, name text, public boolean, file_size_limit bigint, allowed_mime_types text[]);
create schema extensions;
create extension pg_trgm schema extensions;
-- GET-340 reader stand-in (the columns it reads)
create table public.users (id uuid default gen_random_uuid(), auth_user_id uuid unique, profile_image_url varchar);
create table public.insyts (
  id uuid default gen_random_uuid() not null, title varchar(150) not null, abstract text not null,
  content_type varchar, sport varchar, price_eur integer not null, insyt_id varchar, tags text[],
  updated_at timestamptz default now(), is_hidden boolean default false, status varchar, published_at timestamptz,
  rating_avg numeric(3,2), rating_count int not null default 0, creator_auth_user_id uuid,
  creator_display_name varchar, visibility text not null default 'public');
grant usage on schema public to anon, authenticated, service_role;
-- Supabase's default privileges: every NEW table/function in public is granted to the API roles
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant execute on functions to anon, authenticated, service_role;
`

const SEED = `
insert into auth.users (id, email) values ('${U1}', 'u1@x.test');
insert into public.social_search_areas (id, name, search_terms) values ('soccer', 'Football (soccer)', '{footballer}');
insert into public.players (id, display_name, name_key, birth_year, area, first_seen_at) values
  ('${PX}', 'Twin Name', 'twin name', 2001, 'soccer', now()),
  ('${PY}', 'Twin Name', 'twin name', 2003, 'soccer', now()),
  ('${PZ}', 'Solo Kid',  'solo kid',  2005, 'soccer', now());
`

async function db(phase2: boolean): Promise<PGlite> {
  const pg = new PGlite({ extensions: { pg_trgm } })
  await pg.exec(STAND_IN)
  for (const sql of historic) await pg.exec(sql)
  for (const sql of get553) await pg.exec(sql)
  // re-runnable: applied twice
  await pg.exec(FIX)
  await pg.exec(FIX)
  await pg.exec(SEED)
  if (phase2) {
    // re-runnable: applied twice
    await pg.exec(PHASE2)
    await pg.exec(PHASE2)
  }
  return pg
}

async function save(pg: PGlite, nameKey: string, row: Record<string, unknown>): Promise<string> {
  const r = await pg.query<{ id: string }>(`select public.saved_player_upsert_snapshot($1, 'soccer', $2, $3::jsonb) as id`, [U1, nameKey, JSON.stringify(row)])
  return r.rows[0].id
}
// PGlite's now() is one value per transaction, so created_at ties: rows are compared by club (unique per row
// in every test here), never by insert order
async function savedRows(pg: PGlite) {
  return (
    await pg.query<{ id: string; name_key: string; player_id: string | null; club: string | null; note: string | null }>(
      `select id, name_key, player_id, club, note from public.social_search_saved_players where auth_user_id = $1 order by club nulls first, id`,
      [U1],
    )
  ).rows
}

Deno.test('phase 2: a namesake saved by id gets its own row; the other player\'s row is untouched; re-saves hit their own row', async () => {
  const pg = await db(true)
  const x = await save(pg, 'twin name', { playerId: PX, name: 'Twin Name', club: 'FC X' })
  await pg.query(`update public.social_search_saved_players set note = 'x note' where id = $1`, [x])
  const y = await save(pg, 'twin name', { playerId: PY, name: 'Twin Name', club: 'FC Y' })
  assert(x !== y, 'the namesake is a second row, not the first one overwritten')
  assertEquals(
    (await savedRows(pg)).map((r) => [r.player_id, r.club, r.note]),
    [[PX, 'FC X', 'x note'], [PY, 'FC Y', null]],
  )
  // re-save by id → its own row, whichever order; the note stays
  assertEquals(await save(pg, 'twin name', { playerId: PX, club: 'FC X2' }), x)
  assertEquals(await save(pg, 'twin name', { playerId: PY, club: 'FC Y2' }), y)
  assertEquals(
    (await savedRows(pg)).map((r) => [r.player_id, r.club, r.note]),
    [[PX, 'FC X2', 'x note'], [PY, 'FC Y2', null]],
  )
})

Deno.test('the unlinked classic row is taken over and LINKED only when no namesake is linked', async () => {
  const pg = await db(true)
  // a classic save of "solo kid" (no player id)
  const classic = await save(pg, 'solo kid', { name: 'Solo Kid', club: 'FC Classic' })
  assertEquals(await save(pg, 'solo kid', { playerId: PZ, club: 'FC Z' }), classic)
  assertEquals((await savedRows(pg)).map((r) => [r.id, r.player_id, r.club]), [[classic, PZ, 'FC Z']])

  // "twin name": X linked, plus an unlinked classic row → a save of Y inserts, both others untouched
  const x = await save(pg, 'twin name', { playerId: PX, club: 'FC X' })
  // an older classic row of the same name (phase 2 allows one unlinked row next to linked ones)
  const unlinked = (
    await pg.query<{ id: string }>(
      `insert into public.social_search_saved_players (auth_user_id, area, local_id, name, name_key, club)
       values ($1, 'soccer', 'p1', 'Twin Name', 'twin name', 'FC Unlinked') returning id`,
      [U1],
    )
  ).rows[0].id
  const y = await save(pg, 'twin name', { playerId: PY, club: 'FC Y' })
  assert(y !== x && y !== unlinked)
  const twins = (await savedRows(pg)).filter((r) => r.name_key === 'twin name').map((r) => [r.id, r.player_id, r.club])
  assertEquals(twins, [[unlinked, null, 'FC Unlinked'], [x, PX, 'FC X'], [y, PY, 'FC Y']])
})

Deno.test('phase 1 (old unique still there): a second namesake raises 23505 namesake_saved, nothing overwritten', async () => {
  const pg = await db(false)
  const x = await save(pg, 'twin name', { playerId: PX, club: 'FC X' })
  const err = await assertRejects(() => save(pg, 'twin name', { playerId: PY, club: 'FC Y' }))
  assertEquals((err as { code?: string }).code, '23505')
  assert(String((err as Error).message).includes('namesake_saved'))
  assertEquals((await savedRows(pg)).map((r) => [r.id, r.player_id, r.club]), [[x, PX, 'FC X']])
})

Deno.test('classic save (no playerId) unchanged: the one linked row, else the unlinked row, else insert', async () => {
  const pg = await db(true)
  const x = await save(pg, 'twin name', { playerId: PX, club: 'FC X' })
  // exactly one linked, no unlinked → that row (the classic re-save of a backfilled player)
  assertEquals(await save(pg, 'twin name', { name: 'Twin Name', club: 'FC Classic' }), x)
  assertEquals((await savedRows(pg)).map((r) => [r.player_id, r.club]), [[PX, 'FC Classic']])
  // two linked namesakes → the classic save gets (and then keeps) one unlinked row
  await save(pg, 'twin name', { playerId: PY })
  const u = await save(pg, 'twin name', { name: 'Twin Name', club: 'C1' })
  assertEquals(await save(pg, 'twin name', { name: 'Twin Name', club: 'C2' }), u)
  assertEquals(await pg.query(`select count(*)::int as n from public.social_search_saved_players where player_id is null`).then((r) => (r.rows[0] as { n: number }).n), 1)
})

Deno.test('R3: still service_role only', async () => {
  const pg = await db(true)
  const can = async (role: string) =>
    ((await pg.query<{ ok: boolean }>(`select has_function_privilege($1, 'public.saved_player_upsert_snapshot(uuid,text,text,jsonb)', 'execute') as ok`, [role])).rows[0].ok)
  assertEquals([await can('anon'), await can('authenticated'), await can('service_role')], [false, false, true])
})

Deno.test('only the old (user, area, name_key) unique becomes namesake_saved; any other unique violation is re-raised as is', async () => {
  const pg = await db(false)
  // a second unique on the table (stand-in for any other constraint): its violation must not be renamed
  await pg.exec(`create unique index saved_test_club_one on public.social_search_saved_players (auth_user_id, club)`)
  await save(pg, 'solo kid', { playerId: PZ, club: 'FC Same' })
  const err = await assertRejects(() => save(pg, 'twin name', { playerId: PX, club: 'FC Same' }))
  assertEquals((err as { code?: string }).code, '23505')
  assert(!String((err as Error).message).includes('namesake_saved'), String((err as Error).message))
  assert(String((err as Error).message).includes('saved_test_club_one'), String((err as Error).message))
})
