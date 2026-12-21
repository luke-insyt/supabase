-- GET-565 · Hard onboarding: "How did you find us?" (no skip), markets per side, "About you".
-- Ticket: https://linear.app/getinsyt/issue/GET-565
-- Plan:   webflow-app-documentation/features/hard-onboarding/implementation.md (§1)
-- API:    webflow-app-documentation/features/hard-onboarding/api-contract.md
--
-- Additive and backwards-compatible: nothing is dropped or narrowed, every new column has a
-- default or is nullable, and the old server keeps working against this schema (it never
-- reads the new objects). Re-runnable (if-not-exists / drop-then-create / or-replace).
--
-- 1. user_acquisition: 'declined' joins the source CHECK ("I really don't want to help").
--    'skipped' stays valid so legacy rows still pass; the server now treats it as "not
--    answered" and overwrites it on the next answer.
-- 2. user_markets: the step-2 region/league pairs, one row per pair and side (read|provide).
--    Replace-only through replace_user_markets(); clients get select-own and nothing else.
-- 3. replace_user_markets(): ONE transaction replaces both sides AND writes the step-2
--    fields of user_content_preferences, so a failure halfway can never wipe the pairs.
-- 4. user_content_preferences: provide_content_types + markets_completed_at (D9 marker).
-- 5. user_profile_details: step 3 "About you", one row per user, owner-only.
-- 6. GDPR: a soft-deleted user's pairs and profile details are dropped (trigger, like
--    GET-527's user_acquisition), and the GET-520 restrictive is_active_user() policy is
--    added to both new tables.
-- 7. admin_user_crm_v: GET-520 body verbatim, GET-565 columns APPENDED at the end only.

-- 1. user_acquisition ---------------------------------------------------------------------
alter table public.user_acquisition
  drop constraint if exists user_acquisition_acquisition_source_check;
alter table public.user_acquisition
  add constraint user_acquisition_acquisition_source_check
  check (acquisition_source in (
    'friend', 'link', 'linkedin', 'reddit', 'social', 'community', 'search',
    'ai', 'newsletter', 'event', 'press', 'other', 'skipped', 'declined'
  ));

comment on table public.user_acquisition is
  'GET-527: self-reported "How did you find GetInsyt?" + derived channel class. One row per account, written by the RN server (service role). declined = opted out ("I really don''t want to help", GET-565), never re-asked; skipped = legacy GET-527 skip, re-asked and overwritten by the next answer; no row = never asked.';

