// GET-560 — the live criteria estimates functions (20261219140000), on a real Postgres (PGlite,
// in-process; no Docker, no network, no secrets). Replays the same historic + GET-553 migrations as
// get553_social_discovery_data_test.ts, then the GET-560 migration twice (re-runnable), and asserts
// (feature.md §6.3, §7.2; requirements S9-AC1 to AC3, R3):
//   - S9-AC1: one event per (search, criterion, slice); a retried append adds nothing;
//   - S9-AC2: apply sums events per stats key in SQL and ADDS them to criterion_stats (a second batch on
//     the same key adds, never overwrites); events are marked processed; a re-run applies nothing;
//     p_limit caps a batch (the rest waits for the next run); months bucket by the event's UTC month;
//   - S9-AC3: read returns the slice / region / all levels with the 6-month half-life weights; purge
//     deletes processed events older than 30 days only (never an unprocessed one);
//   - R3: the three functions are service_role only.
// PGlite is ONE connection: two workers at the same time (SKIP LOCKED) and parallel appends are proven
// by getinsyts-native server/src/data/criterion-estimates.staging.test.ts against staging.
//
// Run (from the supabase repo root):
//   DENO_NO_PACKAGE_JSON=1 npx -y deno@2.1.4 test -A supabase/tests/get560_criterion_estimates_test.ts
import { assert, assertEquals } from 'jsr:@std/assert@1'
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
const GET560 = await read('20261219140000_get560_criterion_estimates_functions.sql')

const S1 = '20000000-0000-0000-0000-000000000001'
const S2 = '20000000-0000-0000-0000-000000000002'
const S3 = '20000000-0000-0000-0000-000000000003'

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

async function db(): Promise<PGlite> {
  const pg = new PGlite({ extensions: { pg_trgm } })
  await pg.exec(STAND_IN)
  for (const sql of historic) await pg.exec(sql)
  for (const sql of get553) await pg.exec(sql)
  // re-runnable: applied twice
  await pg.exec(GET560)
  await pg.exec(GET560)
  await pg.exec(`insert into public.social_searches (id, query) values ('${S1}', 'a'), ('${S2}', 'b'), ('${S3}', 'c')`)
  return pg
}

type Ev = {
  search: string
  criterion: string
  region?: string
  pos?: string
  seen: number
  stated: number
  asked?: number
  at?: string
}
async function append(pg: PGlite, evs: Ev[]) {
  for (const e of evs)
    await pg.query(
      `insert into public.criterion_count_events
         (search_id, area_id, criterion, region, position_group, posts_seen, posts_stated, players_seen, players_stated, asked, created_at)
       values ($1, 'soccer', $2, $3, $4, $5, $6, $7, $8, $9, coalesce($10::timestamptz, now()))
       on conflict (search_id, criterion, region, position_group, platform) do nothing`,
      [e.search, e.criterion, e.region ?? '', e.pos ?? '', e.seen, e.stated, Math.ceil(e.seen / 2), Math.ceil(e.stated / 2), e.asked ?? 0, e.at ?? null],
    )
}
const apply = async (pg: PGlite, limit = 5000) =>
  (await pg.query<{ events: number; stat_rows: number }>(`select * from public.criterion_estimates_apply($1)`, [limit])).rows[0]
const stats = async (pg: PGlite) =>
  (
    await pg.query<{ criterion: string; region: string; position_group: string; month: string; posts_seen: string; posts_stated: string; players_seen: string; asked_count: string }>(
      `select criterion, region, position_group, to_char(month, 'YYYY-MM-DD') as month, posts_seen::text, posts_stated::text,
              players_seen::text, asked_count::text
         from public.criterion_stats order by criterion, region, position_group, month`,
    )
  ).rows.map((r) => [r.criterion, r.region, r.position_group, r.month, Number(r.posts_seen), Number(r.posts_stated), Number(r.players_seen), Number(r.asked_count)])

Deno.test('S9-AC1: one event per (search, criterion, slice); a retried append adds nothing', async () => {
  const pg = await db()
  const ev = { search: S1, criterion: 'foot', region: 'ghana', pos: 'winger', seen: 40, stated: 6, asked: 1 }
  await append(pg, [ev, ev, { ...ev, region: 'nigeria' }])
  const n = (await pg.query<{ n: number }>(`select count(*)::int n from public.criterion_count_events`)).rows[0].n
  assertEquals(n, 2)
})

Deno.test('S9-AC2: apply sums per key in SQL, adds to the stats, marks processed; a re-run adds nothing', async () => {
  const pg = await db()
  const at = '2026-12-10T10:00:00Z'
  await append(pg, [
    { search: S1, criterion: 'foot', region: 'ghana', pos: 'winger', seen: 40, stated: 6, asked: 1, at },
    { search: S2, criterion: 'foot', region: 'ghana', pos: 'winger', seen: 10, stated: 4, at },
    { search: S1, criterion: 'club', region: 'ghana', pos: 'winger', seen: 40, stated: 20, at },
  ])
  assertEquals(await apply(pg), { events: 3, stat_rows: 2 })
  assertEquals(await stats(pg), [
    ['club', 'ghana', 'winger', '2026-12-01', 40, 20, 20, 0],
    ['foot', 'ghana', 'winger', '2026-12-01', 50, 10, 25, 1],
  ])
  // nothing left: a second run applies nothing and the stats stay put
  assertEquals(await apply(pg), { events: 0, stat_rows: 0 })
  assertEquals((await stats(pg))[1][4], 50)
  // a later batch on the same key ADDS (x = x + excluded.x), never overwrites
  await append(pg, [{ search: S3, criterion: 'foot', region: 'ghana', pos: 'winger', seen: 5, stated: 5, asked: 1, at }])
  assertEquals(await apply(pg), { events: 1, stat_rows: 1 })
  assertEquals((await stats(pg))[1], ['foot', 'ghana', 'winger', '2026-12-01', 55, 15, 28, 2])
  const left = (await pg.query<{ n: number }>(`select count(*)::int n from public.criterion_count_events where processed_at is null`)).rows[0].n
  assertEquals(left, 0)
})

