-- GET-539 Phase 1 — bundle proposals: an Insyter lists N finished private insyts with a price
-- each; the requester pays once (Stripe Checkout, one line per insyt) and every insyt unlocks.
--
-- Design: webflow-app-documentation/features/inquiries/bundle-feature.md §2, §3.2, §5.1, §5.3, §5.4
-- Plan:   webflow-app-documentation/features/inquiries/bundle-implementation.md "P1.1"
-- Test:   supabase/tests/get539_bundle_proposals_test.ts (PGlite, offline; replays the real
--         migration chain, then this file)
-- Mirror: getinsyts-native/db/schema.sql (local-dev approximation)
--
-- What this adds, in this order (columns before triggers, views and RPCs last):
--   1. inquiry_proposals: kind (outline | bundle), lines_rev, the checkout lock columns,
--      capacity_short_by; outline_html nullable for bundles only. The version trigger counts
--      lines_rev as content (a lines edit bumps `version`) and clears capacity_short_by.
--   2. insyts: inquiry_proposal_kind (kept in step by a BEFORE trigger), bundle_inquiry_id (a
--      private bundle draft), edit_frozen_until. "One insyt per proposal" becomes "one insyt per
--      OUTLINE proposal" (partial unique index), so a bundle can hold N.
--   3. inquiry_proposal_lines: a bundle's lines (server-only), its guard and its sync trigger.
--   4. insyts / insyt_attachments triggers: the bought-insyt freeze, the bundle version bump,
--      and the delivered trigger restricted to outline proposals.
--   5. purchases: the two RN idempotency indexes widened to (session, insyt), bundle_proposal_id,
--      refunded_at; creator_own_sales dedupes on (session, insyt).
--   6. Slots: inquiry_proposal_slots() (a bundle = its line count, an outline = 1) in every
--      capacity count: inquiry_reevaluate, accept_inquiry_proposal, submit_inquiry_proposal,
--      inquiry_close_by_requester and the GET-496 admin views.
--   7. Lifecycle triggers: a bundle that stops being pending releases its insyts; an inquiry
--      that stops taking proposals (completed, archived, unpublished, taken down) releases its
--      unlisted bundle drafts.
--   8. RPCs (service_role only): submit_bundle_proposal, update_bundle_lines (the PATCH's one
--      transaction), bundle_checkout_lock, bundle_checkout_release, bundle_settle.
--   9. The checkout lock on the requester's side (§5.2): decline_inquiry_proposal,
--      cancel_inquiry_proposal (requester actor), the inquiry's unpublish / archive / close
--      (inquiries_bundle_checkout_guard), and inquiry_retire_for_deleted_requester's exemption.
--      The Insyter's side is in inquiry_proposals_before_update (§1).
--
-- §5.2 exemptions — never refused by the lock: admin moderation (the takedown write that sets
-- moderated_at, and cancel_inquiry_proposal with a null actor), account deletion
-- (inquiry_retire_for_deleted_requester, Insyter-gone cancels), the automatic completion in
-- inquiry_reevaluate, and the lock's own RPCs (bundle_checkout_release, bundle_settle).
--
-- Additive and backwards compatible: kind defaults to 'outline', every existing proposal keeps
-- its single-insyt rules (its 23505, its delivered trigger, its accept, its close), and every
-- slot count of an outline proposal is still 1. Nothing here runs until a bundle row exists.
--
-- Lock order everywhere (unchanged from GET-318): the inquiry row, then its proposals, then
-- lines and insyts.
--
-- Error contract for the trigger refusals (P0001, the message is the code the RN server maps):
--   checkout_in_progress      the bundle is locked by an open checkout (B-S4-AC4, §5.2); on the
--                             requester's side, any bundle of the inquiry is
--   bundle_not_editable       lines change only on a pending (submitted) bundle
--   bundle_last_line          a bundle can't drop to 0 lines ("withdraw the proposal instead")
--   bundle_line_insyt         not the Insyter's private bundle draft for this inquiry, or a blank Preview
--   bundle_line_read_time     the insyt has no read time (null or ≤ 0): open and save it again
--   bundle_line_publish       the insyt fails the publish validation (no title — 'Untitled draft'
--                             is save_draft's blank — a title over 150 characters, or no sport)
--   bundle_line_listed       the insyt is already on another pending or paid proposal (B-S2-AC8)
--   bundle_line_public_price  public_price_cents is required iff the inquiry is timed (B-S2-AC4)
--   bundle_line_immutable     a line's insyt / proposal never changes (delete + insert instead)
--   bundle_max_lines          100 lines (Stripe's line-item limit)
--   insyt_frozen              a bought bundle insyt's content is frozen (B-S6-AC7, DD-12)

-- 🚨 EXPLICIT TRANSACTION — our deploy path does NOT wrap a migration file in one.
begin;
set local lock_timeout      = '3s';
set local statement_timeout = '60s';
-- the two purchases index rebuilds

-- ============================================================================
-- 1. inquiry_proposals (feature §2.1)
-- ============================================================================
alter table public.inquiry_proposals
  add column if not exists kind                  text not null default 'outline',
  add column if not exists lines_rev             integer not null default 0,
  add column if not exists checkout_session_id   text,
  add column if not exists checkout_locked_until timestamptz,
  add column if not exists capacity_short_by     integer;
alter table public.inquiry_proposals drop constraint if exists inquiry_proposals_kind_check;
alter table public.inquiry_proposals
  add constraint inquiry_proposals_kind_check check (kind in ('outline', 'bundle'));
alter table public.inquiry_proposals drop constraint if exists inquiry_proposals_capacity_short_by_check;
alter table public.inquiry_proposals
  add constraint inquiry_proposals_capacity_short_by_check
    check (capacity_short_by is null or capacity_short_by > 0);
-- A bundle has no outline (its content is its lines); an outline proposal still must.
alter table public.inquiry_proposals alter column outline_html drop not null;
alter table public.inquiry_proposals drop constraint if exists inquiry_proposals_outline_required;
alter table public.inquiry_proposals
  add constraint inquiry_proposals_outline_required
    check (kind <> 'outline' or outline_html is not null);
comment on column public.inquiry_proposals.kind is
  'GET-539: outline = a priced outline, delivered later (one insyt); bundle = N finished insyts '
  'listed in inquiry_proposal_lines, accepted by paying (bundle_checkout_lock → bundle_settle).';
comment on column public.inquiry_proposals.lines_rev is
  'GET-539: bumped by inquiry_proposal_lines_sync and insyts_bundle_version; counted as content '
  'by inquiry_proposals_before_update, so any change the requester sees bumps `version`.';
comment on column public.inquiry_proposals.checkout_locked_until is
  'GET-539: the bundle''s checkout lock (now() + 45 min at bundle_checkout_lock). While it is in '
  'the future the lines and the listed insyts can''t change and reevaluate won''t cancel it.';
comment on column public.inquiry_proposals.checkout_session_id is
  'GET-539: the Stripe Checkout session holding the lock; a release only clears its own session.';
comment on column public.inquiry_proposals.capacity_short_by is
  'GET-539 (B-S5-AC6): set when a checkout was refused as full (lines − remaining slots); the '
  'Insyter''s banner. Cleared by the next lines edit (and by a successful lock).';
-- The version trigger (latest body: 20261025220000_get318_proposal_attached_insyt.sql:66-82),
-- with lines_rev in the "content changed" comparison. A lines edit also clears the
-- capacity_short_by banner: the Insyter acted on it.
--
-- §5.2 / B-S4-AC4: while a checkout holds a bundle, nobody withdraws or declines it, and what
-- the requester is paying for (message, attachment, price, lines_rev) doesn't change — for
-- every writer, not just the RN server's filtered update. Everything else passes: the lock's
-- own columns (bundle_checkout_lock / _release, the route storing its session id),
-- bundle_settle's `delivered`, the system cancels (admin moderation, account deletion,
-- Insyter gone, reevaluate), owner_seen_at and the FK SET NULLs.
create or replace function public.inquiry_proposals_before_update()
  returns trigger
  language plpgsql
  set search_path = public
as $$
begin
  if old.kind = 'bundle'
     and coalesce(old.checkout_locked_until > now(), false)
     and ((new.status is distinct from old.status and new.status in ('withdrawn', 'declined'))
          or (new.abstract, new.outline_html, new.read_time_min, new.price_cents, new.deliver_by, new.attached_insyt_id, new.lines_rev)
             is distinct from
             (old.abstract, old.outline_html, old.read_time_min, old.price_cents, old.deliver_by, old.attached_insyt_id, old.lines_rev)) then
    raise exception 'checkout_in_progress' using errcode = 'P0001',
      detail = format('proposal %s is locked by a checkout until %s', old.id, old.checkout_locked_until);
  end if;

  if (new.abstract, new.outline_html, new.read_time_min, new.price_cents, new.deliver_by, new.attached_insyt_id, new.lines_rev)
     is distinct from
     (old.abstract, old.outline_html, old.read_time_min, old.price_cents, old.deliver_by, old.attached_insyt_id, old.lines_rev) then
    new.version := old.version + 1;
  else
    new.version := old.version;
  end if;
  if new.lines_rev is distinct from old.lines_rev then
    new.capacity_short_by := null;
  end if;
  new.updated_at := now();
  return new;
end;
$$;
-- ============================================================================
-- 2. insyts (feature §2.1b, §2.3)
-- ============================================================================
alter table public.insyts
  add column if not exists inquiry_proposal_kind text,
  add column if not exists bundle_inquiry_id     uuid references public.inquiries (id) on delete set null,
  add column if not exists edit_frozen_until     timestamptz;
alter table public.insyts drop constraint if exists insyts_inquiry_proposal_kind_check;
alter table public.insyts
  add constraint insyts_inquiry_proposal_kind_check
    check (inquiry_proposal_kind is null or inquiry_proposal_kind in ('outline', 'bundle'));
-- Server-only, like private_until / inquiry_proposal_id (insyts has column-level grants).
revoke select (inquiry_proposal_kind, bundle_inquiry_id, edit_frozen_until),
       insert (inquiry_proposal_kind, bundle_inquiry_id, edit_frozen_until),
       update (inquiry_proposal_kind, bundle_inquiry_id, edit_frozen_until)
  on public.insyts from anon, authenticated;
comment on column public.insyts.inquiry_proposal_kind is
  'GET-539: the kind of the proposal inquiry_proposal_id points to (set by insyts_proposal_kind_sync). '
  'insyts_inquiry_proposal_id_key only constrains outline proposals.';
comment on column public.insyts.bundle_inquiry_id is
  'GET-539: set = a private bundle draft written for this inquiry (B-S1). Cleared when the bundle '
  'is cancelled or the inquiry stops taking proposals (the insyt becomes an ordinary draft).';
comment on column public.insyts.edit_frozen_until is
  'GET-539 (B-S6-AC7, DD-12): title, Preview, body, read time and cover can''t change until then '
  '(insyts_bundle_freeze, for every writer). bundle_settle sets ''infinity'' in Phase 1.';
create index if not exists insyts_bundle_inquiry_idx
  on public.insyts (bundle_inquiry_id)
  where bundle_inquiry_id is not null;
-- BEFORE, so the partial unique index below already sees the kind on the INSERT that sets
-- inquiry_proposal_id (publishPrivate's upsert). Also fires on a direct write of the kind, so
-- no writer can mark an outline insyt 'bundle' to slip past the index.
create or replace function public.insyts_proposal_kind_sync()
  returns trigger
  language plpgsql
  security definer
  set search_path = public
as $$
begin
  if new.inquiry_proposal_id is null then
    new.inquiry_proposal_kind := null;
  else
    new.inquiry_proposal_kind := (select p.kind from public.inquiry_proposals p where p.id = new.inquiry_proposal_id);
  end if;
  return new;
end;
$$;
drop trigger if exists insyts_proposal_kind_sync on public.insyts;
create trigger insyts_proposal_kind_sync
  before insert or update of inquiry_proposal_id, inquiry_proposal_kind on public.insyts
  for each row execute function public.insyts_proposal_kind_sync();
-- Backfill: every existing proposal insyt is an outline delivery. updated_at untouched (the
-- feed sorts on it — the GET-277 defect, same guard as GET-459's backfill).
alter table public.insyts disable trigger touch_insyts_updated_at;
update public.insyts
   set inquiry_proposal_kind = 'outline'
 where inquiry_proposal_id is not null
   and inquiry_proposal_kind is distinct from 'outline';
alter table public.insyts enable trigger touch_insyts_updated_at;
-- One insyt per OUTLINE proposal (was: per proposal, 20261012152621_get318_inquiries.sql:305).
-- publishPrivate / saveDraft still get their 23505 for an outline proposal.
drop index if exists public.insyts_inquiry_proposal_id_key;
create unique index insyts_inquiry_proposal_id_key
  on public.insyts (inquiry_proposal_id)
  where inquiry_proposal_id is not null and inquiry_proposal_kind = 'outline';
do $$
begin
  if exists (select 1 from public.insyts where inquiry_proposal_id is not null and inquiry_proposal_kind is null) then
    raise exception 'GET-539: insyts.inquiry_proposal_kind backfill incomplete';
  end if;
end $$;
-- ============================================================================
-- 3. inquiry_proposal_lines (feature §2.2)
-- ============================================================================
create table if not exists public.inquiry_proposal_lines (
  id                 uuid primary key default gen_random_uuid(),
  proposal_id        uuid not null references public.inquiry_proposals (id) on delete cascade,
  insyt_uuid         uuid references public.insyts (id) on delete set null,
  insyt_slug         text,                       -- insyts.insyt_id, set by the guard at insert
  position           integer not null default 0 check (position >= 0),
  price_cents        integer not null check (price_cents >= 100 and price_cents % 100 = 0),
  public_price_cents integer check (public_price_cents is null or (public_price_cents >= 100 and public_price_cents % 100 = 0)),
  created_at         timestamptz not null default now(),
  constraint inquiry_proposal_lines_one_insyt unique (proposal_id, insyt_uuid)
);
comment on table public.inquiry_proposal_lines is
  'GET-539: the lines of a bundle proposal (one insyt + its price each). History: never deleted '
  'when the proposal ends. Server-only (RLS on, no policies).';
create index if not exists inquiry_proposal_lines_insyt_idx
  on public.inquiry_proposal_lines (insyt_uuid)
  where insyt_uuid is not null;
alter table public.inquiry_proposal_lines enable row level security;
revoke all on public.inquiry_proposal_lines from anon, authenticated;
grant select, insert, update, delete on public.inquiry_proposal_lines to service_role;
-- §3.2 / B-S1-AC2: a listed insyt passes the publish validation submit-create-insyt's `submit`
-- applies (a title of at most 150 characters, a sport), read on the stored row. save_draft
-- stores a blank title as 'Untitled draft' and a blank sport as 'soccer', so that placeholder
-- title counts as blank (as `' '` does for the Preview). The price is the line's, checked by
-- the line rules, not the insyt's. Mirrored by the RN server's bundleProposalErrors.
create or replace function public.bundle_insyt_publishable(p_title text, p_sport text)
  returns boolean
  language sql
  immutable
  set search_path = public
as $$
  select coalesce(btrim(p_title), '') not in ('', 'Untitled draft')
     and char_length(btrim(p_title)) <= 150
     and coalesce(btrim(p_sport), '') <> '';
$$;
-- The guard. Lines change only on a pending, unlocked bundle. Two exemptions:
--   * parent gone: the cascade delete of the inquiry / proposal passes;
--   * insyt deleted: the FK's SET NULL on insyt_uuid passes (B-S1-AC3), whatever the parent.
create or replace function public.inquiry_proposal_lines_guard()
  returns trigger
  language plpgsql
  security definer
  set search_path = public
as $$
declare
  v_pid  uuid := case when tg_op = 'DELETE' then old.proposal_id else new.proposal_id end;
  prop   public.inquiry_proposals%rowtype;
  ins    public.insyts%rowtype;
  v_mode text;
  v_n    integer;
begin
  if tg_op = 'UPDATE'
     and old.insyt_uuid is not null and new.insyt_uuid is null
     and (to_jsonb(new) - 'insyt_uuid') = (to_jsonb(old) - 'insyt_uuid') then
    return new;
  end if;

  select * into prop from public.inquiry_proposals where id = v_pid for update;
  if not found then
    if tg_op = 'DELETE' then
      return old;
    end if;
    raise exception 'bundle_not_editable' using errcode = 'P0001', detail = 'no such proposal';
  end if;
  if prop.kind <> 'bundle' or prop.status <> 'submitted' then
    raise exception 'bundle_not_editable' using errcode = 'P0001',
      detail = format('proposal %s is a %s in status %s', prop.id, prop.kind, prop.status);
  end if;
  if coalesce(prop.checkout_locked_until > now(), false) then
    raise exception 'checkout_in_progress' using errcode = 'P0001';
  end if;

  if tg_op = 'DELETE' then
    if not exists (select 1 from public.inquiry_proposal_lines l
                    where l.proposal_id = old.proposal_id and l.id <> old.id) then
      raise exception 'bundle_last_line' using errcode = 'P0001',
        hint = 'withdraw the proposal instead';
    end if;
    return old;
  end if;

  if tg_op = 'UPDATE'
     and (new.proposal_id is distinct from old.proposal_id or new.insyt_uuid is distinct from old.insyt_uuid) then
    raise exception 'bundle_line_immutable' using errcode = 'P0001';
  end if;

  select q.access_mode into v_mode from public.inquiries q where q.id = prop.inquiry_id;
  if coalesce(v_mode = 'timed', false) <> (new.public_price_cents is not null) then
    raise exception 'bundle_line_public_price' using errcode = 'P0001';
  end if;

  if tg_op = 'INSERT' then
    if new.insyt_uuid is null then
      raise exception 'bundle_line_insyt' using errcode = 'P0001';
    end if;
    -- Row lock: two listings of one insyt serialise here, and the second sees the first's
    -- inquiry_proposal_id (B-S2-AC8).
    select * into ins from public.insyts where id = new.insyt_uuid for update;
    if not found
       or ins.bundle_inquiry_id is distinct from prop.inquiry_id
       or ins.status is distinct from 'draft'
       or public.get486_insyt_owner(ins.id) is distinct from prop.insyter_auth_user_id
       or nullif(btrim(ins.abstract), '') is null then
      raise exception 'bundle_line_insyt' using errcode = 'P0001', detail = new.insyt_uuid::text;
    end if;
    -- The requester judges the read time (DD-6) and the published insyt shows it.
    if coalesce(ins.read_time_min, 0) <= 0 then
      raise exception 'bundle_line_read_time' using errcode = 'P0001', detail = new.insyt_uuid::text;
    end if;
    -- What a normal publish would refuse, a listing refuses too (§3.2).
    if not public.bundle_insyt_publishable(ins.title, ins.sport) then
      raise exception 'bundle_line_publish' using errcode = 'P0001', detail = new.insyt_uuid::text;
    end if;
    if ins.inquiry_proposal_id is not null and ins.inquiry_proposal_id <> new.proposal_id then
      raise exception 'bundle_line_listed' using errcode = 'P0001', detail = new.insyt_uuid::text;
    end if;
    select count(*) into v_n from public.inquiry_proposal_lines where proposal_id = new.proposal_id;
    if v_n >= 100 then
      raise exception 'bundle_max_lines' using errcode = 'P0001';
    end if;
    -- The slug, by publishPrivate's rule (insyt_id = id::text); purchases and the Stripe
    -- metadata key on it.
    new.insyt_slug := coalesce(nullif(ins.insyt_id::text, ''), ins.id::text);
  end if;
  return new;
end;
$$;
drop trigger if exists inquiry_proposal_lines_guard on public.inquiry_proposal_lines;
create trigger inquiry_proposal_lines_guard
  before insert or update or delete on public.inquiry_proposal_lines
  for each row execute function public.inquiry_proposal_lines_guard();
-- The sync: list / unlist the insyt (and give it its slug), then recompute the parent's
-- price (= the sum of the lines) and bump lines_rev (→ version, via the version trigger).
-- Inside update_bundle_lines (getinsyt.bundle_lines_batch = the proposal id, transaction-local)
-- the parent write is skipped: the RPC writes price + lines_rev once, so a whole replacement
-- is ONE version bump.
create or replace function public.inquiry_proposal_lines_sync()
  returns trigger
  language plpgsql
  security definer
  set search_path = public
as $$
declare
  v_pid uuid := case when tg_op = 'DELETE' then old.proposal_id else new.proposal_id end;
begin
  if tg_op = 'UPDATE'
     and old.insyt_uuid is not null and new.insyt_uuid is null
     and (to_jsonb(new) - 'insyt_uuid') = (to_jsonb(old) - 'insyt_uuid') then
    return null;   -- the insyt was deleted: nothing the requester judges changed
  end if;

  if tg_op = 'INSERT' then
    update public.insyts
       set inquiry_proposal_id = new.proposal_id,
           insyt_id = coalesce(nullif(insyt_id, ''), new.insyt_slug)
     where id = new.insyt_uuid;
  elsif tg_op = 'DELETE' and old.insyt_uuid is not null then
    update public.insyts
       set inquiry_proposal_id = null
     where id = old.insyt_uuid
       and inquiry_proposal_id = old.proposal_id;
  end if;

  if current_setting('getinsyt.bundle_lines_batch', true) = v_pid::text then
    return null;
  end if;

  -- 0 rows when the parent is gone (cascade).
  update public.inquiry_proposals p
     set price_cents = coalesce((select sum(l.price_cents)::integer from public.inquiry_proposal_lines l
                                  where l.proposal_id = v_pid), p.price_cents),
         lines_rev = p.lines_rev + 1
   where p.id = v_pid;
  return null;
end;
$$;
drop trigger if exists inquiry_proposal_lines_sync on public.inquiry_proposal_lines;
create trigger inquiry_proposal_lines_sync
  after insert or update or delete on public.inquiry_proposal_lines
  for each row execute function public.inquiry_proposal_lines_sync();
-- ============================================================================
-- 4. Insyt triggers (feature §2.3)
-- ============================================================================

-- 4a. The freeze (B-S6-AC7, DD-12). Fires for the service role too: no writer edits a bought
--     bundle insyt's content while it is frozen. Phase 2 adds "or a claim is open".
create or replace function public.insyts_bundle_freeze()
  returns trigger
  language plpgsql
  set search_path = public
as $$
begin
  if coalesce(old.edit_frozen_until > now(), false)
     and (new.title, new.abstract, new.body_html, new.read_time_min, new.thumbnail_url)
         is distinct from
         (old.title, old.abstract, old.body_html, old.read_time_min, old.thumbnail_url) then
    raise exception 'insyt_frozen' using errcode = 'P0001',
      detail = format('insyt %s is frozen until %s', old.id, old.edit_frozen_until);
  end if;
  return new;
end;
$$;
drop trigger if exists insyts_bundle_freeze on public.insyts;
create trigger insyts_bundle_freeze
  before update of title, abstract, body_html, read_time_min, thumbnail_url on public.insyts
  for each row
  when (old.edit_frozen_until is not null)
  execute function public.insyts_bundle_freeze();
-- 4b. The same freeze on attachments (images, PDFs, video). Parent-gone exemption: deleting
--     the insyt cascades its attachments, and the parent is no longer visible then.
create or replace function public.insyt_attachments_bundle_freeze()
  returns trigger
  language plpgsql
  security definer
  set search_path = public
as $$
begin
  if exists (
    select 1 from public.insyts i
     where i.id in (case when tg_op = 'INSERT' then null else old.insyt_id end,
                    case when tg_op = 'DELETE' then null else new.insyt_id end)
       and coalesce(i.edit_frozen_until > now(), false)
  ) then
    raise exception 'insyt_frozen' using errcode = 'P0001';
  end if;
  return case when tg_op = 'DELETE' then old else new end;
end;
$$;
drop trigger if exists insyt_attachments_bundle_freeze on public.insyt_attachments;
create trigger insyt_attachments_bundle_freeze
  before insert or update or delete on public.insyt_attachments
  for each row execute function public.insyt_attachments_bundle_freeze();
-- 4c. A listed insyt's title / Preview / read time is what the requester judges (DD-6): a
--     change bumps its pending bundle's lines_rev (→ version). A body edit doesn't (the
--     requester never sees it). While the bundle is locked by a checkout, every content edit
--     of a listed insyt is refused, body included (B-S4-AC4, DD-7).
create or replace function public.insyts_bundle_version()
  returns trigger
  language plpgsql
  security definer
  set search_path = public
as $$
declare
  prop public.inquiry_proposals%rowtype;
begin
  if (new.title, new.abstract, new.read_time_min, new.body_html)
     is not distinct from (old.title, old.abstract, old.read_time_min, old.body_html) then
    return null;
  end if;
  select * into prop from public.inquiry_proposals
   where id = new.inquiry_proposal_id and kind = 'bundle'
   for update;
  if not found or prop.status <> 'submitted' then
    return null;
  end if;
  if coalesce(prop.checkout_locked_until > now(), false) then
    raise exception 'checkout_in_progress' using errcode = 'P0001';
  end if;
  if (new.title, new.abstract, new.read_time_min) is distinct from (old.title, old.abstract, old.read_time_min) then
    update public.inquiry_proposals set lines_rev = lines_rev + 1 where id = prop.id;
  end if;
  return null;
end;
$$;
drop trigger if exists insyts_bundle_version on public.insyts;
create trigger insyts_bundle_version
  after update of title, abstract, read_time_min, body_html on public.insyts
  for each row
  when (new.inquiry_proposal_id is not null and new.inquiry_proposal_kind = 'bundle')
  execute function public.insyts_bundle_version();
-- 4d. The delivery handover (latest body: 20261016090000_get328_private_reads.sql:95-134),
--     outline proposals only: a bundle is delivered by bundle_settle, never by an insyt going
--     live (and a bundle is never `accepted` / `delivering` anyway).
create or replace function public.insyts_mark_proposal_delivered()
  returns trigger
  language plpgsql
  security definer
  set search_path = public
as $$
declare
  v_inquiry_id uuid;
begin
  if new.inquiry_proposal_id is null or new.status not in ('live', 'published') then
    return new;
  end if;
  if tg_op = 'UPDATE'
     and old.inquiry_proposal_id is not distinct from new.inquiry_proposal_id
     and old.status in ('live', 'published') then
    return new;
  end if;

  update public.inquiry_proposals
     set status           = 'delivered',
         insyt_id         = new.id,
         error            = null,
         delivering_since = null
   where id = new.inquiry_proposal_id
     and status in ('delivering', 'accepted')
     and kind = 'outline'
  returning inquiry_id into v_inquiry_id;

  if v_inquiry_id is not null then
    perform public.inquiry_reevaluate(v_inquiry_id);
  end if;
  return new;
end;
$$;
-- ============================================================================
-- 5. purchases (feature §2.4)
-- ============================================================================
alter table public.purchases
  add column if not exists bundle_proposal_id uuid,          -- no FK: purchase rows outlive proposals
  add column if not exists refunded_at        timestamptz;
-- Phase 1 adds it, Phase 2 writes it

comment on column public.purchases.bundle_proposal_id is
  'GET-539: the bundle proposal this row was bought through (one row per line, same session).';
comment on column public.purchases.refunded_at is
  'GET-539 Phase 2: when this line was refunded (claim). Null = not refunded.';
create index if not exists purchases_bundle_proposal_idx
  on public.purchases (bundle_proposal_id)
  where bundle_proposal_id is not null;
-- The two RN idempotency indexes, widened from (session) to (session, insyt) with the same
-- predicates: a bundle session writes N rows, a single-insyt session still exactly one.
-- Widening can't fail on existing rows (fewer collisions than before).
drop index if exists public.purchases_rn_session_uidx;
create unique index purchases_rn_session_uidx
  on public.purchases (stripe_session_id, insyt_id)
  where stripe_blob is null and stripe_session_id <> '';
comment on index public.purchases_rn_session_uidx is
  'GET-459, widened by GET-539: one RN-webhook purchase row (stripe_blob null) per (Stripe '
  'checkout session, insyt); n8n''s twin row carries stripe_blob and is outside the index.';
drop index if exists public.purchases_rn_session_once;
create unique index purchases_rn_session_once
  on public.purchases (stripe_session_id, insyt_id)
  where writer = 'rn_webhook';
-- creator_own_sales (latest body: 20261017120000_get332_sales_anonymity.sql:148-168), one row
-- per (checkout, insyt) instead of per checkout: a bundle session is N sales. Both writers'
-- twin rows of a single-insyt checkout still collapse to one (same session, same insyt).
create or replace function public.creator_own_sales()
  returns table (
    id bigint, insyt_id text, buyer_email text, is_anonymous boolean,
    purchased_at timestamptz, amount_paid bigint
  )
  language sql
  stable
  security definer
  set search_path = public
as $$
  select distinct on (s.k)
         s.id, s.insyt_id, s.buyer_email,
         bool_or(s.is_anonymous) over (partition by s.k),
         s.purchased_at, s.amount_paid
    from (
      select p.*,
             coalesce(nullif(p.stripe_session_id, '') || ':' || coalesce(p.insyt_id, ''),
                      'row:' || p.id::text) as k
        from public.purchases p
       where p.creator_email = auth.jwt() ->> 'email'
    ) s
   order by s.k, s.id;
$$;
revoke execute on function public.creator_own_sales() from public, anon, authenticated;
-- ============================================================================
-- 6. Slots (feature §2.5): one helper in every capacity count
-- ============================================================================
create or replace function public.inquiry_proposal_slots(p public.inquiry_proposals)
  returns integer
  language sql
  stable
  set search_path = public
as $$
  select case
           when p.kind = 'bundle'
             then (select count(*)::integer from public.inquiry_proposal_lines l where l.proposal_id = p.id)
           else 1
         end;
$$;
comment on function public.inquiry_proposal_slots(public.inquiry_proposals) is
  'GET-539: the "Insyts wanted" slots a proposal takes: a bundle = its line count, an outline '
  'proposal = 1. Every filled/delivered count sums it.';
-- 6a. inquiry_reevaluate (latest body: 20261012152621_get318_inquiries.sql:404-461; GET-370
--     changed no capacity logic). Counts slots, and the "full" cancel skips a bundle locked by
--     an open checkout: its expiry (bundle_checkout_release) re-runs this and cancels it then.
create or replace function public.inquiry_reevaluate(p_inquiry_id uuid)
  returns text
  language plpgsql
  security definer
  set search_path = public
as $$
declare
  v_status    text;
  v_wanted    integer;
  v_moderated boolean;
  v_delivered integer;
  v_filled    integer;
  v_next      text;
begin
  select status, insyts_wanted, moderated_at is not null
    into v_status, v_wanted, v_moderated
    from public.inquiries
   where id = p_inquiry_id
   for update;
  if not found then
    return null;
  end if;

  select coalesce(sum(public.inquiry_proposal_slots(p)) filter (where p.status = 'delivered'), 0),
         coalesce(sum(public.inquiry_proposal_slots(p)) filter (where p.status in ('accepted', 'delivering', 'delivered')), 0)
    into v_delivered, v_filled
    from public.inquiry_proposals p
   where p.inquiry_id = p_inquiry_id;

  if v_status = 'archived' then
    update public.inquiry_proposals
       set status = 'cancelled', cancel_reason = 'inquiry_archived'
     where inquiry_id = p_inquiry_id and status = 'submitted';
    return v_status;
  end if;

  if v_delivered >= v_wanted then
    if v_status <> 'completed' and not v_moderated then
      update public.inquiries set status = 'completed' where id = p_inquiry_id;
      v_status := 'completed';
    end if;
    update public.inquiry_proposals
       set status = 'cancelled', cancel_reason = 'inquiry_completed'
     where inquiry_id = p_inquiry_id and status = 'submitted'
       and not (kind = 'bundle' and coalesce(checkout_locked_until > now(), false));
    return v_status;
  end if;

  if v_status in ('open', 'in_progress') then
    v_next := case when v_filled > 0 then 'in_progress' else 'open' end;
    if v_next <> v_status then
      update public.inquiries set status = v_next where id = p_inquiry_id;
      v_status := v_next;
    end if;
  end if;

  return v_status;
end;
$$;
-- 6b. accept_inquiry_proposal (latest body: 20261012152621_get318_inquiries.sql:472-538).
--     Counts slots, and refuses a bundle: accepting a bundle IS the checkout
--     (bundle_checkout_lock → bundle_settle).
create or replace function public.accept_inquiry_proposal(
  p_proposal_id  uuid,
  p_requester    uuid,
  p_seen_version integer
)
  returns jsonb
  language plpgsql
  security definer
  set search_path = public
as $$
declare
  v_inquiry_id uuid;
  inq          public.inquiries%rowtype;
  prop         public.inquiry_proposals%rowtype;
  v_filled     integer;
begin
  select inquiry_id into v_inquiry_id from public.inquiry_proposals where id = p_proposal_id;
  if v_inquiry_id is null then
    return jsonb_build_object('result', 'not_found');
  end if;

  select * into inq from public.inquiries where id = v_inquiry_id for update;
  if not found or p_requester is null or inq.requester_auth_user_id is distinct from p_requester then
    return jsonb_build_object('result', 'not_found');
  end if;

  select * into prop from public.inquiry_proposals where id = p_proposal_id for update;

  -- GET-539: a bundle is accepted by paying for it.
  if prop.kind = 'bundle' then
    return jsonb_build_object('result', 'not_acceptable', 'reason', 'bundle_accept_is_checkout', 'proposal', to_jsonb(prop));
  end if;

  -- Idempotent double-tap: already accepted at exactly the version the
  -- requester saw → the same answer as the first tap.
  if prop.status = 'accepted' and prop.version = p_seen_version then
    return jsonb_build_object('result', 'ok', 'proposal', to_jsonb(prop));
  end if;

  -- The Insyter edited it after the requester loaded it (S5-AC7).
  if prop.version is distinct from p_seen_version then
    return jsonb_build_object('result', 'stale', 'proposal', to_jsonb(prop));
  end if;

  if prop.status <> 'submitted' then
    return jsonb_build_object('result', 'not_acceptable', 'reason', 'status', 'proposal', to_jsonb(prop));
  end if;

  -- E2: not archived, not moderated, filled < N. (Expired / requester-
  -- unpublished inquiries can still accept.)
  if inq.status = 'archived' then
    return jsonb_build_object('result', 'not_acceptable', 'reason', 'archived', 'proposal', to_jsonb(prop));
  end if;
  if inq.moderated_at is not null then
    return jsonb_build_object('result', 'not_acceptable', 'reason', 'moderated', 'proposal', to_jsonb(prop));
  end if;
  select coalesce(sum(public.inquiry_proposal_slots(p)), 0) into v_filled
    from public.inquiry_proposals p
   where p.inquiry_id = inq.id and p.status in ('accepted', 'delivering', 'delivered');
  if v_filled >= inq.insyts_wanted then
    return jsonb_build_object('result', 'not_acceptable', 'reason', 'full', 'proposal', to_jsonb(prop));
  end if;

  update public.inquiry_proposals
     set status = 'accepted', decided_at = now()
   where id = p_proposal_id
  returning * into prop;

  perform public.inquiry_reevaluate(inq.id);
  return jsonb_build_object('result', 'ok', 'proposal', to_jsonb(prop));
end;
$$;
-- 6c. submit_inquiry_proposal (latest body: 20261125122000_get470_legal_registry.sql §11),
--     same signature; only the filled count changes to slots. The per-Insyter cap stays a
--     proposal count (a bundle is ONE proposal, DD-4).
create or replace function public.submit_inquiry_proposal(
  p_inquiry_id        uuid,
  p_insyter           uuid,
  p_abstract          text,
  p_outline_html      text,
  p_read_time_min     integer,
  p_price_cents       integer,
  p_deliver_by        date,
  p_daily_cap         integer,
  p_attached_insyt_id uuid default null,
  p_ip                text default null,
  p_user_agent        text default null,
  p_agreement_version text default null
)
  returns jsonb
  language plpgsql
  security definer
  set search_path = public
as $$
declare
  inq       public.inquiries%rowtype;
  prop      public.inquiry_proposals%rowtype;
  v_filled  integer;
  v_mine    integer;
  v_recent  integer;
  v_agree   text;
begin
  if p_insyter is null then
    return jsonb_build_object('result', 'not_found');
  end if;

  -- Still an Insyter, right now (S8-AC3) — locked FOR SHARE so a concurrent
  -- demotion queues behind this submit (or this submit behind it).
  perform 1 from public.users where auth_user_id = p_insyter and is_creator for share;
  if not found then
    return jsonb_build_object('result', 'not_insyter');
  end if;

  -- GET-470 (AC2.3, D-8): the proposal is made under the agreement the form displayed.
  select av.version::text into v_agree
    from public.agreement_versions av
   where av.document_type = 'insyter_agreement'
     and av.is_current;
  if p_agreement_version is not null and p_agreement_version is distinct from v_agree then
    raise exception 'terms_changed'
      using errcode = 'P0001',
            detail = format('insyter_agreement %s is not the current version (%s)', p_agreement_version, v_agree);
  end if;

  select * into inq from public.inquiries where id = p_inquiry_id for update;
  if not found then
    return jsonb_build_object('result', 'not_found');
  end if;
  if inq.requester_auth_user_id = p_insyter then
    return jsonb_build_object('result', 'own');
  end if;

  -- Audience: a targeted inquiry is invisible to non-targets (S3-AC2).
  if inq.audience = 'specific' and not exists (
    select 1 from public.inquiry_targets
     where inquiry_id = inq.id and creator_auth_user_id = p_insyter
  ) then
    return jsonb_build_object('result', 'not_found');
  end if;

  -- E1 — open / in progress, not expired, filled < N (S8-AC1/2). GET-539: slots.
  select coalesce(sum(public.inquiry_proposal_slots(p)), 0) into v_filled
    from public.inquiry_proposals p
   where p.inquiry_id = inq.id and p.status in ('accepted', 'delivering', 'delivered');
  if inq.status not in ('open', 'in_progress')
     or (inq.open_until is not null and inq.open_until <= now())
     or v_filled >= inq.insyts_wanted then
    return jsonb_build_object('result', 'not_open');
  end if;

  -- R2-S9 — up to N ACTIVE proposals per Insyter (unlimited N → 100, the
  -- range ceiling). Withdrawn / declined / cancelled ones free their slot.
  -- Counted under the inquiry-row lock taken above, so it's race-safe.
  select count(*) into v_mine
    from public.inquiry_proposals
   where inquiry_id = inq.id
     and insyter_auth_user_id = p_insyter
     and status in ('submitted', 'accepted', 'delivering', 'delivered');
  if v_mine >= coalesce(inq.insyts_wanted, 100) then
    return jsonb_build_object('result', 'insyter_cap');
  end if;

  -- S4-AC6 — the cap, counted under a per-Insyter lock so parallel submits
  -- queue instead of all reading the same count.
  perform pg_advisory_xact_lock(hashtext('inquiry_proposals:' || p_insyter::text));
  select count(*) into v_recent
    from public.inquiry_proposals
   where insyter_auth_user_id = p_insyter
     and created_at > now() - interval '24 hours';
  if v_recent >= p_daily_cap then
    return jsonb_build_object('result', 'cap');
  end if;

  insert into public.inquiry_proposals (
    inquiry_id, insyter_auth_user_id, abstract, outline_html,
    read_time_min, price_cents, deliver_by, terms_accepted_at, attached_insyt_id,
    agreement_version
  ) values (
    inq.id, p_insyter, p_abstract, p_outline_html,
    p_read_time_min, p_price_cents, p_deliver_by, now(), p_attached_insyt_id,
    v_agree
  )
  returning * into prop;

  -- GET-470 (AC5.2): the proposal ledger row. Skipped only while no Insyter Agreement is
  -- current (null-current rule); p_require_current = false because it was checked above
  -- under the same transaction.
  if v_agree is not null then
    perform public.record_terms_acceptance(
      p_insyter, null, 'insyter_agreement', v_agree, 'proposal', prop.id::text,
      prop.terms_accepted_at, p_ip, p_user_agent, false);
  end if;

  return jsonb_build_object('result', 'ok', 'proposal', to_jsonb(prop));
end;
$$;
-- 6d. inquiry_close_by_requester (latest body: 20261128200000_get467_complete_without_deliveries.sql).
--     Counts delivered slots, and never cancels a delivered bundle as "unbought": a bundle is
--     only delivered once it is paid.
create or replace function public.inquiry_close_by_requester(p_inquiry_id uuid, p_requester uuid)
  returns jsonb
  language plpgsql
  security definer
  set search_path = public
as $$
declare
  v_inq        public.inquiries%rowtype;
  v_delivered  integer;
  v_open       jsonb;
  v_unbought   jsonb;
  v_bought     integer;
begin
  -- 1. Owner check under the inquiry lock.
  select * into v_inq from public.inquiries where id = p_inquiry_id for update;
  if not found or v_inq.requester_auth_user_id is distinct from p_requester then
    return jsonb_build_object('result', 'not_found');
  end if;

  -- 2. Already completed (by hand or automatically): nothing changes.
  if v_inq.status = 'completed' then
    return jsonb_build_object('result', 'already');
  end if;

  -- 3. Refusals.
  if v_inq.status not in ('open', 'in_progress', 'unpublished') or v_inq.moderated_at is not null then
    return jsonb_build_object('result', 'refused', 'reason', 'status');
  end if;

  select coalesce(sum(public.inquiry_proposal_slots(p)) filter (where p.status = 'delivered'), 0)
    into v_delivered
    from public.inquiry_proposals p
   where p.inquiry_id = p_inquiry_id;

  if exists (select 1 from public.inquiry_proposals
              where inquiry_id = p_inquiry_id and status = 'delivering') then
    return jsonb_build_object('result', 'delivering');
  end if;

  -- 4. The close.
  update public.inquiries
     set status = 'completed', closed_by_requester_at = now()
   where id = p_inquiry_id;

  with c as (
    update public.inquiry_proposals p
       set status = 'cancelled', cancel_reason = 'inquiry_closed'
      from public.inquiry_proposals o
     where p.id = o.id
       and p.inquiry_id = p_inquiry_id
       and p.status in ('submitted', 'accepted')
    returning p.id, p.insyter_auth_user_id, o.status as was, p.insyt_id
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'proposal_id', c.id, 'insyter_auth_user_id', c.insyter_auth_user_id,
           'was', c.was, 'insyt_id', c.insyt_id)), '[]'::jsonb)
    into v_open
    from c;

  with c as (
    update public.inquiry_proposals p
       set status = 'cancelled', cancel_reason = 'inquiry_closed_delivered'
     where p.inquiry_id = p_inquiry_id
       and p.status = 'delivered'
       and p.kind = 'outline'
       and not public.inquiry_delivery_bought(p.insyt_id, p_requester)
    returning p.id, p.insyter_auth_user_id, p.insyt_id
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'proposal_id', c.id, 'insyter_auth_user_id', c.insyter_auth_user_id,
           'was', 'delivered', 'insyt_id', c.insyt_id)), '[]'::jsonb)
    into v_unbought
    from c;

  -- An outline delivery is 1 slot, so this stays "delivered slots − unbought deliveries".
  v_bought := v_delivered - jsonb_array_length(v_unbought);

  -- 5. Race re-check: a delivery claimed meanwhile undoes the whole close.
  if exists (select 1 from public.inquiry_proposals
              where inquiry_id = p_inquiry_id and status = 'delivering') then
    raise exception 'GET-467: a delivery is being published on inquiry %', p_inquiry_id
      using errcode = 'P0467';
  end if;

  -- 6. What changed, so the server's releases and emails use exactly these rows.
  return jsonb_build_object(
    'result',    'ok',
    'delivered', v_delivered,
    'bought',    v_bought,
    'cancelled', v_open || v_unbought,
    'wanted',    v_inq.insyts_wanted);
