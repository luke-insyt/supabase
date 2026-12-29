// GET-539 — bundle mode in the create pipeline (bundle.ts).
// Run: deno test --allow-env --allow-read supabase/functions/submit-create-insyt/
import { assertEquals } from 'https://deno.land/std@0.224.0/assert/mod.ts'
import {
  BUNDLE_PUBLISH_REFUSAL,
  type BundleContext,
  bundleEditPrice,
  bundleInquiryRefusal,
  bundleSaveRefusal,
  bundleSubmitRefusal,
  bundleWriteRefusal,
  canReceiveProposals,
  discardRefusal,
  filledSlots,
  freezeRefusal,
  generalDrafts,
  inquiryMode,
  isBundleInsyt,
  isFuture,
  loadDraftById,
  planBundleAction,
} from './bundle.ts'
import { inquiryPrice, readTimeMin } from './inquiry.ts'

const NOW = new Date('2026-12-21T12:00:00Z')
const LATER = '2026-12-21T12:30:00Z'
const EARLIER = '2026-12-21T11:30:00Z'
const INQ = '11111111-1111-4111-8111-111111111111'
const ME = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
const OTHER = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'
const DRAFT = 'dddddddd-dddd-4ddd-8ddd-dddddddddddd'
const PROP = 'cccccccc-cccc-4ccc-8ccc-cccccccccccc'

const ctx = (over: Partial<BundleContext> = {}): BundleContext => ({
  bundle: true,
  inquiryId: INQ,
  isNew: false,
  proposal: null,
  editFrozenUntil: null,
  priceLocked: false,
  storedPriceCents: null,
  ...over,
})

// A minimal PostgREST stand-in: eq / is / in filters over in-memory rows, maybeSingle, await.
type Row = Record<string, unknown>
function fakeSvc(tables: Record<string, Row[]>) {
  const calls: { table: string; filters: string[] }[] = []
  const from = (table: string) => {
    const filters: ((r: Row) => boolean)[] = []
    const seen: string[] = []
    calls.push({ table, filters: seen })
    const result = () => ({ data: (tables[table] || []).filter((r) => filters.every((f) => f(r))), error: null })
    const q = {
      select: () => q,
      eq: (c: string, v: unknown) => (seen.push(`eq:${c}`), filters.push((r) => r[c] === v), q),
      is: (c: string, v: null) => (seen.push(`is:${c}`), filters.push((r) => (r[c] ?? null) === v), q),
      in: (c: string, vs: unknown[]) => (seen.push(`in:${c}`), filters.push((r) => vs.includes(r[c])), q),
      maybeSingle: () => Promise.resolve({ data: result().data[0] ?? null, error: null }),
      then: (ok: (v: unknown) => unknown, ko?: (e: unknown) => unknown) => Promise.resolve(result()).then(ok, ko),
    }
    return q
  }
  // deno-lint-ignore no-explicit-any
  return { svc: { from } as any, calls }
}

// ── Classifier ──────────────────────────────────────────────────────────────

Deno.test('classifier: bundle_inquiry_id, a bundle proposal (row kind or proposal kind), or a new bundle draft', () => {
  // an unlisted private bundle draft
  assertEquals(inquiryMode({ bundle_inquiry_id: INQ }, {}), 'bundle')
  // listed on a pending bundle (both set)
  assertEquals(inquiryMode({ bundle_inquiry_id: INQ, inquiry_proposal_id: PROP, inquiry_proposal_kind: 'bundle' }, {}), 'bundle')
  // bought: the proposal link alone, kind from the row or from the proposal read
  assertEquals(inquiryMode({ inquiry_proposal_id: PROP, inquiry_proposal_kind: 'bundle' }, {}), 'bundle')
  assertEquals(inquiryMode({ inquiry_proposal_id: PROP }, {}, 'bundle'), 'bundle')
  // save_draft with bundle_inquiry_id and no row yet
  assertEquals(inquiryMode(null, { bundle_inquiry_id: INQ }), 'bundle')
  // an outline delivery stays GET-328
  assertEquals(inquiryMode({ inquiry_proposal_id: PROP, inquiry_proposal_kind: 'outline' }, {}, 'outline'), 'outline')
  assertEquals(inquiryMode(null, { inquiry_proposal_id: PROP }, 'outline'), 'outline')
  // an ordinary insyt
  assertEquals(inquiryMode({ bundle_inquiry_id: null, inquiry_proposal_id: null }, {}), 'none')
  assertEquals(inquiryMode(null, { bundle_inquiry_id: '  ' }), 'none')
  assertEquals(isBundleInsyt(null), false)
})

