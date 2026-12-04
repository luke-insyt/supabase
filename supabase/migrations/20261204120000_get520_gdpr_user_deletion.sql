-- GET-520 — GDPR user deletion (soft delete + anonymize, keep reporting data).
-- Design: webflow-app-documentation/features/gdpr-user-deletion/feature.md (§3, §4).
--
-- A user is never hard-deleted for an erasure request (auth.admin.deleteUser cascades ~30
-- tables and fails on creator_payouts). Instead soft_delete_user() keeps the auth user id and
-- every financial / aggregate row, scrubs all personal data from the live tables, rewrites every
-- email column to a per-user placeholder, and copies what the law makes us keep into the
-- restricted retention store. The RN server orchestrates the non-SQL steps (Brevo, Auth, Storage,
-- PostHog) around this function and records each step in user_deletion_audit.
--
-- Additive + behavior-neutral for live users: the hard-delete triggers are refactored into
-- callable functions that the triggers still call; the restrictive RLS only bites deleted users.

-- 1. Columns ---------------------------------------------------------------------------------
alter table public.users
  add column if not exists deleted_at timestamptz,
  add column if not exists deleted_reason text;

do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'users_deleted_reason_check') then
    alter table public.users add constraint users_deleted_reason_check
      check (deleted_reason is null or deleted_reason = 'gdpr_request');
  end if;
end $$;

create index if not exists users_deleted_at_idx on public.users (deleted_at) where deleted_at is not null;

-- 2. GET-117 column guard: clients may not set the deletion columns ----------------------------
create or replace function public.guard_users_privileged_cols()
 returns trigger
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
begin
  if coalesce(
       nullif(current_setting('request.jwt.claims', true), '')::json ->> 'role',
       ''
     ) = 'service_role' then
    return new;
  end if;

  if new.is_creator                   is distinct from old.is_creator
     or new.creator_activated_at      is distinct from old.creator_activated_at
     or new.creator_terms_accepted_at is distinct from old.creator_terms_accepted_at
     or new.webflow_creator_id        is distinct from old.webflow_creator_id
     or new.signature_name            is distinct from old.signature_name
     or new.agreement_version         is distinct from old.agreement_version
     or new.signature_ip              is distinct from old.signature_ip
     or new.stripe_customer_id        is distinct from old.stripe_customer_id
     or new.stripe_connect_id         is distinct from old.stripe_connect_id
     or new.stripe_connect_onboarded  is distinct from old.stripe_connect_onboarded
     or new.stripe_subscription_price_id is distinct from old.stripe_subscription_price_id
     or new.deleted_at                is distinct from old.deleted_at        -- GET-520
     or new.deleted_reason            is distinct from old.deleted_reason    -- GET-520
  then
    raise exception 'Update to a protected column on public.users is not allowed'
      using errcode = '42501';
  end if;

  return new;
end;
$function$;

-- 3. Audit + retention store (service role only) ----------------------------------------------
create table if not exists public.user_deletion_audit (
  user_id             uuid primary key,          -- auth user id; no FK so the row outlives anything
  actor_id            uuid not null,             -- the admin (insert-only)
  request_received_on date not null,             -- the emailed request (insert-only)
  reason              text not null check (char_length(reason) between 1 and 500),
  requested_at        timestamptz not null default now(),
  brevo_done_at       timestamptz,
  db_done_at          timestamptz,
  auth_done_at        timestamptz,
  storage_done_at     timestamptz,
  posthog_done_at     timestamptz,
  brevo_error         text,
  auth_error          text,
  storage_error       text,
  posthog_error       text,
  completed_at        timestamptz
);
alter table public.user_deletion_audit enable row level security;
revoke all on public.user_deletion_audit from anon, authenticated;

-- Restricted store (requirements S8): legal/accounting purpose only. Written by
-- soft_delete_user, never read by the app, the admin UI, a view, a sync or a skill.
-- No automatic purge (D1): retain_until feeds a yearly manual review (manual §admin users).
create table if not exists public.retained_legal_records (
  user_id             uuid primary key,
  original_email      text not null,
  original_auth_email text,                      -- only when auth.users.email differed
  signature_name      text,
  signed_at           timestamptz,
  agreement_version   text,
  retain_until        date not null,
  created_at          timestamptz not null default now()
);
alter table public.retained_legal_records enable row level security;
revoke all on public.retained_legal_records from anon, authenticated;