end;
$$;
comment on function public.inquiry_close_by_requester(uuid, uuid) is
  'GET-467: the requester marks the inquiry as complete, with or without deliveries (D1, '
  '2026-11-28). One transaction: status completed + '
  'closed_by_requester_at; submitted/accepted → cancelled (inquiry_closed); delivered and not '
  'bought → cancelled (inquiry_closed_delivered; outline proposals only — GET-539: a delivered '
  'bundle is paid). Delivered counts slots. Raises P0467 when a delivery was claimed '
  'meanwhile. service_role only.';
-- 6e. The GET-496 admin views (20261130120000_get496_admin_inquiry_stats.sql), verbatim except
--     the "slots taken" count of is_awaiting, which sums slots. Dropped and recreated together
--     (admin_inquiry_stats_v reads the signals view); the REVOKE/GRANT is re-applied below —
--     load-bearing, Supabase's default privileges grant every new object to the API roles.
drop view if exists public.admin_inquiry_stats_v;
drop view if exists public.admin_inquiry_proposal_signals_v;
-- One row per proposal, carrying every signal and funnel flag.
create view public.admin_inquiry_proposal_signals_v with (security_invoker = true) as
select
  b.*,
  (b.is_awaiting and b.owner_seen_at is null)                                    as is_unseen,
  -- requirements §3 "Ever accepted", literally
  (b.status in ('accepted', 'delivering', 'delivered')
     or b.is_delivered_then_closed or b.is_accepted_then_cancelled)               as is_ever_accepted
