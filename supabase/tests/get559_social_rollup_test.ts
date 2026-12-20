// GET-559 — player_social_rollup (20261219150000), on a real Postgres (PGlite, in-process; no Docker, no
// network, no secrets). Replays the historic + GET-553 migrations (as get553_social_discovery_data_test.ts), then the
// roll-up twice (re-runnable), and asserts (feature.md §7.2; S6-AC3):
//   - per player, month, platform: the LATEST check of each post in the month is summed; null stays null;
//     followers_end = the last account check of the month; merged players get no rows;
//   - the fold rebuilds a never-rolled month older than 24 months BEFORE it deletes that month's checks;
//   - a month older than 24 months that already has monthly rows is never rebuilt (its rows stay as they are);
//   - a second call writes the same rows (idempotent) and folds nothing more;
//   - only service_role can execute it (anon / authenticated are refused), invoker rights, search_path pinned.
//
// Run (from the supabase repo root):
//   DENO_NO_PACKAGE_JSON=1 npx -y deno@2.1.4 test -A supabase/tests/get559_social_rollup_test.ts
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
const ROLLUP = await read('20261219150000_get559_social_rollup.sql')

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
-- Supabase's default privileges: every NEW table/function in public is granted to the API roles
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant execute on functions to anon, authenticated, service_role;
`
const P1 = '30000000-0000-0000-0000-0000000000a1' // has posts + an X account
const P2 = '30000000-0000-0000-0000-0000000000a2' // only old (already rolled, merged-in) history
const P3 = '30000000-0000-0000-0000-0000000000a3' // merged into P1
const V1 = '50000000-0000-0000-0000-000000000001' // P1 YouTube video
const X1 = '50000000-0000-0000-0000-000000000002' // P1 X post
const V3 = '50000000-0000-0000-0000-000000000003' // P3 (merged) video
const NOW = '2026-12-19T00:00:00Z' // fold boundary = 2024-12-01

async function db() {
  const pg = new PGlite({ extensions: { pg_trgm } })
  await pg.exec(STAND_IN)
  for (const s of historic) await pg.exec(s)
  for (const s of get553) await pg.exec(s)
  await pg.exec(ROLLUP)
  await pg.exec(ROLLUP) // re-runnable
  await pg.exec(`
  insert into public.social_search_areas (id, name, search_terms) values ('soccer','Football (soccer)','{footballer}');
  insert into public.players (id, display_name, name_key, area, first_seen_at) values
   ('${P1}','A','a','soccer',now()),('${P2}','B','b','soccer',now()),('${P3}','C','c','soccer',now());
  update public.players set merged_into = '${P1}' where id = '${P3}';
  insert into public.player_posts (id, area_id, platform, url, kind) values
   ('${V1}','soccer','youtube','https://www.youtube.com/watch?v=a','video'),
   ('${X1}','soccer','x','https://x.com/i/status/1','post'),
   ('${V3}','soccer','youtube','https://www.youtube.com/watch?v=c','video');
  insert into public.player_post_links (post_id, player_id, role) values
   ('${V1}','${P1}','subject'),('${X1}','${P1}','subject'),('${V3}','${P3}','subject');
  insert into public.player_identifiers (player_id, kind, value) values ('${P1}','x','pa');
  -- 2024-01 was rolled long ago and holds history a merge summed in: it must never be rebuilt
  insert into public.player_social_monthly (player_id, month, platform, posts, views) values ('${P2}','2024-01-01','x',3,999);
  insert into public.post_metric_checks (post_id, run_id, checked_at, views, likes, source) values
   ('${V1}', gen_random_uuid(), '2024-01-15T00:00:00Z', 7, 1, 'api'),   -- in the already-rolled old month
   ('${V1}', gen_random_uuid(), '2024-05-10T00:00:00Z', 10, 1, 'api'),  -- old month never rolled: rebuild, then fold
   ('${V1}', gen_random_uuid(), '2026-10-03T00:00:00Z', 100, 5, 'api'),
   ('${V1}', gen_random_uuid(), '2026-10-20T00:00:00Z', 150, null, 'api'), -- latest of October wins (likes null)
   ('${X1}', gen_random_uuid(), '2026-12-02T00:00:00Z', null, 7, 'api'),  -- X gave no views: null, not 0
   ('${V3}', gen_random_uuid(), '2026-12-03T00:00:00Z', 500, 50, 'api'); -- merged player: no row
  insert into public.account_metric_checks (identifier_kind, identifier_value, run_id, checked_at, followers, source) values
   ('x','pa',gen_random_uuid(),'2026-12-01T00:00:00Z',40,'api'),('x','pa',gen_random_uuid(),'2026-12-08T00:00:00Z',42,'api');
  `)
  return pg
}
// deno-lint-ignore no-explicit-any
const q = async (pg: PGlite, s: string, p: unknown[] = []) => (await pg.query<any>(s, p)).rows
const monthly = (pg: PGlite) =>
  q(pg, `select player_id, month::text as month, platform, posts, views::int as views, likes::int as likes,
                followers_end::int as followers_end
           from public.player_social_monthly order by 1, 2, 3`)

Deno.test('rollup: latest check per month, nulls stay null, merged players skipped, followers_end', async () => {
  const pg = await db()
  const [r] = await q(pg, `select * from public.player_social_rollup($1)`, [NOW])
  const rows = await monthly(pg)
  const p1 = rows.filter((x) => x.player_id === P1)
  assertEquals(p1, [
    { player_id: P1, month: '2024-05-01', platform: 'youtube', posts: 1, views: 10, likes: 1, followers_end: null },
    { player_id: P1, month: '2026-10-01', platform: 'youtube', posts: 1, views: 150, likes: null, followers_end: null },
    { player_id: P1, month: '2026-12-01', platform: 'x', posts: 1, views: null, likes: 7, followers_end: 42 },
  ])
  assertEquals(rows.filter((x) => x.player_id === P3), [], 'a merged player gets no rows')
  assertEquals(r.months_rolled, 3) // 2024-05 (never rolled), 2026-10 (no row yet), 2026-12 (recent)
  assertEquals(r.rows_written, 3)
})

Deno.test('fold: a never-rolled month older than 24 months is rebuilt BEFORE its checks are deleted', async () => {
  const pg = await db()
  const [r] = await q(pg, `select * from public.player_social_rollup($1)`, [NOW])
  assertEquals(r.checks_folded, 2) // 2024-01 and 2024-05
  assertEquals(r.account_checks_folded, 0)
  const left = await q(pg, `select count(*)::int as n from public.post_metric_checks where checked_at < '2024-12-01'`)
  assertEquals(left[0].n, 0)
  const may = (await monthly(pg)).filter((x) => x.month === '2024-05-01')
  assertEquals(may.length, 1, '2024-05 history survives the fold')
  assertEquals(may[0].views, 10)
})

Deno.test('fold: an old month that already has monthly rows is never rebuilt', async () => {
  const pg = await db()
  await q(pg, `select * from public.player_social_rollup($1)`, [NOW])
  const jan = (await monthly(pg)).filter((x) => x.month === '2024-01-01')
  assertEquals(jan, [{ player_id: P2, month: '2024-01-01', platform: 'x', posts: 3, views: 999, likes: null, followers_end: null }])
})

Deno.test('idempotent: a second call writes the same rows and folds nothing more', async () => {
  const pg = await db()
  await q(pg, `select * from public.player_social_rollup($1)`, [NOW])
  const first = await monthly(pg)
  const [r2] = await q(pg, `select * from public.player_social_rollup($1)`, [NOW])
  assertEquals(await monthly(pg), first)
  assertEquals(r2.checks_folded, 0)
  assertEquals(r2.account_checks_folded, 0)
  assertEquals(r2.months_rolled, 1) // only 2026-12: 2026-11 has no checks, 2026-10 already has rows
})

Deno.test('access: EXECUTE for service_role only; invoker rights; search_path pinned', async () => {
  const pg = await db()
  const grants = await q(pg, `select grantee from information_schema.routine_privileges
                               where routine_name = 'player_social_rollup' and privilege_type = 'EXECUTE' order by 1`)
  const who = grants.map((g) => g.grantee)
  assert(who.includes('service_role'))
  for (const r of ['anon', 'authenticated', 'PUBLIC']) assert(!who.includes(r), `${r} must not execute`)
  const [fn] = await q(pg, `select prosecdef, proconfig from pg_proc where proname = 'player_social_rollup'`)
  assertEquals(fn.prosecdef, false)
  assertEquals(fn.proconfig, ['search_path=public'])
  for (const role of ['anon', 'authenticated']) {
    await assertRejects(() => pg.exec(`set role ${role}; select public.player_social_rollup();`), Error, 'permission denied')
    await pg.exec('reset role')
  }
  await pg.exec(`set role service_role`)
  await pg.query(`select * from public.player_social_rollup($1)`, [NOW])
  await pg.exec('reset role')
})
