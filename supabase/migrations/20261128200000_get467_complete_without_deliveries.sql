-- GET-467 follow-up (D1, product owner 2026-11-28) — "Mark as complete" works with or without
-- deliveries. Before, inquiry_close_by_requester refused with `nothing_delivered` when no proposal
-- was delivered, which left the requester no way to end such an inquiry (Archive keeps accepted
-- proposals standing; Unpublish keeps everything standing).
--
-- Same function, minus that refusal. Everything else is unchanged: the owner check under the
-- inquiry lock, the status refusals, the `delivering` guard, the P0467 race re-check and the
-- cancellations. With nothing delivered the close just cancels submitted + accepted proposals
-- (inquiry_closed) and returns delivered = 0, bought = 0.
--
-- Backwards compatible: the current server still maps `nothing_delivered`, which this function no
-- longer returns, so this can be applied ahead of the server deploy.

begin;
set local lock_timeout      = '3s';
set local statement_timeout = '30s';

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

  select count(*) filter (where status = 'delivered')
    into v_delivered
    from public.inquiry_proposals
   where inquiry_id = p_inquiry_id;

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
       and not public.inquiry_delivery_bought(p.insyt_id, p_requester)
    returning p.id, p.insyter_auth_user_id, p.insyt_id
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'proposal_id', c.id, 'insyter_auth_user_id', c.insyter_auth_user_id,
           'was', 'delivered', 'insyt_id', c.insyt_id)), '[]'::jsonb)
    into v_unbought
    from c;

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
  'bought → cancelled (inquiry_closed_delivered). Raises P0467 when a delivery was claimed '
  'meanwhile. service_role only.';

revoke execute on function public.inquiry_close_by_requester(uuid, uuid) from public, anon, authenticated;
grant execute on function public.inquiry_close_by_requester(uuid, uuid) to service_role;

commit;
