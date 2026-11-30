-- GET-496 — Admin Stats · inquiries & proposals: two read-only admin views.
--
-- Design: webflow-app-documentation/features/admin-stats-inquiries/feature.md §2
-- Definitions: requirements.md §3 (normative).
--
-- THE THRESHOLDS LIVE ONLY HERE (3 days awaiting, 7 days late, 24 hours stuck, 7 days stale
-- draft). The RN server only head-counts and pages these views; it never re-derives a signal, so
-- a counter and the table it opens can never disagree (S4-AC2).
--
-- Both views are security_invoker and REVOKEd from anon/authenticated (pattern:
-- 20261114120000_get454_admin_user_crm.sql). The REVOKEs are load-bearing: Supabase's default
-- privileges grant every new public object to the API roles. Only the service role (the RN
-- server behind requireAdmin) reads them.
--
-- Idempotent: drop the dependent view first, then recreate both.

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
    ( p.status = 'submitted'
      and p.created_at < now() - interval '3 days'
      and i.status <> 'archived'
      and i.moderated_at is null
      and ( i.insyts_wanted is null
            or (select count(*) from public.inquiry_proposals t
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
