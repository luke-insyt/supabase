// GET-553 — social discovery data model (sub-ticket A of GET-552), checked on a real Postgres
// (PGlite, in-process; no Docker, no network, no secrets).
//
// Builds the Search schema by replaying the REAL historic migrations (social_searches → players →
// facts → areas → saved players → reviews → GET-343/345/348/355/472/475/543) over a minimal
// stand-in (auth.users, storage.buckets, users/insyts for the GET-340 reader, pg_trgm), with
// Supabase's default privileges so the server-only revokes are really tested. Seeds classic rows,
// then applies the nine GET-553 migrations TWICE (re-runnable) and asserts
// (webflow-app-documentation features/social-search/social_discovery/feature.md §1–§3,
// requirements S4/S5/S10, R3/R5):
//   - R3: every new table has RLS on, no policies, no anon/authenticated privilege; every new
//     function is service_role only;
//   - S5-AC8: the classic rows and every CHECK value of today still pass (facts, reviews, searches,
//     the classic saved-player upsert on (auth_user_id, area, name_key));
//   - S5-AC4: the backfill links exactly-one-match rows only; saved_player_upsert_snapshot keeps one
//     row on a classic re-save of a backfilled player, in phase 1 and after phase 2 (the real
//     20261218121000 migration, applied twice);
//   - player_create_or_get (name, identifier under another name, link_to → survivor, birth veto,
//     removal tombstones), player_persist_batch (duplicate keys in one batch, skipped bad values,
//     contact only 18+, idempotent re-run, one metric row per run, summary rules S5-AC2/S4-AC8),
//     player_merge (S4-AC7 union with every clash), player_remove (S5-AC5, shared post kept),
//     quota_reserve/settle and ig_hashtag_reserve (S10-AC3/AC5), feedback holds (S4-AC5), setups
//     (S1-AC5, cap 20), the persist claim (S5-AC7), social_search_save_area's old and new call
//     shapes (R4), the prune leaving post facts alone, soft_delete_user covering setups.
// PGlite is ONE connection: advisory-lock and row-lock concurrency (parallel batches, parallel
// reserves, remove during a batch) is proven by the staging tests in getinsyts-native
// (server/src/data/*.staging.test.ts), not here.
//
// Run (from the supabase repo root):
//   DENO_NO_PACKAGE_JSON=1 npx -y deno@2.1.4 test -A supabase/tests/get553_social_discovery_data_test.ts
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
// phase 2 of saved players (ships after the B0 server is live): applied inside the S5-AC4 test only
const PHASE2 = await read('20261218121000_get554_saved_players_drop_old_unique.sql')

const U1 = '10000000-0000-0000-0000-000000000001'
const U2 = '10000000-0000-0000-0000-000000000002'
const U3 = '10000000-0000-0000-0000-000000000003'
const U4 = '10000000-0000-0000-0000-000000000004'
const S1 = '20000000-0000-0000-0000-000000000001'
const S2 = '20000000-0000-0000-0000-000000000002'
const PA = '30000000-0000-0000-0000-00000000000a' // "max muster", linked by the backfill
const PB1 = '30000000-0000-0000-0000-0000000000b1' // two "twin name" players: no backfill
const PB2 = '30000000-0000-0000-0000-0000000000b2'
const RUN1 = '40000000-0000-0000-0000-000000000001'
const RUN2 = '40000000-0000-0000-0000-000000000002'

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

const CLASSIC = `
insert into auth.users (id, email) values ('${U1}', 'u1@x.test'), ('${U2}', 'u2@x.test'), ('${U3}', 'u3@x.test'), ('${U4}', 'u4@x.test');
insert into public.social_search_areas (id, name, search_terms) values ('soccer', 'Football (soccer)', '{footballer}'), ('volleyball', 'Volleyball', '{volleyball}');
insert into public.social_searches (id, auth_user_id, query) values ('${S1}', '${U1}', 'a classic search'), ('${S2}', '${U2}', 'another');
insert into public.players (id, display_name, name_key, birth_year, area, first_seen_at) values
  ('${PA}',  'Max Muster', 'max muster', 2004, 'soccer', now() - interval '3 days'),
  ('${PB1}', 'Twin Name',  'twin name',  2001, 'soccer', now() - interval '2 days'),
  ('${PB2}', 'Twin Name',  'twin name',  2003, 'soccer', now() - interval '1 days');
insert into public.player_identifiers (kind, value, player_id) values ('transfermarkt', '123', '${PA}');
insert into public.player_facts (area_id, source_kind, source_id, name_key, player_id, field, value)
  values ('soccer', 'transfermarkt', '123', 'max muster', '${PA}', 'club', 'FC Classic');
insert into public.social_search_saved_players (auth_user_id, area, search_id, local_id, name, name_key, note) values
  ('${U1}', 'soccer', '${S1}', 'p1', 'Max Muster', 'max muster', 'my note'),
  ('${U1}', 'soccer', '${S1}', 'p2', 'Twin Name', 'twin name', null),
  ('${U2}', 'soccer', '${S2}', 'p9', 'Nobody Here', 'nobody here', null);
insert into public.social_search_reviews (search_id, auth_user_id, target_kind, target_id, rating)
  values ('${S1}', '${U1}', 'insyt', 'ins-1', 1), ('${S1}', '${U1}', 'search', '${S1}', 4);
`

async function db(): Promise<PGlite> {
  const pg = new PGlite({ extensions: { pg_trgm } })
  await pg.exec(STAND_IN)
  for (const sql of historic) await pg.exec(sql)
  await pg.exec(CLASSIC)
  for (const sql of get553) await pg.exec(sql)
  return pg
}

let shared: PGlite | null = null
async function fresh(): Promise<PGlite> {
  return await db()
}
async function once(): Promise<PGlite> {
  shared ??= await db()
  return shared
}

async function rows<T>(pg: PGlite, sql: string, params: unknown[] = []): Promise<T[]> {
  return (await pg.query<T>(sql, params)).rows
}
async function one<T>(pg: PGlite, sql: string, params: unknown[] = []): Promise<T> {
  return (await pg.query<T>(sql, params)).rows[0]
}
async function val<T = number>(pg: PGlite, sql: string, params: unknown[] = []): Promise<T> {
  const r = (await pg.query<Record<string, T>>(sql, params)).rows[0]
  return Object.values(r)[0]
}

