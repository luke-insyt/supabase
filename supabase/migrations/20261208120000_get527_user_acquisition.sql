-- GET-527: "How did you find GetInsyt?" — the self-reported acquisition source.
--
-- The TRACKED first-touch signal already exists (GET-501: users.signup_source /
-- signup_referrer / signup_share_ref, written by handle_new_user at signup). This
-- table adds the SELF-REPORT the onboarding gate asks for, plus the derived
-- channel class (organic / network / paid / unknown) that reporting groups by.
--
-- One row per account, written ONCE (the question is asked once; a skip is an
-- answer too — acquisition_source = 'skipped' — so a skipper is never re-asked).
--
-- Why a separate table rather than columns on public.users:
--   * acquisition_detail is free text that can hold a THIRD party's name or email
--     ("Who was it? A name or email"). Keeping it out of users means no client
--     select on users can ever reach it, and GDPR deletion can drop the whole row.
--   * users already carries a long privileged-column guard; nothing here needs to
--     be on the profile row.
--
-- Writes go through the RN server with the service role ONLY: the channel class
-- and referred_by_user_id are derived server-side from tracked signals (the
-- invite ref's owner, the GET-501 utm medium), so a client must not be able to
-- write them. Clients get read-own and nothing else.

create table if not exists public.user_acquisition (
  user_id                   uuid primary key references auth.users (id) on delete cascade,
  acquisition_source        text not null
    check (acquisition_source in (
      'friend', 'link', 'linkedin', 'reddit', 'social', 'community', 'search',
      'ai', 'newsletter', 'event', 'press', 'other', 'skipped'
    )),
  acquisition_detail        text
    check (acquisition_detail is null or char_length(acquisition_detail) <= 280),
  acquisition_channel_class text not null
    check (acquisition_channel_class in ('organic', 'network', 'paid', 'unknown')),
  -- The inviter, from a valid share/invite ref (tracked, never typed). A typed
  -- "who" stays an unverified claim in acquisition_detail — no matching.
  referred_by_user_id       uuid references auth.users (id) on delete set null,
  -- 'question' = answered/skipped in the gate; 'invite_note' = arrived on an
  -- invite carrying a personal note, so the question was not asked at all.
  answered_via              text not null default 'question'
    check (answered_via in ('question', 'invite_note')),
  source_answered_at        timestamptz not null default now()
);

comment on table public.user_acquisition is
  'GET-527: self-reported "How did you find GetInsyt?" + derived channel class. One row per account, written once by the RN server (service role). skipped = asked and declined; no row = never asked.';

create index if not exists user_acquisition_answered_at_idx
  on public.user_acquisition (source_answered_at);

alter table public.user_acquisition enable row level security;

revoke all on public.user_acquisition from anon, authenticated;
grant select on public.user_acquisition to authenticated;

drop policy if exists user_acquisition_select_own on public.user_acquisition;
create policy user_acquisition_select_own on public.user_acquisition
  for select to authenticated
  using (user_id = (select auth.uid()));

-- GDPR deletion (GET-520) soft-deletes public.users rather than auth.users, so
-- the cascade above never fires for it. Follow the deleted_at flip instead: drop
-- the person's own answer (its free text may name third parties) and unlink them
-- as anyone's inviter. Kept as a trigger so delete_user_gdpr needs no rewrite.
create or replace function public.user_acquisition_on_user_deleted()
returns trigger
language plpgsql
security definer
set search_path to ''
as $function$
begin
  if new.deleted_at is not null and old.deleted_at is null then
    delete from public.user_acquisition where user_id = new.auth_user_id;
    update public.user_acquisition
       set referred_by_user_id = null
     where referred_by_user_id = new.auth_user_id;
  end if;
  return new;
end;
$function$;

drop trigger if exists user_acquisition_on_user_deleted on public.users;
create trigger user_acquisition_on_user_deleted
  after update of deleted_at on public.users
  for each row execute function public.user_acquisition_on_user_deleted();
