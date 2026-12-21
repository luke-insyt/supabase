// GET-539 — bundle mode in the create pipeline (feature: inquiries/bundle-feature.md §3.1).
//
// A bundle insyt is written BEFORE the proposal: the Insyter writes N private drafts for an
// inquiry (insyts.bundle_inquiry_id), then lists them on one `kind='bundle'` proposal
// (inquiry_proposal_lines; the lines trigger sets insyts.inquiry_proposal_id). The requester's
// payment is what publishes them (RN server, bundle_settle), so here:
//   * save_draft is the only write: gated on the inquiry still taking proposals (an existing
//     draft: on the inquiry being live, so an expired or full one doesn't strand it), refused while
//     the listing bundle is in checkout or the insyt is frozen (bought, DD-12), never priced
//     (the line holds the price), and it stores the derived fields publish would have set;
//   * submit is refused before any publish step;
//   * a listed draft can't be discarded; bundle drafts stay out of the general drafts list;
//   * an edit of a bought bundle insyt skips the proposal-price rule (its proposal price is the
//     bundle TOTAL), but keeps the GET-459 €0 lock of a released open-mode insyt.
// Separate from index.ts because index.ts calls Deno.serve on load, so it can't be imported by
// a test.
import type { SupabaseClient } from 'https://esm.sh/@supabase/supabase-js@2'
import { inquiryPrice, privateEditFields, type InquiryPrice } from './inquiry.ts'

// Untyped schema: the generated types aren't in this repo.
// deno-lint-ignore no-explicit-any
type Svc = SupabaseClient<any>

export type Refusal = { status: number; body: Record<string, unknown> }

const uuidRe = /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/

export const BUNDLE_PUBLISH_REFUSAL: Refusal = {
  status: 409,
  body: {
    error: 'bundle_draft_publishes_on_payment',
    message: 'This insyt is written for a bundle proposal: it’s published when the requester pays for it.',
  },
}

export const CHECKOUT_IN_PROGRESS_MESSAGE = 'The requester is paying right now; try again in a few minutes.'
export const EDIT_FROZEN_MESSAGE =
  'This insyt was bought in a bundle: its title, Preview, body and read time can’t change for now.'

// ── Classification ──────────────────────────────────────────────────────────

export type BundleRowFields = {
  bundle_inquiry_id?: string | null
  inquiry_proposal_id?: string | null
  inquiry_proposal_kind?: string | null
}

// A bundle insyt: a private draft written for an inquiry, or an insyt listed on (or bought
// through) a bundle proposal. insyts.inquiry_proposal_kind mirrors the proposal's kind
// (insyts_proposal_kind_sync); proposalKind covers a proposal read on its own.
export function isBundleInsyt(row: BundleRowFields | null | undefined, proposalKind?: string | null): boolean {
  return !!row?.bundle_inquiry_id || row?.inquiry_proposal_kind === 'bundle' || proposalKind === 'bundle'
}

export type InquiryMode = 'bundle' | 'outline' | 'none'

// What an action works in: bundle mode (the row or the asked proposal is a bundle's, or the body
// starts a bundle draft with bundle_inquiry_id), an outline delivery (GET-328), or neither.
export function inquiryMode(
  row: BundleRowFields | null | undefined,
  asked: { bundle_inquiry_id?: string | null; inquiry_proposal_id?: string | null },
  proposalKind?: string | null,
): InquiryMode {
  if (isBundleInsyt(row, proposalKind) || String(asked.bundle_inquiry_id || '').trim()) return 'bundle'
  if (row?.inquiry_proposal_id || String(asked.inquiry_proposal_id || '').trim()) return 'outline'
  return 'none'
}

// timestamptz as PostgREST sends it: an ISO string, or 'infinity' (the Phase 1 freeze, DD-15).
export function isFuture(ts: string | null | undefined, now: Date): boolean {
  if (ts == null || ts === '' || ts === '-infinity') return false
  if (ts === 'infinity') return true
  const t = Date.parse(ts)
  return Number.isFinite(t) && t > now.getTime()
}

// ── The bundle context resolveInquiry hands back ───────────────────────────