const NEW_TABLES = [
  'player_posts', 'player_post_links', 'player_identifier_candidates', 'player_insyts', 'post_metric_checks',
  'account_metric_checks', 'player_social_monthly', 'player_removals', 'player_removal_identifiers', 'search_setups',
  'search_setup_items', 'area_default_setup_items', 'area_setup_locks', 'area_focuses', 'area_focus_weights',
  'area_blocked_accounts', 'area_signal_lists', 'area_criterion_priors', 'search_cost_items', 'quota_counters',
  'ig_hashtag_slots', 'search_lane_runs', 'search_switches', 'criterion_count_events', 'criterion_stats',
]
const NEW_FUNCTIONS = [
  'player_survivor(uuid)', 'player_try_timestamptz(text)', 'player_identifier_blocked(text,text,text)',
  'player_create_or_get(text,text,text,integer,date,text,text,text,text,text[],uuid,timestamptz)',
  'player_refresh_summary(uuid[])', 'player_persist_batch(uuid,uuid,text,uuid[],jsonb,jsonb,jsonb,jsonb,jsonb,jsonb)',
  'player_insyts_link(uuid,jsonb,text)', 'player_merge(uuid,uuid,text)', 'player_remove(uuid,text,timestamptz,text)',
  'quota_reserve(text,date,numeric,numeric)', 'quota_settle(text,date,numeric,numeric)', 'ig_hashtag_reserve(text,integer)',
  'social_search_feedback_upsert(text,uuid,text,uuid,uuid,uuid,uuid,uuid,text,integer)',
  'player_fact_set_state(uuid,text,text)', 'social_discovery_persist_claim(integer)',
  'search_setup_create(uuid,text,text,jsonb)', 'search_setup_update(uuid,uuid,integer,text,jsonb)', 'saved_player_upsert_snapshot(uuid,text,text,jsonb)',
  'social_search_save_area(text,integer,text,text[],text,jsonb,jsonb,jsonb,text,text[],jsonb,jsonb,jsonb,jsonb,jsonb,text,integer,jsonb,jsonb,jsonb,jsonb,jsonb,jsonb)',
  'player_facts_prune()', 'soft_delete_user(uuid,uuid,date,text)',
]

// ---------------------------------------------------------------------------------------------
// helpers around the functions
// ---------------------------------------------------------------------------------------------
type Got = { player_id: string | null; created: boolean; blocked: boolean }
const createOrGet = (pg: PGlite, area: string, key: string, opts: { by?: number; ids?: string[]; linkTo?: string } = {}) =>
  one<Got>(pg, `select * from public.player_create_or_get($1, $2, $3, $4, null, null, null, null, null, $5, $6, null)`, [
    area, key, key, opts.by ?? null, opts.ids ?? null, opts.linkTo ?? null,
  ])

const batch = (pg: PGlite, run: string, ids: string[], b: Record<string, unknown[]>) =>
  val<Record<string, number | string[]> & { dropped: string[] }>(
    pg,
    `select public.player_persist_batch($1, $2, 'soccer', $3::uuid[], $4::jsonb, $5::jsonb, $6::jsonb, $7::jsonb, $8::jsonb, $9::jsonb)`,
    [S1, run, ids, ...['posts', 'links', 'facts', 'identifiers', 'candidates', 'metrics'].map((k) => JSON.stringify(b[k] ?? []))],
  )

const YT = 'https://www.youtube.com/watch?v=abc'
const XP = 'https://x.com/i/status/42'

// =============================================================================================

Deno.test('re-runnable: every GET-553 migration applies a second time without error or change', async () => {
  const pg = await fresh()
  const before = await rows(pg, `select key, enabled from public.search_switches order by key`)
  const saved = await rows(pg, `select id, player_id from public.social_search_saved_players order by id`)
  for (const sql of get553) await pg.exec(sql)
  assertEquals(await rows(pg, `select key, enabled from public.search_switches order by key`), before)
  assertEquals(await rows(pg, `select id, player_id from public.social_search_saved_players order by id`), saved)
  assertEquals(before.length, 6)
  // an admin's switch change survives a re-run (on conflict do nothing)
  await pg.exec(`update public.search_switches set enabled = false where key = 'worker_persist'`)
  for (const sql of get553) await pg.exec(sql)
  assertEquals(await val<boolean>(pg, `select enabled from public.search_switches where key = 'worker_persist'`), false)
  assertEquals(await val<boolean>(pg, `select enabled from public.search_switches where key = 'instagram_api'`), false)
  // the banner keys on the last successful test (nullable until one ran)
  assertEquals(await one(pg, `select last_test_ok, last_test_ok_at from public.search_switches where key = 'instagram_api'`), { last_test_ok: null, last_test_ok_at: null })
})

Deno.test('R3: new tables RLS on, no policies, no anon/authenticated privilege; functions service_role only', async () => {
  const pg = await once()
  for (const t of NEW_TABLES) {
    const r = await one<{ rls: boolean; policies: number; anon: boolean; authd: boolean; svc: boolean }>(
      pg,
      `select c.relrowsecurity as rls,
              (select count(*)::int from pg_policies p where p.schemaname = 'public' and p.tablename = c.relname) as policies,
              has_table_privilege('anon', c.oid, 'select,insert,update,delete') as anon,
              has_table_privilege('authenticated', c.oid, 'select,insert,update,delete') as authd,
              has_table_privilege('service_role', c.oid, 'select,insert,update,delete') as svc
         from pg_class c where c.oid = ('public.' || $1)::regclass`,
      [t],
    )
    assertEquals(r, { rls: true, policies: 0, anon: false, authd: false, svc: true }, t)
  }
  for (const f of NEW_FUNCTIONS) {
    for (const role of ['anon', 'authenticated']) {
      assertEquals(await val<boolean>(pg, `select has_function_privilege($1, 'public.${f}', 'execute')`, [role]), false, `${role} ${f}`)
    }
    assertEquals(await val<boolean>(pg, `select has_function_privilege('service_role', 'public.${f}', 'execute')`), true, f)
  }
  // a column-level read through the API roles is refused too
  await pg.exec(`set role anon`)
  await assertRejects(() => pg.query(`select url from public.player_posts`), Error, 'permission denied')
  await pg.exec(`reset role`)
})

Deno.test('R5: no jsonb column in any new table', async () => {
  const pg = await once()
  const n = await val(
    pg,
    `select count(*)::int from information_schema.columns
      where table_schema = 'public' and data_type in ('json', 'jsonb') and table_name = any($1)`,
    [NEW_TABLES],
  )
  assertEquals(n, 0)
})

Deno.test('S5-AC8: classic rows and every CHECK value of today still pass', async () => {
  const pg = await fresh()
  assertEquals(await val(pg, `select count(*)::int from public.player_facts where source_kind = 'transfermarkt' and state = 'ok'`), 1)
  for (const s of ['wikidata', 'api-football', 'sportmonks', 'fupa', 'transfermarkt']) {
    for (const f of ['age', 'club', 'position', 'foot', 'league', 'nationality', 'gender', 'minutes', 'appearances', 'goals', 'assists']) {
      await pg.query(`insert into public.player_facts (area_id, source_kind, source_id, name_key, field, value) values ('soccer', $1, 'x', 'k', $2, 'v')`, [s, f])
    }
  }
  // a post fact needs its post, player, quote and first-hand flag
  await assertRejects(
    () => pg.query(`insert into public.player_facts (area_id, source_kind, source_id, name_key, field, value) values ('soccer', 'post', 'x', 'k', 'club', 'v')`),
    Error,
    'player_facts_post_shape',
  )
  for (const k of ['search', 'player', 'fact', 'insyt']) {
    await pg.query(`insert into public.social_search_reviews (search_id, auth_user_id, target_kind, target_id, rating) values ($1, $2, $3, 'cl-' || $3, $4)`, [
      S2, U2, k, k === 'search' ? 5 : -1,
    ])
  }
  await assertRejects(
    () => pg.query(`insert into public.social_search_reviews (auth_user_id, target_kind, target_id, rating) values ($1, 'insyt', 'i', 1)`, [U2]),
    Error,
    'social_search_reviews_target_shape',
  )
  // a classic search row: none of the new columns given
  await pg.query(`insert into public.social_searches (id, auth_user_id, query, status) values (gen_random_uuid(), $1, 'q', 'done')`, [U1])
  const r = await one<{ engine: string; kind: string; costs_itemised: boolean; persist_state: string }>(
    pg,
    `select engine, kind, costs_itemised, persist_state from public.social_searches where id = $1`,
    [S1],
  )
  assertEquals(r, { engine: 'classic', kind: 'search', costs_itemised: false, persist_state: 'none' })
  // the classic area keeps its engine
  assertEquals(await val<string>(pg, `select engine from public.social_search_areas where id = 'soccer'`), 'classic')
  // the area-package tables start empty (R4)
  for (const t of ['area_default_setup_items', 'area_setup_locks', 'area_focuses', 'area_focus_weights', 'area_blocked_accounts', 'area_signal_lists', 'area_criterion_priors']) {
    assertEquals(await val(pg, `select count(*)::int from public.${t}`), 0, t)
  }
})

