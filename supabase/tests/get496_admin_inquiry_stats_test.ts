// GET-496 — admin_inquiry_proposal_signals_v + admin_inquiry_stats_v, checked on a real Postgres
// (PGlite, in-process; no Docker, no network, no secrets).
//
// Runs 20261130120000_get496_admin_inquiry_stats.sql on a minimal stand-in of the tables the
// views read (users, inquiries, inquiry_proposals) — WITHOUT their triggers, so a stale draft's
// updated_at can be backdated — and asserts every threshold edge, the "still acceptable" rule,
// the cancelled split, bool_or roll-ups, expiry, the deleted-requester shape, the grants, and
// idempotency. Timestamps are relative to now() with a 1-minute margin because the views read
// now() themselves.
//
// Run (from the supabase repo root):
//   DENO_NO_PACKAGE_JSON=1 deno test -A supabase/tests/get496_admin_inquiry_stats_test.ts
// No local Deno?
//   DENO_NO_PACKAGE_JSON=1 npx -y deno@2.1.4 test -A --node-modules-dir=none supabase/tests/get496_admin_inquiry_stats_test.ts
import { assertEquals } from 'jsr:@std/assert@1'
import { PGlite } from 'npm:@electric-sql/pglite@0.2.17'

const migration = await Deno.readTextFile(
  new URL('../migrations/20261130120000_get496_admin_inquiry_stats.sql', import.meta.url),
)

// Supabase's default privileges are seeded BEFORE the migration: without them the REVOKE check
// below could never fail (a view nobody was granted is trivially unreadable).
const STAND_IN = `
create role anon; create role authenticated; create role service_role;
alter default privileges in schema public grant select on tables to anon, authenticated;
create table public.users (
  auth_user_id uuid unique,
  email varchar not null,
  display_name varchar);
create table public.inquiries (
  id uuid primary key default gen_random_uuid(),
  requester_auth_user_id uuid,
  status text not null default 'open',
  title text not null default 't',
  sport text, content_type text,
  is_anonymous boolean not null default false,
  insyts_wanted integer, insyts_wanted_min integer,
  open_until timestamptz,
  moderated_at timestamptz,
  published_at timestamptz,
  closed_by_requester_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now());
create table public.inquiry_proposals (
  id uuid primary key default gen_random_uuid(),
  inquiry_id uuid not null references public.inquiries (id),
  insyter_auth_user_id uuid,
  status text not null default 'submitted',
  price_cents integer, abstract text, insyt_id uuid,
  cancel_reason text,
  decided_at timestamptz, delivering_since timestamptz, owner_seen_at timestamptz,
  created_at timestamptz not null default now());
`

type Over = Record<string, string | number | boolean | null>

async function db() {
  const pg = new PGlite()
  await pg.exec(STAND_IN)
  await pg.exec(migration)
  // Values that are SQL expressions (now() - interval …) are passed as {sql: '…'}.
  const insert = async (table: string, row: Record<string, unknown>) => {
    const cols = Object.keys(row)
    const params: unknown[] = []
    const vals = cols.map((c) => {
      const v = row[c] as unknown
      if (v && typeof v === 'object' && 'sql' in (v as Record<string, unknown>)) return (v as { sql: string }).sql
      params.push(v)
      return `$${params.length}`
    })
    const sql = cols.length
      ? `insert into public.${table} (${cols.join(', ')}) values (${vals.join(', ')}) returning *`
      : `insert into public.${table} default values returning *`
    return (await pg.query<Record<string, unknown>>(sql, params)).rows[0]
  }
  const inquiry = async (over: Record<string, unknown> = {}) => (await insert('inquiries', over)).id as string
  const proposal = async (inquiryId: string, over: Record<string, unknown> = {}) =>
    (await insert('inquiry_proposals', { inquiry_id: inquiryId, ...over })).id as string
  const sig = async (proposalId: string) =>
    (await pg.query<Record<string, unknown>>(
      `select * from public.admin_inquiry_proposal_signals_v where id = $1`, [proposalId])).rows[0]
  const inq = async (inquiryId: string) =>
    (await pg.query<Record<string, unknown>>(
      `select * from public.admin_inquiry_stats_v where id = $1`, [inquiryId])).rows[0]
  return { pg, inquiry, proposal, sig, inq }
}

