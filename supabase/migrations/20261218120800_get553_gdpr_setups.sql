-- GET-553 (social discovery, sub-ticket A): GDPR deletion covers search setups (feature.md §1.7).
--
-- soft_delete_user() keeps the auth user (GET-520), so the auth.users cascade never fires: a
-- deleted user's setups (names they typed, notes) are deleted explicitly, next to the saved
-- players (setup items cascade). Cost items, quota rows and lane runs hold no email; reviews keep
-- today's handling (email column placeholdered). The body is the GET-520 one
-- (20261204120000, identical to staging's on 2026-12-18) plus that one statement; the signature
-- and grants are unchanged. Re-runnable.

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