Deno.test('S5-AC4: backfill links exactly-one matches; classic upsert and the snapshot RPC keep one row (phase 1 and 2)', async () => {
  const pg = await fresh()
  const saved = await rows<{ name_key: string; player_id: string | null }>(
    pg,
    `select name_key, player_id from public.social_search_saved_players order by name_key`,
  )
  assertEquals(saved, [
    { name_key: 'max muster', player_id: PA },
    { name_key: 'nobody here', player_id: null },
    { name_key: 'twin name', player_id: null },
  ])
  // classic savePlayer() still upserts on the old unique (phase 1)
  await pg.query(
    `insert into public.social_search_saved_players (auth_user_id, area, search_id, local_id, name, name_key, club)
     values ($1, 'soccer', $2, 'p1', 'Max Muster', 'max muster', 'FC New')
     on conflict (auth_user_id, area, name_key) do update set club = excluded.club, local_id = excluded.local_id`,
    [U1, S1],
  )
  const linkedId = await val<string>(pg, `select id from public.social_search_saved_players where auth_user_id = $1 and name_key = 'max muster'`, [U1])
  // a classic re-save of the backfilled player through the RPC → the linked row, note kept
  const resave = async () =>
    await val<string>(pg, `select public.saved_player_upsert_snapshot($1, 'soccer', 'max muster', $2::jsonb)`, [
      U1, JSON.stringify({ searchId: S2, localId: 'p7', name: 'Max Muster', club: 'FC Newer', matchPct: 140 }),
    ])
  assertEquals(await resave(), linkedId)
  const row = await one<{ n: number; club: string; note: string; match_pct: number; player_id: string }>(
    pg,
    `select count(*) over ()::int as n, club, note, match_pct, player_id from public.social_search_saved_players where auth_user_id = $1 and name_key = 'max muster'`,
    [U1],
  )
  assertEquals(row, { n: 1, club: 'FC Newer', note: 'my note', match_pct: 100, player_id: PA })
  // a first save inserts
  const fresh1 = await val<string>(pg, `select public.saved_player_upsert_snapshot($1, 'soccer', 'new kid', '{"name":"New Kid"}'::jsonb)`, [U3])
  assert(fresh1)
  // phase 2 (GET-554): the REAL migration, twice (re-runnable) — the old unique goes (found by its
  // columns: its name differs per database), the partial snapshot index comes; the RPC still keeps one row
  // staging's constraint carries the column's old name (sport): mimic it, the migration must still find it
  await pg.exec(`alter table public.social_search_saved_players rename constraint social_search_saved_players_auth_user_id_area_name_key_key
    to social_search_saved_players_auth_user_id_sport_name_key_key`)
  for (let i = 0; i < 2; i++) await pg.exec(PHASE2)
  assertEquals(
    await val(pg, `select count(*)::int from pg_constraint where conrelid = 'public.social_search_saved_players'::regclass and contype = 'u'`),
    0,
  )
  assertEquals(await val<string>(pg, `select indexdef from pg_indexes where indexname = 'social_search_saved_players_snapshot_one'`),
    'CREATE UNIQUE INDEX social_search_saved_players_snapshot_one ON public.social_search_saved_players USING btree (auth_user_id, area, name_key) WHERE (player_id IS NULL)')
  assertEquals(await resave(), linkedId)
  assertEquals(await val(pg, `select count(*)::int from public.social_search_saved_players where auth_user_id = $1 and name_key = 'max muster'`, [U1]), 1)
  // the unlinked "twin name" row is updated in place
  const twin = await val<string>(pg, `select id from public.social_search_saved_players where auth_user_id = $1 and name_key = 'twin name'`, [U1])
  assertEquals(await val<string>(pg, `select public.saved_player_upsert_snapshot($1, 'soccer', 'twin name', '{"name":"Twin Name"}'::jsonb)`, [U1]), twin)
  // phase 2 lets a user save BOTH namesakes by players.id (one linked row each) next to the unlinked snapshot…
  for (const p of [PB1, PB2]) {
    await pg.query(
      `insert into public.social_search_saved_players (auth_user_id, area, name, name_key, player_id) values ($1, 'soccer', 'Twin Name', 'twin name', $2)`,
      [U1, p],
    )
  }
  assertEquals(await val(pg, `select count(*)::int from public.social_search_saved_players where auth_user_id = $1 and name_key = 'twin name'`, [U1]), 3)
  // …but never a second unlinked snapshot for the same (user, area, name_key)
  await assertRejects(() =>
    pg.query(`insert into public.social_search_saved_players (auth_user_id, area, name, name_key) values ($1, 'soccer', 'Twin Name', 'twin name')`, [U1]),
  )
  // and the RPC, with two linked rows + the unlinked one, refreshes the unlinked one (no new row)
  assertEquals(await val<string>(pg, `select public.saved_player_upsert_snapshot($1, 'soccer', 'twin name', '{"name":"Twin Name","club":"X"}'::jsonb)`, [U1]), twin)
  assertEquals(await val(pg, `select count(*)::int from public.social_search_saved_players where auth_user_id = $1 and name_key = 'twin name'`, [U1]), 3)
  // a first save after phase 2 still inserts exactly one row, and a re-save finds it
  const fresh2 = await val<string>(pg, `select public.saved_player_upsert_snapshot($1, 'soccer', 'later kid', '{"name":"Later Kid"}'::jsonb)`, [U3])
  assertEquals(await val<string>(pg, `select public.saved_player_upsert_snapshot($1, 'soccer', 'later kid', '{"name":"Later Kid"}'::jsonb)`, [U3]), fresh2)
})