Deno.test('S9-AC2: p_limit caps a batch in id order; months bucket by the event UTC month', async () => {
  const pg = await db()
  await append(pg, [
    { search: S1, criterion: 'height', seen: 10, stated: 1, at: '2026-11-30T23:30:00Z' },
    { search: S2, criterion: 'height', seen: 10, stated: 2, at: '2026-12-01T00:30:00Z' },
    { search: S3, criterion: 'height', seen: 10, stated: 3, at: '2026-12-02T00:30:00Z' },
  ])
  assertEquals(await apply(pg, 2), { events: 2, stat_rows: 2 })
  assertEquals((await stats(pg)).map((r) => [r[3], r[4], r[5]]), [['2026-11-01', 10, 1], ['2026-12-01', 10, 2]])
  assertEquals(await apply(pg, 2), { events: 1, stat_rows: 1 })
  assertEquals((await stats(pg)).map((r) => [r[3], r[4], r[5]]), [['2026-11-01', 10, 1], ['2026-12-01', 20, 5]])
})

Deno.test('S9-AC3: read returns slice / region / all with the 6-month half-life', async () => {
  const pg = await db()
  await pg.exec(`
    insert into public.criterion_stats (area_id, criterion, region, position_group, month, posts_seen, posts_stated) values
      ('soccer', 'foot', 'ghana',   'winger',  '2026-12-01', 100, 20),
      ('soccer', 'foot', 'ghana',   'striker', '2026-06-01', 100, 50),
      ('soccer', 'foot', 'nigeria', '',        '2026-12-01', 300, 30),
      ('soccer', 'foot', 'ghana',   'winger',  '2023-01-01', 999, 999),
      ('hockey', 'foot', 'ghana',   'winger',  '2026-12-01', 999, 999)`)
  const rows = (
    await pg.query<{ criterion: string; level: string; raw_posts: string; w_seen: number; w_stated: number }>(
      `select * from public.criterion_estimates_read('soccer', 'ghana', 'winger', '2026-12-19T12:00:00Z')`,
    )
  ).rows.map((r) => [r.criterion, r.level, Number(r.raw_posts), Math.round(r.w_seen * 100) / 100, Math.round(r.w_stated * 100) / 100])
  // June is 6 months back: weight 0.5. 2023-01 is outside the 36-month window; hockey is another area.
  assertEquals(rows, [
    ['foot', 'all', 500, 100 + 50 + 300, 20 + 25 + 30],
    ['foot', 'region', 200, 150, 45],
    ['foot', 'slice', 100, 100, 20],
  ])
  // no region asked: only the 'all' level
  const all = (await pg.query<{ level: string }>(`select level from public.criterion_estimates_read('soccer', '', '', '2026-12-19T12:00:00Z')`)).rows
  assertEquals(all.map((r) => r.level), ['all'])
})

Deno.test('S9-AC3: purge deletes events processed more than 30 days ago, never an unprocessed one', async () => {
  const pg = await db()
  await append(pg, [
    { search: S1, criterion: 'foot', seen: 1, stated: 1 },
    { search: S2, criterion: 'foot', seen: 1, stated: 1 },
    { search: S3, criterion: 'foot', seen: 1, stated: 1, at: '2020-01-01T00:00:00Z' },
  ])
  await pg.exec(`
    update public.criterion_count_events set processed_at = now() - interval '31 days' where search_id = '${S1}';
    update public.criterion_count_events set processed_at = now() - interval '29 days' where search_id = '${S2}';`)
  const n = (await pg.query<{ n: number }>(`select public.criterion_estimates_purge() as n`)).rows[0].n
  assertEquals(n, 1)
  const left = (await pg.query<{ search_id: string }>(`select search_id from public.criterion_count_events order by search_id`)).rows
  assertEquals(left.map((r) => r.search_id), [S2, S3])
})

Deno.test('R3: the three functions are service_role only', async () => {
  const pg = await db()
  for (const fn of [
    'public.criterion_estimates_apply(integer)',
    'public.criterion_estimates_purge(integer, integer)',
    'public.criterion_estimates_read(text, text, text, timestamptz, numeric, integer)',
  ]) {
    for (const role of ['anon', 'authenticated']) {
      const r = (await pg.query<{ ok: boolean }>(`select has_function_privilege($1, $2, 'execute') as ok`, [role, fn])).rows[0]
      assert(!r.ok, `${role} can execute ${fn}`)
    }
    const s = (await pg.query<{ ok: boolean }>(`select has_function_privilege('service_role', $1, 'execute') as ok`, [fn])).rows[0]
    assert(s.ok, `service_role can't execute ${fn}`)
  }
})
