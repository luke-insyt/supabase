-- GET-553 (social discovery, sub-ticket A): itemised costs, shared quotas, lanes, kill switches and
-- the new social_searches columns (feature.md §1.5; S10, S11, S2).
--
-- search_cost_items: one row per cost (S10-AC1). cost_usd is our cost (admins only), user_price_usd
-- what the user is charged (GET-475). quota_counters: the X / YouTube counters every server
-- instance shares, reserve-then-settle (R6; quota_reserve / quota_settle in 20261218120700).
-- ig_hashtag_slots: Instagram's 30 hashtags per rolling 7 days. search_lane_runs: per search, per
-- lane, how it ran and any fallback (S2-AC2, S10-AC5). search_switches: kill switches that act at
-- once (S8-AC4, S11-AC2); limits stay in the versioned search config (S10-AC2).
--
-- social_searches: the classic path reads none of the new columns until B0 registers kind/engine
-- in lib/schema-compat.ts, and every new column is nullable or defaulted, so today's inserts keep
-- working (status/other checks unchanged).
--
-- Scalar columns only (R5). Server-only (R3): RLS on, no policies, no anon/authenticated grants.
-- Re-runnable.

-- ============================================================================
-- 1. search_cost_items (S10-AC1)
-- ============================================================================
create table if not exists public.search_cost_items (
  id             uuid primary key default gen_random_uuid(),
  -- null for worker costs
  auth_user_id   uuid references auth.users (id) on delete set null,
  search_id      uuid references public.social_searches (id) on delete set null,
  -- the Start screen session (feature.md §2.6)
  start_id       uuid,
  understand_id  uuid,
  kind           text not null,
  source         text not null,
  units          numeric(12, 2) not null default 0,
  unit_price_usd numeric(12, 6) not null default 0,
  cost_usd       numeric(10, 4) not null default 0,
  user_price_usd numeric(10, 4) not null default 0,
  is_benchmark   boolean not null default false,
  created_at     timestamptz not null default now()
);

alter table public.search_cost_items drop constraint if exists search_cost_items_kind_check;
alter table public.search_cost_items add constraint search_cost_items_kind_check
  check (kind in ('understand', 'search', 'find_more', 'brief', 'worker'));
alter table public.search_cost_items drop constraint if exists search_cost_items_source_check;
alter table public.search_cost_items add constraint search_cost_items_source_check
  check (source ~ '^(model:[a-z0-9.-]{1,60}|brave|serper|x|youtube|instagram|bluesky)$');
alter table public.search_cost_items drop constraint if exists search_cost_items_numbers_check;
alter table public.search_cost_items add constraint search_cost_items_numbers_check check (
  units >= 0 and unit_price_usd >= 0 and cost_usd >= 0 and user_price_usd >= 0);

create index if not exists search_cost_items_user_created_idx
  on public.search_cost_items (auth_user_id, created_at) where not is_benchmark;
create index if not exists search_cost_items_search_idx on public.search_cost_items (search_id);
create index if not exists search_cost_items_start_idx on public.search_cost_items (start_id);

-- ============================================================================
-- 2. quota_counters (S10-AC3, S10-AC5, R6)
-- ============================================================================
-- period_start: the UTC date for x_units, the America/Los_Angeles date for youtube_units (S10-AC0)
create table if not exists public.quota_counters (
  quota        text not null,
  period_start date not null,
  cap          numeric(12, 2) not null default 0,
  reserved     numeric(12, 2) not null default 0,
  used         numeric(12, 2) not null default 0,
  updated_at   timestamptz not null default now(),
  primary key (quota, period_start)
);

alter table public.quota_counters drop constraint if exists quota_counters_quota_check;
alter table public.quota_counters add constraint quota_counters_quota_check check (quota in ('x_units', 'youtube_units'));
alter table public.quota_counters drop constraint if exists quota_counters_numbers_check;
alter table public.quota_counters add constraint quota_counters_numbers_check check (cap >= 0 and reserved >= 0 and used >= 0);