Deno.test('player_create_or_get: name, identifier under another name, link_to survivor, birth veto, removal', async () => {
  const pg = await fresh()
  const a = await createOrGet(pg, 'soccer', 'jan novak', { by: 2005, ids: ['instagram:@Jan.Novak10'] })
  assertEquals([a.created, a.blocked], [true, false])
  assertEquals(await val<string>(pg, `select player_id::text from public.player_identifiers where kind = 'instagram' and value = 'jan.novak10'`), a.player_id)
  // same name, compatible birth year (unknown) → same player
  assertEquals((await createOrGet(pg, 'soccer', 'jan novak')).player_id, a.player_id)
  // same handle under another name → the handle's owner (one owner)
  const b = await createOrGet(pg, 'soccer', 'j novak', { ids: ['instagram:jan.novak10'] })
  assertEquals([b.player_id, b.created], [a.player_id, false])
  // birth veto: same name, another birth year → a new player
  const c = await createOrGet(pg, 'soccer', 'jan novak', { by: 1999 })
  assert(c.created && c.player_id !== a.player_id)
  // another area never matches
  assert((await createOrGet(pg, 'volleyball', 'jan novak', { by: 2005 })).created)
  // link_to a merged player → its survivor
  await pg.query(`update public.players set merged_into = $1 where id = $2`, [a.player_id, c.player_id])
  assertEquals((await createOrGet(pg, 'soccer', 'other key', { linkTo: c.player_id! })).player_id, a.player_id)
  // link_to a player of another area is ignored: a new player in this area
  const vb = (await createOrGet(pg, 'volleyball', 'vb only')).player_id!
  const crossLink = await createOrGet(pg, 'soccer', 'cross link', { linkTo: vb })
  assert(crossLink.created && crossLink.player_id !== vb)
  // bad values are left empty, never raised
  const d = await one<Got>(pg, `select * from public.player_create_or_get('soccer', 'odd one', 'Odd One', 3000, null, null, null, null, 'weak', null, null, null)`)
  assertEquals(await one(pg, `select birth_year, foot from public.players where id = $1`, [d.player_id]), { birth_year: null, foot: null })
  // tombstones (S5-AC5): by identifier, and by name key with a compatible birth year
  await pg.query(`insert into public.player_removals (id, area_id, name_key, birth_year, reason, requested_at, removed_by)
                  values ('50000000-0000-0000-0000-000000000001', 'soccer', 'gone guy', 2002, 'request', now(), 'admin@x.test')`)
  await pg.query(`insert into public.player_removal_identifiers (removal_id, kind, value) values ('50000000-0000-0000-0000-000000000001', 'x', 'goneguy')`)
  assertEquals(await createOrGet(pg, 'soccer', 'gone guy'), { player_id: null, created: false, blocked: true })
  assertEquals((await createOrGet(pg, 'soccer', 'someone', { ids: ['x:@GoneGuy'] })).blocked, true)
  assertEquals((await createOrGet(pg, 'soccer', 'gone guy', { by: 1990 })).blocked, false)
  await assertRejects(() => createOrGet(pg, 'Bad Area', 'x'), Error, 'invalid area')
})

Deno.test('player_persist_batch: dedupe in one batch, skipped values, contact 18+, idempotent, metrics per run', async () => {
  const pg = await fresh()
  const kid = (await createOrGet(pg, 'soccer', 'young kid')).player_id! // unknown age
  const adult = (await one<Got>(pg, `select * from public.player_create_or_get('soccer', 'old pro', 'Old Pro', 1990)`)).player_id!
  const posts = [
    { url: YT, platform: 'youtube', kind: 'video', authorKind: 'club', title: 'first', seenAt: '2026-12-01T00:00:00Z' },
    { url: YT, platform: 'youtube', kind: 'video', title: 'dup in batch', seenAt: '2026-12-02T00:00:00Z' },
    { url: XP, platform: 'x', kind: 'post', publishedAt: 'not a date' },
    { url: 'https://tiktok.com/@a/video/1', platform: 'tiktok', kind: 'video' }, // S11-AC4: skipped
    { url: 'short', platform: 'web', kind: 'article' }, // url too short: skipped
  ]
  const links = [
    { url: YT, playerId: kid, role: 'mentioned' },
    { url: YT, playerId: kid, role: 'subject' }, // same key twice: the stronger role
    { url: YT, playerId: adult, role: 'squad' },
    { url: XP, playerId: adult, role: 'subject' },
    { url: XP, playerId: '00000000-0000-0000-0000-000000000000', role: 'subject' }, // not in the batch: skipped
  ]
  const facts = [
    { url: YT, playerId: kid, field: 'club', value: 'FC A', quote: 'plays for FC A', firstHand: false },
    { url: YT, playerId: kid, field: 'club', value: 'FC B', quote: 'I play for FC B', firstHand: true }, // same key: first-hand kept
    { url: YT, playerId: kid, field: 'contact', value: 'kid@mail.test', quote: 'mail me', firstHand: true }, // unknown age: dropped
    { url: XP, playerId: adult, field: 'contact', value: 'pro@mail.test', quote: 'mail me', firstHand: true },
    { url: XP, playerId: adult, field: 'foot', value: 'weak', quote: 'weak foot', firstHand: true },
    { url: XP, playerId: adult, field: 'height', value: '250', quote: '250 cm', firstHand: true },
    { url: XP, playerId: adult, field: 'nonsense', value: 'x', quote: 'x', firstHand: true }, // field not allowed: skipped
    { url: XP, playerId: adult, field: 'club', value: 'x'.repeat(201), quote: 'long', firstHand: true }, // > 200: skipped
  ]
  const metrics = [
    { url: YT, source: 'api', views: 100, likes: 5, checkedAt: '2026-12-01T00:00:00Z' },
    { url: YT, source: 'api', views: 150, likes: -3, checkedAt: '2026-12-02T00:00:00Z' }, // same post twice: newest
    { url: XP, source: 'search_text', views: 'lots' },
  ]
  const identifiers = [
    { playerId: adult, kind: 'x', value: '@OldPro' },
    { playerId: kid, kind: 'x', value: 'oldpro' }, // same key: one row, first owner
    { playerId: kid, kind: 'BAD KIND', value: 'v' },
  ]
  const candidates = [{ playerId: kid, kind: 'instagram', value: 'young.kid', url: YT, score: 7 }]
  const input = { posts, links, facts, metrics, identifiers, candidates }
  const r1 = await batch(pg, RUN1, [kid, adult], input)
  assertEquals(r1, { players: 2, posts: 2, links: 3, facts: 4, identifiers: 1, candidates: 1, metrics: 2, dropped: [] })
  const yt = await one<{ title: string; views: number; likes: number; author_kind: string; published_at: string | null }>(
    pg, `select title, views::int, likes::int, author_kind, published_at from public.player_posts where url = $1`, [YT])
  assertEquals(yt, { title: 'dup in batch', views: 150, likes: null as unknown as number, author_kind: 'unknown', published_at: null })
  assertEquals(await val<string>(pg, `select role from public.player_post_links l join public.player_posts p on p.id = l.post_id where p.url = $1 and l.player_id = $2`, [YT, kid]), 'subject')
  assertEquals(await val<string>(pg, `select value from public.player_facts where player_id = $1 and field = 'club'`, [kid]), 'FC B')
  assertEquals(await val(pg, `select count(*)::int from public.player_facts where field = 'contact'`), 1)
  assertEquals(await val<string>(pg, `select player_id::text from public.player_identifiers where kind = 'x' and value = 'oldpro'`), adult)
  assertEquals(await val<string>(pg, `select score::text from public.player_identifier_candidates where player_id = $1`, [kid]), '1.000')
  // summary: weak foot and height 250 skipped; club from the first-hand fact
  assertEquals(await one(pg, `select foot, height_cm, club from public.players where id = $1`, [adult]), { foot: null, height_cm: null, club: null })
  assertEquals(await val<string>(pg, `select club from public.players where id = $1`, [kid]), 'FC B')

  // the same batch again (same run): nothing new
  const count = () => rows(pg, `select (select count(*)::int from public.player_posts) p, (select count(*)::int from public.player_post_links) l,
                                   (select count(*)::int from public.player_facts) f, (select count(*)::int from public.post_metric_checks) m`)
  const before = await count()
  const r2 = await batch(pg, RUN1, [kid, adult], input)
  assertEquals([r2.links, r2.facts, r2.identifiers, r2.candidates, r2.metrics], [0, 0, 0, 0, 0])
  assertEquals(await count(), before)
  // another run: one more metric row per post; the newer counts win, an older check never does
  await batch(pg, RUN2, [kid], { posts: [posts[0]], metrics: [{ url: YT, source: 'api', views: 90, checkedAt: '2026-11-01T00:00:00Z' }] })
  assertEquals(await val(pg, `select count(*)::int from public.post_metric_checks m join public.player_posts p on p.id = m.post_id where p.url = $1`, [YT]), 2)
  assertEquals(await val(pg, `select views::int from public.player_posts where url = $1`, [YT]), 150)
  // a player removed meanwhile drops out of the batch instead of failing it
  await pg.query(`delete from public.players where id = $1`, [kid])
  const r3 = await batch(pg, RUN2, [kid, adult], { posts: [posts[0]], links: [links[0], links[2]] })
  assertEquals([r3.players, r3.links], [1, 0])
})