-- 2. user_markets -------------------------------------------------------------------------
create table if not exists public.user_markets (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid not null references auth.users (id) on delete cascade,
  side        text not null check (side in ('read', 'provide')),
  -- null = the pair spans several chosen sports (the prototype's '*')
  sport       text check (sport is null or char_length(btrim(sport)) between 1 and 60),
  -- null = "Any region"
  region      text check (region is null or char_length(btrim(region)) between 1 and 60),
  -- null = "All leagues"
  league      text check (league is null or char_length(btrim(league)) between 1 and 60),
  -- Same ladder as crm_derived_attributes / insyt_derived_attributes.league_tier: the level
  -- in that country's pyramid, 1 = top flight; null = unknown, youth/women's or custom.
  league_tier smallint check (league_tier between 1 and 7),
  -- English country names as crm/insyt_derived_attributes.country store them ('Germany',
  -- 'England', 'United States', …), resolved by the server from its vocab (DACH → three).
  countries   text[] not null default '{}'
                check (cardinality(countries) <= 20 and array_position(countries, null) is null),
  -- typed in via "Add your own…" (region or league not in the curated vocab)
  is_custom   boolean not null default false,
  created_at  timestamptz not null default now(),
  -- a pair can leave one side open, never both (D5)
  constraint user_markets_region_or_league check (region is not null or league is not null)
);

comment on table public.user_markets is
  'GET-565: onboarding step 2 — region/league pairs per side (read = interested in, provide = could provide). Replace-only via replace_user_markets(); select-own for clients.';

-- A double tap can't store a pair twice (case-insensitive, nulls folded).
create unique index if not exists user_markets_unique_pair_idx
  on public.user_markets (user_id, side, lower(coalesce(sport, '')),
                          lower(coalesce(region, '')), lower(coalesce(league, '')));

-- Market-demand roll-ups group by these.
create index if not exists user_markets_league_tier_idx on public.user_markets (league_tier);
create index if not exists user_markets_countries_idx on public.user_markets using gin (countries);

alter table public.user_markets enable row level security;

revoke all on public.user_markets from anon, authenticated;
grant select on public.user_markets to authenticated;

drop policy if exists user_markets_select_own on public.user_markets;
create policy user_markets_select_own on public.user_markets
  for select to authenticated
  using (user_id = (select auth.uid()));
-- No insert/update/delete policy: writes go only through replace_user_markets().

-- 4. user_content_preferences (before the RPC, which writes these) -------------------------
alter table public.user_content_preferences
  add column if not exists provide_content_types text[] not null default '{}',
  add column if not exists markets_completed_at  timestamptz;

comment on column public.user_content_preferences.provide_content_types is
  'GET-565: content types the user could PROVIDE (the Insyter side). content_types stays the read side.';
comment on column public.user_content_preferences.markets_completed_at is
  'GET-565 D9: set when onboarding step 2 saves. Null = step 2 still owed (with sports empty also owed).';

-- 3. replace_user_markets -----------------------------------------------------------------
-- p_read / p_provide: jsonb arrays of
--   { sport, region, league, league_tier, countries, is_custom }
-- already resolved by the RN server from its vocab. intent is derived by the server
-- (read side → buyer, provide side → creator) and still has to pass ucp_intent_valid.
create or replace function public.replace_user_markets(
  p_read                  jsonb,
  p_provide               jsonb,
  p_sports                text[],
  p_content_types         text[],
  p_provide_content_types text[],
  p_intent                text[]
)
returns void
language plpgsql
volatile
security definer
set search_path to ''
as $function$
declare
  v_uid uuid := auth.uid();
begin
  if v_uid is null then
    raise exception 'not authenticated' using errcode = '42501';
  end if;
  -- SECURITY DEFINER bypasses RLS, so the GET-520 restrictive policy must be re-checked here.
  if not public.is_active_user() then
    raise exception 'account deleted' using errcode = '42501';
  end if;
  if jsonb_typeof(coalesce(p_read, '[]'::jsonb)) <> 'array'
     or jsonb_typeof(coalesce(p_provide, '[]'::jsonb)) <> 'array' then
    raise exception 'pairs must be arrays' using errcode = '22023';
  end if;
  if jsonb_array_length(coalesce(p_read, '[]'::jsonb)) > 20
     or jsonb_array_length(coalesce(p_provide, '[]'::jsonb)) > 20 then
    raise exception 'at most 20 pairs per side' using errcode = '22023';
  end if;
  if coalesce(cardinality(p_sports), 0) < 1 or cardinality(p_sports) > 80 then
    raise exception 'pick at least one sport' using errcode = '22023';
  end if;
  if coalesce(cardinality(p_content_types), 0) > 20
     or coalesce(cardinality(p_provide_content_types), 0) > 20 then
    raise exception 'too many content types' using errcode = '22023';
  end if;

  delete from public.user_markets where user_id = v_uid;

  insert into public.user_markets (user_id, side, sport, region, league, league_tier, countries, is_custom)
  select v_uid, s.side, nullif(btrim(p.sport), ''), nullif(btrim(p.region), ''),
         nullif(btrim(p.league), ''), p.league_tier, coalesce(p.countries, '{}'),
         coalesce(p.is_custom, false)
    from (
      select 'read'::text as side, e from jsonb_array_elements(coalesce(p_read, '[]'::jsonb)) e
      union all
      select 'provide'::text, e from jsonb_array_elements(coalesce(p_provide, '[]'::jsonb)) e
    ) s
    cross join lateral jsonb_to_record(s.e)
      as p(sport text, region text, league text, league_tier smallint, countries text[], is_custom boolean)
  on conflict do nothing;

  insert into public.user_content_preferences
    (user_id, sports, content_types, provide_content_types, intent, markets_completed_at)
  values
    (v_uid, p_sports, coalesce(p_content_types, '{}'), coalesce(p_provide_content_types, '{}'),
     coalesce(p_intent, '{}'), now())
  on conflict (user_id) do update
    set sports                = excluded.sports,
        content_types         = excluded.content_types,
        provide_content_types = excluded.provide_content_types,
        -- no data loss (Lukas 2026-12-21): the derived intent is ADDED to what the user
        -- already had, never replacing it (a creator who only fills the read side stays a creator)
        intent                = array(select distinct x from unnest(
                                  coalesce(public.user_content_preferences.intent, '{}') || excluded.intent) x
                                  order by x),
        markets_completed_at  = excluded.markets_completed_at;
end;
$function$;

revoke all on function public.replace_user_markets(jsonb, jsonb, text[], text[], text[], text[])
  from public, anon;
grant execute on function public.replace_user_markets(jsonb, jsonb, text[], text[], text[], text[])
  to authenticated;

-- 5. user_profile_details -----------------------------------------------------------------
create table if not exists public.user_profile_details (
  user_id          uuid primary key references auth.users (id) on delete cascade,
  roles            text[] not null default '{}'
                     check (roles <@ array['scout', 'agent', 'sport_director', 'upper_management',
                                           'coach', 'analyst', 'journalist', 'player', 'fan',
                                           'other']::text[]),
  employer         text check (employer in ('club', 'agency', 'federation', 'media', 'independent')),
  years_experience smallint check (years_experience between 0 and 60),
  organization     text check (organization is null or char_length(organization) <= 80),
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now()
);

comment on table public.user_profile_details is
  'GET-565: onboarding step 3 "About you" (all optional). Separate from public.users so its admin-only columns stay untouched. Owner-only.';

alter table public.user_profile_details enable row level security;

revoke all on public.user_profile_details from anon, authenticated;
grant select, insert, update on public.user_profile_details to authenticated;

drop policy if exists user_profile_details_select_own on public.user_profile_details;
create policy user_profile_details_select_own on public.user_profile_details
  for select to authenticated using (user_id = (select auth.uid()));
drop policy if exists user_profile_details_insert_own on public.user_profile_details;
create policy user_profile_details_insert_own on public.user_profile_details
  for insert to authenticated with check (user_id = (select auth.uid()));
drop policy if exists user_profile_details_update_own on public.user_profile_details;
create policy user_profile_details_update_own on public.user_profile_details
  for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

create or replace function public.touch_user_profile_details_updated_at()
returns trigger language plpgsql set search_path to '' as $$
begin new.updated_at = now(); return new; end $$;
drop trigger if exists trg_user_profile_details_touch on public.user_profile_details;
create trigger trg_user_profile_details_touch before update on public.user_profile_details
  for each row execute function public.touch_user_profile_details_updated_at();

-- 6. GDPR ---------------------------------------------------------------------------------
-- GET-520 soft-deletes public.users (auth.users stays), so the FK cascades never fire for it.
-- Follow the deleted_at flip like user_acquisition_on_user_deleted does.
create or replace function public.user_onboarding_on_user_deleted()
returns trigger
language plpgsql
security definer
set search_path to ''
as $function$
begin
  if new.deleted_at is not null and old.deleted_at is null then
    delete from public.user_markets where user_id = new.auth_user_id;
    delete from public.user_profile_details where user_id = new.auth_user_id;
  end if;
  return new;
end;
$function$;

drop trigger if exists user_onboarding_on_user_deleted on public.users;
create trigger user_onboarding_on_user_deleted
  after update of deleted_at on public.users
  for each row execute function public.user_onboarding_on_user_deleted();

-- GET-520 §8: a deleted user's still-valid token can't touch auth.uid()-keyed rows.
drop policy if exists user_markets_active_user on public.user_markets;
create policy user_markets_active_user on public.user_markets
  as restrictive for all to authenticated
  using ((select public.is_active_user())) with check ((select public.is_active_user()));
drop policy if exists user_profile_details_active_user on public.user_profile_details;
create policy user_profile_details_active_user on public.user_profile_details
  as restrictive for all to authenticated
  using ((select public.is_active_user())) with check ((select public.is_active_user()));

-- 7. admin_user_crm_v ---------------------------------------------------------------------
-- GET-520 body verbatim; GET-565 columns APPENDED at the very end only. Note: GET-520's
-- replace dropped the earlier security_invoker option; the live view has none and stays
-- service-role only (re-revoked below), so this replace keeps that exact state.
-- acquisition_label mirrors the admin "How they found us" wording so the Users table can
-- filter and sort on it; keep it in step with server/src/data/acquisition-rules.ts.
create or replace view public.admin_user_crm_v as
 select u.auth_user_id,
    u.email,
    u.display_name,
    u.username,
    u.roles,
    u.location,
    u.created_at,
    u.last_logged_in_at,
        case
            when u.is_creator then 'Insyter'::text
            else 'Reader'::text
        end as user_type,
    p.sports as pref_sports,
    p.content_types as pref_content_types,
    p.interests as pref_interests,
    p.intent as pref_intent,
    p.interest_note as pref_interest_note,
    (coalesce(( select count(distinct a.day) as count
           from user_activity_days a
          where ((a.user_id = u.auth_user_id) and (a.day >= (((now() at time zone 'utc'::text))::date - 29)))), (0)::bigint))::integer as active_days_30d,
    coalesce(c.organization, nullif(btrim((u.organization)::text), ''::text)) as organization,
        case
            when (c.organization is not null) then 'crm'::text
            when (nullif(btrim((u.organization)::text), ''::text) is not null) then 'user'::text
            else null::text
        end as organization_source,
    nullif(btrim((u.organization)::text), ''::text) as profile_organization,
    u.creator_terms_accepted_at as agreement_accepted_at,
    u.agreement_version,
    (( select count(*) as count
           from admin_user_notes n
          where (n.user_id = u.auth_user_id)))::integer as notes_count,
    ln.body as latest_note,
    ln.author_name as latest_note_author,
    ln.created_at as latest_note_at,
    ( select string_agg(n.body, ' '::text) as string_agg
           from admin_user_notes n
          where (n.user_id = u.auth_user_id)) as notes_search,
    d.club_name as derived_club,
    d.league_name as derived_league,
    d.league_tier as derived_league_tier,
    d.country as derived_country,
    d.derived_interests,
    d.confidence as derived_confidence,
    d.computed_at as derived_computed_at,
    d.role as derived_role,
    d.organization_name as derived_organization,
    d.is_agent as derived_is_agent,
    u.deleted_at,                                                         -- GET-520
    ( select case
               when a.completed_at is not null then null
               when a.auth_error is not null then 'auth_failed'
               when a.db_done_at is not null then 'incomplete'
               else null
             end
        from user_deletion_audit a
       where a.user_id = u.auth_user_id ) as deletion_status,              -- GET-520
    ua.acquisition_source,                                                -- GET-565
        case ua.acquisition_source
            when 'friend' then 'A friend or someone they know'
            when 'link' then 'A link someone sent'
            when 'linkedin' then 'LinkedIn'
            when 'reddit' then 'Reddit'
            when 'social' then 'Instagram or X'
            when 'community' then 'A community or group'
            when 'search' then 'Google or search'
            when 'ai' then 'ChatGPT, Claude or another AI'
            when 'newsletter' then 'Newsletter, podcast or YouTube'
            when 'event' then 'An event or club'
            when 'press' then 'Press or an article'
            when 'other' then 'Something else'
            when 'declined' then 'Didn''t want to say'
            else 'Not answered yet'                                       -- no row or legacy 'skipped'
        end as acquisition_label,                                         -- GET-565
    coalesce(m.market_sports, '{}'::text[]) as market_sports,             -- GET-565
    coalesce(m.market_countries, '{}'::text[]) as market_countries,       -- GET-565
    coalesce(m.market_leagues, '{}'::text[]) as market_leagues,           -- GET-565
    coalesce(m.market_tiers, '{}'::smallint[]) as market_tiers,           -- GET-565
    coalesce(m.market_sides, '{}'::text[]) as market_sides,               -- GET-565
    m.markets_label                                                       -- GET-565
   from (((((users u
     left join user_content_preferences p on ((p.user_id = u.auth_user_id)))
     left join admin_user_crm c on ((c.user_id = u.auth_user_id)))
     left join crm_derived_attributes d on ((d.user_id = u.auth_user_id)))
     left join user_acquisition ua on ((ua.user_id = u.auth_user_id)))
     left join lateral ( select n.body,
            n.author_name,
            n.created_at
           from admin_user_notes n
          where (n.user_id = u.auth_user_id)
          order by n.created_at desc, n.id desc
         limit 1) ln on (true))
     left join lateral ( select
            array_agg(distinct um.sport) filter (where um.sport is not null) as market_sports,
            ( select array_agg(distinct ctry)
                from user_markets um2, unnest(um2.countries) as ctry
               where um2.user_id = u.auth_user_id ) as market_countries,
            array_agg(distinct um.league) filter (where um.league is not null) as market_leagues,
            array_agg(distinct um.league_tier) filter (where um.league_tier is not null) as market_tiers,
            array_agg(distinct um.side) as market_sides,
            -- "Germany · Regionalliga Bayern (4) · provides"; pairs joined with "; "
            string_agg(
              coalesce(um.region, 'Any region')
                || ' · ' || coalesce(um.league || coalesce(' (' || um.league_tier || ')', ''), 'All leagues')
                || ' · ' || case um.side when 'provide' then 'provides' else 'reads' end,
              '; ' order by um.side desc, um.created_at, um.id) as markets_label
           from user_markets um
          where (um.user_id = u.auth_user_id)) m on (true);

-- The CRM view stays service-role only (GET-454 decision); re-assert after the replace.
revoke all on public.admin_user_crm_v from anon, authenticated;