const ago = (spec: string) => ({ sql: `now() - interval '${spec}'` })
const JUST_OVER_3D = ago('3 days 1 minute')
const JUST_UNDER_3D = ago('2 days 23 hours 59 minutes')

Deno.test('awaiting: the 3-day edge', async () => {
  const { inquiry, proposal, sig } = await db()
  const q = await inquiry()
  assertEquals((await sig(await proposal(q, { created_at: JUST_OVER_3D }))).is_awaiting, true)
  assertEquals((await sig(await proposal(q, { created_at: JUST_UNDER_3D }))).is_awaiting, false)
})

Deno.test('awaiting: only while the requester can still accept', async () => {
  const { inquiry, proposal, sig } = await db()
  const awaiting = async (inq: Record<string, unknown>, setup?: (q: string) => Promise<void>) => {
    const q = await inquiry(inq)
    if (setup) await setup(q)
    return (await sig(await proposal(q, { created_at: JUST_OVER_3D }))).is_awaiting
  }
  assertEquals(await awaiting({ insyts_wanted: null }), true, 'unlimited (null wanted) has a free slot')
  assertEquals(await awaiting({ insyts_wanted: 1 }, async (q) => { await proposal(q, { status: 'accepted', decided_at: ago('1 day') }) }), false, 'full')
  assertEquals(await awaiting({ insyts_wanted: 2 }, async (q) => { await proposal(q, { status: 'delivered' }) }), true, 'one slot left')
  assertEquals(await awaiting({ insyts_wanted: 1 }, async (q) => { await proposal(q, { status: 'declined' }) }), true, 'declined does not take a slot')
  assertEquals(await awaiting({ status: 'archived' }), false, 'archived')
  assertEquals(await awaiting({ moderated_at: ago('1 day') }), false, 'taken down')
  assertEquals(await awaiting({ status: 'open', open_until: ago('1 day') }), true, 'expired still accepts')
  assertEquals(await awaiting({ status: 'unpublished' }), true, 'requester-unpublished still accepts')
})

Deno.test('unseen = awaiting and owner_seen_at is null', async () => {
  const { inquiry, proposal, sig } = await db()
  const q = await inquiry()
  assertEquals((await sig(await proposal(q, { created_at: JUST_OVER_3D }))).is_unseen, true)
  assertEquals((await sig(await proposal(q, { created_at: JUST_OVER_3D, owner_seen_at: ago('1 day') }))).is_unseen, false)
  assertEquals((await sig(await proposal(q, { created_at: JUST_UNDER_3D }))).is_unseen, false, 'not awaiting yet')
})

Deno.test('late: accepted only, the 7-day edge', async () => {
  const { inquiry, proposal, sig } = await db()
  const q = await inquiry({ insyts_wanted: null })
  assertEquals((await sig(await proposal(q, { status: 'accepted', decided_at: ago('7 days 1 minute') }))).is_late, true)
  assertEquals((await sig(await proposal(q, { status: 'accepted', decided_at: ago('6 days 23 hours 59 minutes') }))).is_late, false)
  assertEquals((await sig(await proposal(q, { status: 'delivering', decided_at: ago('8 days'), delivering_since: ago('1 hour') }))).is_late, false, 'delivering is never late')
})

Deno.test('stuck: delivering, the 24-hour edge', async () => {
  const { inquiry, proposal, sig } = await db()
  const q = await inquiry({ insyts_wanted: null })
  assertEquals((await sig(await proposal(q, { status: 'delivering', delivering_since: ago('24 hours 1 minute') }))).is_stuck, true)
  assertEquals((await sig(await proposal(q, { status: 'delivering', delivering_since: ago('23 hours 59 minutes') }))).is_stuck, false)
  assertEquals((await sig(await proposal(q, { status: 'accepted', delivering_since: ago('2 days') }))).is_stuck, false)
})