Deno.test('player_refresh_summary: first-hand beats newer second-hand; held/wrong ignored (S5-AC2, S4-AC8)', async () => {
  const pg = await fresh()
  const p = (await createOrGet(pg, 'soccer', 'sum mary')).player_id!
  await batch(pg, RUN1, [p], {
    posts: [
      { url: 'https://example.com/a', platform: 'web', kind: 'article' },
      { url: 'https://example.com/b', platform: 'web', kind: 'article' },
      { url: 'https://example.com/c', platform: 'web', kind: 'article' },
    ],
    facts: [
      { url: 'https://example.com/a', playerId: p, field: 'club', value: 'First Hand FC', quote: 'q', firstHand: true, fetchedAt: '2026-01-01T00:00:00Z' },
      { url: 'https://example.com/b', playerId: p, field: 'club', value: 'Newer Rumour FC', quote: 'q', firstHand: false, fetchedAt: '2026-12-01T00:00:00Z' },
      { url: 'https://example.com/c', playerId: p, field: 'height', value: '182', quote: 'q', firstHand: true },
      { url: 'https://example.com/b', playerId: p, field: 'foot', value: 'left', quote: 'q', firstHand: false },
    ],
  })
  assertEquals(await one(pg, `select club, height_cm, foot from public.players where id = $1`, [p]), { club: 'First Hand FC', height_cm: 182, foot: 'left' })
  const fid = await val<string>(pg, `select id from public.player_facts where player_id = $1 and value = 'First Hand FC'`, [p])
  assertEquals(await val<boolean>(pg, `select public.player_fact_set_state($1, 'wrong', 'admin@x.test')`, [fid]), true)
  assertEquals(await val<string>(pg, `select club from public.players where id = $1`, [p]), 'Newer Rumour FC')
  // a wrong fact can't come back from a re-read of the same post
  await batch(pg, RUN2, [p], {
    posts: [{ url: 'https://example.com/a', platform: 'web', kind: 'article' }],
    facts: [{ url: 'https://example.com/a', playerId: p, field: 'club', value: 'First Hand FC', quote: 'q', firstHand: true }],
  })
  assertEquals(await val<string>(pg, `select state from public.player_facts where id = $1`, [fid]), 'wrong')
  assertEquals(await val<boolean>(pg, `select public.player_fact_set_state(gen_random_uuid(), 'ok', 'a')`), false)
})

Deno.test('feedback: three distinct reporters hold a fact; release resets the count (S4-AC5)', async () => {
  const pg = await fresh()
  const p = (await createOrGet(pg, 'soccer', 'held fact')).player_id!
  await batch(pg, RUN1, [p], {
    posts: [{ url: 'https://example.com/h', platform: 'web', kind: 'article' }],
    facts: [{ url: 'https://example.com/h', playerId: p, field: 'club', value: 'Disputed FC', quote: 'q', firstHand: true }],
  })
  const fid = await val<string>(pg, `select id from public.player_facts where player_id = $1`, [p])
  const report = (u: string) =>
    val<{ held: boolean }>(pg, `select public.social_search_feedback_upsert('fact_report', $1, null, null, null, $2, $3, null, null, -1)`, [u, p, fid])
  assertEquals((await report(U1)).held, false)
  assertEquals((await report(U1)).held, false) // same user twice = one reporter
  assertEquals((await report(U2)).held, false)
  assertEquals((await report(U3)).held, true)
  assertEquals(await val<string>(pg, `select state from public.player_facts where id = $1`, [fid]), 'held')
  assertEquals(await val<string | null>(pg, `select club from public.players where id = $1`, [p]), null)
  assertEquals(await val(pg, `select count(*)::int from public.social_search_reviews where target_kind = 'fact_report'`), 3)
  // release: earlier reports no longer count; the same three re-reporting hold it again
  await pg.query(`select public.player_fact_set_state($1, 'ok', 'admin@x.test')`, [fid])
  await pg.exec(`select pg_sleep(0.01)`)
  assertEquals((await report(U1)).held, false)
  assertEquals((await report(U2)).held, false)
  assertEquals((await report(U3)).held, true)
  // a fact of another player is refused
  await assertRejects(
    () => pg.query(`select public.social_search_feedback_upsert('fact_report', $1, null, null, null, $2, $3, null, null, -1)`, [U4, PA, fid]),
    Error,
    'does not belong',
  )
  // the other kinds upsert on their own index
  const start = '60000000-0000-0000-0000-000000000001'
  const req = (r: number) => pg.query(`select public.social_search_feedback_upsert('request', $1, null, null, $2, null, null, null, 'position:winger', $3)`, [U1, start, r])
  await req(-1)
  await req(1)
  assertEquals(await val(pg, `select count(*)::int from public.social_search_reviews where target_kind = 'request'`), 1)
  for (const r of [1, -1]) {
    await pg.query(`select public.social_search_feedback_upsert('fit', $1, null, $2, null, $3, null, null, null, $4)`, [U1, S1, p, r])
    await pg.query(`select public.social_search_feedback_upsert('match_suggestion', $1, null, null, null, $2, null, null, 'x:someone', $3)`, [U1, p, r])
    await pg.query(`select public.social_search_feedback_upsert('list', $1, null, $2, null, null, null, null, null, 4)`, [U1, S1])
  }
  assertEquals(
    await rows(pg, `select target_kind, count(*)::int n from public.social_search_reviews where auth_user_id = $1 and target_kind in ('fit','match_suggestion','search') group by 1 order by 1`, [U1]),
    [{ target_kind: 'fit', n: 1 }, { target_kind: 'match_suggestion', n: 1 }, { target_kind: 'search', n: 1 }],
  )
})