-- ============================================================================
-- 3. ig_hashtag_slots (Instagram: 30 distinct hashtags per rolling 7 days)
-- ============================================================================
create table if not exists public.ig_hashtag_slots (
  hashtag       text primary key,
  first_used_at timestamptz not null default now(),
  last_used_at  timestamptz not null default now()
);

alter table public.ig_hashtag_slots drop constraint if exists ig_hashtag_slots_hashtag_check;
alter table public.ig_hashtag_slots add constraint ig_hashtag_slots_hashtag_check check (hashtag ~ '^[a-z0-9_]{1,100}$');
create index if not exists ig_hashtag_slots_first_used_idx on public.ig_hashtag_slots (first_used_at desc);

-- ============================================================================
-- 4. search_lane_runs (S2-AC2, S10-AC5)
-- ============================================================================
create table if not exists public.search_lane_runs (
  search_id       uuid not null references public.social_searches (id) on delete cascade,
  lane            text not null,
  status          text not null default 'running',
  via             text,
  posts_read      integer not null default 0,
  fallback_reason text,
  note            text,
  started_at      timestamptz not null default now(),
  finished_at     timestamptz,
  primary key (search_id, lane)
);

alter table public.search_lane_runs drop constraint if exists search_lane_runs_lane_check;
alter table public.search_lane_runs add constraint search_lane_runs_lane_check
  check (lane in ('youtube', 'x', 'instagram', 'bluesky', 'linkedin', 'web', 'own_index'));
alter table public.search_lane_runs drop constraint if exists search_lane_runs_status_check;
alter table public.search_lane_runs add constraint search_lane_runs_status_check check (status in ('running', 'ok', 'skipped', 'failed'));
alter table public.search_lane_runs drop constraint if exists search_lane_runs_via_check;
alter table public.search_lane_runs add constraint search_lane_runs_via_check check (via in ('api', 'brave', 'serper'));
alter table public.search_lane_runs drop constraint if exists search_lane_runs_posts_read_check;
alter table public.search_lane_runs add constraint search_lane_runs_posts_read_check check (posts_read >= 0);
alter table public.search_lane_runs drop constraint if exists search_lane_runs_fallback_reason_check;
alter table public.search_lane_runs add constraint search_lane_runs_fallback_reason_check
  check (fallback_reason in ('quota', 'permission', 'budget', 'error'));
alter table public.search_lane_runs drop constraint if exists search_lane_runs_note_check;
alter table public.search_lane_runs add constraint search_lane_runs_note_check check (char_length(note) <= 200);
create index if not exists search_lane_runs_started_idx on public.search_lane_runs (started_at);

-- ============================================================================
-- 5. search_switches (S8-AC4, S11-AC2)
-- ============================================================================
create table if not exists public.search_switches (
  key           text primary key,
  enabled       boolean not null,
  last_error    text,
  last_error_at timestamptz,
  last_alert_at timestamptz,
  last_test_at  timestamptz,
  last_test_ok  boolean,
  last_test_ok_at timestamptz,
  updated_by    text,
  updated_at    timestamptz not null default now()
);

-- re-runnable on a table created by an earlier run of this file
alter table public.search_switches add column if not exists last_test_ok boolean;
alter table public.search_switches add column if not exists last_test_ok_at timestamptz;

alter table public.search_switches drop constraint if exists search_switches_key_check;
alter table public.search_switches add constraint search_switches_key_check check (key in (
  'instagram_api', 'worker_persist', 'worker_refresh', 'worker_weekly', 'worker_estimates', 'worker_rollup'));
alter table public.search_switches drop constraint if exists search_switches_last_error_check;
alter table public.search_switches add constraint search_switches_last_error_check check (char_length(last_error) <= 300);
alter table public.search_switches drop constraint if exists search_switches_updated_by_check;
alter table public.search_switches add constraint search_switches_updated_by_check check (char_length(updated_by) <= 320);

