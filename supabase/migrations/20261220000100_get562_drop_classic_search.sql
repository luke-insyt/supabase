-- GET-562 (social discovery, sub-ticket J — clean-up; requirements S15-AC1/AC2, feature OP-11/OP-15).
--
-- Every area runs social discovery now; the classic search's own storage is dropped:
--   social_search_clarify_rounds   the clarify (follow-up question) rounds
--   social_search_extra_costs      profile-brief costs (briefs are search_cost_items kind 'brief' since GET-562)
--   social_search_area_questions   the fixed questions
--   social_search_area_channels    the area social channels (GET-355)
--   social_search_areas.follow_up_instructions
-- plus the stored 'clarify' prompt rows. KEPT: players + player_facts and the other player tables,
-- social_search_budgets, social_searches (History still opens v1 searches from their result files in the
-- social-search-traces bucket, S15-AC2) and search_cost_items.
--
-- Before the drop:
--   1. the 48 historic brief costs move into search_cost_items (kind 'brief', the cheap model), so the
--      admin search detail keeps its "Profile briefs" line; and the clarify rounds that never became a search
--      (search_id null — a used round's cost is already in its search's row) move in as kind 'understand'
--      (the discovery step that replaced them; source 'model:clarify-round', the model a round used was not
--      stored). Together they keep the history of spend whole (budget days, admin totals);
--   2. social_search_save_area keeps its exact 23-argument signature (an older server can still call it
--      during the rollout) but ignores p_follow_up, p_questions and p_channels and skips a 'clarify' prompt;
--   3. soft_delete_user loses its clarify-rounds email update (that table is gone); body otherwise the
--      GET-553 one (20261218120800), signature and grants unchanged.
--
-- ROLLOUT ORDER: merge only after (a) the native server without the classic engine is live on the target and
-- (b) every area there is switched to discovery — the older server reads these tables on every config load.
-- Re-runnable: every step is guarded (to_regclass / if exists / create or replace).

-- 1. Historic brief costs → cost items (only while the old table still exists)
do $$
begin
  if to_regclass('public.social_search_extra_costs') is not null then
    execute $q$
      insert into public.search_cost_items
        (auth_user_id, search_id, kind, source, units, unit_price_usd, cost_usd, user_price_usd, is_benchmark, created_at)
      select (select u.id from auth.users u where u.id = e.auth_user_id),
             (select s.id from public.social_searches s where s.id = e.search_id),
             'brief', 'model:claude-haiku-5-5', 1, coalesce(e.cost_usd, 0), coalesce(e.cost_usd, 0),
             coalesce(e.user_price_usd, round(coalesce(e.cost_usd, 0) * 2, 4)), false, e.created_at
        from public.social_search_extra_costs e
       where e.kind = 'brief'
    $q$;
  end if;
end
$$;

-- 1b. Unused clarify rounds → cost items (only while the old table still exists)
do $$
begin
  if to_regclass('public.social_search_clarify_rounds') is not null then
    execute $q$
      insert into public.search_cost_items
        (auth_user_id, search_id, kind, source, units, unit_price_usd, cost_usd, user_price_usd, is_benchmark, created_at)
      select (select u.id from auth.users u where u.id = c.auth_user_id),
             null,
             'understand', 'model:clarify-round', 1, coalesce(c.cost_usd, 0), coalesce(c.cost_usd, 0),
             coalesce(c.user_price_usd, round(coalesce(c.cost_usd, 0) * 2, 4)), false, c.created_at
        from public.social_search_clarify_rounds c
       where c.search_id is null
    $q$;
  end if;
end
$$;

-- 2. The area save, same signature, without the dropped tables / column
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
begin
  if p_base_version = 0 then
    insert into social_search_areas (id, name, search_terms, insyt_sports, sort_order,
                                     version, public_version, updated_by)
    values (p_id, p_name, p_search_terms, coalesce(p_insyt_sports, '{}'),
            coalesce((select max(sort_order) + 1 from social_search_areas), 0), 1, 1, p_by)
    on conflict (id) do nothing;
    if not found then
      return null;
    end if;
    v := 1;
  else
    update social_search_areas
       set name = p_name, search_terms = p_search_terms,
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

  -- GET-562: p_follow_up and p_questions are ignored (the follow-up instructions and fixed questions are dropped)
  delete from social_search_area_prompts where area_id = p_id;
  insert into social_search_area_prompts (area_id, key, prompt)
  select p_id, p.key, p.value from jsonb_each_text(coalesce(p_prompts, '{}'::jsonb)) as p
   -- GET-562 (OP-11): the classic clarify prompt is gone; an older server still sending it is ignored
   where p.key <> 'clarify';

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

  -- GET-562: p_channels is ignored (the area channels table is dropped)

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