Deno.test('player_merge: survivor gets the union with every clash resolved (S4-AC7)', async () => {
  const pg = await fresh()
  const into = (await createOrGet(pg, 'soccer', 'merge into', { ids: ['instagram:into'] })).player_id!
  const dup = (await createOrGet(pg, 'soccer', 'merge dup', { ids: ['x:dup'] })).player_id!
  const shared = { url: 'https://example.com/shared', platform: 'web', kind: 'article' }
  const own = { url: 'https://example.com/own', platform: 'web', kind: 'article' }
  await batch(pg, RUN1, [into, dup], {
    posts: [shared, own],
    links: [{ url: shared.url, playerId: into, role: 'mentioned' }, { url: shared.url, playerId: dup, role: 'subject' }, { url: own.url, playerId: dup, role: 'subject' }],
    facts: [
      { url: shared.url, playerId: into, field: 'club', value: 'Same FC', quote: 'q', firstHand: true },
      { url: shared.url, playerId: dup, field: 'club', value: 'Same FC', quote: 'q', firstHand: true },
      { url: own.url, playerId: dup, field: 'position', value: 'winger', quote: 'q', firstHand: true },
    ],
    candidates: [{ playerId: into, kind: 'x', value: 'dup' }, { playerId: dup, kind: 'bluesky', value: 'dup.bsky' }],
  })
  const fInto = await val<string>(pg, `select id from public.player_facts where player_id = $1 and field = 'club'`, [into])
  const fDup = await val<string>(pg, `select id from public.player_facts where player_id = $1 and field = 'club'`, [dup])
  await pg.query(`select public.player_fact_set_state($1, 'held', 'reports')`, [fDup])
  // the same user reported both copies of the fact; another only the duplicate's
  await pg.query(`select public.social_search_feedback_upsert('fact_report', $1, null, null, null, $2, $3, null, null, -1)`, [U1, into, fInto])
  await pg.query(`select public.social_search_feedback_upsert('fact_report', $1, null, null, null, $2, $3, null, null, -1)`, [U1, dup, fDup])
  await pg.query(`select public.social_search_feedback_upsert('fact_report', $1, null, null, null, $2, $3, null, null, -1)`, [U2, dup, fDup])
  // fit votes by the same user and search on both
  await pg.query(`select public.social_search_feedback_upsert('fit', $1, null, $2, null, $3, null, null, null, -1)`, [U1, S1, into])
  // PGlite's clock can repeat within a millisecond: make "the dup's vote is newer" explicit
  await pg.query(`update public.social_search_reviews set updated_at = updated_at - interval '1 minute' where target_kind = 'fit' and target_id = $1`, [into])
  await pg.query(`select public.social_search_feedback_upsert('fit', $1, null, $2, null, $3, null, null, null, 1)`, [U1, S1, dup])
  // an insyt on both, saved by the same user on both, monthly rows on both
  await pg.query(`select public.player_insyts_link($1, $2::jsonb)`, [S1, JSON.stringify([{ player_id: into, insyt_id: 'ins-1' }, { player_id: dup, insyt_id: 'ins-1' }, { playerId: dup, insytId: 'ins-2' }])])
  await pg.query(`insert into public.social_search_saved_players (auth_user_id, area, name, name_key, player_id, note) values
                  ($1, 'soccer', 'Merge Into', 'merge into', $2, 'keep'), ($1, 'soccer', 'Merge Dup', 'merge dup', $3, 'dup note'),
                  ($4, 'soccer', 'Merge Dup', 'merge dup', $3, null)`, [U3, into, dup, U4])
  await pg.query(`insert into public.player_social_monthly (player_id, month, platform, posts, views, followers_end) values
                  ($1, '2026-11-01', 'youtube', 2, 100, 50), ($2, '2026-11-01', 'youtube', 1, null, 80)`, [into, dup])
  await pg.query(`insert into public.player_sightings (search_id, local_id, player_id, name, name_key) values ($1, 'l1', $2, 'Merge Dup', 'merge dup')`, [S1, dup])

  assertEquals(await val<boolean>(pg, `select public.player_merge($1, $2, 'admin')`, [dup, into]), true)

  assertEquals(await val<string>(pg, `select merged_into::text from public.players where id = $1`, [dup]), into)
  assertEquals(await val<string>(pg, `select merged_by from public.players where id = $1 and merged_at is not null`, [dup]), 'admin')
  assertEquals(await val(pg, `select sightings from public.players where id = $1`, [into]), 1)
  assertEquals(await rows(pg, `select p.url, l.role from public.player_post_links l join public.player_posts p on p.id = l.post_id where l.player_id = $1 order by p.url`, [into]), [
    { url: own.url, role: 'subject' },
    { url: shared.url, role: 'subject' },
  ])
  assertEquals(await val(pg, `select count(*)::int from public.player_post_links where player_id = $1`, [dup]), 0)
  assertEquals(await rows(pg, `select field, state from public.player_facts where player_id = $1 order by field`, [into]), [
    { field: 'club', state: 'held' },
    { field: 'position', state: 'ok' },
  ])
  // fact reports: one per user, all on the survivor's fact
  assertEquals(await rows(pg, `select auth_user_id::text u, fact_id::text f, player_id::text p from public.social_search_reviews where target_kind = 'fact_report' order by 1`), [
    { u: U1, f: fInto, p: into },
    { u: U2, f: fInto, p: into },
  ])
  // fit: one vote left (the newer, +1), keyed to the survivor
  assertEquals(await rows(pg, `select target_id, player_id::text p, rating from public.social_search_reviews where target_kind = 'fit'`), [{ target_id: into, p: into, rating: 1 }])
  assertEquals(await rows(pg, `select insyt_id from public.player_insyts where player_id = $1 order by 1`, [into]), [{ insyt_id: 'ins-1' }, { insyt_id: 'ins-2' }])
  assertEquals(await rows(pg, `select auth_user_id::text u, note from public.social_search_saved_players where player_id = $1 order by 1`, [into]), [
    { u: U3, note: 'keep\ndup note' },
    { u: U4, note: null },
  ])
  assertEquals(await one(pg, `select posts, views::int, followers_end::int from public.player_social_monthly where player_id = $1`, [into]), { posts: 3, views: 100, followers_end: 80 })
  assertEquals(await val<string>(pg, `select player_id::text from public.player_identifiers where kind = 'x' and value = 'dup'`), into)
  // the candidate the survivor now owns is gone; the other moved
  assertEquals(await rows(pg, `select kind, value from public.player_identifier_candidates where player_id = $1`, [into]), [{ kind: 'bluesky', value: 'dup.bsky' }])
  // self-merge and cross-area
  assertEquals(await val<boolean>(pg, `select public.player_merge($1, $1, 'a')`, [into]), false)
  assertEquals(await val<boolean>(pg, `select public.player_merge($1, $2, 'a')`, [into, dup]), false) // dup resolves to into
  const vb = (await createOrGet(pg, 'volleyball', 'merge into')).player_id!
  await assertRejects(() => pg.query(`select public.player_merge($1, $2, 'a')`, [vb, into]), Error, 'different search areas')
})