-- 4. Hard-delete side effects as callable functions (triggers keep calling them) --------------
create or replace function public.anonymise_user_followups(p_user uuid)
 returns void
 language plpgsql
 security definer
 set search_path to 'public', 'pg_temp'
as $function$
begin
  -- GET-486 S3 (AC3.9): rules confirmations keep auth_user_id, lose IP/UA.
  if to_regclass('public.insyt_rules_confirmations') is not null then
    update public.insyt_rules_confirmations
       set ip = null,
           user_agent = null,
           anonymised_at = now()
     where auth_user_id = p_user
       and anonymised_at is null;
  end if;

  -- GET-486 S4 (AC4.10): a deleted reporter's reports stay, with the deleted-user marker;
  -- id, email and IP are nulled, the note (the content of the notice) stays.
  if to_regclass('public.insyt_reports') is not null then
    update public.insyt_reports
       set reporter_auth_user_id = null,
           reporter_email = null,
           reporter_ip = null,
           reporter_deleted_at = now()
     where reporter_auth_user_id = p_user
       and reporter_deleted_at is null;
  end if;
end;
$function$;

create or replace function public.auth_user_deleted_anonymise_followup()
 returns trigger
 language plpgsql
 security definer
 set search_path to 'public', 'pg_temp'
as $function$
begin
  perform public.anonymise_user_followups(old.id);
  return old;
end;
$function$;

create or replace function public.retire_user_inquiries(p_user uuid)
 returns void
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_inquiry_id uuid;
begin
  perform public.inquiry_cancel_insyter_proposals(p_user, 'insyter_deleted');
  for v_inquiry_id in
    select id from public.inquiries
     where requester_auth_user_id = p_user
     order by id
  loop
    perform public.inquiry_retire_for_deleted_requester(v_inquiry_id);
  end loop;
end;
$function$;

create or replace function public.users_inquiries_on_delete()
 returns trigger
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
begin
  if old.auth_user_id is null
     or not exists (select 1 from auth.users where id = old.auth_user_id) then
    return old;
  end if;
  perform public.retire_user_inquiries(old.auth_user_id);
  return old;
end;
$function$;

-- 5. Helpers ---------------------------------------------------------------------------------
-- True unless the caller's users row is soft-deleted. A caller with no users row yet (signup)
-- is active. Policies call it as (select public.is_active_user()) so it runs once per statement.
create or replace function public.is_active_user()
 returns boolean
 language sql
 stable
 security definer
 set search_path to 'public'
as $function$
  select not exists (
    select 1 from public.users
     where auth_user_id = auth.uid() and deleted_at is not null)
$function$;

create or replace function public.deletion_blockers(p_user_id uuid)
 returns jsonb
 language sql
 stable
 security definer
 set search_path to 'public'
as $function$
  select coalesce(jsonb_agg(b order by ord), '[]'::jsonb) from (
    select 0 as ord, jsonb_build_object('kind', 'admin') as b
      from public.users
     where auth_user_id = p_user_id
       and ('admin' = any(coalesce(roles, '{}')) or role = 'admin')
    union all
    -- D2: anything still billing (or able to start billing: incomplete) blocks the deletion.
    select 1, jsonb_build_object(
             'kind', 'subscription',
             'id', s.id,
             'role', case when s.subscriber_id = p_user_id then 'subscriber' else 'creator' end,
             'status', s.status,
             'since', coalesce(s.started_at, s.created_at))
      from public.creator_subscriptions s
     where (s.subscriber_id = p_user_id or s.creator_id = p_user_id)
       and s.status in ('active', 'trialing', 'past_due', 'unpaid', 'incomplete')
  ) x
$function$;

-- Kills every way to mint a new access token. Called by soft_delete_user and again by the
-- server after the Auth email change (closes a session created in between).
create or replace function public.revoke_user_sessions(p_user_id uuid)
 returns void
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
begin
  delete from auth.refresh_tokens where user_id = p_user_id::text;
  delete from auth.sessions where user_id = p_user_id;
  delete from auth.one_time_tokens where user_id = p_user_id;
  delete from auth.flow_state where user_id = p_user_id;
end;
$function$;