from (
  select
    p.id, p.inquiry_id,
    i.created_at as inquiry_created_at, i.status as inquiry_status,
    p.insyter_auth_user_id, p.price_cents, p.abstract, p.insyt_id,
    p.status, p.cancel_reason, p.created_at, p.decided_at, p.delivering_since, p.owner_seen_at,
    -- Awaiting requester: submitted > 3 days AND the requester can still accept it — the same
    -- rule as canAcceptProposal/hasFreeSlot (inquiries-rules.ts): not archived, not taken down,
    -- and a free slot. insyts_wanted NULL = unlimited (GET-370). "Slots taken" is status-only
    -- (FILLED_STATUSES), counted per inquiry with a correlated subquery so the
    -- (inquiry_id, status) index serves it and an inquiry_id filter on this view pushes down.
    -- GET-539: slots, not proposals (a paid bundle takes one slot per line).
    ( p.status = 'submitted'
      and p.created_at < now() - interval '3 days'
      and i.status <> 'archived'
      and i.moderated_at is null
      and ( i.insyts_wanted is null
            or (select coalesce(sum(public.inquiry_proposal_slots(t)), 0) from public.inquiry_proposals t
                 where t.inquiry_id = p.inquiry_id
                   and t.status in ('accepted', 'delivering', 'delivered')) < i.insyts_wanted ) ) as is_awaiting,
    -- Delivery late: accepted (not yet delivering) more than 7 days after the accept.
    ( p.status = 'accepted' and p.decided_at < now() - interval '7 days' )          as is_late,
    -- Stuck delivering: a publish running for more than 24 hours.
    ( p.status = 'delivering' and p.delivering_since < now() - interval '24 hours' ) as is_stuck,
    -- Funnel parts (S3-AC1). closed_delivered = carriesDelivery's cancelled branch.
    ( p.status = 'cancelled' and p.cancel_reason = 'inquiry_closed_delivered' )      as is_delivered_then_closed,
    -- decided_at is written only on accept/decline, and a declined proposal is never cancelled.
    ( p.status = 'cancelled' and p.decided_at is not null
      and p.cancel_reason is distinct from 'inquiry_closed_delivered' )              as is_accepted_then_cancelled
  from public.inquiry_proposals p
  join public.inquiries i on i.id = p.inquiry_id
) b;
-- One row per inquiry: the /admin/stats/inquiries table's source.
create view public.admin_inquiry_stats_v with (security_invoker = true) as
select
  i.id, i.created_at, i.updated_at, i.published_at, i.status, i.title, i.sport, i.content_type,
  i.is_anonymous, i.insyts_wanted, i.insyts_wanted_min, i.open_until, i.moderated_at,
  i.closed_by_requester_at, i.requester_auth_user_id,
  -- displayState's expiry: open or in_progress past open_until; NULL open_until never expires.
  (i.status in ('open', 'in_progress') and i.open_until is not null and i.open_until < now()) as is_expired,
  (i.moderated_at is not null)                                                    as is_taken_down,
  -- The requester FK targets auth.users; public.users is joined on its unique auth_user_id.
  -- users.email is NOT NULL, so requester_email IS NULL ⇔ no users row ("Deleted account").
  u.display_name                                                                  as requester_name,
  u.email                                                                         as requester_email,
  coalesce(a.proposals_total, 0)::int                                             as proposals_total,
  coalesce(a.proposals_submitted, 0)::int                                         as proposals_submitted,
  coalesce(a.proposals_ever_accepted, 0)::int                                     as proposals_ever_accepted,
  coalesce(a.proposals_declined, 0)::int                                          as proposals_declined,
  a.oldest_waiting_days,
  coalesce(a.has_awaiting, false)                                                 as has_awaiting,
  coalesce(a.has_late, false)                                                     as has_late,
  coalesce(a.has_stuck, false)                                                    as has_stuck,
  (i.status = 'draft' and i.updated_at < now() - interval '7 days')               as is_stale_draft