export type BundleContext = {
  bundle: true
  // The inquiry the insyt is written for (the row's, the listing proposal's, or the body's).
  inquiryId: string | null
  // save_draft with bundle_inquiry_id and no insyt_id: the private draft is created.
  isNew: boolean
  // The listing proposal, when the insyt is on one (it's the caller's: loadOwnProposal).
  proposal: { id: string; status: string; checkout_locked_until: string | null } | null
  editFrozenUntil: string | null
  // GET-459 §5: a released open-mode insyt is €0 for good (bundle_settle releases open lines).
  priceLocked: boolean
  // The stored price_eur (cents), kept when an edit omits the price.
  storedPriceCents: number | null
}

export type BundlePlan =
  | { ok: false; refusal: Refusal }
  | { ok: true; kind: 'save_draft'; inquiryId: string; fields: Record<string, unknown> }
  | { ok: true; kind: 'edit'; price: Extract<InquiryPrice, { ok: true }> }

// While the bundle is in checkout (bundle_checkout_lock), or the insyt is frozen, the save
// would be refused by the triggers anyway (insyts_bundle_version / insyts_bundle_freeze);
// this answers first, with words.
export function bundleSaveRefusal(ctx: Pick<BundleContext, 'proposal' | 'editFrozenUntil'>, now: Date): Refusal | null {
  if (isFuture(ctx.proposal?.checkout_locked_until, now)) {
    return { status: 409, body: { error: 'checkout_in_progress', message: CHECKOUT_IN_PROGRESS_MESSAGE } }
  }
  if (isFuture(ctx.editFrozenUntil, now)) {
    return { status: 409, body: { error: 'edit_frozen', message: EDIT_FROZEN_MESSAGE, frozen_until: ctx.editFrozenUntil } }
  }
  return null
}

// A content edit of a frozen (bought) bundle insyt (B-S6-AC7). Price, tags and sport still edit.
export function freezeRefusal(
  stored: { edit_frozen_until?: string | null },
  contentChanged: boolean,
  now: Date,
): Refusal | null {
  if (!contentChanged || !isFuture(stored.edit_frozen_until, now)) return null
  return { status: 409, body: { error: 'edit_frozen', message: EDIT_FROZEN_MESSAGE, frozen_until: stored.edit_frozen_until } }
}

// The price of an edit of a bought bundle insyt. Not the proposal's (inquiryPrice would force
// the bundle total): the Insyter's own, as on any insyt — the stored one when the body omits
// it (the bundle editor has no price field) — except a released open-mode insyt, €0 for good.
export function bundleEditPrice(
  ctx: Pick<BundleContext, 'priceLocked' | 'storedPriceCents'>,
  payload: { price_cents?: number; is_free?: boolean },
): InquiryPrice {
  if (ctx.priceLocked) return inquiryPrice({ price_cents: 0, price_locked: true }, payload)
  if (payload.is_free) return { ok: true, price_cents: 0, is_free: true }
  const cents = payload.price_cents != null ? Number(payload.price_cents) : Number(ctx.storedPriceCents || 0)
  return { ok: true, price_cents: cents, is_free: false }
}

// What bundle mode does with an action. The inquiry gate (bundleInquiryRefusal) is the caller's
// next step for save_draft: it needs the database.
export function planBundleAction(
  action: string,
  ctx: BundleContext,
  payload: {
    cover?: { bucket?: string; path?: string } | null
    full_text?: string
    description?: string
    price_cents?: number
    is_free?: boolean
  },
  now: Date,
): BundlePlan {
  if (action === 'submit') return { ok: false, refusal: BUNDLE_PUBLISH_REFUSAL }
  if (action === 'update_published' || action === 'confirm_update') {
    const price = bundleEditPrice(ctx, payload)
    if (!price.ok) return { ok: false, refusal: { status: price.status, body: price.body } }
    return { ok: true, kind: 'edit', price }
  }
  if (action !== 'save_draft') {
    return { ok: false, refusal: { status: 400, body: { error: `Unsupported action for a bundle insyt: ${action}` } } }
  }
  const refused = bundleSaveRefusal(ctx, now)
  if (refused) return { ok: false, refusal: refused }
  if (!ctx.inquiryId) {
    return { ok: false, refusal: { status: 409, body: { error: 'This insyt isn’t written for an inquiry.' } } }
  }
  return {
    ok: true,
    kind: 'save_draft',
    inquiryId: ctx.inquiryId,
    fields: {
      // Publish never runs for a bundle draft, so the save stores what it would derive: the
      // read time (B-S1-AC2, listed on the line) and the public cover URL (privateEditFields,
      // the same functions publishPrivate uses).
      ...privateEditFields(payload),
      visibility: 'private',
      ...(ctx.isNew ? { bundle_inquiry_id: ctx.inquiryId } : {}),
    },
  }
}