Deno.test('player_remove: tombstones, data gone, shared post kept, re-insert blocked (S5-AC5)', async () => {
  const pg = await fresh()
  const gone = (await createOrGet(pg, 'soccer', 'remove me', { by: 2000, ids: ['instagram:removeme', 'transfermarkt:999'] })).player_id!
  const dupe = (await createOrGet(pg, 'soccer', 'remove me too')).player_id!
  const other = (await createOrGet(pg, 'soccer', 'stays here')).player_id!
  await pg.query(`select public.player_merge($1, $2, 'a')`, [dupe, gone])
  const shared = { url: 'https://example.com/team', platform: 'web', kind: 'article' }
  const solo = { url: 'https://example.com/solo', platform: 'web', kind: 'article' }
  await batch(pg, RUN1, [gone, other], {
    posts: [shared, solo],
    links: [{ url: shared.url, playerId: gone, role: 'squad' }, { url: shared.url, playerId: other, role: 'squad' }, { url: solo.url, playerId: gone, role: 'subject' }],
  })
  await pg.query(`insert into public.player_facts (area_id, source_kind, source_id, name_key, field, value) values ('soccer', 'transfermarkt', '999', 'remove me', 'club', 'X')`)
  await pg.query(`insert into public.social_search_saved_players (auth_user_id, area, name, name_key, player_id) values ($1, 'soccer', 'Remove Me', 'remove me', $2)`, [U2, gone])
  await assertRejects(() => pg.query(`select public.player_remove($1, '', now(), 'admin')`, [gone]), Error, 'reason')

  const rid = await val<string>(pg, `select public.player_remove($1, 'GDPR request', now() - interval '1 day', 'admin@x.test')`, [dupe])
  assert(rid)
  assertEquals(await val(pg, `select count(*)::int from public.players where id in ($1, $2)`, [gone, dupe]), 0)
  assertEquals(await rows(pg, `select url from public.player_posts order by url`), [{ url: shared.url }])
  assertEquals(await val(pg, `select count(*)::int from public.player_facts where source_id = '999'`), 0)
  assertEquals(await val(pg, `select count(*)::int from public.social_search_saved_players where name_key = 'remove me'`), 0)
  assertEquals(await rows(pg, `select name_key from public.player_removals order by 1`), [{ name_key: 'remove me' }, { name_key: 'remove me too' }])
  assertEquals(await val(pg, `select count(*)::int from public.player_removal_identifiers where removal_id = $1`, [rid]), 2)
  // they can't come back, by name or by account; a batch skips their account
  assertEquals((await createOrGet(pg, 'soccer', 'remove me')).blocked, true)
  assertEquals((await createOrGet(pg, 'soccer', 'new name', { ids: ['instagram:removeme'] })).blocked, true)
  const r = await batch(pg, RUN2, [other, gone], { identifiers: [{ playerId: other, kind: 'instagram', value: 'removeme' }] })
  assertEquals(r.identifiers, 0)
  assertEquals(r.dropped, [gone]) // a removed player drops out of a batch and is reported
  assertEquals(await val<boolean>(pg, `select public.player_remove(gen_random_uuid(), 'x', now(), 'a') is null`), true)
})

Deno.test('quotas: reserve never passes the cap, settle moves reserved → used; Instagram 30 tags / 7 days (S10-AC3, S10-AC5)', async () => {
  const pg = await fresh()
  let granted = 0
  for (let i = 0; i < 20; i++) granted += Number(await val(pg, `select public.quota_reserve('x_units', '2026-12-18', 10, 1)`))
  assertEquals(granted, 10)
  assertEquals(Number(await val(pg, `select public.quota_reserve('x_units', '2026-12-18', 10, 5)`)), 0)
  assertEquals(Number(await val(pg, `select public.quota_settle('x_units', '2026-12-18', 4, 3)`)), 3)
  assertEquals(await one(pg, `select reserved::int, used::int from public.quota_counters where quota = 'x_units'`), { reserved: 6, used: 3 })
  // the 1 unit freed is grantable again; a partial grant
  assertEquals(Number(await val(pg, `select public.quota_reserve('x_units', '2026-12-18', 10, 5)`)), 1)
  // another period is its own row; an unknown quota is refused by the check
  assertEquals(Number(await val(pg, `select public.quota_reserve('youtube_units', '2026-12-18', 10000, 100)`)), 100)
  await assertRejects(() => pg.query(`select public.quota_reserve('tiktok_units', '2026-12-18', 10, 1)`), Error, 'quota_counters_quota_check')
  for (let i = 0; i < 30; i++) assertEquals(await val<boolean>(pg, `select public.ig_hashtag_reserve($1, 30)`, [`tag${i}`]), true)
  assertEquals(await val<boolean>(pg, `select public.ig_hashtag_reserve('tag30', 30)`), false)
  assertEquals(await val<boolean>(pg, `select public.ig_hashtag_reserve('#TAG5', 30)`), true) // reuse inside the window is free
  // a slot older than 7 days frees up
  await pg.exec(`update public.ig_hashtag_slots set first_used_at = now() - interval '8 days' where hashtag = 'tag0'`)
  assertEquals(await val<boolean>(pg, `select public.ig_hashtag_reserve('tag30', 30)`), true)
})

Deno.test('setups: name unique per user across areas, cap 20 (S1-AC5, S7-AC8)', async () => {
  const pg = await fresh()
  const items = JSON.stringify([{ field: 'focus', op: 'set', value: 'hidden-gems' }, { field: 'accounts', op: 'add', value: 'club', platform: 'x' }])
  const id = await val<string>(pg, `select public.search_setup_create($1, 'soccer', 'Wingers', $2::jsonb)`, [U1, items])
  assertEquals(await val(pg, `select count(*)::int from public.search_setup_items where setup_id = $1 and version = 1`, [id]), 2)
  await assertRejects(() => pg.query(`select public.search_setup_create($1, 'volleyball', 'WINGERS', '[]')`, [U1]), Error, 'search_setups_name_one')
  // a bad item (account without a platform) rolls the create back
  await assertRejects(() => pg.query(`select public.search_setup_create($1, 'soccer', 'Bad', '[{"field":"accounts","op":"add","value":"x"}]')`, [U1]), Error, 'search_setup_items_shape')
  // an edit is a compare-and-set new version; a stale base is a conflict (GS409)
  const v2items = JSON.stringify([{ field: 'focus', op: 'set', value: 'most-results' }])
  assertEquals(await val<number>(pg, `select public.search_setup_update($1, $2, 1, 'Wide men', $3::jsonb)`, [U1, id, v2items]), 2)
  assertEquals(await one(pg, `select name, version from public.search_setups where id = $1`, [id]), { name: 'Wide men', version: 2 })
  assertEquals(await val(pg, `select count(*)::int from public.search_setup_items where setup_id = $1 and version = 2`, [id]), 1)
  assertEquals(await val(pg, `select count(*)::int from public.search_setup_items where setup_id = $1 and version = 1`, [id]), 2)
  const stale = await pg.query(`select public.search_setup_update($1, $2, 1, null, '[]')`, [U1, id]).then(() => null, (e: { code?: string; message: string }) => e)
  assertEquals([stale?.code, stale?.message], ['GS409', 'setup_version_conflict'])
  await assertRejects(() => pg.query(`select public.search_setup_update($1, $2, 2, null, '[{"field":"accounts","op":"add","value":"x"}]')`, [U1, id]), Error, 'search_setup_items_shape')
  assertEquals(await val(pg, `select version from public.search_setups where id = $1`, [id]), 2) // rolled back
  await assertRejects(() => pg.query(`select public.search_setup_update($1, $2, 2, null, '[]')`, [U2, id]), Error, 'setup not found')
  const other = await val<string>(pg, `select public.search_setup_create($1, 'soccer', 'Strikers', '[]')`, [U1])
  await assertRejects(() => pg.query(`select public.search_setup_update($1, $2, 1, 'WIDE MEN', '[]')`, [U1, other]), Error, 'search_setups_name_one')
  await pg.query(`update public.search_setups set deleted_at = now() where id = $1`, [other])
  await pg.query(`update public.search_setups set name = 'Wingers' where id = $1`, [id])
  for (let i = 1; i < 20; i++) await pg.query(`select public.search_setup_create($1, 'soccer', $2, '[]')`, [U1, `Setup ${i}`])
  await assertRejects(() => pg.query(`select public.search_setup_create($1, 'soccer', 'One too many', '[]')`, [U1]), Error, 'setup_limit')
  // a deleted setup frees its slot and its name
  await pg.query(`update public.search_setups set deleted_at = now() where id = $1`, [id])
  await pg.query(`select public.search_setup_create($1, 'soccer', 'wingers', '[]')`, [U1])
  // GDPR: soft_delete_user now deletes them
  assert((await val<string>(pg, `select pg_get_functiondef('public.soft_delete_user(uuid,uuid,date,text)'::regprocedure)`)).includes('delete from public.search_setups where auth_user_id = p_user_id'))
})