from public.inquiries i
left join public.users u on u.auth_user_id = i.requester_auth_user_id
left join lateral (
  select
    count(*)                                                         as proposals_total,
    count(*) filter (where s.status = 'submitted')                   as proposals_submitted,
    count(*) filter (where s.is_ever_accepted)                       as proposals_ever_accepted,
    count(*) filter (where s.status = 'declined')                    as proposals_declined,
    floor(extract(epoch from now() - min(s.created_at) filter (where s.is_awaiting)) / 86400)::int
                                                                     as oldest_waiting_days,
    bool_or(s.is_awaiting)                                           as has_awaiting,
    bool_or(s.is_late)                                               as has_late,
    bool_or(s.is_stuck)                                              as has_stuck
  from public.admin_inquiry_proposal_signals_v s
  where s.inquiry_id = i.id
) a on true;
revoke all on public.admin_inquiry_proposal_signals_v, public.admin_inquiry_stats_v from anon, authenticated;
grant select on public.admin_inquiry_proposal_signals_v, public.admin_inquiry_stats_v to service_role;
-- ============================================================================
-- 7. Lifecycle (feature §2.6 + the plan's "unlisted drafts" detail)
-- ============================================================================

-- 7a. A bundle leaves `submitted` for anything but `delivered` → its listed insyts are
--     released, on every path (RPCs, reevaluate's plain updates, close-by-requester,
--     insyter-gone, moderation, a server withdraw):
--       withdrawn / declined → unlisted, still a private bundle draft for this inquiry, listable
--                              again (B-S4-AC5) — unless the inquiry has stopped taking
--                              proposals (completed, archived, unpublished, taken down), in
--                              which case they're released like a cancel (else they'd be
--                              stranded: the inquiry's own release (7b) already ran);
--       cancelled            → the Insyter's ordinary unpublished drafts (public, draft status;
--                              B-S6b-AC2, DD-13).
create or replace function public.inquiry_proposals_bundle_status()
  returns trigger
  language plpgsql
  security definer
  set search_path = public