Deno.test('stale draft: drafts only, the 7-day edge', async () => {
  const { inquiry, inq } = await db()
  assertEquals((await inq(await inquiry({ status: 'draft', updated_at: ago('7 days 1 minute') }))).is_stale_draft, true)
  assertEquals((await inq(await inquiry({ status: 'draft', updated_at: ago('6 days 23 hours 59 minutes') }))).is_stale_draft, false)
  assertEquals((await inq(await inquiry({ status: 'open', updated_at: ago('8 days') }))).is_stale_draft, false)
})

Deno.test('cancelled split and ever accepted', async () => {
  const { inquiry, proposal, sig } = await db()
  const q = await inquiry({ insyts_wanted: null })
  const closedDelivered = await sig(await proposal(q, { status: 'cancelled', cancel_reason: 'inquiry_closed_delivered', decided_at: ago('9 days') }))
  assertEquals([closedDelivered.is_delivered_then_closed, closedDelivered.is_accepted_then_cancelled, closedDelivered.is_ever_accepted], [true, false, true])
  // a direct-insert row with no decided_at still counts as ever accepted (§3, literally)
  const closedDeliveredNoDecision = await sig(await proposal(q, { status: 'cancelled', cancel_reason: 'inquiry_closed_delivered' }))
  assertEquals(closedDeliveredNoDecision.is_ever_accepted, true)
  const acceptedThenCancelled = await sig(await proposal(q, { status: 'cancelled', cancel_reason: 'inquiry_closed', decided_at: ago('9 days') }))
  assertEquals([acceptedThenCancelled.is_delivered_then_closed, acceptedThenCancelled.is_accepted_then_cancelled, acceptedThenCancelled.is_ever_accepted], [false, true, true])
  const cancelledSubmitted = await sig(await proposal(q, { status: 'cancelled', cancel_reason: 'inquiry_closed' }))
  assertEquals([cancelledSubmitted.is_delivered_then_closed, cancelledSubmitted.is_accepted_then_cancelled, cancelledSubmitted.is_ever_accepted], [false, false, false])
  for (const s of ['accepted', 'delivering', 'delivered']) {
    assertEquals((await sig(await proposal(q, { status: s, decided_at: ago('1 day') }))).is_ever_accepted, true, s)
  }
  for (const s of ['submitted', 'declined', 'withdrawn']) {
    assertEquals((await sig(await proposal(q, { status: s }))).is_ever_accepted, false, s)
  }
})

Deno.test('inquiry flags are bool_or of proposal flags, and a counter equals its filtered rows (N = N)', async () => {
  const { pg, inquiry, proposal, inq } = await db()
  const a = await inquiry({ insyts_wanted: null })
  await proposal(a, { created_at: JUST_OVER_3D })
  await proposal(a, { created_at: JUST_OVER_3D }) // two awaiting proposals, ONE inquiry
  const b = await inquiry({ insyts_wanted: null })
  await proposal(b, { status: 'accepted', decided_at: ago('8 days') })
  await proposal(b, { created_at: JUST_UNDER_3D })
  const c = await inquiry()
  assertEquals([(await inq(a)).has_awaiting, (await inq(a)).has_late], [true, false])
  assertEquals([(await inq(b)).has_awaiting, (await inq(b)).has_late], [false, true])
  assertEquals([(await inq(c)).has_awaiting, (await inq(c)).has_late, (await inq(c)).has_stuck], [false, false, false])
  const count = async (sql: string) => Number((await pg.query<{ n: number }>(sql)).rows[0].n)
  // the counter the panel shows = the rows the table filter returns
  assertEquals(await count(`select count(*) as n from public.admin_inquiry_stats_v where has_awaiting`), 1)
  assertEquals(
    await count(`select count(*) as n from public.admin_inquiry_stats_v where has_awaiting`),
    await count(`select count(distinct inquiry_id) as n from public.admin_inquiry_proposal_signals_v where is_awaiting`),
  )
  assertEquals(await count(`select count(*) as n from public.admin_inquiry_proposal_signals_v where is_awaiting`), 2, 'the bracketed proposal figure')
  assertEquals(await count(`select count(*) as n from public.admin_inquiry_stats_v where has_late`), 1)
})