-- 6. soft_delete_user -------------------------------------------------------------------------
-- One transaction, design §3.5. Service role only; the RN server's requireAdmin is the caller.
-- Returns {status: deleted | already_deleted | blocked, blockers?}.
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
  update public.social_search_clarify_rounds set user_email = v_ph where lower(user_email) = any(v_old);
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

-- Grants: every new function is service-role only, except is_active_user (policies call it).
revoke execute on function public.soft_delete_user(uuid, uuid, date, text) from public, anon, authenticated;
revoke execute on function public.deletion_blockers(uuid) from public, anon, authenticated;
revoke execute on function public.revoke_user_sessions(uuid) from public, anon, authenticated;
revoke execute on function public.retire_user_inquiries(uuid) from public, anon, authenticated;
revoke execute on function public.anonymise_user_followups(uuid) from public, anon, authenticated;
revoke execute on function public.is_active_user() from public, anon;
grant execute on function public.soft_delete_user(uuid, uuid, date, text) to service_role;
grant execute on function public.deletion_blockers(uuid) to service_role;
grant execute on function public.revoke_user_sessions(uuid) to service_role;
grant execute on function public.retire_user_inquiries(uuid) to service_role;
grant execute on function public.anonymise_user_followups(uuid) to service_role;
grant execute on function public.is_active_user() to authenticated, service_role;

-- 7. Read surfaces ----------------------------------------------------------------------------
-- creator_search already drops a deleted user (is_creator = false after the scrub); the explicit
-- filter states the intent and survives any future is_creator change. Same column list.
create or replace view public.creator_search as
 select auth_user_id,
    display_name,
    headline,
    bio,
    profile_image_url,
    experience_years,
    search_vector,
    creator_activated_at,
    created_at,
    coalesce(( select array_agg(t.label order by t.label) as array_agg
           from (creator_expertise ce
             join expertise_tags t on ((t.id = ce.tag_id)))
          where (ce.user_id = u.auth_user_id)), '{}'::text[]) as expertise,
    coalesce(( select array_agg(t.slug order by t.slug) as array_agg
           from (creator_expertise ce
             join expertise_tags t on ((t.id = ce.tag_id)))
          where (ce.user_id = u.auth_user_id)), '{}'::text[]) as expertise_slugs,
    report_count,
    follower_count,
    coalesce(sports, '{}'::text[]) as sports,
    coalesce(content_types, '{}'::text[]) as content_types,
        case
            when hide_location then null::text
            else location
        end as location,
        case
            when hide_website then null::text
            else website
        end as website,
    username
   from users u
  where (is_creator = true and deleted_at is null);

-- Admin CRM view: deleted users stay listed (S1-AC7) with their deletion state appended.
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
       where a.user_id = u.auth_user_id ) as deletion_status               -- GET-520
   from ((((users u
     left join user_content_preferences p on ((p.user_id = u.auth_user_id)))
     left join admin_user_crm c on ((c.user_id = u.auth_user_id)))
     left join crm_derived_attributes d on ((d.user_id = u.auth_user_id)))
     left join lateral ( select n.body,
            n.author_name,
            n.created_at
           from admin_user_notes n
          where (n.user_id = u.auth_user_id)
          order by n.created_at desc, n.id desc
         limit 1) ln on (true));

-- The CRM view stays service-role only (GET-454 decision); re-assert after the replace.
revoke all on public.admin_user_crm_v from anon, authenticated;

-- 8. Restrictive RLS: a deleted user's still-valid token can't touch auth.uid()-keyed rows ----
-- Derived from pg_policies (not a hand list) so every such table is covered; idempotent.
do $$
declare
  r record;
begin
  for r in
    select distinct schemaname, tablename
      from pg_policies
     where (coalesce(qual, '') || coalesce(with_check, '')) ~ 'auth\.uid\(\)'
       and policyname not like '%\_active\_user'
  loop
    if not exists (
      select 1 from pg_policies
       where schemaname = r.schemaname and tablename = r.tablename
         and policyname = r.tablename || '_active_user'
    ) then
      execute format(
        'create policy %I on %I.%I as restrictive for all to authenticated '
        'using ((select public.is_active_user())) with check ((select public.is_active_user()))',
        r.tablename || '_active_user', r.schemaname, r.tablename);
    end if;
  end loop;
end $$;