as $$
declare
  v_closed boolean;
begin
  select q.status in ('completed', 'archived', 'unpublished') or q.moderated_at is not null
    into v_closed
    from public.inquiries q
   where q.id = new.inquiry_id;

  if new.status in ('withdrawn', 'declined') and not coalesce(v_closed, true) then
    update public.insyts
       set inquiry_proposal_id = null
     where inquiry_proposal_id = new.id;
  else
    update public.insyts
       set inquiry_proposal_id = null,
           bundle_inquiry_id = null,
           visibility = 'public'
     where inquiry_proposal_id = new.id
       and status = 'draft';
  end if;
  return null;
end;
$$;
drop trigger if exists inquiry_proposals_bundle_status on public.inquiry_proposals;
create trigger inquiry_proposals_bundle_status
  after update of status on public.inquiry_proposals
  for each row
  when (new.kind = 'bundle' and old.status = 'submitted' and new.status not in ('submitted', 'delivered'))
  execute function public.inquiry_proposals_bundle_status();
-- 7b. The inquiry stops taking proposals (completed, archived, unpublished by the requester,
--     taken down) → its UNLISTED bundle drafts (never listed, or listed in a withdrawn /
--     declined bundle) become the Insyter's ordinary unpublished drafts, like a cancelled
--     bundle's (DD-13): the edge fn's bundle save_draft refuses an inquiry that isn't live, so
--     left as bundle drafts they could be neither saved nor listed. Unpublish is the one
--     reversible stop: a re-publish doesn't re-attach them (the Insyter writes or keeps them as
--     ordinary drafts). A listed draft stays on its pending bundle — still acceptable after an
--     unpublish — and is released through its proposal's cancel / withdraw / decline (7a).
--     Fires on every update of a stopped inquiry, so a straggler is caught too; with the
--     partial index that is one index probe.
--     Expiry ("Open until" passed) is derived, never written, so nothing fires for it: the
--     drafts stay bundle drafts, and the edge fn lets the Insyter keep editing an existing one
--     while the inquiry is live (open / in progress), expired or full (bundle.ts).
create or replace function public.inquiries_bundle_drafts_release()
  returns trigger
  language plpgsql
  security definer
  set search_path = public
as $$
begin
  update public.insyts
     set bundle_inquiry_id = null,
         visibility = 'public'
   where bundle_inquiry_id = new.id
     and inquiry_proposal_id is null
     and status = 'draft';
  return null;
end;
$$;
drop trigger if exists inquiries_bundle_drafts_release on public.inquiries;
create trigger inquiries_bundle_drafts_release
  after update on public.inquiries
  for each row
  when (new.status in ('completed', 'archived', 'unpublished') or new.moderated_at is not null)
  execute function public.inquiries_bundle_drafts_release();
-- ============================================================================
-- 8. RPCs (service_role only; results are jsonb { result, reason?, … } like the GET-318 RPCs)
-- ============================================================================

