-- GET-501: signup attribution. Where did a new account come from?
--
-- The app sends three keys in the signup metadata (raw_user_meta_data), via
-- signInWithOtp options.data on the RN server's /api/auth/otp:
--   signup_source   'direct' | 'utm:<source>/<medium>/<campaign>' | 'referrer:<host>' | 'share_link'
--   signup_referrer the raw landing URL / referrer (optional)
--   share_ref       the share link ref (?i=) the visitor arrived on (optional)
--
-- This was first applied to production by hand (migration `signup_attribution`,
-- 2026-11-29) and never reached the supabase repo or staging. This file is the
-- repo copy, idempotent so it also applies cleanly on prod. One deliberate change
-- from the hand-applied version: share_refs.signed_up_at is stamped for PLAIN
-- refs only. A NOTED ref's signed_up_at is GET-228's "the invited address signed
-- up" chip (S1-AC12): it needs a verified email match, which the claim paths in
-- the RN server already do. Stamping it on any opener would tell the inviter a
-- named person signed up when a stranger with a forwarded link did.
-- users.signup_share_ref records the ref for EVERY valid ref, so reporting can
-- still count signups per link of either kind.

alter table public.users
  add column if not exists signup_source    text,
  add column if not exists signup_referrer  text,
  add column if not exists signup_share_ref text;

comment on column public.users.signup_source is
  'GET-501: first-touch source sent at signup (direct, utm:…, referrer:…, share_link). unknown = the client sent nothing; null = account predates tracking.';
comment on column public.users.signup_referrer is 'GET-501: raw landing URL / referrer at first touch.';
comment on column public.users.signup_share_ref is 'GET-501: the valid share_refs.ref the account signed up from.';

create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path to ''
as $function$
declare
  meta     jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
  v_source text  := nullif(left(btrim(meta ->> 'signup_source'), 300), '');
  v_ref_in text  := nullif(left(btrim(meta ->> 'share_ref'), 200), '');
  v_ref    text;
begin
  -- Attribution must never break a signup: any failure here only loses the ref.
  if v_ref_in is not null then
    begin
      select sr.ref into v_ref
        from public.share_refs sr
       where sr.ref = v_ref_in
         and sr.revoked_at is null
         and sr.expires_at > now()
         and sr.owner_id <> new.id;

      if v_ref is not null then
        update public.share_refs
           set signed_up_at = now()
         where ref = v_ref
           and kind = 'plain'
           and signed_up_at is null;
      end if;
    exception when others then
      v_ref := null;
    end;
  end if;

  insert into public.users (
    id, auth_user_id, email, username, display_name, profile_image_url,
    signup_source, signup_referrer, signup_share_ref
  )
  values (
    new.id,
    new.id,
    new.email,
    meta ->> 'username',
    meta ->> 'display_name',
    meta ->> 'profile_image_url',
    coalesce(v_source, case when v_ref is not null then 'share_link' else 'unknown' end),
    nullif(left(btrim(meta ->> 'signup_referrer'), 1000), ''),
    v_ref
  );
  return new;
end;
$function$;

-- Write-once for clients: the guard from GET-117 (+ GET-520's deleted_*), plus
-- the three attribution columns. The service role still passes.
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
     or new.signup_source             is distinct from old.signup_source     -- GET-501
     or new.signup_referrer           is distinct from old.signup_referrer   -- GET-501
     or new.signup_share_ref          is distinct from old.signup_share_ref  -- GET-501
  then
    raise exception 'Update to a protected column on public.users is not allowed'
      using errcode = '42501';
  end if;

  return new;
end;
$function$;