Deno.test('persist claim: pending and stale running rows, at most 5 attempts (S5-AC7)', async () => {
  const pg = await fresh()
  await pg.exec(`
    insert into public.social_searches (id, query, engine, persist_state, persist_claimed_at, persist_attempts) values
      ('70000000-0000-0000-0000-000000000001', 'a', 'discovery', 'pending', null, 0),
      ('70000000-0000-0000-0000-000000000002', 'b', 'discovery', 'running', now() - interval '11 minutes', 1),
      ('70000000-0000-0000-0000-000000000003', 'c', 'discovery', 'running', now() - interval '2 minutes', 1),
      ('70000000-0000-0000-0000-000000000004', 'd', 'discovery', 'pending', null, 5),
      ('70000000-0000-0000-0000-000000000005', 'e', 'classic', 'pending', null, 0);`)
  const ids = (await rows<{ id: string }>(pg, `select id::text from public.social_discovery_persist_claim(10) as id order by 1`)).map((r) => r.id)
  assertEquals(ids, ['70000000-0000-0000-0000-000000000001', '70000000-0000-0000-0000-000000000002'])
  assertEquals(await val(pg, `select persist_attempts from public.social_searches where id = '70000000-0000-0000-0000-000000000002'`), 2)
  assertEquals((await rows(pg, `select * from public.social_discovery_persist_claim(10)`)).length, 0)
})

Deno.test('social_search_save_area: the old call shape keeps working; new arguments store, null keeps, [] clears (R4)', async () => {
  const pg = await fresh()
  const SAVE15 = `select public.social_search_save_area($1, $2, $3, '{term}', '', '[]', '[]', '{}', 'admin', null, null, null, null, null, null) as v`
  const v1 = await val<number>(pg, SAVE15, ['hockey', 0, 'Hockey'])
  assertEquals(v1, 1)
  const foci = [{ id: 'most-results', name: 'Most results', isDefault: true, weights: { criteria_matched: 60, recency: 40 } }, { id: 'hidden-gems', name: 'Hidden gems', weights: { low_reach: 100 } }]
  const v2 = await val<number>(
    pg,
    `select public.social_search_save_area('hockey', 1, 'Hockey', '{term}', '', '[]', '[]', '{}', 'admin', null, null, null, null, null, null,
       'discovery', 120, $1::jsonb, $2::jsonb, $3::jsonb, $4::jsonb, $5::jsonb, $6::jsonb)`,
    [
      // repeats (an item, a handle in another case/with @, a (criterion, region)) are kept once, never a 23505
      JSON.stringify([{ field: 'platforms', value: 'youtube' }, { field: 'accounts', value: 'nhl', platform: 'x' }, { field: 'platforms', value: 'youtube' }]),
      JSON.stringify({ focus: true }),
      JSON.stringify(foci),
      JSON.stringify([{ platform: 'x', handle: '@SpamBot' }, { platform: 'x', handle: 'spambot' }]),
      JSON.stringify({ academies: ['Ajax', 'Ajax'], underscouted_regions: ['West Africa'] }),
      JSON.stringify([{ criterion: 'position', statedPer10: 6.5, basisPosts: 733 }, { criterion: 'position', statedPer10: 1, basisPosts: 1 }]),
    ],
  )
  assertEquals(v2, 2)
  const counts = () =>
    one(pg, `select (select engine from public.social_search_areas where id = 'hockey') engine,
                    (select typical_pool from public.social_search_areas where id = 'hockey') pool,
                    (select count(*)::int from public.area_default_setup_items where area_id = 'hockey') d,
                    (select count(*)::int from public.area_setup_locks where area_id = 'hockey') l,
                    (select count(*)::int from public.area_focus_weights where area_id = 'hockey') w,
                    (select count(*)::int from public.area_blocked_accounts where area_id = 'hockey' and handle = 'spambot') b,
                    (select count(*)::int from public.area_signal_lists where area_id = 'hockey') s,
                    (select count(*)::int from public.area_criterion_priors where area_id = 'hockey') p`)
  assertEquals(await counts(), { engine: 'discovery', pool: 120, d: 2, l: 1, w: 3, b: 1, s: 2, p: 1 })
  // the old 15-argument call: everything new is kept
  assertEquals(await val<number>(pg, SAVE15, ['hockey', 2, 'Hockey']), 3)
  assertEquals(await counts(), { engine: 'discovery', pool: 120, d: 2, l: 1, w: 3, b: 1, s: 2, p: 1 })
  // '[]' / '{}' clear
  await pg.query(`select public.social_search_save_area('hockey', 3, 'Hockey', '{term}', '', '[]', '[]', '{}', 'admin', null, null, null, null, null, null,
                    null, null, '[]', '{}', '[]', '[]', '{}', '[]')`)
  assertEquals(await counts(), { engine: 'discovery', pool: 120, d: 0, l: 0, w: 0, b: 0, s: 0, p: 0 })
  // two default foci are refused, and the whole save rolls back
  const two = JSON.stringify([{ id: 'a', name: 'A', isDefault: true }, { id: 'b', name: 'B', isDefault: true }])
  await assertRejects(
    () => pg.query(`select public.social_search_save_area('hockey', 4, 'Hockey', '{term}', '', '[]', '[]', '{}', 'admin', null, null, null, null, null, null, null, null, null, null, $1::jsonb)`, [two]),
    Error,
    'area_focuses_one_default',
  )
  assertEquals(await val<number>(pg, `select version from public.social_search_areas where id = 'hockey'`), 4)
})

Deno.test('player_facts_prune: post facts are never pruned; data-source rows still are', async () => {
  const pg = await fresh()
  const a = (await createOrGet(pg, 'soccer', 'prune one')).player_id!
  const b = (await createOrGet(pg, 'soccer', 'prune two')).player_id!
  const post = { url: 'https://example.com/old', platform: 'web', kind: 'article' }
  await batch(pg, RUN1, [a, b], {
    posts: [post],
    facts: [
      { url: post.url, playerId: a, field: 'club', value: 'Old FC', quote: 'q', firstHand: true, fetchedAt: '2024-01-01T00:00:00Z' },
      { url: post.url, playerId: b, field: 'club', value: 'Old FC', quote: 'q', firstHand: true, fetchedAt: '2024-02-01T00:00:00Z' },
    ],
  })
  await pg.exec(`insert into public.player_facts (area_id, source_kind, source_id, name_key, field, value, fetched_at) values
                 ('soccer', 'wikidata', 'Q1', 'k', 'club', 'old', now() - interval '2 years'),
                 ('soccer', 'wikidata', 'Q1', 'k', 'club', 'new', now())`)
  assertEquals(await val(pg, `select public.player_facts_prune()`), 1)
  assertEquals(await val(pg, `select count(*)::int from public.player_facts where source_kind = 'post'`), 2)
})