-- 8a. Submit a bundle (feature §3.2). p_lines = [{insyt_uuid, price_cents, public_price_cents?}]
--     in display order; p_rules = {version, ticks} (GET-486 Content & Image Rules).
--     Reuses submit_inquiry_proposal's guards in the same order (not_insyter, terms_changed,
--     not_found, own, audience, not_open, insyter_cap, cap), then:
--       lines_empty · too_many_lines {max} (min(100, remaining slots), B-S2-AC5) ·
--       rules_confirmation_required / rules_changed {current_version} · rules_ticks_invalid ·
--       line_invalid {insyt_uuid, reason: not_bundle_draft | already_listed | no_preview |
--                     not_publishable | duplicate | price | public_price}.
--     Writes, in one transaction: the proposal (kind bundle, no outline, no deliver_by), its
--     lines (the triggers list each insyt, give it its slug and sum the price), the Insyter
--     Agreement ledger row, and ONE Content & Image Rules confirmation per listed insyt
--     (`delivery` context, the insyt's content_rev) — bundle insyts never pass through the
--     edge fn's `submit`, so this is where they're confirmed.
create or replace function public.submit_bundle_proposal(
  p_inquiry_id        uuid,
  p_insyter           uuid,
  p_message           text,
  p_lines             jsonb,
  p_rules             jsonb,
  p_daily_cap         integer,
  p_attached_insyt_id uuid default null,
  p_ip                text default null,
  p_user_agent        text default null,
  p_agreement_version text default null
)
  returns jsonb
  language plpgsql
  security definer
  set search_path = public
as $$
declare
  inq       public.inquiries%rowtype;
  prop      public.inquiry_proposals%rowtype;
  v_filled  integer;
  v_mine    integer;
  v_recent  integer;
  v_agree   text;
  v_n       integer;
  v_max     integer;
  v_rules   text;
  v_ticks   text[];
  v_sorted  text[];
  r         record;
  v_lines   jsonb;
begin
  if p_insyter is null then
    return jsonb_build_object('result', 'not_found');
  end if;

  perform 1 from public.users where auth_user_id = p_insyter and is_creator for share;
  if not found then
    return jsonb_build_object('result', 'not_insyter');
  end if;

  select av.version::text into v_agree
    from public.agreement_versions av
   where av.document_type = 'insyter_agreement'
     and av.is_current;
  if p_agreement_version is not null and p_agreement_version is distinct from v_agree then
    raise exception 'terms_changed'
      using errcode = 'P0001',
            detail = format('insyter_agreement %s is not the current version (%s)', p_agreement_version, v_agree);
  end if;

  select * into inq from public.inquiries where id = p_inquiry_id for update;
  if not found then
    return jsonb_build_object('result', 'not_found');
  end if;
  if inq.requester_auth_user_id = p_insyter then
    return jsonb_build_object('result', 'own');
  end if;

  if inq.audience = 'specific' and not exists (
    select 1 from public.inquiry_targets
     where inquiry_id = inq.id and creator_auth_user_id = p_insyter
  ) then
    return jsonb_build_object('result', 'not_found');
  end if;

  select coalesce(sum(public.inquiry_proposal_slots(p)), 0) into v_filled
    from public.inquiry_proposals p
   where p.inquiry_id = inq.id and p.status in ('accepted', 'delivering', 'delivered');
  if inq.status not in ('open', 'in_progress')
     or (inq.open_until is not null and inq.open_until <= now())
     or v_filled >= inq.insyts_wanted then
    return jsonb_build_object('result', 'not_open');
  end if;

  -- DD-4: a bundle is ONE proposal against the per-Insyter cap.
  select count(*) into v_mine
    from public.inquiry_proposals
   where inquiry_id = inq.id
     and insyter_auth_user_id = p_insyter
     and status in ('submitted', 'accepted', 'delivering', 'delivered');
  if v_mine >= coalesce(inq.insyts_wanted, 100) then
    return jsonb_build_object('result', 'insyter_cap');
  end if;

  perform pg_advisory_xact_lock(hashtext('inquiry_proposals:' || p_insyter::text));
  select count(*) into v_recent
    from public.inquiry_proposals
   where insyter_auth_user_id = p_insyter
     and created_at > now() - interval '24 hours';
  if v_recent >= p_daily_cap then
    return jsonb_build_object('result', 'cap');
  end if;

  -- Lines: 1 ≤ n ≤ min(100, remaining slots) (B-S2-AC2, AC5).
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    return jsonb_build_object('result', 'lines_empty');
  end if;
  v_n := jsonb_array_length(p_lines);
  v_max := least(100, coalesce(inq.insyts_wanted, 100) - v_filled);
  if v_n > v_max then
    return jsonb_build_object('result', 'too_many_lines', 'max', v_max);
  end if;

  -- GET-486: the Content & Image Rules, checked before anything is written (null-current: no
  -- gate, nothing recorded — the edge fn's rule).
  select av.version::text into v_rules
    from public.agreement_versions av
   where av.document_type = 'content_rules'
     and av.is_current;
  if v_rules is not null then
    if p_rules is null or jsonb_typeof(p_rules) <> 'object' then
      return jsonb_build_object('result', 'rules_confirmation_required', 'current_version', v_rules);
    end if;
    if (p_rules ->> 'version') is distinct from v_rules then
      return jsonb_build_object('result', 'rules_changed', 'current_version', v_rules);
    end if;
    if jsonb_typeof(p_rules -> 'ticks') is distinct from 'array' then
      return jsonb_build_object('result', 'rules_ticks_invalid');
    end if;
    v_ticks := array(select jsonb_array_elements_text(p_rules -> 'ticks'));
    v_sorted := array(select distinct t from unnest(v_ticks) t order by t);
    if v_sorted is distinct from public.content_rules_tick_ids()
       or coalesce(array_length(v_ticks, 1), 0) <> array_length(public.content_rules_tick_ids(), 1) then
      return jsonb_build_object('result', 'rules_ticks_invalid');
    end if;
  end if;

  -- Each line (clean refusals; the lines guard is the backstop).
  for r in
    select e.ord, e.line,
           (e.line ->> 'insyt_uuid') as insyt_uuid,
           i.id as row_id, i.bundle_inquiry_id, i.status, i.inquiry_proposal_id, i.abstract,
           i.title, i.sport,
           public.get486_insyt_owner(i.id) as owner
      from jsonb_array_elements(p_lines) with ordinality as e(line, ord)
      left join public.insyts i
        on i.id::text = (e.line ->> 'insyt_uuid')
     order by e.ord
  loop
    if r.row_id is null or r.bundle_inquiry_id is distinct from inq.id
       or r.status is distinct from 'draft' or r.owner is distinct from p_insyter then
      return jsonb_build_object('result', 'line_invalid', 'insyt_uuid', r.insyt_uuid, 'reason', 'not_bundle_draft');
    end if;
    if r.inquiry_proposal_id is not null then
      return jsonb_build_object('result', 'line_invalid', 'insyt_uuid', r.insyt_uuid, 'reason', 'already_listed');
    end if;
    if nullif(btrim(r.abstract), '') is null then
      return jsonb_build_object('result', 'line_invalid', 'insyt_uuid', r.insyt_uuid, 'reason', 'no_preview');
    end if;
    if not public.bundle_insyt_publishable(r.title, r.sport) then
      return jsonb_build_object('result', 'line_invalid', 'insyt_uuid', r.insyt_uuid, 'reason', 'not_publishable');
    end if;
    if (select count(*) from jsonb_array_elements(p_lines) x where x ->> 'insyt_uuid' = r.insyt_uuid) > 1 then
      return jsonb_build_object('result', 'line_invalid', 'insyt_uuid', r.insyt_uuid, 'reason', 'duplicate');
    end if;
    if jsonb_typeof(r.line -> 'price_cents') is distinct from 'number'
       or (r.line ->> 'price_cents')::numeric < 100
       or (r.line ->> 'price_cents')::numeric % 100 <> 0 then
      return jsonb_build_object('result', 'line_invalid', 'insyt_uuid', r.insyt_uuid, 'reason', 'price');
    end if;
    if coalesce(inq.access_mode = 'timed', false)
         <> coalesce(jsonb_typeof(r.line -> 'public_price_cents') = 'number', false)
       or (jsonb_typeof(r.line -> 'public_price_cents') = 'number'
           and ((r.line ->> 'public_price_cents')::numeric < 100
                or (r.line ->> 'public_price_cents')::numeric % 100 <> 0)) then
      return jsonb_build_object('result', 'line_invalid', 'insyt_uuid', r.insyt_uuid, 'reason', 'public_price');
    end if;
  end loop;

  insert into public.inquiry_proposals (
    inquiry_id, insyter_auth_user_id, kind, abstract, outline_html,
    read_time_min, price_cents, deliver_by, terms_accepted_at, attached_insyt_id,
    agreement_version
  ) values (
    inq.id, p_insyter, 'bundle', p_message, null,
    null,
    (select sum((x ->> 'price_cents')::integer) from jsonb_array_elements(p_lines) x),
    null, now(), p_attached_insyt_id,
    v_agree
  )
  returning * into prop;

  insert into public.inquiry_proposal_lines (proposal_id, insyt_uuid, position, price_cents, public_price_cents)
  select prop.id, (e.line ->> 'insyt_uuid')::uuid, (e.ord - 1)::integer,
         (e.line ->> 'price_cents')::integer, (e.line ->> 'public_price_cents')::integer
    from jsonb_array_elements(p_lines) with ordinality as e(line, ord)
   order by e.ord;

  if v_agree is not null then
    perform public.record_terms_acceptance(
      p_insyter, null, 'insyter_agreement', v_agree, 'proposal', prop.id::text,
      prop.terms_accepted_at, p_ip, p_user_agent, false);
  end if;

  if v_rules is not null then
    for r in
      select i.id, coalesce(i.content_rev, 0) as rev
        from public.inquiry_proposal_lines l
        join public.insyts i on i.id = l.insyt_uuid
       where l.proposal_id = prop.id
       order by l.position
    loop
      perform public.record_rules_confirmation(
        p_insyter, null, r.id, v_rules, v_ticks, 'delivery', r.rev, p_ip, p_user_agent);
    end loop;
  end if;

  select * into prop from public.inquiry_proposals where id = prop.id;
  select coalesce(jsonb_agg(to_jsonb(l) order by l.position), '[]'::jsonb) into v_lines
    from public.inquiry_proposal_lines l where l.proposal_id = prop.id;

  return jsonb_build_object('result', 'ok', 'proposal', to_jsonb(prop), 'lines', v_lines);
end;
$$;
-- 8a'. Edit a pending bundle (feature §3.3, B-S4): PATCH /api/me/proposals/:id in ONE
--      transaction — the message, the attachment and the whole line set, or none of it.
--      p_lines = the full replacement list [{insyt_uuid, price_cents, public_price_cents?}] in
--      display order, or null to leave the lines alone; p_message null = unchanged;
--      p_set_attachment = whether p_attached_insyt_id is written (null detaches).
--      Locks the inquiry, then the proposal (the global order; bundle_checkout_lock takes the
--      same two, so a checkout can't start halfway through). Raises the lines guard's P0001
--      codes: bundle_not_editable (not a pending bundle), checkout_in_progress (locked), and
--      every per-line refusal of the guard (insyt, read time, publish, listed, public price, max).
--      Returns: not_found · lines_empty · too_many_lines {max} · line_invalid {insyt_uuid,
--      reason: duplicate} · rules_confirmation_required / rules_changed {current_version} ·
--      rules_ticks_invalid · ok {proposal, lines}.
--      Rules (GET-486): only the insyts this edit ADDS get a `delivery` confirmation (the
--      listed ones were confirmed when they were listed); none needed while no version is
--      current. Checked before any write, recorded after the lines (the guard has vetted the
--      insyts by then).
--      Version: the sync trigger's per-row parent write is skipped (bundle_lines_batch), and
--      the proposal is written once at the end, so a saved edit bumps `version` exactly once
--      and a no-op save not at all.
create or replace function public.update_bundle_lines(
  p_proposal_id       uuid,
  p_insyter           uuid,
  p_lines             jsonb,
  p_message           text,
  p_rules             jsonb,
  p_ip                text default null,
  p_user_agent        text default null,
  p_set_attachment    boolean default false,
  p_attached_insyt_id uuid default null
)
  returns jsonb
  language plpgsql
  security definer
  set search_path = public
as $$
declare
  v_inquiry_id uuid;
  inq          public.inquiries%rowtype;
  prop         public.inquiry_proposals%rowtype;
  v_filled     integer;
  v_max        integer;
  v_dup        text;
  v_added      uuid[] := '{}';
  v_keep_one   boolean;
  v_rules      text;
  v_ticks      text[];
  v_sorted     text[];
  v_changed    integer := 0;
  v_n          integer;
  r            record;
  v_lines      jsonb;
begin
  select inquiry_id into v_inquiry_id from public.inquiry_proposals where id = p_proposal_id;
  if v_inquiry_id is null or p_insyter is null then
    return jsonb_build_object('result', 'not_found');
  end if;

  select * into inq from public.inquiries where id = v_inquiry_id for update;
  select * into prop from public.inquiry_proposals where id = p_proposal_id for update;
  if prop.insyter_auth_user_id is distinct from p_insyter then
    return jsonb_build_object('result', 'not_found');
  end if;
  if prop.kind <> 'bundle' or prop.status <> 'submitted' then
    raise exception 'bundle_not_editable' using errcode = 'P0001',
      detail = format('proposal %s is a %s in status %s', prop.id, prop.kind, prop.status);
  end if;
  if coalesce(prop.checkout_locked_until > now(), false) then
    raise exception 'checkout_in_progress' using errcode = 'P0001';
  end if;

  if p_lines is not null then
    if jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
      return jsonb_build_object('result', 'lines_empty');
    end if;
    select e ->> 'insyt_uuid' into v_dup
      from jsonb_array_elements(p_lines) e
     group by e ->> 'insyt_uuid'
    having count(*) > 1
     limit 1;
    if v_dup is not null then
      return jsonb_build_object('result', 'line_invalid', 'insyt_uuid', v_dup, 'reason', 'duplicate');
    end if;

    -- B-S2-AC5 at edit: this bundle is pending, so it isn't in `filled`.
    select coalesce(sum(public.inquiry_proposal_slots(p)), 0) into v_filled
      from public.inquiry_proposals p
     where p.inquiry_id = inq.id and p.status in ('accepted', 'delivering', 'delivered');
    v_max := least(100, coalesce(inq.insyts_wanted, 100) - v_filled);
    if jsonb_array_length(p_lines) > v_max then
      return jsonb_build_object('result', 'too_many_lines', 'max', greatest(v_max, 0));
    end if;

    v_added := array(
      select (e.line ->> 'insyt_uuid')::uuid
        from jsonb_array_elements(p_lines) with ordinality as e(line, ord)
       where not exists (select 1 from public.inquiry_proposal_lines l
                          where l.proposal_id = prop.id and l.insyt_uuid::text = e.line ->> 'insyt_uuid')
       order by e.ord);

    -- GET-486, before anything is written (submit_bundle_proposal's checks).
    if cardinality(v_added) > 0 then
      select av.version::text into v_rules
        from public.agreement_versions av
       where av.document_type = 'content_rules'
         and av.is_current;
      if v_rules is not null then
        if p_rules is null or jsonb_typeof(p_rules) <> 'object' then
          return jsonb_build_object('result', 'rules_confirmation_required', 'current_version', v_rules);
        end if;
        if (p_rules ->> 'version') is distinct from v_rules then
          return jsonb_build_object('result', 'rules_changed', 'current_version', v_rules);
        end if;
        if jsonb_typeof(p_rules -> 'ticks') is distinct from 'array' then
          return jsonb_build_object('result', 'rules_ticks_invalid');
        end if;
        v_ticks := array(select jsonb_array_elements_text(p_rules -> 'ticks'));
        v_sorted := array(select distinct t from unnest(v_ticks) t order by t);
        if v_sorted is distinct from public.content_rules_tick_ids()
           or coalesce(array_length(v_ticks, 1), 0) <> array_length(public.content_rules_tick_ids(), 1) then
          return jsonb_build_object('result', 'rules_ticks_invalid');
        end if;
      end if;
    end if;

    -- The writes, through the guarded table: the guard and the sync trigger vet and list each
    -- line. Removals go first when a kept line stays (so a full bundle never trips
    -- bundle_max_lines on the way); when every line is replaced, additions go first (so it
    -- never trips bundle_last_line).
    perform set_config('getinsyt.bundle_lines_batch', prop.id::text, true);
    v_keep_one := exists (
      select 1 from public.inquiry_proposal_lines l
       where l.proposal_id = prop.id
         and l.insyt_uuid::text in (select e ->> 'insyt_uuid' from jsonb_array_elements(p_lines) e));

    if v_keep_one then
      delete from public.inquiry_proposal_lines l
       where l.proposal_id = prop.id
         and l.insyt_uuid is not null
         and l.insyt_uuid::text not in (select e ->> 'insyt_uuid' from jsonb_array_elements(p_lines) e);
      get diagnostics v_n = row_count;
      v_changed := v_changed + v_n;
    end if;

    insert into public.inquiry_proposal_lines (proposal_id, insyt_uuid, position, price_cents, public_price_cents)
    select prop.id, (e.line ->> 'insyt_uuid')::uuid, (e.ord - 1)::integer,
           (e.line ->> 'price_cents')::integer, (e.line ->> 'public_price_cents')::integer
      from jsonb_array_elements(p_lines) with ordinality as e(line, ord)
     where (e.line ->> 'insyt_uuid')::uuid = any (v_added)
     order by e.ord;
    get diagnostics v_n = row_count;
    v_changed := v_changed + v_n;

    update public.inquiry_proposal_lines l
       set position = w.position,
           price_cents = w.price_cents,
           public_price_cents = w.public_price_cents
      from (select e.line ->> 'insyt_uuid' as insyt_uuid, (e.ord - 1)::integer as position,
                   (e.line ->> 'price_cents')::integer as price_cents,
                   (e.line ->> 'public_price_cents')::integer as public_price_cents
              from jsonb_array_elements(p_lines) with ordinality as e(line, ord)) w
     where l.proposal_id = prop.id
       and l.insyt_uuid::text = w.insyt_uuid
       and not (l.insyt_uuid = any (v_added))
       and (l.position, l.price_cents, l.public_price_cents)
           is distinct from (w.position, w.price_cents, w.public_price_cents);
    get diagnostics v_n = row_count;
    v_changed := v_changed + v_n;

    if not v_keep_one then
      delete from public.inquiry_proposal_lines l
       where l.proposal_id = prop.id
         and l.insyt_uuid is not null
         and not (l.insyt_uuid = any (v_added));
      get diagnostics v_n = row_count;
      v_changed := v_changed + v_n;
    end if;

    perform set_config('getinsyt.bundle_lines_batch', '', true);
  end if;

  -- One write of the proposal: one version bump for everything the requester judges.
  if v_changed > 0
     or (p_message is not null and p_message is distinct from prop.abstract)
     or (p_set_attachment and p_attached_insyt_id is distinct from prop.attached_insyt_id) then
    update public.inquiry_proposals p
       set abstract          = coalesce(p_message, p.abstract),
           attached_insyt_id = case when p_set_attachment then p_attached_insyt_id else p.attached_insyt_id end,
           price_cents       = case when v_changed > 0
                                    then coalesce((select sum(l.price_cents)::integer from public.inquiry_proposal_lines l
                                                    where l.proposal_id = p.id), p.price_cents)
                                    else p.price_cents end,
           lines_rev         = p.lines_rev + case when v_changed > 0 then 1 else 0 end
     where p.id = prop.id
    returning * into prop;
  end if;

  if v_rules is not null then
    for r in
      select i.id, coalesce(i.content_rev, 0) as rev
        from public.inquiry_proposal_lines l
        join public.insyts i on i.id = l.insyt_uuid
       where l.proposal_id = prop.id
         and l.insyt_uuid = any (v_added)
       order by l.position
    loop
      perform public.record_rules_confirmation(
        p_insyter, null, r.id, v_rules, v_ticks, 'delivery', r.rev, p_ip, p_user_agent);
    end loop;
  end if;

  select coalesce(jsonb_agg(to_jsonb(l) order by l.position), '[]'::jsonb) into v_lines
    from public.inquiry_proposal_lines l where l.proposal_id = prop.id;

  return jsonb_build_object('result', 'ok', 'proposal', to_jsonb(prop), 'lines', v_lines);
end;
$$;
-- 8b. Checkout lock (feature §5.1). Re-checks what accept checks (B-S5-AC3) and takes the
--     45-minute lock (the session's 31 minutes + webhook lag):
--       not_found · not_acceptable {reason: not_bundle | status | archived | moderated} ·
--       stale {proposal} · locked {session_id, locked_until} (a live lock — the requester gets
--       their open session back) · full {remaining} (sets capacity_short_by, B-S5-AC6) ·
--       ok {proposal, locked_until}.
--     The route stores the Stripe session id on the proposal (checkout_session_id) once it has
--     one, and clears the lock with bundle_checkout_release(p, null) if Stripe fails.
create or replace function public.bundle_checkout_lock(
  p_proposal_id  uuid,
  p_requester    uuid,
  p_seen_version integer
)
  returns jsonb
  language plpgsql
  security definer
  set search_path = public
as $$
declare
  v_inquiry_id  uuid;
  inq           public.inquiries%rowtype;
  prop          public.inquiry_proposals%rowtype;
  v_filled      integer;
  v_slots       integer;
  v_remaining   integer;
begin
  select inquiry_id into v_inquiry_id from public.inquiry_proposals where id = p_proposal_id;
  if v_inquiry_id is null then
    return jsonb_build_object('result', 'not_found');
  end if;

  select * into inq from public.inquiries where id = v_inquiry_id for update;
  if not found or p_requester is null or inq.requester_auth_user_id is distinct from p_requester then
    return jsonb_build_object('result', 'not_found');
  end if;

  select * into prop from public.inquiry_proposals where id = p_proposal_id for update;

  if prop.kind <> 'bundle' then
    return jsonb_build_object('result', 'not_acceptable', 'reason', 'not_bundle', 'proposal', to_jsonb(prop));
  end if;
  if prop.version is distinct from p_seen_version then
    return jsonb_build_object('result', 'stale', 'proposal', to_jsonb(prop));
  end if;
  if prop.status <> 'submitted' then
    return jsonb_build_object('result', 'not_acceptable', 'reason', 'status', 'proposal', to_jsonb(prop));
  end if;
  if inq.status = 'archived' then
    return jsonb_build_object('result', 'not_acceptable', 'reason', 'archived', 'proposal', to_jsonb(prop));
  end if;
  if inq.moderated_at is not null then
    return jsonb_build_object('result', 'not_acceptable', 'reason', 'moderated', 'proposal', to_jsonb(prop));
  end if;

  if coalesce(prop.checkout_locked_until > now(), false) then
    return jsonb_build_object('result', 'locked', 'session_id', prop.checkout_session_id,
                              'locked_until', prop.checkout_locked_until, 'proposal', to_jsonb(prop));
  end if;

  select coalesce(sum(public.inquiry_proposal_slots(p)), 0) into v_filled
    from public.inquiry_proposals p
   where p.inquiry_id = inq.id and p.status in ('accepted', 'delivering', 'delivered');
  v_slots := public.inquiry_proposal_slots(prop);
  if inq.insyts_wanted is not null and v_filled + v_slots > inq.insyts_wanted then
    v_remaining := greatest(inq.insyts_wanted - v_filled, 0);
    update public.inquiry_proposals
       set capacity_short_by = v_slots - v_remaining
     where id = prop.id
    returning * into prop;
    return jsonb_build_object('result', 'full', 'remaining', v_remaining, 'proposal', to_jsonb(prop));
  end if;

  update public.inquiry_proposals
     set checkout_locked_until = now() + interval '45 minutes',
         checkout_session_id = null,
         capacity_short_by = null
   where id = prop.id
  returning * into prop;

  return jsonb_build_object('result', 'ok', 'locked_until', prop.checkout_locked_until, 'proposal', to_jsonb(prop));
end;
$$;
-- 8c. Release the lock — only the lock this session holds (a late `expired` event for an
--     older session can't free a newer checkout). p_session_id null releases a lock that never
--     got a session (the route's Stripe failure). Then re-evaluates the inquiry: a bundle the
--     "full" cancel skipped while locked is cancelled now. not_found · not_held · ok.
create or replace function public.bundle_checkout_release(p_proposal_id uuid, p_session_id text)
  returns jsonb
  language plpgsql
  security definer
  set search_path = public
as $$
declare
  v_inquiry_id uuid;
  prop         public.inquiry_proposals%rowtype;
begin
  select inquiry_id into v_inquiry_id from public.inquiry_proposals where id = p_proposal_id;
  if v_inquiry_id is null then
    return jsonb_build_object('result', 'not_found');
  end if;

  perform 1 from public.inquiries where id = v_inquiry_id for update;
  select * into prop from public.inquiry_proposals where id = p_proposal_id for update;

  if prop.checkout_locked_until is null
     or prop.checkout_session_id is distinct from nullif(btrim(p_session_id), '') then
    return jsonb_build_object('result', 'not_held', 'proposal', to_jsonb(prop));
  end if;

  update public.inquiry_proposals
     set checkout_locked_until = null,
         checkout_session_id = null
   where id = prop.id
  returning * into prop;

  perform public.inquiry_reevaluate(v_inquiry_id);
  select * into prop from public.inquiry_proposals where id = p_proposal_id;
  return jsonb_build_object('result', 'ok', 'proposal', to_jsonb(prop));
end;
$$;
-- 8d. Settle a paid bundle (feature §5.3 step 4, §5.4), in one transaction, after locking the
--     session, then the inquiry, then the proposal:
--       duplicate  any purchase row already exists for (session, a paid insyt) — a replay;
--       orphaned   the proposal is gone, isn't a pending bundle, or none of the paid lines is
--                  one of its lines — nothing is written; the webhook refunds (DD-16);
--       inserted   every paid line's insyt published (status live, visible, private, public
--                  cover URL from p_thumbs, frozen) with its mode fields (B-S6-AC2), ONE
--                  purchases row per paid line (B-S6-AC1), open-mode insyts released right
--                  after through release_inquiry_insyt (the GET-459 writes: public,
--                  released_at, published_at, €0), the proposal delivered and unlocked, the
--                  inquiry re-evaluated. `unmatched` lists paid slugs that aren't lines of
--                  this proposal (B-S6-AC4: logged by the webhook, not settled).
--     p_lines  = [{insyt_slug, amount_total, amount_tax}] read from the session's line items;
--     p_thumbs = {insyt_slug: public cover URL};
--     p_terms  = {terms_version, withdrawal_waiver_version, withdrawal_waiver_at} (copied onto
--                every row; the GET-470 stamp trigger fills what's missing from the ledger).
create or replace function public.bundle_settle(
  p_session      text,
  p_proposal     uuid,
  p_buyer_email  text,
  p_buyer        uuid,
  p_is_anonymous boolean,
  p_lines        jsonb,
  p_thumbs       jsonb default '{}'::jsonb,
  p_terms        jsonb default '{}'::jsonb,
  p_paid_at      timestamptz default null
)
  returns jsonb
  language plpgsql
  security definer
  set search_path = public
as $$
declare
  v_session    text := nullif(btrim(p_session), '');
  v_paid_at    timestamptz := coalesce(p_paid_at, now());
  v_inquiry_id uuid;
  inq          public.inquiries%rowtype;
  prop         public.inquiry_proposals%rowtype;
  r            record;
  v_matched    integer;
  v_paid       jsonb;
  v_unmatched  jsonb;
  v_settled    jsonb := '[]'::jsonb;
  v_released   jsonb := '[]'::jsonb;
  v_rel        record;
begin
  if v_session is null then
    raise exception 'bundle_settle: p_session is required' using errcode = '22004';
  end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' then
    raise exception 'bundle_settle: p_lines must be an array' using errcode = '22023';
  end if;

  -- Concurrent deliveries of one event queue here; the second one sees the first's rows.
  perform pg_advisory_xact_lock(hashtext('get539:bundle_settle:' || v_session));

  if exists (
    select 1 from public.purchases pu
     where pu.stripe_session_id = v_session
       and pu.insyt_id in (select x ->> 'insyt_slug' from jsonb_array_elements(p_lines) x)
  ) then
    return jsonb_build_object('result', 'duplicate');
  end if;

  select inquiry_id into v_inquiry_id from public.inquiry_proposals where id = p_proposal;
  if v_inquiry_id is null then
    return jsonb_build_object('result', 'orphaned', 'reason', 'not_found');
  end if;
  select * into inq from public.inquiries where id = v_inquiry_id for update;
  select * into prop from public.inquiry_proposals where id = p_proposal for update;
  if prop.kind <> 'bundle' or prop.status <> 'submitted' then
    return jsonb_build_object('result', 'orphaned', 'reason', 'status', 'status', prop.status);
  end if;

  -- The paid lines (one per slug; amounts summed defensively), matched to this bundle's lines.
  select coalesce(jsonb_agg(jsonb_build_object(
           'insyt_slug', pl.insyt_slug, 'amount_total', pl.amount_total, 'amount_tax', pl.amount_tax,
           'line_id', l.id, 'insyt_uuid', l.insyt_uuid,
           'price_cents', l.price_cents, 'public_price_cents', l.public_price_cents)
           order by pl.insyt_slug), '[]'::jsonb)
    into v_paid
    from (select x ->> 'insyt_slug' as insyt_slug,
                 sum(coalesce((x ->> 'amount_total')::bigint, 0)) as amount_total,
                 sum((x ->> 'amount_tax')::integer)::integer as amount_tax
            from jsonb_array_elements(p_lines) x
           where coalesce(x ->> 'insyt_slug', '') <> ''
           group by x ->> 'insyt_slug') pl
    left join public.inquiry_proposal_lines l
      on l.proposal_id = prop.id and l.insyt_slug = pl.insyt_slug and l.insyt_uuid is not null;

  select count(*) filter (where e ->> 'line_id' is not null),
         coalesce(jsonb_agg(e -> 'insyt_slug') filter (where e ->> 'line_id' is null), '[]'::jsonb)
    into v_matched, v_unmatched
    from jsonb_array_elements(v_paid) e;
  if v_matched = 0 then
    return jsonb_build_object('result', 'orphaned', 'reason', 'no_matching_lines', 'unmatched', v_unmatched);
  end if;

  -- 1. Publish each paid insyt (before the purchases: the stamp trigger reads it by slug).
  for r in select * from jsonb_to_recordset(v_paid) as t(insyt_slug text, amount_total bigint, amount_tax integer, line_id uuid, insyt_uuid uuid, price_cents integer, public_price_cents integer) where line_id is not null loop
    update public.insyts i
       set status              = 'live',
           is_hidden           = false,
           visibility          = 'private',
           insyt_id            = coalesce(nullif(i.insyt_id, ''), r.insyt_slug),
           thumbnail_url       = coalesce(nullif(p_thumbs ->> r.insyt_slug, ''), i.thumbnail_url),
           private_until       = case when inq.access_mode = 'timed' then v_paid_at + interval '30 days'
                                      else 'infinity'::timestamptz end,
           price_eur           = case when inq.access_mode = 'timed' then coalesce(r.public_price_cents, r.price_cents)
                                      else r.price_cents end,
           release_price_cents = case when inq.access_mode = 'open' then 0 else null end,
           edit_frozen_until   = 'infinity'
     where i.id = r.insyt_uuid;

    -- 2. One purchases row per paid line.
    insert into public.purchases (
      insyt_id, buyer_email, amount_paid, tax_amount_cents, stripe_session_id, payment_status,
      writer, bundle_proposal_id, is_anonymous,
      terms_version, withdrawal_waiver_version, withdrawal_waiver_at
    ) values (
      r.insyt_slug, coalesce(p_buyer_email, ''), r.amount_total, r.amount_tax, v_session, 'paid',
      'rn_webhook', prop.id,
      coalesce(p_is_anonymous, false)
        or public.purchases_is_anonymous(r.insyt_slug, p_buyer_email, p_buyer::text),
      nullif(p_terms ->> 'terms_version', ''),
      nullif(p_terms ->> 'withdrawal_waiver_version', ''),
      nullif(p_terms ->> 'withdrawal_waiver_at', '')::timestamptz
    );

    v_settled := v_settled || jsonb_build_object(
      'insyt_uuid', r.insyt_uuid, 'insyt_slug', r.insyt_slug, 'line_id', r.line_id,
      'amount_total', r.amount_total, 'price_cents', r.price_cents);
  end loop;

  -- 3. Open mode: released for everyone right after the payment (GET-459 S3), with exactly
  --    release_inquiry_insyt's writes; no per-insyt release emails (one 146, one Insyter email).
  if inq.access_mode = 'open' then
    for r in select * from jsonb_to_recordset(v_paid) as t(insyt_slug text, amount_total bigint, amount_tax integer, line_id uuid, insyt_uuid uuid, price_cents integer, public_price_cents integer) where line_id is not null loop
      for v_rel in select * from public.release_inquiry_insyt(r.insyt_uuid) loop
        v_released := v_released || to_jsonb(v_rel.id);
      end loop;
    end loop;
  end if;

  -- 4. Delivered and unlocked; then the inquiry (N slots filled).
  update public.inquiry_proposals
     set status = 'delivered',
         decided_at = now(),
         checkout_locked_until = null,
         capacity_short_by = null
   where id = prop.id;

  perform public.inquiry_reevaluate(inq.id);

  return jsonb_build_object(
    'result',     'inserted',
    'inquiry_id', inq.id,
    'access_mode', inq.access_mode,
    'lines',      v_settled,
    'unmatched',  v_unmatched,
    'released',   v_released);
end;
$$;
-- ============================================================================
-- 9. The checkout lock on the requester's side (feature §5.2)
-- ============================================================================
-- While any bundle of the inquiry is locked by an open checkout, the requester can't decline,
-- cancel, unpublish, archive or close it: those raise P0001 checkout_in_progress. The RN
-- server checks first (a clean 409); these are the backstop for a checkout that starts in
-- between, and for every other writer.

-- 9a. "A checkout is open on this inquiry". Like the server's lockedBundleOn: any bundle, any
--     status — a bundle cancelled by moderation keeps its session open until it expires.
create or replace function public.inquiry_bundle_checkout_open(p_inquiry_id uuid)
  returns boolean
  language sql
  stable
  security definer
  set search_path = public
as $$
  select exists (
    select 1 from public.inquiry_proposals p
     where p.inquiry_id = p_inquiry_id
       and p.kind = 'bundle'
       and p.checkout_locked_until > now());
$$;
-- 9b. Unpublish / archive (the RN server's plain status update) and the requester's close
--     (inquiry_close_by_requester, which stamps closed_by_requester_at). Exempt, per §5.2: the
--     takedown (the write that sets moderated_at), account deletion (the transaction-local
--     getinsyt.bundle_lock_exempt flag inquiry_retire_for_deleted_requester sets), and
--     inquiry_reevaluate's automatic completion (no closed_by_requester_at stamp) — so an
--     outline delivery, or bundle_settle filling the inquiry, still completes it.
create or replace function public.inquiries_bundle_checkout_guard()
  returns trigger
  language plpgsql
  security definer
  set search_path = public
as $$
begin
  if old.moderated_at is null and new.moderated_at is not null then
    return new;
  end if;
  if new.status = 'completed' and new.closed_by_requester_at is not distinct from old.closed_by_requester_at then
    return new;
  end if;
  if current_setting('getinsyt.bundle_lock_exempt', true) = new.id::text then
    return new;
  end if;
  if public.inquiry_bundle_checkout_open(new.id) then
    raise exception 'checkout_in_progress' using errcode = 'P0001',
      detail = format('inquiry %s → %s while a bundle checkout is open', new.id, new.status);
  end if;
  return new;
end;
$$;
drop trigger if exists inquiries_bundle_checkout_guard on public.inquiries;
create trigger inquiries_bundle_checkout_guard
  before update of status on public.inquiries
  for each row
  when (new.status is distinct from old.status and new.status in ('unpublished', 'archived', 'completed'))
  execute function public.inquiries_bundle_checkout_guard();
-- 9c. The account-deletion exemption (latest body: 20261012152621_get318_inquiries.sql:685-707;
--     GET-520 only calls it). Unchanged except the flag around the archive write.
create or replace function public.inquiry_retire_for_deleted_requester(p_inquiry_id uuid)
  returns void
  language plpgsql
  security definer
  set search_path = public
as $$
begin
  perform 1 from public.inquiries where id = p_inquiry_id for update;
  if not found then
    return;
  end if;
  -- GET-539 §5.2: account deletion is never refused by an open bundle checkout.
  perform set_config('getinsyt.bundle_lock_exempt', p_inquiry_id::text, true);
  update public.inquiries
     set title = '[deleted]',
         description_html = '',
         tags = '{}',
         expertise_slugs = '{}',
         status = 'archived'
   where id = p_inquiry_id;
  perform set_config('getinsyt.bundle_lock_exempt', '', true);
  update public.inquiry_proposals
     set status = 'cancelled', cancel_reason = 'requester_deleted'
   where inquiry_id = p_inquiry_id
     and status in ('submitted', 'accepted');
  perform public.inquiry_reevaluate(p_inquiry_id);
end;
$$;
-- 9d. decline_inquiry_proposal (latest body: 20261108120000_get375_inquiries_round2.sql:167-210).
--     Refused while a checkout is open on the inquiry (any proposal of it, the locked bundle
--     too). The idempotent repeat still answers ok: it changes nothing.
create or replace function public.decline_inquiry_proposal(
  p_proposal_id uuid,
  p_requester   uuid,
  p_note        text default null
)
  returns jsonb
  language plpgsql
  security definer
  set search_path = public
as $$
declare
  v_inquiry_id uuid;
  inq          public.inquiries%rowtype;
  prop         public.inquiry_proposals%rowtype;
begin
  select inquiry_id into v_inquiry_id from public.inquiry_proposals where id = p_proposal_id;
  if v_inquiry_id is null then
    return jsonb_build_object('result', 'not_found');
  end if;

  select * into inq from public.inquiries where id = v_inquiry_id for update;
  if not found or p_requester is null or inq.requester_auth_user_id is distinct from p_requester then
    return jsonb_build_object('result', 'not_found');
  end if;

  select * into prop from public.inquiry_proposals where id = p_proposal_id for update;

  if prop.status = 'declined' then
    return jsonb_build_object('result', 'ok', 'proposal', to_jsonb(prop));
  end if;
  if prop.status <> 'submitted' then
    return jsonb_build_object('result', 'not_acceptable', 'reason', 'status', 'proposal', to_jsonb(prop));
  end if;

  -- GET-539 §5.2: not while the requester is paying for a bundle of this inquiry.
  if public.inquiry_bundle_checkout_open(inq.id) then
    raise exception 'checkout_in_progress' using errcode = 'P0001';
  end if;

  update public.inquiry_proposals
     set status = 'declined',
         decided_at = now(),
         decline_note = nullif(btrim(coalesce(p_note, '')), '')
   where id = p_proposal_id
  returning * into prop;

  perform public.inquiry_reevaluate(inq.id);
  return jsonb_build_object('result', 'ok', 'proposal', to_jsonb(prop));
end;
$$;
-- 9e. cancel_inquiry_proposal (latest body: 20261012152621_get318_inquiries.sql:589-640). The
--     requester's cancel (p_actor set: an overdue accepted proposal) is refused while a
--     checkout is open on the inquiry; the system cancel (p_actor null: admin takedown,
--     sweeps) never is (§5.2).
create or replace function public.cancel_inquiry_proposal(
  p_proposal_id uuid,
  p_actor       uuid,
  p_reason      text
)
  returns jsonb
  language plpgsql
  security definer
  set search_path = public
as $$
declare
  v_inquiry_id uuid;
  inq          public.inquiries%rowtype;
  prop         public.inquiry_proposals%rowtype;
begin
  select inquiry_id into v_inquiry_id from public.inquiry_proposals where id = p_proposal_id;
  if v_inquiry_id is null then
    return jsonb_build_object('result', 'not_found');
  end if;

  select * into inq from public.inquiries where id = v_inquiry_id for update;
  if not found or (p_actor is not null and inq.requester_auth_user_id is distinct from p_actor) then
    return jsonb_build_object('result', 'not_found');
  end if;

  select * into prop from public.inquiry_proposals where id = p_proposal_id for update;

  if prop.status = 'cancelled' then
    return jsonb_build_object('result', 'ok', 'proposal', to_jsonb(prop));
  end if;

  if p_actor is not null then
    if prop.status <> 'accepted' then
      return jsonb_build_object('result', 'not_acceptable', 'reason', 'status', 'proposal', to_jsonb(prop));
    end if;
    if prop.deliver_by >= current_date then
      return jsonb_build_object('result', 'not_acceptable', 'reason', 'not_overdue', 'proposal', to_jsonb(prop));
    end if;
    -- GET-539 §5.2: not while the requester is paying for a bundle of this inquiry.
    if public.inquiry_bundle_checkout_open(inq.id) then
      raise exception 'checkout_in_progress' using errcode = 'P0001';
    end if;
  elsif prop.status not in ('submitted', 'accepted') then
    return jsonb_build_object('result', 'not_acceptable', 'reason', 'status', 'proposal', to_jsonb(prop));
  end if;

  update public.inquiry_proposals
     set status = 'cancelled',
         cancel_reason = coalesce(nullif(btrim(p_reason), ''),
                                  case when p_actor is null then 'system' else 'requester_overdue' end)
   where id = p_proposal_id
  returning * into prop;

  perform public.inquiry_reevaluate(inq.id);
  return jsonb_build_object('result', 'ok', 'proposal', to_jsonb(prop));
end;
$$;
-- ============================================================================
-- 10. EXECUTE: Supabase's default privileges grant every new public function to
--    anon/authenticated. Trigger functions and the slots helper's internals are callable by
--    nobody over /rpc; the RPCs (and the helper, which the service-role views read) by
--    service_role only. Replaced functions keep their existing grants (create or replace).
-- ============================================================================
revoke execute on function
  public.bundle_insyt_publishable(text, text),
  public.insyts_proposal_kind_sync(),
  public.inquiry_proposal_lines_guard(),
  public.inquiry_proposal_lines_sync(),
  public.insyts_bundle_freeze(),
  public.insyt_attachments_bundle_freeze(),
  public.insyts_bundle_version(),
  public.inquiry_proposals_bundle_status(),
  public.inquiries_bundle_drafts_release(),
  public.inquiries_bundle_checkout_guard(),
  public.inquiry_bundle_checkout_open(uuid)
  from public, anon, authenticated, service_role;
revoke execute on function
  public.inquiry_proposal_slots(public.inquiry_proposals),
  public.submit_bundle_proposal(uuid, uuid, text, jsonb, jsonb, integer, uuid, text, text, text),
  public.update_bundle_lines(uuid, uuid, jsonb, text, jsonb, text, text, boolean, uuid),
  public.bundle_checkout_lock(uuid, uuid, integer),
  public.bundle_checkout_release(uuid, text),
  public.bundle_settle(text, uuid, text, uuid, boolean, jsonb, jsonb, jsonb, timestamptz)
  from public, anon, authenticated;
grant execute on function
  public.inquiry_proposal_slots(public.inquiry_proposals),
  public.submit_bundle_proposal(uuid, uuid, text, jsonb, jsonb, integer, uuid, text, text, text),
  public.update_bundle_lines(uuid, uuid, jsonb, text, jsonb, text, text, boolean, uuid),
  public.bundle_checkout_lock(uuid, uuid, integer),
  public.bundle_checkout_release(uuid, text),
  public.bundle_settle(text, uuid, text, uuid, boolean, jsonb, jsonb, jsonb, timestamptz)
  to service_role;
commit;