Deno.test('expired: open or in_progress past open_until; null never expires', async () => {
  const { inquiry, inq } = await db()
  assertEquals((await inq(await inquiry({ status: 'open', open_until: ago('1 minute') }))).is_expired, true)
  assertEquals((await inq(await inquiry({ status: 'in_progress', open_until: ago('1 minute') }))).is_expired, true)
  assertEquals((await inq(await inquiry({ status: 'open', open_until: null }))).is_expired, false)
  assertEquals((await inq(await inquiry({ status: 'open', open_until: { sql: `now() + interval '1 day'` } }))).is_expired, false)
  assertEquals((await inq(await inquiry({ status: 'completed', open_until: ago('1 day') }))).is_expired, false)
})

Deno.test('requester: joined from users; no users row → null name and email', async () => {
  const { pg, inquiry, inq } = await db()
  const uid = crypto.randomUUID()
  await pg.query(`insert into public.users (auth_user_id, email, display_name) values ($1, 'r@x.test', 'Rita')`, [uid])
  const known = await inq(await inquiry({ requester_auth_user_id: uid }))
  assertEquals([known.requester_name, known.requester_email], ['Rita', 'r@x.test'])
  // the RN deletion path removes public.users before auth.users: the id survives briefly
  const gone = await inq(await inquiry({ requester_auth_user_id: crypto.randomUUID() }))
  assertEquals([gone.requester_name, gone.requester_email], [null, null])
  const nulled = await inq(await inquiry({ requester_auth_user_id: null }))
  assertEquals(nulled.requester_email, null)
})

Deno.test('counts and oldest waiting (the oldest AWAITING proposal, not the oldest submitted)', async () => {
  const { inquiry, proposal, inq } = await db()
  const q = await inquiry({ insyts_wanted: null })
  await proposal(q, { created_at: ago('5 days 1 hour') })
  await proposal(q, { created_at: ago('1 day') })                      // submitted, not awaiting
  await proposal(q, { status: 'declined', decided_at: ago('2 days') })
  await proposal(q, { status: 'delivered', decided_at: ago('3 days') })
  const row = await inq(q)
  assertEquals(
    [row.proposals_total, row.proposals_submitted, row.proposals_ever_accepted, row.proposals_declined, row.oldest_waiting_days],
    [4, 2, 1, 1, 5],
  )
  const empty = await inq(await inquiry())
  assertEquals([empty.proposals_total, empty.oldest_waiting_days, empty.has_awaiting], [0, null, false])
})

Deno.test('taken down = moderated_at set, on any status', async () => {
  const { inquiry, inq } = await db()
  assertEquals((await inq(await inquiry({ status: 'unpublished', moderated_at: ago('1 day') }))).is_taken_down, true)
  assertEquals((await inq(await inquiry({ status: 'archived', moderated_at: ago('1 day') }))).is_taken_down, true)
  assertEquals((await inq(await inquiry({ status: 'unpublished' }))).is_taken_down, false)
})

Deno.test('grants: service_role only', async () => {
  const { pg } = await db()
  const can = async (role: string, view: string) =>
    (await pg.query<{ ok: boolean }>(`select has_table_privilege($1, $2, 'select') as ok`, [role, view])).rows[0].ok
  for (const view of ['public.admin_inquiry_stats_v', 'public.admin_inquiry_proposal_signals_v']) {
    assertEquals(await can('anon', view), false, `anon on ${view}`)
    assertEquals(await can('authenticated', view), false, `authenticated on ${view}`)
    assertEquals(await can('service_role', view), true, `service_role on ${view}`)
  }
})

Deno.test('the migration is idempotent', async () => {
  const { pg, inquiry, inq } = await db()
  await pg.exec(migration)
  const q = await inquiry()
  assertEquals((await inq(q)).proposals_total, 0)
})