Deno.test('isFuture: ISO times and the infinity freeze (DD-15) as PostgREST sends them', () => {
  assertEquals(isFuture(LATER, NOW), true)
  assertEquals(isFuture(EARLIER, NOW), false)
  assertEquals(isFuture('infinity', NOW), true)
  assertEquals(isFuture('-infinity', NOW), false)
  assertEquals(isFuture(null, NOW), false)
  assertEquals(isFuture('garbage', NOW), false)
})

// ── submit: the publish refusal ─────────────────────────────────────────────

Deno.test('submit: a bundle insyt is refused with 409 bundle_draft_publishes_on_payment', () => {
  const plan = planBundleAction('submit', ctx(), {}, NOW)
  assertEquals(plan, { ok: false, refusal: BUNDLE_PUBLISH_REFUSAL })
  assertEquals(BUNDLE_PUBLISH_REFUSAL.status, 409)
  assertEquals(BUNDLE_PUBLISH_REFUSAL.body.error, 'bundle_draft_publishes_on_payment')
})

Deno.test('bundleSubmitRefusal: refuses every way of naming a bundle insyt, before any publish step', async () => {
  const { svc } = fakeSvc({
    insyts: [
      { id: DRAFT, bundle_inquiry_id: INQ, inquiry_proposal_id: null, inquiry_proposal_kind: null },
      { id: 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee', bundle_inquiry_id: null, inquiry_proposal_id: PROP, inquiry_proposal_kind: 'bundle' },
      { id: 'ffffffff-ffff-4fff-8fff-ffffffffffff', bundle_inquiry_id: null, inquiry_proposal_id: null, inquiry_proposal_kind: null },
    ],
    inquiry_proposals: [{ id: PROP, kind: 'bundle', insyter_auth_user_id: ME }],
  })
  assertEquals(await bundleSubmitRefusal(svc, { bundle_inquiry_id: INQ }, ME), BUNDLE_PUBLISH_REFUSAL)
  assertEquals(await bundleSubmitRefusal(svc, { insyt_id: DRAFT }, ME), BUNDLE_PUBLISH_REFUSAL)
  assertEquals(await bundleSubmitRefusal(svc, { insyt_id: 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee' }, ME), BUNDLE_PUBLISH_REFUSAL)
  assertEquals(await bundleSubmitRefusal(svc, { inquiry_proposal_id: PROP }, ME), BUNDLE_PUBLISH_REFUSAL)
  // an ordinary draft, a brand-new publish, and someone else's proposal id go on unchanged
  assertEquals(await bundleSubmitRefusal(svc, { insyt_id: 'ffffffff-ffff-4fff-8fff-ffffffffffff' }, ME), null)
  assertEquals(await bundleSubmitRefusal(svc, {}, ME), null)
  assertEquals(await bundleSubmitRefusal(svc, { inquiry_proposal_id: PROP }, OTHER), null)
})

// ── save_draft ──────────────────────────────────────────────────────────────

Deno.test('save_draft: the read time is computed with the publish path\'s function', () => {
  const body = '<p>' + 'word '.repeat(401) + '</p>'
  const plan = planBundleAction('save_draft', ctx(), { full_text: body, description: 'two words' }, NOW)
  assertEquals(plan.ok && plan.kind === 'save_draft' && plan.fields.read_time_min, readTimeMin(body, 'two words'))
  assertEquals(plan.ok && plan.kind === 'save_draft' && plan.fields.read_time_min, 3)
  // an empty body still stores the floor
  const empty = planBundleAction('save_draft', ctx(), {}, NOW)
  assertEquals(empty.ok && empty.kind === 'save_draft' && empty.fields.read_time_min, 1)
})

Deno.test('save_draft: a new bundle draft is private and tied to its inquiry; an update keeps its link', () => {
  const created = planBundleAction('save_draft', ctx({ isNew: true }), {}, NOW)
  assertEquals(created.ok && created.kind === 'save_draft' && created.fields.visibility, 'private')
  assertEquals(created.ok && created.kind === 'save_draft' && created.fields.bundle_inquiry_id, INQ)
  assertEquals(created.ok && created.kind === 'save_draft' && created.inquiryId, INQ)
  const updated = planBundleAction('save_draft', ctx({ isNew: false }), {}, NOW)
  assertEquals(updated.ok && updated.kind === 'save_draft' && 'bundle_inquiry_id' in updated.fields, false)
})

Deno.test('save_draft: no price refusal — any price or is_free passes, where the proposal rule would refuse', () => {
  for (const payload of [{ price_cents: 999 }, { is_free: true }, { price_cents: 0 }, {}]) {
    const plan = planBundleAction('save_draft', ctx({ proposal: { id: PROP, status: 'submitted', checkout_locked_until: null } }), payload, NOW)
    assertEquals(plan.ok, true)
    // the fields never carry a price: the line holds it
    assertEquals(plan.ok && plan.kind === 'save_draft' && 'price_eur' in plan.fields, false)
  }
  // what inquiryPrice would have done with the bundle total
  assertEquals(inquiryPrice({ price_cents: 5000 }, { price_cents: 999 }).ok, false)
})

Deno.test('save_draft: 409 while the listing bundle is in checkout, or the insyt is frozen', () => {
  const locked = planBundleAction('save_draft', ctx({ proposal: { id: PROP, status: 'submitted', checkout_locked_until: LATER } }), {}, NOW)
  assertEquals(locked.ok, false)
  assertEquals(!locked.ok && locked.refusal.status, 409)
  assertEquals(!locked.ok && locked.refusal.body.error, 'checkout_in_progress')
  assertEquals(!locked.ok && locked.refusal.body.message, 'The requester is paying right now; try again in a few minutes.')

  for (const until of [LATER, 'infinity']) {
    const frozen = planBundleAction('save_draft', ctx({ editFrozenUntil: until }), {}, NOW)
    assertEquals(!frozen.ok && frozen.refusal.status, 409)
    assertEquals(!frozen.ok && frozen.refusal.body.error, 'edit_frozen')
  }

  // an expired lock or freeze no longer blocks
  assertEquals(bundleSaveRefusal({ proposal: { id: PROP, status: 'submitted', checkout_locked_until: EARLIER }, editFrozenUntil: EARLIER }, NOW), null)
})

Deno.test('save_draft: the inquiry gate mirrors submitProposal (404 / own / not taking proposals)', () => {
  const inq = { status: 'open', open_until: null, insyts_wanted: 3, audience: 'all_insyters', requester_auth_user_id: OTHER }
  const c = { authUserId: ME, isTarget: false, filled: 0, now: NOW }
  assertEquals(bundleWriteRefusal(inq, c), null)
  assertEquals(bundleWriteRefusal(null, c)?.status, 404)
  assertEquals(bundleWriteRefusal({ ...inq, status: 'draft' }, c)?.status, 404)
  assertEquals(bundleWriteRefusal({ ...inq, requester_auth_user_id: ME }, c)?.status, 409)
  assertEquals(bundleWriteRefusal({ ...inq, audience: 'specific' }, c)?.status, 404)
  assertEquals(bundleWriteRefusal({ ...inq, audience: 'specific' }, { ...c, isTarget: true }), null)
  assertEquals(bundleWriteRefusal({ ...inq, status: 'completed' }, c)?.status, 409)
  assertEquals(bundleWriteRefusal({ ...inq, status: 'in_progress' }, c), null)
  assertEquals(bundleWriteRefusal({ ...inq, open_until: EARLIER }, c)?.status, 409)
  assertEquals(bundleWriteRefusal(inq, { ...c, filled: 3 })?.status, 409)
  assertEquals(canReceiveProposals({ ...inq, insyts_wanted: null }, 500, NOW), true)
})

Deno.test('save_draft of an EXISTING bundle draft: only needs the inquiry live, so expiry / full don\'t strand it', () => {
  const inq = { status: 'open', open_until: null, insyts_wanted: 3, audience: 'all_insyters', requester_auth_user_id: OTHER }
  const c = { authUserId: ME, isTarget: false, filled: 0, now: NOW, existing: true }
  assertEquals(bundleWriteRefusal({ ...inq, open_until: EARLIER }, c), null, 'expired')
  assertEquals(bundleWriteRefusal(inq, { ...c, filled: 3 }), null, 'full')
  assertEquals(bundleWriteRefusal({ ...inq, status: 'in_progress', open_until: EARLIER }, c), null)
  // Not live: the migration's 7b has released its unlisted drafts; a listed one waits for its proposal.
  for (const status of ['unpublished', 'completed', 'archived']) {
    assertEquals(bundleWriteRefusal({ ...inq, status }, c)?.status, 409, status)
  }
  // Visibility and ownership are unchanged.
  assertEquals(bundleWriteRefusal({ ...inq, requester_auth_user_id: ME }, c)?.status, 409)
  assertEquals(bundleWriteRefusal({ ...inq, audience: 'specific' }, c)?.status, 404)
  // A NEW bundle draft still needs the inquiry to take proposals.
  assertEquals(bundleWriteRefusal({ ...inq, open_until: EARLIER }, { ...c, existing: false })?.status, 409)
  assertEquals(bundleWriteRefusal(inq, { ...c, existing: false, filled: 3 })?.status, 409)
})

Deno.test('filledSlots: a bundle fills one slot per line, an outline proposal one; only filled statuses', () => {
  assertEquals(
    filledSlots([
      { status: 'delivered', kind: 'bundle', inquiry_proposal_lines: [{ count: 3 }] },
      { status: 'accepted', kind: 'outline', inquiry_proposal_lines: [{ count: 0 }] },
      { status: 'delivering' },
      { status: 'submitted', kind: 'bundle', inquiry_proposal_lines: [{ count: 5 }] },
      { status: 'declined', kind: 'outline' },
    ]),
    5,
  )
})

Deno.test('bundleInquiryRefusal: reads the inquiry, the target row and the filled slots', async () => {
  const base = { id: INQ, status: 'open', open_until: null, insyts_wanted: 3, audience: 'all_insyters', requester_auth_user_id: OTHER }
  const full = fakeSvc({
    inquiries: [base],
    inquiry_proposals: [{ inquiry_id: INQ, status: 'delivered', kind: 'bundle', inquiry_proposal_lines: [{ count: 3 }] }],
  })
  assertEquals((await bundleInquiryRefusal(full.svc, INQ, ME, NOW))?.status, 409)
  const open = fakeSvc({ inquiries: [base], inquiry_proposals: [] })
  assertEquals(await bundleInquiryRefusal(open.svc, INQ, ME, NOW), null)
  const targeted = fakeSvc({
    inquiries: [{ ...base, audience: 'specific' }],
    inquiry_proposals: [],
    inquiry_targets: [{ inquiry_id: INQ, creator_auth_user_id: ME }],
  })
  assertEquals(await bundleInquiryRefusal(targeted.svc, INQ, ME, NOW), null)
  assertEquals((await bundleInquiryRefusal(targeted.svc, INQ, OTHER, NOW))?.status, 409) // OTHER is the requester
  assertEquals((await bundleInquiryRefusal(open.svc, 'not-a-uuid', ME, NOW))?.status, 400)
  assertEquals((await bundleInquiryRefusal(fakeSvc({ inquiries: [] }).svc, INQ, ME, NOW))?.status, 404)
  // An existing draft on a full or expired inquiry still saves.
  assertEquals(await bundleInquiryRefusal(full.svc, INQ, ME, NOW, { existing: true }), null)
  const expired = fakeSvc({ inquiries: [{ ...base, open_until: EARLIER }], inquiry_proposals: [] })
  assertEquals((await bundleInquiryRefusal(expired.svc, INQ, ME, NOW))?.status, 409)
  assertEquals(await bundleInquiryRefusal(expired.svc, INQ, ME, NOW, { existing: true }), null)
})

// ── edits of a bought bundle insyt ──────────────────────────────────────────

Deno.test('update_published / confirm_update: no proposal price — the Insyter\'s own, stored when omitted', () => {
  for (const action of ['update_published', 'confirm_update']) {
    const plan = planBundleAction(action, ctx({ storedPriceCents: 1500 }), { price_cents: 2200 }, NOW)
    assertEquals(plan, { ok: true, kind: 'edit', price: { ok: true, price_cents: 2200, is_free: false } })
  }
  assertEquals(bundleEditPrice({ priceLocked: false, storedPriceCents: 1500 }, {}), { ok: true, price_cents: 1500, is_free: false })
  assertEquals(bundleEditPrice({ priceLocked: false, storedPriceCents: 1500 }, { is_free: true }), { ok: true, price_cents: 0, is_free: true })
  // a released open-mode line stays €0 for good (GET-459 §5)
  assertEquals(bundleEditPrice({ priceLocked: true, storedPriceCents: 0 }, {}), { ok: true, price_cents: 0, is_free: true })
  assertEquals(bundleEditPrice({ priceLocked: true, storedPriceCents: 0 }, { price_cents: 900 }).ok, false)
})

Deno.test('freezeRefusal: a content edit of a frozen insyt → 409; a non-content edit or an ended freeze passes', () => {
  assertEquals(freezeRefusal({ edit_frozen_until: 'infinity' }, true, NOW)?.status, 409)
  assertEquals(freezeRefusal({ edit_frozen_until: LATER }, true, NOW)?.body.error, 'edit_frozen')
  assertEquals(freezeRefusal({ edit_frozen_until: 'infinity' }, false, NOW), null)
  assertEquals(freezeRefusal({ edit_frozen_until: EARLIER }, true, NOW), null)
  // an ordinary insyt (null) is never frozen
  assertEquals(freezeRefusal({ edit_frozen_until: null }, true, NOW), null)
})

// ── load_draft {insyt_id} ───────────────────────────────────────────────────

Deno.test('load_draft {insyt_id}: the owner gets the row with its attachments; anyone else a 404', async () => {
  const att = [{ kind: 'thumbnail', bucket: 'insyt-thumbnails', storage_path: `${ME}/c/cover.jpg` }]
  const { svc } = fakeSvc({
    insyts: [
      { id: DRAFT, status: 'draft', creator_auth_user_id: ME, creator_email: 'me@x.io', bundle_inquiry_id: INQ, insyt_attachments: att },
      { id: PROP, status: 'live', creator_auth_user_id: ME, creator_email: 'me@x.io' },
    ],
  })
  const mine = await loadDraftById(svc, DRAFT, ME, 'me@x.io')
  assertEquals(mine.status, 200)
  assertEquals((mine.body.draft as Row).id, DRAFT)
  assertEquals((mine.body.draft as Row).insyt_attachments, att)
  // matched by email too (assertOwner's rule), case-insensitively
  assertEquals((await loadDraftById(svc, DRAFT, OTHER, 'ME@x.io')).status, 200)
  // someone else's draft answers like a missing one
  assertEquals(await loadDraftById(svc, DRAFT, OTHER, 'other@x.io'), { status: 404, body: { error: 'Draft not found' } })
  assertEquals((await loadDraftById(svc, 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee', ME, 'me@x.io')).status, 404)
  // only drafts
  assertEquals((await loadDraftById(svc, PROP, ME, 'me@x.io')).status, 404)
  assertEquals((await loadDraftById(svc, 'nope', ME, 'me@x.io')).status, 400)
})

// ── discard / drafts lists ──────────────────────────────────────────────────

Deno.test('discard: refused while the bundle insyt is listed; allowed once it isn\'t; outline drafts unchanged', () => {
  const listed = discardRefusal({ bundle_inquiry_id: INQ, inquiry_proposal_id: PROP, inquiry_proposal_kind: 'bundle' })
  assertEquals(listed?.status, 409)
  assertEquals(listed?.body.error, 'bundle_insyt_listed')
  // withdrawn / declined: the line is gone, the draft stays the Insyter's (B-S1-AC3)
  assertEquals(discardRefusal({ bundle_inquiry_id: INQ, inquiry_proposal_id: null, inquiry_proposal_kind: null }), null)
  // a GET-328 outline draft keeps today's behavior
  assertEquals(discardRefusal({ bundle_inquiry_id: null, inquiry_proposal_id: PROP, inquiry_proposal_kind: 'outline' }), null)
  assertEquals(discardRefusal({ bundle_inquiry_id: null, inquiry_proposal_id: null }), null)
})

Deno.test('list_drafts: bundle drafts (and outline inquiry drafts) are left out of the general list', async () => {
  const rows = [
    { id: 'general', status: 'draft', inquiry_proposal_id: null, bundle_inquiry_id: null },
    { id: 'bundle-unlisted', status: 'draft', inquiry_proposal_id: null, bundle_inquiry_id: INQ },
    { id: 'bundle-listed', status: 'draft', inquiry_proposal_id: PROP, bundle_inquiry_id: INQ },
    { id: 'outline', status: 'draft', inquiry_proposal_id: PROP, bundle_inquiry_id: null },
  ]
  const { svc, calls } = fakeSvc({ insyts: rows })
  const { data } = await generalDrafts(svc.from('insyts').select('*').eq('status', 'draft')) as { data: Row[] }
  assertEquals(data.map((r) => r.id), ['general'])
  assertEquals(calls[0].filters, ['eq:status', 'is:inquiry_proposal_id', 'is:bundle_inquiry_id'])
})