// ── The inquiry gate (the same rule submitProposal uses) ───────────────────

export type GateInquiry = {
  status: string
  open_until: string | null
  insyts_wanted: number | null
  audience: string | null
  requester_auth_user_id: string | null
}

// E1 (inquiries-rules.ts canReceiveProposals): open / in progress, not expired, a free slot.
export function canReceiveProposals(inq: GateInquiry, filled: number, now: Date): boolean {
  const open = inq.status === 'open' || inq.status === 'in_progress'
  const t = inq.open_until ? Date.parse(inq.open_until) : NaN
  const expired = Number.isFinite(t) && t < now.getTime()
  const free = inq.insyts_wanted == null || filled < inq.insyts_wanted
  return open && !expired && free
}

// Filled slots (inquiry_proposal_slots): a bundle fills one per line, an outline proposal one.
export function filledSlots(
  rows: ReadonlyArray<{ status: string; kind?: string | null; inquiry_proposal_lines?: { count: number }[] | null }>,
): number {
  const FILLED = new Set(['accepted', 'delivering', 'delivered'])
  return rows
    .filter((r) => FILLED.has(r.status))
    .reduce((n, r) => n + (r.kind === 'bundle' ? Number(r.inquiry_proposal_lines?.[0]?.count ?? 0) : 1), 0)
}

// Live = still open or in progress (a takedown is `unpublished`), whatever its "Open until" or
// its free slots. Expiry is derived, never written, so nothing releases an expired inquiry's
// bundle drafts (the migration's 7b releases them on complete / archive / unpublish / takedown).
export function isLiveInquiry(inq: Pick<GateInquiry, 'status'>): boolean {
  return inq.status === 'open' || inq.status === 'in_progress'
}

// submitProposal's answers: not visible → 404, own → 409, not taking proposals → 409.
// (The caller is an Insyter: index.ts refuses a non-creator before any action.)
// `existing`: saving a bundle draft that already exists. It only needs the inquiry live — an
// expired or full inquiry would otherwise strand it (it can't be saved, listed or released);
// it stays a private bundle draft, listable again if the requester extends "Open until" or a
// slot frees up. Creating a new bundle draft still needs the inquiry to take proposals.
export function bundleWriteRefusal(
  inq: GateInquiry | null,
  ctx: { authUserId: string; isTarget: boolean; filled: number; now: Date; existing?: boolean },
): Refusal | null {
  if (!inq || inq.status === 'draft') return { status: 404, body: { error: 'Not found' } }
  if (inq.requester_auth_user_id === ctx.authUserId) {
    return { status: 409, body: { error: 'You can’t write insyts for your own inquiry.' } }
  }
  if (inq.audience === 'specific' && !ctx.isTarget) return { status: 404, body: { error: 'Not found' } }
  const open = ctx.existing ? isLiveInquiry(inq) : canReceiveProposals(inq, ctx.filled, ctx.now)
  if (!open) {
    return { status: 409, body: { error: 'This inquiry isn’t taking new proposals.' } }
  }
  return null
}

export async function bundleInquiryRefusal(
  svc: Svc,
  inquiryId: string,
  authUserId: string,
  now: Date,
  opts: { existing?: boolean } = {},
): Promise<Refusal | null> {
  if (!uuidRe.test(inquiryId)) return { status: 400, body: { error: 'bundle_inquiry_id must be a UUID' } }
  const { data, error } = await svc
    .from('inquiries')
    .select('id, status, open_until, insyts_wanted, audience, requester_auth_user_id')
    .eq('id', inquiryId)
    .maybeSingle()
  if (error) return { status: 500, body: { error: error.message } }
  const inq = (data as GateInquiry | null) ?? null
  if (!inq) return bundleWriteRefusal(null, { authUserId, isTarget: false, filled: 0, now })
  const [props, target] = await Promise.all([
    svc
      .from('inquiry_proposals')
      .select('status, kind, inquiry_proposal_lines(count)')
      .eq('inquiry_id', inquiryId)
      .in('status', ['accepted', 'delivering', 'delivered']),
    inq.audience === 'specific'
      ? svc
        .from('inquiry_targets')
        .select('inquiry_id')
        .eq('inquiry_id', inquiryId)
        .eq('creator_auth_user_id', authUserId)
        .maybeSingle()
      : Promise.resolve({ data: null, error: null }),
  ])
  if (props.error) return { status: 500, body: { error: props.error.message } }
  if (target.error) return { status: 500, body: { error: target.error.message } }
  return bundleWriteRefusal(inq, {
    authUserId,
    isTarget: !!target.data,
    filled: filledSlots((props.data as Parameters<typeof filledSlots>[0] | null) ?? []),
    now,
    existing: opts.existing,
  })
}

