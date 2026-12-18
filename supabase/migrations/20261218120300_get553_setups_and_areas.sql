-- GET-553 (social discovery, sub-ticket A): user setups and the area's discovery package
-- (feature.md §1.4; S7, S8, built by GET-556 D).
--
-- search_setups / search_setup_items: a user's saved search setup stores ONLY what differs from
-- the area's default (S7-AC4, S7-AC7b); each edit writes a new version's items, never an update.
-- Creation goes through search_setup_create() (20261218120700): advisory lock per user + the
-- 20-setup cap, so two parallel creates can't pass it.
--
-- The area package grows by engine (the switch: 'classic' until an admin makes a 'discovery'
-- version public), typical_pool and seven child tables. They start EMPTY: no rows = the code
-- defaults (DEFAULT_FOCI, DEFAULT_PRIORS, DEFAULT_SIGNAL_LISTS, a default setup built from the
-- area's channels). Real values are saved as a NEW area version by an admin action, never written
-- into the live version here (R4, S8-AC7). social_search_save_area takes them as 8 more trailing
-- arguments, all default null = keep the stored rows (the GET-345/355/472 pattern), so today's
-- 15-argument calls keep working unchanged.
--
-- Scalar columns only (jsonb is only the argument format of social_search_save_area, R5).
-- Server-only (R3): RLS on, no policies, no anon/authenticated grants. Re-runnable.

-- ============================================================================
-- 1. search_setups + search_setup_items (S7-AC8, S1-AC5)
-- ============================================================================
create table if not exists public.search_setups (
  id           uuid primary key default gen_random_uuid(),
  auth_user_id uuid not null references auth.users (id) on delete cascade,
  area_id      text not null references public.social_search_areas (id) on delete cascade,
  name         text not null,
  version      integer not null default 1,
  deleted_at   timestamptz,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);

alter table public.search_setups drop constraint if exists search_setups_name_check;
alter table public.search_setups add constraint search_setups_name_check check (char_length(btrim(name)) between 1 and 40 and char_length(name) <= 40);
alter table public.search_setups drop constraint if exists search_setups_version_check;
alter table public.search_setups add constraint search_setups_version_check check (version >= 1);
-- unique per user across areas, case-insensitive (S1-AC5, OP-17); a deleted name is free again
create unique index if not exists search_setups_name_one on public.search_setups (auth_user_id, lower(name)) where deleted_at is null;
create index if not exists search_setups_user_area_idx on public.search_setups (auth_user_id, area_id);

create table if not exists public.search_setup_items (
  id         bigint generated always as identity primary key,
  setup_id   uuid not null references public.search_setups (id) on delete cascade,
  version    integer not null,
  field      text not null,
  op         text not null,
  value      text not null,
  platform   text,
  sort_order integer not null default 0
);

alter table public.search_setup_items drop constraint if exists search_setup_items_field_check;
alter table public.search_setup_items add constraint search_setup_items_field_check check (field in (
  'focus', 'posts_from_months', 'notes', 'filters', 'platforms', 'regions', 'accounts', 'events', 'clubs',
  'squad_lists', 'hashtags'));
alter table public.search_setup_items drop constraint if exists search_setup_items_op_check;
alter table public.search_setup_items add constraint search_setup_items_op_check check (op in ('set', 'add', 'remove'));
alter table public.search_setup_items drop constraint if exists search_setup_items_value_check;
alter table public.search_setup_items add constraint search_setup_items_value_check check (char_length(value) between 1 and 500);
alter table public.search_setup_items drop constraint if exists search_setup_items_platform_check;
alter table public.search_setup_items add constraint search_setup_items_platform_check
  check (platform in ('youtube', 'instagram', 'x', 'linkedin', 'bluesky'));
alter table public.search_setup_items drop constraint if exists search_setup_items_version_check;
alter table public.search_setup_items add constraint search_setup_items_version_check check (version >= 1);
-- scalar fields are set, list fields are added/removed; only accounts carry a platform
alter table public.search_setup_items drop constraint if exists search_setup_items_shape;
alter table public.search_setup_items add constraint search_setup_items_shape check (
  (field in ('focus', 'posts_from_months', 'notes')) = (op = 'set')
  and (field = 'accounts') = (platform is not null));
create unique index if not exists search_setup_items_one
  on public.search_setup_items (setup_id, version, field, op, coalesce(platform, ''), value);

-- ============================================================================
-- 2. Areas: engine (the switch) and typical pool (S1-AC4)
-- ============================================================================
alter table public.social_search_areas
  add column if not exists engine       text     not null default 'classic',
  add column if not exists typical_pool smallint not null default 80;
alter table public.social_search_areas drop constraint if exists social_search_areas_engine_check;
alter table public.social_search_areas add constraint social_search_areas_engine_check check (engine in ('classic', 'discovery'));
alter table public.social_search_areas drop constraint if exists social_search_areas_typical_pool_check;
alter table public.social_search_areas add constraint social_search_areas_typical_pool_check check (typical_pool between 1 and 150);

-- ============================================================================
-- 3. The area package tables (all empty = code defaults)
-- ============================================================================

-- "GetInsyt default" setup of the area (same item checks as a user setup, no op)
create table if not exists public.area_default_setup_items (
  id         bigint generated always as identity primary key,
  area_id    text not null references public.social_search_areas (id) on delete cascade,
  field      text not null,
  value      text not null,
  platform   text,
  sort_order integer not null default 0
);
alter table public.area_default_setup_items drop constraint if exists area_default_setup_items_field_check;
alter table public.area_default_setup_items add constraint area_default_setup_items_field_check check (field in (
  'focus', 'posts_from_months', 'notes', 'filters', 'platforms', 'regions', 'accounts', 'events', 'clubs',
  'squad_lists', 'hashtags'));
alter table public.area_default_setup_items drop constraint if exists area_default_setup_items_value_check;
alter table public.area_default_setup_items add constraint area_default_setup_items_value_check check (char_length(value) between 1 and 500);
alter table public.area_default_setup_items drop constraint if exists area_default_setup_items_platform_check;
alter table public.area_default_setup_items add constraint area_default_setup_items_platform_check
  check (platform in ('youtube', 'instagram', 'x', 'linkedin', 'bluesky'));
alter table public.area_default_setup_items drop constraint if exists area_default_setup_items_shape;
alter table public.area_default_setup_items add constraint area_default_setup_items_shape check ((field = 'accounts') = (platform is not null));
create unique index if not exists area_default_setup_items_one
  on public.area_default_setup_items (area_id, field, coalesce(platform, ''), value);

-- 🔒 fields a user setup can't change
create table if not exists public.area_setup_locks (
  area_id text not null references public.social_search_areas (id) on delete cascade,
  field   text not null,
  locked  boolean not null default true,
  primary key (area_id, field)
);
alter table public.area_setup_locks drop constraint if exists area_setup_locks_field_check;
alter table public.area_setup_locks add constraint area_setup_locks_field_check check (field in (
  'focus', 'posts_from_months', 'notes', 'filters', 'platforms', 'regions', 'accounts', 'events', 'clubs',
  'squad_lists', 'hashtags'));

-- foci (S8-AC5, S8-AC8): one default per area
create table if not exists public.area_focuses (
  area_id           text not null references public.social_search_areas (id) on delete cascade,
  focus_id          text not null,
  name              text not null,
  description       text,
  posts_from_months smallint,
  is_default        boolean not null default false,
  sort_order        integer not null default 0,
  primary key (area_id, focus_id)
);
alter table public.area_focuses drop constraint if exists area_focuses_focus_id_check;
alter table public.area_focuses add constraint area_focuses_focus_id_check check (focus_id ~ '^[a-z][a-z0-9-]{0,39}$');
alter table public.area_focuses drop constraint if exists area_focuses_name_check;
alter table public.area_focuses add constraint area_focuses_name_check check (char_length(name) between 1 and 40);
alter table public.area_focuses drop constraint if exists area_focuses_description_check;
alter table public.area_focuses add constraint area_focuses_description_check check (char_length(description) <= 300);
alter table public.area_focuses drop constraint if exists area_focuses_posts_from_months_check;
alter table public.area_focuses add constraint area_focuses_posts_from_months_check check (posts_from_months between 1 and 60);
create unique index if not exists area_focuses_one_default on public.area_focuses (area_id) where is_default;

-- the 12 signals of feature.md §6.2
create table if not exists public.area_focus_weights (
  area_id  text not null,
  focus_id text not null,
  signal   text not null,
  weight   smallint not null,
  primary key (area_id, focus_id, signal),
  foreign key (area_id, focus_id) references public.area_focuses (area_id, focus_id) on delete cascade
);
alter table public.area_focus_weights drop constraint if exists area_focus_weights_signal_check;
alter table public.area_focus_weights add constraint area_focus_weights_signal_check check (signal in (
  'honours', 'academy', 'footage', 'low_reach', 'few_sources', 'no_agent', 'rarity', 'views_per_day', 'growth',
  'buzz', 'criteria_matched', 'recency'));
alter table public.area_focus_weights drop constraint if exists area_focus_weights_weight_check;
alter table public.area_focus_weights add constraint area_focus_weights_weight_check check (weight between 0 and 100);

-- accounts an area never reads (S8-AC3)
create table if not exists public.area_blocked_accounts (
  area_id  text not null references public.social_search_areas (id) on delete cascade,
  platform text not null,
  handle   text not null,
  note     text,
  primary key (area_id, platform, handle)
);
alter table public.area_blocked_accounts drop constraint if exists area_blocked_accounts_platform_check;
alter table public.area_blocked_accounts add constraint area_blocked_accounts_platform_check
  check (platform in ('youtube', 'instagram', 'x', 'linkedin', 'bluesky'));
alter table public.area_blocked_accounts drop constraint if exists area_blocked_accounts_handle_check;
alter table public.area_blocked_accounts add constraint area_blocked_accounts_handle_check check (char_length(handle) between 1 and 200);
alter table public.area_blocked_accounts drop constraint if exists area_blocked_accounts_note_check;
alter table public.area_blocked_accounts add constraint area_blocked_accounts_note_check check (char_length(note) <= 200);

-- lists the academy and rarity signals read
create table if not exists public.area_signal_lists (
  area_id text not null references public.social_search_areas (id) on delete cascade,
  list    text not null,
  value   text not null,
  primary key (area_id, list, value)
);
alter table public.area_signal_lists drop constraint if exists area_signal_lists_list_check;
alter table public.area_signal_lists add constraint area_signal_lists_list_check check (list in ('academies', 'underscouted_regions'));
alter table public.area_signal_lists drop constraint if exists area_signal_lists_value_check;
alter table public.area_signal_lists add constraint area_signal_lists_value_check check (char_length(value) between 1 and 120);

-- static "N of 10" priors (S1-AC2); region '' = any region
create table if not exists public.area_criterion_priors (
  area_id       text not null references public.social_search_areas (id) on delete cascade,
  criterion     text not null,
  region        text not null default '',
  stated_per_10 numeric(3, 1) not null,
  basis_posts   integer,
  primary key (area_id, criterion, region)
);
alter table public.area_criterion_priors drop constraint if exists area_criterion_priors_criterion_check;
alter table public.area_criterion_priors add constraint area_criterion_priors_criterion_check check (char_length(criterion) between 1 and 60);
alter table public.area_criterion_priors drop constraint if exists area_criterion_priors_region_check;
alter table public.area_criterion_priors add constraint area_criterion_priors_region_check check (char_length(region) <= 60);
alter table public.area_criterion_priors drop constraint if exists area_criterion_priors_stated_check;
alter table public.area_criterion_priors add constraint area_criterion_priors_stated_check check (stated_per_10 between 0 and 10);
alter table public.area_criterion_priors drop constraint if exists area_criterion_priors_basis_check;
alter table public.area_criterion_priors add constraint area_criterion_priors_basis_check check (basis_posts >= 0);

-- ============================================================================
-- 4. Access (R3)
-- ============================================================================
alter table public.search_setups enable row level security;
alter table public.search_setup_items enable row level security;
alter table public.area_default_setup_items enable row level security;
alter table public.area_setup_locks enable row level security;
alter table public.area_focuses enable row level security;
alter table public.area_focus_weights enable row level security;
alter table public.area_blocked_accounts enable row level security;
alter table public.area_signal_lists enable row level security;
alter table public.area_criterion_priors enable row level security;
revoke all on table public.search_setups, public.search_setup_items, public.area_default_setup_items,
  public.area_setup_locks, public.area_focuses, public.area_focus_weights, public.area_blocked_accounts,
  public.area_signal_lists, public.area_criterion_priors
  from anon, authenticated;

-- ============================================================================
-- 5. social_search_save_area: + 8 trailing arguments (the GET-472 body otherwise unchanged)
-- ============================================================================
-- Argument shapes (camelCase keys like the earlier arguments; NULL = keep the stored rows, an
-- array/object replaces them whole, '[]' / '{}' clears them):
--   p_engine         'classic' | 'discovery'
--   p_typical_pool   1..150
--   p_default_setup  [{ field, value, platform? }]                    (order = sort_order)
--   p_locks          { "<field>": true|false }
--   p_foci           [{ id, name, description?, postsFromMonths?, isDefault?, weights: { "<signal>": 0..100 } }]
--   p_blocked        [{ platform, handle, note? }]
--   p_signal_lists   { "academies": [text], "underscouted_regions": [text] }
--   p_priors         [{ criterion, region?, statedPer10, basisPosts? }]
-- A bad value (out of the checks above) raises and rolls the whole save back.
-- A new parameter is a new signature, so drop the GET-472 one and recreate.
drop function if exists public.social_search_save_area(text, integer, text, text[], text, jsonb, jsonb, jsonb, text, text[], jsonb, jsonb, jsonb, jsonb, jsonb);

create or replace function public.social_search_save_area(
  p_id text,
  p_base_version integer,
  p_name text,
  p_search_terms text[],
  p_follow_up text,
  p_sources jsonb,
  p_questions jsonb,
  p_prompts jsonb,
  p_by text,
  p_insyt_sports text[] default null,
  p_gates jsonb default null,
  p_targets jsonb default null,
  p_data_sources jsonb default null,
  p_channels jsonb default null,
  p_value_model jsonb default null,
  p_engine text default null,
  p_typical_pool integer default null,
  p_default_setup jsonb default null,
  p_locks jsonb default null,
  p_foci jsonb default null,
  p_blocked jsonb default null,
  p_signal_lists jsonb default null,
  p_priors jsonb default null
)
returns integer
language plpgsql
set search_path = public
as $$
declare
  v integer;
  g jsonb := coalesce(p_gates, '{}'::jsonb);
  t jsonb := coalesce(p_targets, '{}'::jsonb);
  -- a server from before kinds sends none: each question keeps the kind stored for its id
  old_kinds jsonb := coalesce((select jsonb_object_agg(id, kind) from social_search_area_questions where area_id = p_id), '{}'::jsonb);
begin
  if p_base_version = 0 then
    insert into social_search_areas (id, name, search_terms, follow_up_instructions, insyt_sports, sort_order,
                                     version, public_version, updated_by)
    values (p_id, p_name, p_search_terms, p_follow_up, coalesce(p_insyt_sports, '{}'),
            coalesce((select max(sort_order) + 1 from social_search_areas), 0), 1, 1, p_by)
    on conflict (id) do nothing;
    if not found then
      return null;
    end if;
    v := 1;
  else
    update social_search_areas
       set name = p_name, search_terms = p_search_terms, follow_up_instructions = p_follow_up,
           insyt_sports = coalesce(p_insyt_sports, insyt_sports),
           version = version + 1, updated_by = p_by, updated_at = now()
     where id = p_id and version = p_base_version
    returning version into v;
    if v is null then
      return null;
    end if;
  end if;

  update social_search_areas
     set min_match                  = coalesce((g ->> 'minMatch')::integer, min_match),
         min_verified               = coalesce((g ->> 'minVerified')::integer, min_verified),
         min_hosts                  = coalesce((g ->> 'minHosts')::integer, min_hosts),
         strong_fit                 = coalesce((g ->> 'strongFit')::integer, strong_fit),
         good_fit                   = coalesce((g ->> 'goodFit')::integer, good_fit),
         minutes_floor              = coalesce((g ->> 'minutesFloor')::integer, minutes_floor),
         season_calendar            = coalesce(g ->> 'seasonCalendar', season_calendar),
         max_web_queries            = coalesce((g ->> 'maxWebQueries')::integer, max_web_queries),
         show_maybe                 = coalesce((g ->> 'showMaybe')::boolean, show_maybe),
         max_shown                  = coalesce((g ->> 'maxShown')::integer, max_shown),
         target_freshness_pct       = coalesce((t ->> 'freshnessPct')::numeric, target_freshness_pct),
         target_coverage_pct        = coalesce((t ->> 'coveragePct')::numeric, target_coverage_pct),
         target_league_accuracy_pct = coalesce((t ->> 'leagueAccuracyPct')::numeric, target_league_accuracy_pct),
         target_min_results         = coalesce((t ->> 'minResults')::integer, target_min_results),
         target_approval_pct        = coalesce((t ->> 'approvalPct')::numeric, target_approval_pct)
   where id = p_id
     and (p_gates is not null or p_targets is not null);

  -- GET-553: NULL = keep the stored engine / typical pool
  update social_search_areas
     set engine       = coalesce(p_engine, engine),
         typical_pool = coalesce(p_typical_pool::smallint, typical_pool)
   where id = p_id
     and (p_engine is not null or p_typical_pool is not null);

  delete from social_search_area_sources where area_id = p_id;
  insert into social_search_area_sources (area_id, domain, discovery, lookup, sort_order)
  select p_id, e.val ->> 'domain', (e.val ->> 'discovery')::boolean, (e.val ->> 'lookup')::boolean, e.ord - 1
    from jsonb_array_elements(coalesce(p_sources, '[]'::jsonb)) with ordinality as e (val, ord);

  delete from social_search_area_questions where area_id = p_id;
  insert into social_search_area_questions (area_id, id, question, options, kind, sort_order)
  select p_id, e.val ->> 'id', e.val ->> 'question',
         array(select jsonb_array_elements_text(coalesce(e.val -> 'options', '[]'::jsonb))),
         coalesce(e.val ->> 'kind', old_kinds ->> (e.val ->> 'id'), 'choice'), e.ord - 1
    from jsonb_array_elements(coalesce(p_questions, '[]'::jsonb)) with ordinality as e (val, ord);

  delete from social_search_area_prompts where area_id = p_id;
  insert into social_search_area_prompts (area_id, key, prompt)
  select p_id, p.key, p.value from jsonb_each_text(coalesce(p_prompts, '{}'::jsonb)) as p;

  -- GET-345: NULL = keep the stored data sources; an array replaces them (incl. '[]').
  if p_data_sources is not null then
    delete from social_search_area_data_sources where area_id = p_id;
    insert into social_search_area_data_sources (area_id, type, roles, leagues, priority, enabled, daily_cap,
                                                 plan_price_usd, plan_requests, plan_period, sort_order)
    select p_id,
           e.val ->> 'type',
           array(select jsonb_array_elements_text(coalesce(e.val -> 'roles', '[]'::jsonb))),
           array(select jsonb_array_elements_text(coalesce(e.val -> 'leagues', '[]'::jsonb))),
           coalesce((e.val ->> 'priority')::integer, 0),
           coalesce((e.val ->> 'enabled')::boolean, true),
           (e.val ->> 'dailyCap')::integer,
           coalesce((e.val ->> 'planPriceUsd')::numeric, 0),
           (e.val ->> 'planRequests')::integer,
           coalesce(e.val ->> 'planPeriod', 'month'),
           e.ord - 1
      from jsonb_array_elements(p_data_sources) with ordinality as e (val, ord);
  end if;

  -- GET-355: NULL = keep the stored channels; an array replaces them (incl. '[]').
  if p_channels is not null then
    delete from social_search_area_channels where area_id = p_id;
    insert into social_search_area_channels (area_id, platform, handle, channel_id, label, enabled, sort_order)
    select p_id, e.val ->> 'platform', e.val ->> 'handle', nullif(e.val ->> 'channelId', ''),
           nullif(e.val ->> 'label', ''), coalesce((e.val ->> 'enabled')::boolean, true), e.ord - 1
      from jsonb_array_elements(p_channels) with ordinality as e (val, ord);
  end if;

  -- GET-472: NULL = keep the stored value model; an object replaces it whole (bands, base grid, factors + brackets).
  if p_value_model is not null then
    delete from social_search_area_value_bands where area_id = p_id;
    insert into social_search_area_value_bands (area_id, band, max_eur, sort_order)
    select p_id, e.val ->> 'id', (e.val ->> 'maxEur')::bigint, e.ord - 1
      from jsonb_array_elements(coalesce(p_value_model -> 'bands', '[]'::jsonb)) with ordinality as e (val, ord);

    delete from social_search_area_value_base where area_id = p_id;
    insert into social_search_area_value_base (area_id, country, tier, base_eur)
    select p_id, c.key, t.key::integer, (t.value #>> '{}')::bigint
      from jsonb_each(coalesce(p_value_model -> 'baseGrid', '{}'::jsonb)) as c
     cross join lateral jsonb_each(c.value) as t;

    -- brackets cascade with their factor
    delete from social_search_area_value_factors where area_id = p_id;
    insert into social_search_area_value_factors (area_id, factor_id, enabled)
    select p_id, f.key, coalesce((f.value ->> 'enabled')::boolean, true)
      from jsonb_each(coalesce(p_value_model -> 'factors', '{}'::jsonb)) as f;
    insert into social_search_area_value_brackets (area_id, factor_id, up_to, mult, sort_order)
    select p_id, f.key, (b.val ->> 'upTo')::numeric, (b.val ->> 'mult')::numeric, b.ord - 1
      from jsonb_each(coalesce(p_value_model -> 'factors', '{}'::jsonb)) as f
     cross join lateral jsonb_array_elements(coalesce(f.value -> 'brackets', '[]'::jsonb)) with ordinality as b (val, ord);
  end if;

  -- GET-553: the discovery package. NULL = keep the stored rows; an array/object replaces them whole.
  if p_default_setup is not null then
    delete from area_default_setup_items where area_id = p_id;
    -- a repeated item is kept once (first wins): no 23505 on the unique index
    insert into area_default_setup_items (area_id, field, value, platform, sort_order)
    select p_id, d.field, d.value, d.platform, d.ord - 1
      from (select distinct on (e.val ->> 'field', coalesce(nullif(e.val ->> 'platform', ''), ''), e.val ->> 'value')
                   e.val ->> 'field' as field, e.val ->> 'value' as value, nullif(e.val ->> 'platform', '') as platform, e.ord
              from jsonb_array_elements(p_default_setup) with ordinality as e (val, ord)
             order by e.val ->> 'field', coalesce(nullif(e.val ->> 'platform', ''), ''), e.val ->> 'value', e.ord) d
     order by d.ord;
  end if;

  if p_locks is not null then
    delete from area_setup_locks where area_id = p_id;
    insert into area_setup_locks (area_id, field, locked)
    select p_id, l.key, (l.value #>> '{}')::boolean
      from jsonb_each(p_locks) as l;
  end if;

  -- weights cascade with their focus
  if p_foci is not null then
    delete from area_focuses where area_id = p_id;
    -- a repeated focus id is kept once (first wins)
    insert into area_focuses (area_id, focus_id, name, description, posts_from_months, is_default, sort_order)
    select p_id, f.val ->> 'id', f.val ->> 'name', nullif(f.val ->> 'description', ''),
           (f.val ->> 'postsFromMonths')::smallint, coalesce((f.val ->> 'isDefault')::boolean, false), f.ord - 1
      from (select distinct on (e.val ->> 'id') e.val, e.ord
              from jsonb_array_elements(p_foci) with ordinality as e (val, ord)
             order by e.val ->> 'id', e.ord) f
     order by f.ord;
    insert into area_focus_weights (area_id, focus_id, signal, weight)
    select p_id, f.val ->> 'id', w.key, (w.value #>> '{}')::smallint
      from (select distinct on (e.val ->> 'id') e.val
              from jsonb_array_elements(p_foci) with ordinality as e (val, ord)
             order by e.val ->> 'id', e.ord) f
     cross join lateral jsonb_each(coalesce(f.val -> 'weights', '{}'::jsonb)) as w;
  end if;

  if p_blocked is not null then
    delete from area_blocked_accounts where area_id = p_id;
    insert into area_blocked_accounts (area_id, platform, handle, note)
    -- handles compare without case or a leading @: "@Foo" and "foo" are one row (first wins)
    select distinct on (e.val ->> 'platform', lower(ltrim(btrim(e.val ->> 'handle'), '@')))
           p_id, e.val ->> 'platform', lower(ltrim(btrim(e.val ->> 'handle'), '@')), nullif(e.val ->> 'note', '')
      from jsonb_array_elements(p_blocked) with ordinality as e (val, ord)
     order by e.val ->> 'platform', lower(ltrim(btrim(e.val ->> 'handle'), '@')), e.ord;
  end if;

  if p_signal_lists is not null then
    delete from area_signal_lists where area_id = p_id;
    insert into area_signal_lists (area_id, list, value)
    select distinct p_id, l.key, v.value
      from jsonb_each(p_signal_lists) as l
     cross join lateral jsonb_array_elements_text(l.value) as v (value);
  end if;

  if p_priors is not null then
    delete from area_criterion_priors where area_id = p_id;
    insert into area_criterion_priors (area_id, criterion, region, stated_per_10, basis_posts)
    -- one prior per (criterion, region): a repeat is kept once (first wins)
    select distinct on (e.val ->> 'criterion', coalesce(e.val ->> 'region', ''))
           p_id, e.val ->> 'criterion', coalesce(e.val ->> 'region', ''), (e.val ->> 'statedPer10')::numeric,
           (e.val ->> 'basisPosts')::integer
      from jsonb_array_elements(p_priors) with ordinality as e (val, ord)
     order by e.val ->> 'criterion', coalesce(e.val ->> 'region', ''), e.ord;
  end if;

  return v;
end;
$$;

revoke execute on function public.social_search_save_area(text, integer, text, text[], text, jsonb, jsonb, jsonb, text, text[], jsonb, jsonb, jsonb, jsonb, jsonb, text, integer, jsonb, jsonb, jsonb, jsonb, jsonb, jsonb)
  from public, anon, authenticated;
grant execute on function public.social_search_save_area(text, integer, text, text[], text, jsonb, jsonb, jsonb, text, text[], jsonb, jsonb, jsonb, jsonb, jsonb, text, integer, jsonb, jsonb, jsonb, jsonb, jsonb, jsonb)
  to service_role;