-- 3. GDPR deletion without the clarify rounds
create or replace function public.soft_delete_user(
  p_user_id uuid,
  p_actor_id uuid,
  p_request_received_on date,
  p_reason text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public', 'pg_temp'
as $function$
declare
  v_user       public.users%rowtype;
  v_auth_email text;
  v_old        text[];
  v_ph         text := 'deleted+' || p_user_id::text || '@getinsyts.invalid';
  v_blockers   jsonb;
begin
  if p_user_id is null or p_actor_id is null or p_request_received_on is null then
    raise exception 'user, actor and request date are required' using errcode = '22004';
  end if;
  if p_user_id = p_actor_id then
    raise exception 'an admin cannot delete their own account' using errcode = '42501';
  end if;
  if p_reason is null or char_length(btrim(p_reason)) not between 1 and 500 then
    raise exception 'reason must be 1-500 characters' using errcode = '22023';
  end if;
  if p_request_received_on > (now() at time zone 'utc')::date then
    raise exception 'request date is in the future' using errcode = '22023';
  end if;

  -- 1. Lock + check
  select * into v_user from public.users where auth_user_id = p_user_id for update;
  if not found then
    raise exception 'user not found' using errcode = 'P0002';
  end if;
  if v_user.deleted_at is not null then
    return jsonb_build_object('status', 'already_deleted');
  end if;
  v_blockers := public.deletion_blockers(p_user_id);
  if jsonb_array_length(v_blockers) > 0 then
    return jsonb_build_object('status', 'blocked', 'blockers', v_blockers);
  end if;

  -- 2. Old emails (users + auth, case-insensitive; casing drift is a known issue)
  select lower(email) into v_auth_email from auth.users where id = p_user_id;
  select coalesce(array_agg(distinct e), '{}') into v_old
    from unnest(array[lower(v_user.email::text), v_auth_email]) e
   where e is not null and e <> '';

  -- 3. Retention store (S8)
  insert into public.retained_legal_records
    (user_id, original_email, original_auth_email, signature_name, signed_at, agreement_version, retain_until)
  values (
    p_user_id,
    coalesce(lower(v_user.email::text), v_auth_email, v_ph),
    case when v_auth_email is distinct from lower(v_user.email::text) then v_auth_email end,
    v_user.signature_name,
    v_user.signed_at,
    v_user.agreement_version,
    (now() + interval '10 years')::date)
  on conflict (user_id) do nothing;

  -- 4. Hard-delete side effects, BEFORE is_creator flips (else users_inquiries_on_demote
  --    cancels proposals as 'insyter_demoted' instead of 'insyter_deleted').
  perform public.retire_user_inquiries(p_user_id);
  perform public.anonymise_terms_acceptances(p_user_id);
  perform public.anonymise_user_followups(p_user_id);

  -- 5. Every email column (D1). Keep this list in step with the guard test
  --    (supabase/tests/get520_gdpr_user_deletion_test.ts → EMAIL_COLUMNS).
  update public.purchases set buyer_email = v_ph where lower(buyer_email) = any(v_old);
  update public.purchases set creator_email = v_ph where lower(creator_email) = any(v_old);
  update public.insyts set creator_email = v_ph where lower(creator_email) = any(v_old);
  update public.insyt_status set creator_email = v_ph where lower(creator_email) = any(v_old);
  update public.insyt_update_notifications set creator_email = v_ph where lower(creator_email) = any(v_old);
  update public.social_searches set user_email = v_ph where lower(user_email) = any(v_old);
  update public.social_search_reviews set user_email = v_ph where lower(user_email) = any(v_old);
  update public.social_search_budgets set user_email = v_ph where lower(user_email) = any(v_old);
  update public.inquiry_email_invites set email = v_ph where lower(email) = any(v_old);
  update public.share_refs set recipient_email = null                                     -- D4
   where recipient_email is not null
     and (owner_id = p_user_id or lower(recipient_email) = any(v_old));
  delete from public.waitlist where lower(email) = any(v_old);

  -- 6. Hide the creator's insyts (D3). Second condition catches casing-drift rows whose
  --    creator_auth_user_id never got linked.
  update public.insyts
     set is_hidden = true,
         creator_display_name = 'Deleted user'
   where creator_auth_user_id = p_user_id
      or creator_email = v_ph;

  -- 7. Scrub the profile (signature_name lives on in the retention store)
  update public.users set
    display_name       = 'Deleted user',
    username           = 'deleted-' || left(replace(p_user_id::text, '-', ''), 12),
    email              = v_ph,
    bio                = null,
    headline           = null,
    profile_image_url  = null,
    cover_image_url    = null,
    location           = null,
    website            = null,
    credentials        = null,
    organization       = null,
    organization_type  = null,
    sponsor_links      = '[]'::jsonb,                  -- NOT NULL
    experience_years   = null,
    specializations    = null,
    sports             = '{}',                         -- NOT NULL
    content_types      = '{}',                         -- NOT NULL
    last_logged_in_at  = null,
    signature_name     = null,
    signature_ip       = null,
    is_creator         = false,
    deleted_at         = now(),
    deleted_reason     = 'gdpr_request'
  where auth_user_id = p_user_id;

  -- 8. Linked personal rows, recounts, digest
  delete from public.user_social_links where user_id = p_user_id;
  delete from public.user_content_preferences where user_id = p_user_id;
  delete from public.creator_expertise where user_id = p_user_id;
  delete from public.admin_user_crm where user_id = p_user_id;
  delete from public.admin_user_notes where user_id = p_user_id;
  delete from public.crm_derived_attributes where user_id = p_user_id;
  delete from public.social_search_saved_players where auth_user_id = p_user_id;
  delete from public.search_setups where auth_user_id = p_user_id;                       -- GET-553

  -- follows rows stay (aggregate history, S5-AC5); denormalised counts exclude deleted users.
  update public.users u
     set follower_count = (
       select count(*) from public.follows f
         join public.users fu on fu.auth_user_id = f.follower_id and fu.deleted_at is null
        where f.creator_id = u.auth_user_id)
   where u.auth_user_id in (select creator_id from public.follows where follower_id = p_user_id);
  update public.users u
     set following_count = (
       select count(*) from public.follows f
         join public.users cu on cu.auth_user_id = f.creator_id and cu.deleted_at is null
        where f.follower_id = u.auth_user_id)
   where u.auth_user_id in (select follower_id from public.follows where creator_id = p_user_id);

  update public.weekly_digest_state set is_active = false where user_id = p_user_id;

  -- 9. Auth tables (the email/ban/metadata change goes through the Auth Admin API, server-side)
  perform public.revoke_user_sessions(p_user_id);
  delete from auth.identities where user_id = p_user_id and provider <> 'email';
  delete from auth.audit_log_entries where payload ->> 'actor_id' = p_user_id::text;

  -- 10. Audit (insert-only fields never overwritten on a re-run)
  insert into public.user_deletion_audit (user_id, actor_id, request_received_on, reason, db_done_at)
  values (p_user_id, p_actor_id, p_request_received_on, btrim(p_reason), now())
  on conflict (user_id) do update set db_done_at = coalesce(public.user_deletion_audit.db_done_at, now());

  return jsonb_build_object('status', 'deleted');
end;
$function$;

revoke execute on function public.soft_delete_user(uuid, uuid, date, text) from public, anon, authenticated;
grant execute on function public.soft_delete_user(uuid, uuid, date, text) to service_role;

-- 4. The classic prompt rows (OP-11)
delete from public.social_search_area_prompts where key = 'clarify';

-- 5. Drop
drop table if exists public.social_search_clarify_rounds;
drop table if exists public.social_search_extra_costs;
drop table if exists public.social_search_area_questions;
drop table if exists public.social_search_area_channels;
alter table public.social_search_areas drop column if exists follow_up_instructions;