// ── submit: refused before any publish step ─────────────────────────────────

// Runs first on a submit (before the agreement / rules checks and the tag resolution, which may
// write vocabulary), so a bundle insyt never reaches the publish pipeline nor publishPrivate.
// null = not a bundle insyt, go on.
export async function bundleSubmitRefusal(
  svc: Svc,
  payload: { insyt_id?: string; inquiry_proposal_id?: string; bundle_inquiry_id?: string },
  authUserId: string,
): Promise<Refusal | null> {
  if (String(payload.bundle_inquiry_id || '').trim()) return BUNDLE_PUBLISH_REFUSAL
  const ref = String(payload.insyt_id || '').trim()
  if (uuidRe.test(ref)) {
    const { data, error } = await svc
      .from('insyts')
      .select('bundle_inquiry_id, inquiry_proposal_id, inquiry_proposal_kind')
      .eq('id', ref)
      .maybeSingle()
    if (error) return { status: 500, body: { error: error.message } }
    if (isBundleInsyt(data as BundleRowFields | null)) return BUNDLE_PUBLISH_REFUSAL
  }
  const asked = String(payload.inquiry_proposal_id || '').trim()
  if (uuidRe.test(asked)) {
    const { data, error } = await svc
      .from('inquiry_proposals')
      .select('kind')
      .eq('id', asked)
      .eq('insyter_auth_user_id', authUserId)
      .maybeSingle()
    if (error) return { status: 500, body: { error: error.message } }
    if ((data as { kind?: string } | null)?.kind === 'bundle') return BUNDLE_PUBLISH_REFUSAL
  }
  return null
}

// ── discard / drafts lists / load by id ─────────────────────────────────────

// B-S1-AC3: a listed bundle insyt (on a pending bundle) can't be deleted — the line would lose
// it. Withdraw the proposal or drop the line first. Outline inquiry drafts are unchanged.
export function discardRefusal(row: BundleRowFields): Refusal | null {
  if (!isBundleInsyt(row) || !row.inquiry_proposal_id) return null
  return {
    status: 409,
    body: {
      error: 'bundle_insyt_listed',
      message: 'This insyt is on your bundle proposal. Remove it from the bundle, or withdraw the proposal, first.',
    },
  }
}

// The general drafts (resume banner, drafts list): not an inquiry delivery's draft (GET-328,
// it resumes from the proposal), not a bundle draft (it lives in the inquiry's panel).
export function generalDrafts<Q extends { is(column: string, value: null): Q }>(q: Q): Q {
  return q.is('inquiry_proposal_id', null).is('bundle_inquiry_id', null)
}

// The same ownership rule as index.ts assertOwner.
export function ownsRow(
  row: { creator_auth_user_id?: string | null; creator_email?: string | null },
  authUserId: string,
  creatorEmail: string,
): boolean {
  return (
    (!!row.creator_auth_user_id && row.creator_auth_user_id === authUserId) ||
    (!!row.creator_email && row.creator_email.toLowerCase() === creatorEmail.toLowerCase())
  )
}

// load_draft {insyt_id}: one of the caller's drafts, with its attachments (to edit a bundle
// draft). Someone else's id answers like a missing one.
export async function loadDraftById(
  svc: Svc,
  insytId: string,
  authUserId: string,
  creatorEmail: string,
): Promise<Refusal> {
  if (!uuidRe.test(insytId)) return { status: 400, body: { error: 'insyt_id must be a UUID' } }
  const { data, error } = await svc
    .from('insyts')
    .select('*, insyt_attachments(*)')
    .eq('id', insytId)
    .eq('status', 'draft')
    .maybeSingle()
  if (error) return { status: 500, body: { error: error.message } }
  const row = data as ({ creator_auth_user_id?: string | null; creator_email?: string | null } & Record<string, unknown>) | null
  if (!row || !ownsRow(row, authUserId, creatorEmail)) return { status: 404, body: { error: 'Draft not found' } }
  return { status: 200, body: { draft: row } }
}