-- Operational rows, not area config: Instagram's API waits for Meta's review; the workers run.
-- An admin's later change is never overwritten by a re-run.
insert into public.search_switches (key, enabled, updated_by) values
  ('instagram_api', false, 'GET-553 migration'),
  ('worker_persist', true, 'GET-553 migration'),
  ('worker_refresh', true, 'GET-553 migration'),
  ('worker_weekly', true, 'GET-553 migration'),
  ('worker_estimates', true, 'GET-553 migration'),
  ('worker_rollup', true, 'GET-553 migration')
on conflict (key) do nothing;

-- ============================================================================
-- 6. social_searches: engine, kind, setup, Start session, cost cut-over, progress, persistence
-- ============================================================================
alter table public.social_searches
  add column if not exists engine             text not null default 'classic',
  add column if not exists kind               text not null default 'search',
  add column if not exists setup_id           uuid references public.search_setups (id) on delete set null,
  add column if not exists setup_version      integer,
  add column if not exists focus_id           text,
  add column if not exists start_id           uuid,
  -- true = this search's costs are search_cost_items rows (S10-AC1 cut-over, OP-14)
  add column if not exists costs_itemised     boolean not null default false,
  add column if not exists players_found      smallint,
  add column if not exists criteria_met_pct   numeric(4, 1),
  add column if not exists stage              text,
  add column if not exists persist_state      text not null default 'none',
  add column if not exists persist_done       smallint not null default 0,
  add column if not exists persist_claimed_at timestamptz,
  add column if not exists persist_attempts   smallint not null default 0;

alter table public.social_searches drop constraint if exists social_searches_engine_check;
alter table public.social_searches add constraint social_searches_engine_check check (engine in ('classic', 'discovery'));
alter table public.social_searches drop constraint if exists social_searches_kind_check;
alter table public.social_searches add constraint social_searches_kind_check check (kind in ('search', 'find_more'));
alter table public.social_searches drop constraint if exists social_searches_setup_version_check;
alter table public.social_searches add constraint social_searches_setup_version_check check (setup_version >= 1);
alter table public.social_searches drop constraint if exists social_searches_focus_id_check;
alter table public.social_searches add constraint social_searches_focus_id_check check (focus_id ~ '^[a-z][a-z0-9-]{0,39}$');
alter table public.social_searches drop constraint if exists social_searches_players_found_check;
alter table public.social_searches add constraint social_searches_players_found_check check (players_found >= 0);
alter table public.social_searches drop constraint if exists social_searches_criteria_met_pct_check;
alter table public.social_searches add constraint social_searches_criteria_met_pct_check check (criteria_met_pct between 0 and 100);
alter table public.social_searches drop constraint if exists social_searches_stage_check;
alter table public.social_searches add constraint social_searches_stage_check
  check (stage in ('fetch', 'extract', 'group', 'score', 'lookups', 'persist', 'done'));
alter table public.social_searches drop constraint if exists social_searches_persist_state_check;
alter table public.social_searches add constraint social_searches_persist_state_check
  check (persist_state in ('none', 'pending', 'running', 'done', 'failed'));
alter table public.social_searches drop constraint if exists social_searches_persist_numbers_check;
alter table public.social_searches add constraint social_searches_persist_numbers_check check (persist_done >= 0 and persist_attempts >= 0);

create index if not exists social_searches_persist_idx
  on public.social_searches (persist_state, created_at) where persist_state in ('pending', 'running');
create index if not exists social_searches_start_idx on public.social_searches (start_id) where start_id is not null;

-- ============================================================================
-- 7. Access (R3)
-- ============================================================================
alter table public.search_cost_items enable row level security;
alter table public.quota_counters enable row level security;
alter table public.ig_hashtag_slots enable row level security;
alter table public.search_lane_runs enable row level security;
alter table public.search_switches enable row level security;
revoke all on table public.search_cost_items, public.quota_counters, public.ig_hashtag_slots,
  public.search_lane_runs, public.search_switches
  from anon, authenticated;
