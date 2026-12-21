// GET-539 Phase 1 — bundle proposals, checked on a real Postgres (PGlite, in-process; no Docker,
// no network, no secrets).
//
// Unlike the single-migration tests, this one REPLAYS THE REAL CHAIN the GET-539 migration
// builds on (GET-318 inquiries → GET-328 → GET-332 §1 → GET-318 attach → GET-370 → GET-375 →
// GET-330/357 → GET-459 ×3 → GET-470 → GET-486 content rules → GET-467 ×2 → GET-496) over a
// stand-in of the pre-GET-318 tables (shapes from 20260503161943_remote_schema.sql and the
// column migrations after it), with Supabase's default privileges. Every function GET-539
// replaces is therefore checked against its real predecessor, and the privilege checks can fail.
//
// Covers bundle-implementation.md P1.1 "PGlite test": uniqueness (outline 23505 kept, a bundle
// holds N, one pending/paid proposal per insyt), the lines guard (lock, status, cascade,
// set-null, attachments cascade), versioning, the freeze, slots and caps, the status triggers,
// accept refusing a bundle, the checkout lock / release, bundle_settle (inserted, duplicate,
// orphaned, the three mode maps), the rules confirmations, the widened purchase indexes and the
// privileges; plus outline compatibility and that the file re-runs. Hardening: update_bundle_lines
// (atomic replace, one version bump), the checkout lock on every requester / Insyter path and its
// §5.2 exemptions, and the read-time rule (bundle_line_read_time).
//
// Run (from the supabase repo root):
//   DENO_NO_PACKAGE_JSON=1 deno test -A supabase/tests/get539_bundle_proposals_test.ts
// No local Deno?
//   DENO_NO_PACKAGE_JSON=1 npx -y deno@2.1.4 test -A --node-modules-dir=none supabase/tests/get539_bundle_proposals_test.ts
import { assert, assertEquals, assertRejects } from 'jsr:@std/assert@1'
import { PGlite } from 'npm:@electric-sql/pglite@0.2.17'

const read = (f: string) => Deno.readTextFile(new URL(`../migrations/${f}`, import.meta.url))

const MIGRATION = await read('20261221200000_get539_bundle_proposals.sql')
const GET332 = await read('20261017120000_get332_sales_anonymity.sql')
// The real chain, in timestamp order (only the files that touch what GET-539 builds on).
const CHAIN = [
  await read('20261012152621_get318_inquiries.sql'),
  await read('20261016090000_get328_private_reads.sql'),
  GET332.slice(0, GET332.indexOf('-- 2. The creator')), // §1 only: §2+ need tables not modelled
  await read('20261025220000_get318_proposal_attached_insyt.sql'),
  await read('20261101180000_get370_insyts_wanted_range.sql'),
  await read('20261108120000_get375_inquiries_round2.sql'),
  await read('20261111120000_get330_agreement_v1_1.sql'),
  await read('20261111130000_get357_agreement_rollout.sql'),
  await read('20261121120000_get459_open_mode.sql'),
  await read('20261123120000_get459_release_due_open_candidates.sql'),
  await read('20261123130000_get459_purchases_rn_session_unique.sql'),
  await read('20261125120000_get470_drop_agreement_v1_1.sql'),
  await read('20261125121000_get470_registry_columns.sql'),
  await read('20261125122000_get470_legal_registry.sql'),
  await read('20261126120000_get470_drop_legacy_acceptances.sql'),
  await read('20261126180000_get486_content_rules.sql'),
  await read('20261126190000_get467_manual_complete.sql'),
  await read('20261128200000_get467_complete_without_deliveries.sql'),
  await read('20261130120000_get496_admin_inquiry_stats.sql'),
]

// The schema before GET-318 (only what the chain and GET-539 touch). Default privileges are
// seeded first, as on Supabase: without them the REVOKE checks could never fail.
const STAND_IN = `
create role anon; create role authenticated; create role service_role bypassrls;
create schema auth;
create table auth.users (id uuid primary key default gen_random_uuid(), email text, created_at timestamptz default now());
create function auth.uid() returns uuid language sql stable as
  $$ select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid $$;
create function auth.jwt() returns jsonb language sql stable as
  $$ select coalesce(nullif(current_setting('request.jwt.claims', true), ''), '{}')::jsonb $$;
grant usage on schema auth to anon, authenticated, service_role;
grant execute on function auth.uid(), auth.jwt() to anon, authenticated, service_role;
create schema storage;
create table storage.buckets (id text primary key, name text, public boolean);
create table storage.objects (id uuid primary key default gen_random_uuid(), bucket_id text, name text);
alter table storage.objects enable row level security;

alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant execute on functions to anon, authenticated, service_role;

create table public.users (
  id uuid primary key default gen_random_uuid(),
  auth_user_id uuid unique, email varchar, display_name varchar,
  is_creator boolean default false, agreement_version varchar);

create table public.agreement_versions (
  id uuid primary key default gen_random_uuid(),
  version varchar not null, title varchar not null, url varchar not null,
  effective_date date not null, is_current boolean default false, changelog text,
  created_at timestamptz default now(), bucket_path text, content_type text);
alter table public.agreement_versions add constraint agreement_versions_version_key unique (version);
alter table public.agreement_versions enable row level security;
create policy "Public read" on public.agreement_versions for select using (true);
create table public.agreement_acceptances (
  id uuid primary key default gen_random_uuid(),
  auth_user_id uuid not null, email text not null, signature_name text not null,
  version varchar not null references public.agreement_versions(version),
  ip text, accepted_at timestamptz not null default now());
alter table public.agreement_acceptances enable row level security;
insert into public.agreement_versions (version, title, url, effective_date, is_current, bucket_path, content_type)
values ('v1.0', 'Terms of Service',
        'https://xeqjairmlwnjtmselyvo.supabase.co/storage/v1/object/public/creator-agreements/terms/creator-agreement-v1.0.html',
        '2026-05-03', true, 'terms/creator-agreement-v1.0.html', 'text/html');
create table public.creator_subscriptions (
  id uuid primary key default gen_random_uuid(), subscriber_id uuid, creator_id uuid);

create table public.insyts (
  id uuid primary key default gen_random_uuid(),
  title varchar(150) not null,
  abstract text not null,
  body_html text,
  read_time_min integer,
  content_type varchar, sport varchar, tags text[],
  thumbnail_url varchar,
  price_eur integer not null,
  status varchar default 'review',
  creator_email varchar,
  creator_auth_user_id uuid,
  creator_display_name text,
  insyt_id varchar,
  is_hidden boolean default false,
  view_count integer not null default 0,
  correlation_id uuid,
  published_at timestamptz,
  created_at timestamptz default now(),
  updated_at timestamptz default now());
create or replace function public.touch_insyts_updated_at() returns trigger language plpgsql as $$
begin new.updated_at = now(); return new; end; $$;
create trigger touch_insyts_updated_at before update on public.insyts
  for each row execute function public.touch_insyts_updated_at();
create or replace function public.stamp_insyts_published_at() returns trigger language plpgsql set search_path = public as $$
begin
  if new.published_at is null and new.status in ('live','published') and (old.status is distinct from new.status) then
    new.published_at = now();
  end if;
  return new;
end; $$;
create trigger stamp_insyts_published_at before insert or update on public.insyts
  for each row execute function public.stamp_insyts_published_at();
alter table public.insyts enable row level security;
-- Like staging since GET-116: the API roles read insyts through column grants only.
revoke select, insert, update on public.insyts from anon, authenticated;
grant select (id, title, abstract, thumbnail_url, price_eur, status, insyt_id, is_hidden, creator_email)
  on public.insyts to anon, authenticated;

create table public.insyt_attachments (
  id uuid primary key default gen_random_uuid(),
  insyt_id uuid not null references public.insyts(id) on delete cascade,
  kind text not null check (kind in ('video', 'pdf', 'image', 'thumbnail')),
  bucket text not null, storage_path text not null, filename text, mime text,
  size_bytes bigint, position int, created_at timestamptz not null default now());

create table public.insyt_ratings (
  id uuid primary key default gen_random_uuid(), insyt_id uuid references public.insyts(id) on delete cascade,
  user_id uuid, rating int);
alter table public.insyt_ratings enable row level security;
create table public.insyt_views (insyt_id uuid, user_id uuid, last_viewed_at timestamptz);

create table public.purchases (
  id bigint generated by default as identity primary key,
  created_at timestamptz not null default now(),
  buyer_email text, insyt_id text, amount_paid bigint, stripe_session_id text,
  insyt_link text, payment_status text, stripe_blob json, creator_email varchar,
  purchased_at timestamptz default now());
alter table public.purchases enable row level security;
`

const TICKS = ['own_work', 'opinions', 'no_confidential', 'minors_initials', 'images_licensed']
const RULES = { version: 'v1.0', ticks: TICKS }
const DAILY_CAP = 20

type Row = Record<string, unknown>
type Res = { result: string; reason?: string; [k: string]: unknown }

async function one<T = Row>(pg: PGlite, sql: string, params: unknown[] = []): Promise<T> {
  return (await pg.query<T>(sql, params)).rows[0]
}

async function rejects(p: Promise<unknown>): Promise<{ code?: string; message: string }> {
  const err = await assertRejects(() => p)
  return { code: (err as { code?: string }).code, message: String((err as Error).message) }
}

// ── The fixture ─────────────────────────────────────────────────────────────

async function db(opts: { seed?: (pg: PGlite) => Promise<void>; rulesLive?: boolean } = {}) {
  const pg = new PGlite()
  await pg.exec(STAND_IN)
  for (const sql of CHAIN) await pg.exec(sql)
  if (opts.seed) await opts.seed(pg)
  await pg.exec(MIGRATION)
  if (opts.rulesLive ?? true) {
    await pg.query(
      `insert into public.agreement_versions (document_type, version, title, url, effective_date, is_current, sha256, display_text)
       values ('content_rules', 'v1.0', 'Content & Image Rules', 'https://x/legal-documents/content_rules/v1.0.html',
               '2026-12-01', true, $1, 'In short.')`,
      ['b'.repeat(64)],
    )
  }
  return fx(pg)
}

function fx(pg: PGlite) {
  const user = async (email: string, creator = true) => {
    const id = (await one<{ id: string }>(pg, `insert into auth.users (email) values ($1) returning id`, [email])).id
    await pg.query(`insert into public.users (auth_user_id, email, is_creator) values ($1, $2, $3)`, [id, email, creator])
    return id
  }
  const emails = new Map<string, string>()
  const insyter = async (name: string) => {
    const email = `${name}-${crypto.randomUUID().slice(0, 6)}@x.test`
    const id = await user(email)
    emails.set(id, email)
    return id
  }
  const inquiry = async (requester: string, o: { wanted?: number | null; mode?: string; status?: string } = {}) =>
    (await one<{ id: string }>(
      pg,
      `insert into public.inquiries (requester_auth_user_id, status, title, sport, price_min_cents, price_max_cents,
                                     insyts_wanted, access_mode)
       values ($1, $2, 'Scout report', 'soccer', 1000, 5000, $3, $4) returning id`,
      [requester, o.status ?? 'open', o.wanted === undefined ? 3 : o.wanted, o.mode ?? 'exclusive'],
    )).id
  // A private bundle draft, as the edge fn's bundle mode writes it.
  const draft = async (
    owner: string,
    inq: string | null,
    o: { abstract?: string; title?: string; readTime?: number | null; sport?: string | null } = {},
  ) =>
    (await one<{ id: string }>(
      pg,
      `insert into public.insyts (title, abstract, body_html, read_time_min, price_eur, status, is_hidden, visibility,
                                  creator_email, creator_auth_user_id, bundle_inquiry_id, thumbnail_url, sport)
       values ($1, $2, '<p>body</p>', $6, 0, 'draft', true, 'private', $3, $4, $5, 'drafts/path.jpg', $7) returning id`,
      [
        o.title ?? 'A player', o.abstract ?? 'The Preview.', emails.get(owner) ?? null, owner, inq,
        o.readTime === undefined ? 4 : o.readTime, o.sport === undefined ? 'soccer' : o.sport,
      ],
    )).id
  type Line = { insyt_uuid: string; price_cents: number; public_price_cents?: number }
  const submit = async (inq: string, who: string, lines: Line[], rules: unknown = RULES, message = 'Three ready reports.') =>
    (await one<{ r: Res }>(
      pg,
      `select public.submit_bundle_proposal($1, $2, $3, $4::jsonb, $5::jsonb, $6) as r`,
      [inq, who, message, JSON.stringify(lines), rules === null ? null : JSON.stringify(rules), DAILY_CAP],
    )).r
  // Submit N fresh drafts as one bundle; returns the proposal id and the draft ids.
  const bundle = async (inq: string, who: string, n: number, o: { price?: number; publicPrice?: number } = {}) => {
    const ids: string[] = []
    for (let i = 0; i < n; i++) ids.push(await draft(who, inq, { title: `Player ${i + 1}` }))
    const r = await submit(inq, who, ids.map((id) => ({
      insyt_uuid: id, price_cents: o.price ?? 1000,
      ...(o.publicPrice ? { public_price_cents: o.publicPrice } : {}),
    })))
    assertEquals(r.result, 'ok', JSON.stringify(r))
    return { pid: (r.proposal as Row).id as string, ids }
  }
  const outline = async (inq: string, who: string) => {
    const r = (await one<{ r: Res }>(
      pg,
      `select public.submit_inquiry_proposal($1, $2, 'An outline', '<p>outline</p>', 5, 1000, null, $3) as r`,
      [inq, who, DAILY_CAP],
    )).r
    assertEquals(r.result, 'ok', JSON.stringify(r))
    return (r.proposal as Row).id as string
  }
  const prop = (id: string) => one<Row>(pg, `select * from public.inquiry_proposals where id = $1`, [id])
  const ins = (id: string) => one<Row>(pg, `select * from public.insyts where id = $1`, [id])
  // 'infinity' timestamps don't survive the JS Date mapping: read them as text.
  const txt = async (id: string, col: string) =>
    (await one<{ v: string | null }>(pg, `select ${col}::text v from public.insyts where id = $1`, [id])).v
  const inq = (id: string) => one<Row>(pg, `select * from public.inquiries where id = $1`, [id])
  const lines = async (pid: string) =>
    (await pg.query<Row>(`select * from public.inquiry_proposal_lines where proposal_id = $1 order by position`, [pid])).rows
  const lock = (pid: string, requester: string, version: number) =>
    one<{ r: Res }>(pg, `select public.bundle_checkout_lock($1, $2, $3) as r`, [pid, requester, version]).then((x) => x.r)
  const release = (pid: string, session: string | null) =>
    one<{ r: Res }>(pg, `select public.bundle_checkout_release($1, $2) as r`, [pid, session]).then((x) => x.r)
  // Settle every stored line as paid (the webhook reads the paid lines from Stripe).
  const settle = async (pid: string, session: string, o: { buyer?: string; paidAt?: string } = {}) => {
    const paid = (await lines(pid)).map((l) => ({ insyt_slug: l.insyt_slug, amount_total: l.price_cents, amount_tax: 0 }))
    const thumbs = Object.fromEntries(paid.map((l) => [l.insyt_slug as string, `https://cdn/${l.insyt_slug}.jpg`]))
    return (await one<{ r: Res }>(
      pg,
      `select public.bundle_settle($1, $2, 'buyer@x.test', $3, false, $4::jsonb, $5::jsonb, '{}'::jsonb, $6) as r`,
      [session, pid, o.buyer ?? null, JSON.stringify(paid), JSON.stringify(thumbs), o.paidAt ?? null],
    )).r
  }
  // update_bundle_lines: lines null = leave them; message null = unchanged.
  const edit = async (
    pid: string,
    who: string,
    lines: Line[] | null,
    o: { message?: string | null; rules?: unknown; attach?: { id: string | null } } = {},
  ) =>
    (await one<{ r: Res }>(
      pg,
      `select public.update_bundle_lines($1, $2, $3::jsonb, $4, $5::jsonb, '203.0.113.9', 'Insyter/1.0', $6, $7) as r`,
      [
        pid, who, lines === null ? null : JSON.stringify(lines), o.message ?? null,
        o.rules === null ? null : JSON.stringify(o.rules ?? RULES), o.attach !== undefined, o.attach?.id ?? null,
      ],
    )).r
  return { pg, user, insyter, inquiry, draft, submit, bundle, outline, prop, ins, txt, inq, lines, lock, release, settle, edit }
}

// ── Uniqueness ──────────────────────────────────────────────────────────────

Deno.test('uniqueness: outline keeps its 23505 (and the backfill); a bundle holds 3; an insyt is on one pending bundle', async () => {
  let legacy = ''
  const f = await db({
    seed: async (pg) => {
      // A pre-GET-539 outline delivery: the backfill marks it 'outline'.
      const u = (await one<{ id: string }>(pg, `insert into auth.users (email) values ('old@x.test') returning id`)).id
      const q = (await one<{ id: string }>(pg, `insert into public.inquiries (requester_auth_user_id, status, title, sport,
        price_min_cents, price_max_cents, access_mode) values ($1, 'open', 't', 'soccer', 100, 100, 'timed') returning id`, [u])).id
      const p = (await one<{ id: string }>(pg, `insert into public.inquiry_proposals (inquiry_id, abstract, outline_html,
        read_time_min, price_cents, terms_accepted_at) values ($1, 'a', 'o', 1, 100, now()) returning id`, [q])).id
      legacy = (await one<{ id: string }>(pg, `insert into public.insyts (title, abstract, price_eur, inquiry_proposal_id)
        values ('t', 'a', 100, $1) returning id`, [p])).id
    },
  })
  assertEquals((await f.ins(legacy)).inquiry_proposal_kind, 'outline')

  const req = await f.user('req@x.test')
  const ana = await f.insyter('ana')
  const q = await f.inquiry(req, { wanted: 5 })

  // Outline: still one insyt per proposal (publishPrivate / saveDraft rely on the 23505).
  const p = await f.outline(q, ana)
  const first = await one<{ id: string; k: string }>(f.pg,
    `insert into public.insyts (title, abstract, price_eur, inquiry_proposal_id) values ('t', 'a', 100, $1)
     returning id, inquiry_proposal_kind as k`, [p])
  assertEquals(first.k, 'outline', 'the BEFORE trigger sets the kind on the insert itself')
  const dup = await rejects(f.pg.query(`insert into public.insyts (title, abstract, price_eur, inquiry_proposal_id) values ('t', 'a', 100, $1)`, [p]))
  assertEquals(dup.code, '23505')
  // …and no writer can dodge it by naming the kind.
  const dodge = await rejects(f.pg.query(`insert into public.insyts (title, abstract, price_eur, inquiry_proposal_id, inquiry_proposal_kind)
                                          values ('t', 'a', 100, $1, 'bundle')`, [p]))
  assertEquals(dodge.code, '23505')

  // Bundle: three insyts on one proposal.
  const b = await f.bundle(q, ana, 3)
  for (const id of b.ids) {
    const row = await f.ins(id)
    assertEquals([row.inquiry_proposal_id, row.inquiry_proposal_kind, row.insyt_id], [b.pid, 'bundle', id], 'listed + slug')
  }
  assertEquals((await f.lines(b.pid)).map((l) => l.insyt_slug), b.ids)
  assertEquals((await f.prop(b.pid)).price_cents, 3000)

  // B-S2-AC8: the same insyt can't be on a second pending bundle — clean RPC refusal + trigger backstop.
  const again = await f.submit(q, ana, [{ insyt_uuid: b.ids[0], price_cents: 1000 }])
  assertEquals([again.result, again.reason], ['line_invalid', 'already_listed'])
  const other = await f.bundle(q, ana, 1)
  const raw = await rejects(f.pg.query(`insert into public.inquiry_proposal_lines (proposal_id, insyt_uuid, price_cents) values ($1, $2, 1000)`, [other.pid, b.ids[0]]))
  assert(raw.message.includes('bundle_line_listed'), raw.message)
})

// ── Lines guard ─────────────────────────────────────────────────────────────

Deno.test('lines guard: locked / non-submitted parent refused; cascade, set-null and attachments cascade pass', async () => {
  const f = await db()
  const req = await f.user('req@x.test')
  const ana = await f.insyter('ana')
  const q = await f.inquiry(req, { wanted: 10 })
  const b = await f.bundle(q, ana, 2)
  const extra = await f.draft(ana, q)
  const addLine = (pid: string, id: string) =>
    f.pg.query(`insert into public.inquiry_proposal_lines (proposal_id, insyt_uuid, price_cents) values ($1, $2, 1000)`, [pid, id])

  // Locked by a checkout.
  await f.pg.query(`update public.inquiry_proposals set checkout_locked_until = now() + interval '10 minutes' where id = $1`, [b.pid])
  assert((await rejects(addLine(b.pid, extra))).message.includes('checkout_in_progress'))
  assert((await rejects(f.pg.query(`update public.inquiry_proposal_lines set price_cents = 2000 where proposal_id = $1`, [b.pid]))).message.includes('checkout_in_progress'))
  assert((await rejects(f.pg.query(`delete from public.inquiry_proposal_lines where insyt_uuid = $1`, [b.ids[0]]))).message.includes('checkout_in_progress'))
  // An expired lock is no lock.
  await f.pg.query(`update public.inquiry_proposals set checkout_locked_until = now() - interval '1 minute' where id = $1`, [b.pid])
  await addLine(b.pid, extra)

  // Not submitted (withdrawn): lines are history.
  await f.pg.query(`update public.inquiry_proposals set status = 'withdrawn' where id = $1`, [b.pid])
  const late = await f.draft(ana, q)
  assert((await rejects(addLine(b.pid, late))).message.includes('bundle_not_editable'))
  assert((await rejects(f.pg.query(`update public.inquiry_proposal_lines set price_cents = 2000 where proposal_id = $1`, [b.pid]))).message.includes('bundle_not_editable'))
  // An outline proposal never has lines.
  const p = await f.outline(q, ana)
  assert((await rejects(addLine(p, late))).message.includes('bundle_not_editable'))

  // Deleting a draft that was in the withdrawn bundle: the FK's SET NULL passes (B-S1-AC3).
  await f.pg.query(`delete from public.insyts where id = $1`, [b.ids[0]])
  const left = (await f.lines(b.pid)).map((l) => String(l.insyt_uuid)).sort()
  assertEquals(left, ['null', b.ids[1], extra].sort())

  // A frozen insyt with an attachment, deleted: the attachments cascade passes (parent gone).
  const frozen = await f.draft(ana, q)
  await f.pg.query(`insert into public.insyt_attachments (insyt_id, kind, bucket, storage_path) values ($1, 'image', 'b', 'p1')`, [frozen])
  await f.pg.query(`update public.insyts set edit_frozen_until = 'infinity' where id = $1`, [frozen])
  await f.pg.query(`delete from public.insyts where id = $1`, [frozen])
  assertEquals((await one<{ n: number }>(f.pg, `select count(*)::int n from public.insyt_attachments where insyt_id = $1`, [frozen])).n, 0)

  // Deleting the inquiry cascades proposals → lines: the parent-gone exemption passes.
  await f.pg.query(`delete from public.inquiry_proposals where id = $1`, [p])
  await f.pg.query(`delete from public.inquiries where id = $1`, [q])
  assertEquals((await one<{ n: number }>(f.pg, `select count(*)::int n from public.inquiry_proposal_lines`)).n, 0)
})

// ── Versioning ──────────────────────────────────────────────────────────────

Deno.test('versioning: lines and title/Preview/read time bump version, body does not; all refused while locked', async () => {
  const f = await db()
  const req = await f.user('req@x.test')
  const ana = await f.insyter('ana')
  const q = await f.inquiry(req, { wanted: 10 })
  const b = await f.bundle(q, ana, 2)
  const v = async () => (await f.prop(b.pid)).version as number
  let v0 = await v()

  // Price change → sum + lines_rev + version.
  const before = await f.prop(b.pid)
  await f.pg.query(`update public.inquiry_proposal_lines set price_cents = 2500 where insyt_uuid = $1`, [b.ids[0]])
  const after = await f.prop(b.pid)
  assertEquals([after.price_cents, after.lines_rev, after.version], [3500, (before.lines_rev as number) + 1, v0 + 1])
  v0 += 1

  // Add, then remove a line.
  const extra = await f.draft(ana, q)
  await f.pg.query(`insert into public.inquiry_proposal_lines (proposal_id, insyt_uuid, position, price_cents) values ($1, $2, 2, 1000)`, [b.pid, extra])
  assertEquals([(await f.prop(b.pid)).price_cents, await v()], [4500, v0 + 1])
  assertEquals((await f.ins(extra)).inquiry_proposal_id, b.pid)
  await f.pg.query(`delete from public.inquiry_proposal_lines where insyt_uuid = $1`, [extra])
  assertEquals([(await f.prop(b.pid)).price_cents, await v()], [3500, v0 + 2])
  assertEquals((await f.ins(extra)).inquiry_proposal_id, null, 'unlisted again')
  v0 += 2

  // Removing the last line is refused.
  await f.pg.query(`delete from public.inquiry_proposal_lines where insyt_uuid = $1`, [b.ids[1]])
  v0 += 1
  assert((await rejects(f.pg.query(`delete from public.inquiry_proposal_lines where insyt_uuid = $1`, [b.ids[0]]))).message.includes('bundle_last_line'))

  // A listed insyt's title / Preview / read time bump; the body doesn't (DD-6).
  const edit = (set: string) => f.pg.query(`update public.insyts set ${set} where id = $1`, [b.ids[0]])
  await edit(`title = 'New title'`)
  assertEquals(await v(), v0 + 1)
  await edit(`abstract = 'New Preview'`)
  assertEquals(await v(), v0 + 2)
  await edit(`read_time_min = 9`)
  assertEquals(await v(), v0 + 3)
  await edit(`body_html = '<p>new body</p>'`)
  assertEquals(await v(), v0 + 3, 'body edit: no bump')
  v0 += 3

  // The full-banner flag: the next lines edit clears it.
  await f.pg.query(`update public.inquiry_proposals set capacity_short_by = 1 where id = $1`, [b.pid])
  assertEquals(await v(), v0, 'setting the flag is not content')
  await f.pg.query(`update public.inquiry_proposal_lines set price_cents = 1500 where insyt_uuid = $1`, [b.ids[0]])
  assertEquals((await f.prop(b.pid)).capacity_short_by, null)
  v0 += 1

  // Locked: every one of those edits is refused (B-S4-AC4), body included.
  await f.pg.query(`update public.inquiry_proposals set checkout_locked_until = now() + interval '10 minutes' where id = $1`, [b.pid])
  for (const set of [`title = 'x'`, `abstract = 'y'`, `read_time_min = 2`, `body_html = '<p>z</p>'`]) {
    assert((await rejects(edit(set))).message.includes('checkout_in_progress'), set)
  }
  assert((await rejects(f.pg.query(`update public.inquiry_proposal_lines set price_cents = 9900 where proposal_id = $1`, [b.pid]))).message.includes('checkout_in_progress'))
  assertEquals(await v(), v0)
  // A non-content insyt write still passes (e.g. the cover / hidden flag).
  await edit(`is_hidden = true`)
})

// ── Freeze ──────────────────────────────────────────────────────────────────

Deno.test('freeze: a bought insyt\'s content and attachments are refused, for the service role too', async () => {
  const f = await db()
  const req = await f.user('req@x.test')
  const ana = await f.insyter('ana')
  const q = await f.inquiry(req, { wanted: 5 })
  const b = await f.bundle(q, ana, 1)
  await f.pg.query(`insert into public.insyt_attachments (insyt_id, kind, bucket, storage_path) values ($1, 'image', 'b', 'p1')`, [b.ids[0]])
  assertEquals((await f.settle(b.pid, 'cs_freeze')).result, 'inserted')
  assertEquals(await f.txt(b.ids[0], 'edit_frozen_until'), 'infinity')

  await f.pg.exec(`set role service_role`)
  for (const set of [`title = 'x'`, `abstract = 'y'`, `body_html = '<p>z</p>'`, `read_time_min = 2`, `thumbnail_url = 'other.jpg'`]) {
    const e = await rejects(f.pg.query(`update public.insyts set ${set} where id = $1`, [b.ids[0]]))
    assert(e.message.includes('insyt_frozen'), set)
  }
  for (const sql of [
    `insert into public.insyt_attachments (insyt_id, kind, bucket, storage_path) values ($1, 'pdf', 'b', 'p2')`,
    `update public.insyt_attachments set filename = 'x' where insyt_id = $1`,
    `delete from public.insyt_attachments where insyt_id = $1`,
  ]) {
    assert((await rejects(f.pg.query(sql, [b.ids[0]]))).message.includes('insyt_frozen'), sql)
  }
  // Not content: still writable.
  await f.pg.query(`update public.insyts set is_hidden = true where id = $1`, [b.ids[0]])
  await f.pg.exec(`reset role`)
  // Unfrozen (Phase 2's window ends): edits like any insyt.
  await f.pg.query(`update public.insyts set edit_frozen_until = now() - interval '1 second' where id = $1`, [b.ids[0]])
  await f.pg.query(`update public.insyts set title = 'Edited later' where id = $1`, [b.ids[0]])
})

// ── Slots and caps ──────────────────────────────────────────────────────────

Deno.test('slots: a delivered 3-line bundle fills 3 of 3 and closes the inquiry; an outline proposal still counts 1', async () => {
  const f = await db()
  const req = await f.user('req@x.test')
  const ana = await f.insyter('ana')
  const bo = await f.insyter('bo')
  const full = await f.inquiry(req, { wanted: 3 })
  const b = await f.bundle(full, ana, 3)
  const pending = await f.outline(full, bo)
  assertEquals((await f.settle(b.pid, 'cs_slots')).result, 'inserted')
  assertEquals((await f.inq(full)).status, 'completed')
  assertEquals([(await f.prop(pending)).status, (await f.prop(pending)).cancel_reason], ['cancelled', 'inquiry_completed'])

  // Outline = 1: one delivered outline out of 3 leaves 2, so a 3-line bundle is "full".
  const q = await f.inquiry(req, { wanted: 3 })
  const p = await f.outline(q, ana)
  const v = (await f.prop(p)).version as number
  assertEquals((await one<{ r: Res }>(f.pg, `select public.accept_inquiry_proposal($1, $2, $3) as r`, [p, req, v])).r.result, 'ok')
  await f.pg.query(`insert into public.insyts (title, abstract, price_eur, status, inquiry_proposal_id) values ('t', 'a', 1000, 'live', $1)`, [p])
  assertEquals([(await f.prop(p)).status, (await f.inq(q)).status], ['delivered', 'in_progress'])
  const b3 = await f.bundle(q, bo, 2)
  const too = await f.submit(q, bo, [{ insyt_uuid: await f.draft(bo, q), price_cents: 1000 }, { insyt_uuid: await f.draft(bo, q), price_cents: 1000 }, { insyt_uuid: await f.draft(bo, q), price_cents: 1000 }])
  assertEquals([too.result, too.max], ['too_many_lines', 2], 'max lines = remaining slots (B-S2-AC5)')
  const ok = await f.lock(b3.pid, req, (await f.prop(b3.pid)).version as number)
  assertEquals(ok.result, 'ok')
})

Deno.test('caps: a bundle counts as one proposal against the per-Insyter cap (B-S2-AC6)', async () => {
  const f = await db()
  const req = await f.user('req@x.test')
  const ana = await f.insyter('ana')
  const q = await f.inquiry(req, { wanted: 2 })
  await f.bundle(q, ana, 2)
  // 1 active proposal < 2 → another one is allowed (it would be 2 if the bundle counted per line).
  await f.outline(q, ana)
  const third = (await one<{ r: Res }>(f.pg, `select public.submit_inquiry_proposal($1, $2, 'x', '<p>o</p>', 5, 1000, null, $3) as r`, [q, ana, DAILY_CAP])).r
  assertEquals(third.result, 'insyter_cap')
  const thirdBundle = await f.submit(q, ana, [{ insyt_uuid: await f.draft(ana, q), price_cents: 1000 }])
  assertEquals(thirdBundle.result, 'insyter_cap')
})

Deno.test('reevaluate skips a locked bundle when the inquiry fills; its release cancels it', async () => {
  const f = await db()
  const req = await f.user('req@x.test')
  const [ana, bo, cy] = [await f.insyter('ana'), await f.insyter('bo'), await f.insyter('cy')]
  const q = await f.inquiry(req, { wanted: 1 })
  const locked = await f.bundle(q, ana, 1)
  const open = await f.bundle(q, cy, 1)
  assertEquals((await f.lock(locked.pid, req, (await f.prop(locked.pid)).version as number)).result, 'ok')
  await f.pg.query(`update public.inquiry_proposals set checkout_session_id = 'cs_live' where id = $1`, [locked.pid])

  const p = await f.outline(q, bo)
  await one(f.pg, `select public.accept_inquiry_proposal($1, $2, $3)`, [p, req, (await f.prop(p)).version])
  await f.pg.query(`insert into public.insyts (title, abstract, price_eur, status, inquiry_proposal_id) values ('t', 'a', 1000, 'live', $1)`, [p])
  assertEquals((await f.inq(q)).status, 'completed')
  assertEquals((await f.prop(locked.pid)).status, 'submitted', 'locked: skipped')
  assertEquals((await f.prop(open.pid)).status, 'cancelled', 'unlocked: cancelled')
  assertEquals((await f.ins(locked.ids[0])).inquiry_proposal_id, locked.pid, 'still listed while paying')

  // The checkout expires → release → reevaluate cancels it, and its insyt becomes an ordinary draft.
  assertEquals((await f.release(locked.pid, 'cs_live')).result, 'ok')
  assertEquals([(await f.prop(locked.pid)).status, (await f.prop(locked.pid)).cancel_reason], ['cancelled', 'inquiry_completed'])
  const freed = await f.ins(locked.ids[0])
  assertEquals([freed.inquiry_proposal_id, freed.bundle_inquiry_id, freed.visibility, freed.status], [null, null, 'public', 'draft'])
})

Deno.test('inquiry_close_by_requester skips a delivered bundle: it stays delivered and counts N', async () => {
  const f = await db()
  const req = await f.user('req@x.test')
  const ana = await f.insyter('ana')
  const q = await f.inquiry(req, { wanted: 5 })
  const b = await f.bundle(q, ana, 2)
  assertEquals((await f.settle(b.pid, 'cs_close')).result, 'inserted')
  const r = (await one<{ r: Res }>(f.pg, `select public.inquiry_close_by_requester($1, $2) as r`, [q, req])).r
  assertEquals([r.result, r.delivered, r.bought, r.cancelled], ['ok', 2, 2, []])
  assertEquals((await f.prop(b.pid)).status, 'delivered')
})

// ── Status triggers ─────────────────────────────────────────────────────────

Deno.test('status triggers: withdrawn / declined keep the bundle draft; cancelled → an ordinary public draft', async () => {
  const f = await db()
  const req = await f.user('req@x.test')
  const ana = await f.insyter('ana')
  const q = await f.inquiry(req, { wanted: 10 })

  const w = await f.bundle(q, ana, 1)
  await f.pg.query(`update public.inquiry_proposals set status = 'withdrawn' where id = $1`, [w.pid])
  const wi = await f.ins(w.ids[0])
  assertEquals([wi.inquiry_proposal_id, wi.inquiry_proposal_kind, wi.bundle_inquiry_id, wi.visibility], [null, null, q, 'private'])
  // …and it can be listed again (B-S4-AC5).
  assertEquals((await f.submit(q, ana, [{ insyt_uuid: w.ids[0], price_cents: 1000 }])).result, 'ok')

  const d = await f.bundle(q, ana, 1)
  const dr = (await one<{ r: Res }>(f.pg, `select public.decline_inquiry_proposal($1, $2, 'not for us') as r`, [d.pid, req])).r
  assertEquals(dr.result, 'ok')
  const di = await f.ins(d.ids[0])
  assertEquals([di.inquiry_proposal_id, di.bundle_inquiry_id, di.visibility], [null, q, 'private'])

  const c = await f.bundle(q, ana, 2)
  assertEquals((await one<{ r: Res }>(f.pg, `select public.cancel_inquiry_proposal($1, null, 'moderation') as r`, [c.pid])).r.result, 'ok')
  for (const id of c.ids) {
    const ci = await f.ins(id)
    assertEquals([ci.inquiry_proposal_id, ci.bundle_inquiry_id, ci.visibility, ci.status], [null, null, 'public', 'draft'])
  }
  assertEquals((await f.lines(c.pid)).length, 2, 'lines are history')
})

Deno.test('completing, archiving or moderating the inquiry turns its unlisted bundle drafts (and a pending bundle) into public drafts', async () => {
  const f = await db()
  const req = await f.user('req@x.test')
  const ana = await f.insyter('ana')
  const released = async (id: string) => {
    const r = await f.ins(id)
    return [r.inquiry_proposal_id, r.bundle_inquiry_id, r.visibility, r.status]
  }
  const PUBLIC_DRAFT = [null, null, 'public', 'draft']

  // Completed by the requester (B-S6b): a pending bundle, a never-listed draft, a declined bundle's draft.
  const q1 = await f.inquiry(req, { wanted: 5 })
  const pending = await f.bundle(q1, ana, 1)
  const unlisted = await f.draft(ana, q1)
  const declined = await f.bundle(q1, ana, 1)
  await one(f.pg, `select public.decline_inquiry_proposal($1, $2, 'no')`, [declined.pid, req])
  assertEquals((await one<{ r: Res }>(f.pg, `select public.inquiry_close_by_requester($1, $2) as r`, [q1, req])).r.result, 'ok')
  assertEquals((await f.prop(pending.pid)).status, 'cancelled')
  for (const id of [pending.ids[0], unlisted, declined.ids[0]]) assertEquals(await released(id), PUBLIC_DRAFT, id)

  // Archived.
  const q2 = await f.inquiry(req)
  const d2 = await f.draft(ana, q2)
  await f.pg.query(`update public.inquiries set status = 'archived' where id = $1`, [q2])
  assertEquals(await released(d2), PUBLIC_DRAFT)

  // Moderated (taken down → unpublished + moderated_at).
  const q3 = await f.inquiry(req)
  const d3 = await f.draft(ana, q3)
  const live3 = await f.bundle(q3, ana, 1)
  await f.pg.query(`update public.inquiries set status = 'unpublished', moderated_at = now() where id = $1`, [q3])
  assertEquals(await released(d3), PUBLIC_DRAFT)
  assertEquals((await f.ins(live3.ids[0])).inquiry_proposal_id, live3.pid, 'a listed draft waits for its proposal')
  // Withdrawn after the takedown → released straight away, not stranded as a bundle draft.
  await f.pg.query(`update public.inquiry_proposals set status = 'withdrawn' where id = $1`, [live3.pid])
  assertEquals(await released(live3.ids[0]), PUBLIC_DRAFT)

  // An open inquiry leaves its drafts alone.
  const q4 = await f.inquiry(req)
  const d4 = await f.draft(ana, q4)
  await f.pg.query(`update public.inquiries set title = 'Renamed' where id = $1`, [q4])
  assertEquals((await f.ins(d4)).bundle_inquiry_id, q4)
})

// ── accept / checkout lock ──────────────────────────────────────────────────

Deno.test('accept_inquiry_proposal refuses a bundle (accept = pay)', async () => {
  const f = await db()
  const req = await f.user('req@x.test')
  const ana = await f.insyter('ana')
  const q = await f.inquiry(req)
  const b = await f.bundle(q, ana, 1)
  const r = (await one<{ r: Res }>(f.pg, `select public.accept_inquiry_proposal($1, $2, $3) as r`, [b.pid, req, (await f.prop(b.pid)).version])).r
  assertEquals([r.result, r.reason], ['not_acceptable', 'bundle_accept_is_checkout'])
  assertEquals((await f.prop(b.pid)).status, 'submitted')
})

Deno.test('bundle_checkout_lock: stale, full (+capacity_short_by), not_acceptable, ok, locked = same session; release by session only', async () => {
  const f = await db()
  const req = await f.user('req@x.test')
  const other = await f.user('other@x.test')
  const [ana, bo] = [await f.insyter('ana'), await f.insyter('bo')]
  const q = await f.inquiry(req, { wanted: 3 })
  const b = await f.bundle(q, ana, 2)
  const v = (await f.prop(b.pid)).version as number

  assertEquals((await f.lock(b.pid, other, v)).result, 'not_found', 'another user')
  assertEquals((await f.lock(b.pid, req, v - 1)).result, 'stale')

  // Full: 2 lines, only 1 slot left (another bundle of 2 is paid).
  const paid = await f.bundle(q, bo, 1)
  await f.pg.query(`insert into public.inquiry_proposal_lines (proposal_id, insyt_uuid, position, price_cents) values ($1, $2, 1, 1000)`, [paid.pid, await f.draft(bo, q)])
  assertEquals((await f.settle(paid.pid, 'cs_other')).result, 'inserted')
  const full = await f.lock(b.pid, req, v)
  assertEquals([full.result, full.remaining], ['full', 1])
  assertEquals((await f.prop(b.pid)).capacity_short_by, 1)
  assertEquals((await f.prop(b.pid)).version, v, 'the flag is not a version change')
  // The Insyter removes a line → flag cleared → the checkout goes through.
  await f.pg.query(`delete from public.inquiry_proposal_lines where insyt_uuid = $1`, [b.ids[1]])
  const v2 = (await f.prop(b.pid)).version as number
  assertEquals((await f.prop(b.pid)).capacity_short_by, null)

  const ok = await f.lock(b.pid, req, v2)
  assertEquals(ok.result, 'ok')
  const locked = await f.prop(b.pid)
  assert(new Date(String(locked.checkout_locked_until)).getTime() > Date.now() + 44 * 60_000, '45 minutes')
  // The route stores its session; the same requester gets it back while it lives.
  await f.pg.query(`update public.inquiry_proposals set checkout_session_id = 'cs_1' where id = $1`, [b.pid])
  const again = await f.lock(b.pid, req, v2)
  assertEquals([again.result, again.session_id], ['locked', 'cs_1'])

  // A release for another session leaves the lock in place.
  assertEquals((await f.release(b.pid, 'cs_old')).result, 'not_held')
  assertEquals((await f.prop(b.pid)).checkout_session_id, 'cs_1')
  assert((await f.prop(b.pid)).checkout_locked_until !== null)
  assertEquals((await f.release(b.pid, 'cs_1')).result, 'ok')
  assertEquals([(await f.prop(b.pid)).checkout_locked_until, (await f.prop(b.pid)).status], [null, 'submitted'])
  // A lock that never got a session (Stripe failed): the route releases it with null.
  assertEquals((await f.lock(b.pid, req, v2)).result, 'ok')
  assertEquals((await f.release(b.pid, null)).result, 'ok')

  // not_acceptable: archived and moderated (the route path: no reevaluate in between).
  const qa = await f.inquiry(req)
  const ba = await f.bundle(qa, ana, 1)
  await f.pg.query(`alter table public.inquiries disable trigger inquiries_bundle_drafts_release`)
  await f.pg.query(`update public.inquiries set status = 'archived' where id = $1`, [qa])
  const qm = await f.inquiry(req)
  const bm = await f.bundle(qm, ana, 1)
  await f.pg.query(`update public.inquiries set status = 'unpublished', moderated_at = now() where id = $1`, [qm])
  await f.pg.query(`alter table public.inquiries enable trigger inquiries_bundle_drafts_release`)
  const ra = await f.lock(ba.pid, req, (await f.prop(ba.pid)).version as number)
  assertEquals([ra.result, ra.reason], ['not_acceptable', 'archived'])
  const rm = await f.lock(bm.pid, req, (await f.prop(bm.pid)).version as number)
  assertEquals([rm.result, rm.reason], ['not_acceptable', 'moderated'])
  // An outline proposal isn't checked out here.
  const p = await f.outline(q, ana)
  assertEquals((await f.lock(p, req, 1)).reason, 'not_bundle')
})

// ── bundle_settle ───────────────────────────────────────────────────────────

Deno.test('bundle_settle: inserted (N rows, delivered, exclusive map), duplicate on replay, orphaned writes nothing', async () => {
  const f = await db()
  const req = await f.user('req@x.test')
  const ana = await f.insyter('ana')
  const q = await f.inquiry(req, { wanted: 5, mode: 'exclusive' })
  const b = await f.bundle(q, ana, 3, { price: 1200 })
  await f.lock(b.pid, req, (await f.prop(b.pid)).version as number)
  await f.pg.query(`update public.inquiry_proposals set checkout_session_id = 'cs_ok' where id = $1`, [b.pid])

  const r = await f.settle(b.pid, 'cs_ok')
  assertEquals(r.result, 'inserted')
  assertEquals((r.lines as Row[]).length, 3)
  assertEquals(r.unmatched, [])
  const rows = (await f.pg.query<Row>(`select * from public.purchases where stripe_session_id = 'cs_ok' order by insyt_id`)).rows
  assertEquals(rows.map((x) => x.insyt_id), [...b.ids].sort())
  for (const x of rows) {
    assertEquals([x.amount_paid, x.writer, x.bundle_proposal_id, x.payment_status, x.buyer_email], [1200, 'rn_webhook', b.pid, 'paid', 'buyer@x.test'])
    assert(String(x.creator_email).startsWith('ana-'), 'the stamp trigger filled creator_email by slug')
  }
  const p = await f.prop(b.pid)
  assertEquals([p.status, p.checkout_locked_until, p.version], ['delivered', null, p.version])
  assert(p.decided_at !== null)
  for (const id of b.ids) {
    const i = await f.ins(id)
    assertEquals([i.status, i.is_hidden, i.visibility, i.price_eur, i.release_price_cents, i.thumbnail_url],
      ['live', false, 'private', 1200, null, `https://cdn/${id}.jpg`])
    assertEquals([await f.txt(id, 'private_until'), await f.txt(id, 'edit_frozen_until')], ['infinity', 'infinity'])
    assert(i.published_at !== null)
  }
  assertEquals((await f.inq(q)).status, 'in_progress')

  // Replay: nothing new.
  assertEquals((await f.settle(b.pid, 'cs_ok')).result, 'duplicate')
  assertEquals((await one<{ n: number }>(f.pg, `select count(*)::int n from public.purchases`)).n, 3)

  // Cancelled while the checkout was open (admin / account deletion) → orphaned, nothing written (DD-16).
  const c = await f.bundle(q, ana, 1)
  await one(f.pg, `select public.cancel_inquiry_proposal($1, null, 'moderation')`, [c.pid])
  const paid = [{ insyt_slug: (await f.lines(c.pid))[0].insyt_slug, amount_total: 1000, amount_tax: 0 }]
  const o = (await one<{ r: Res }>(f.pg,
    `select public.bundle_settle('cs_orphan', $1, 'buyer@x.test', null, false, $2::jsonb) as r`, [c.pid, JSON.stringify(paid)])).r
  assertEquals(o.result, 'orphaned')
  assertEquals((await one<{ n: number }>(f.pg, `select count(*)::int n from public.purchases where stripe_session_id = 'cs_orphan'`)).n, 0)
  const ci = await f.ins(c.ids[0])
  assertEquals([ci.status, ci.edit_frozen_until], ['draft', null])
  // A proposal that doesn't exist at all → orphaned too.
  const gone = (await one<{ r: Res }>(f.pg, `select public.bundle_settle('cs_gone', $1, 'b@x.test', null, false, '[]'::jsonb) as r`, [crypto.randomUUID()])).r
  assertEquals(gone.result, 'orphaned')
})

Deno.test('bundle_settle: timed and open field maps (B-S6-AC2)', async () => {
  const f = await db()
  const req = await f.user('req@x.test')
  const ana = await f.insyter('ana')

  // Timed: private for 30 days after the payment, then public at the line's public price.
  const qt = await f.inquiry(req, { wanted: 5, mode: 'timed' })
  const missing = await f.submit(qt, ana, [{ insyt_uuid: await f.draft(ana, qt), price_cents: 1000 }])
  assertEquals([missing.result, missing.reason], ['line_invalid', 'public_price'], 'timed needs a public price')
  const t = await f.bundle(qt, ana, 2, { price: 3000, publicPrice: 900 })
  const paidAt = '2026-12-21T10:00:00Z'
  assertEquals((await f.settle(t.pid, 'cs_timed', { paidAt })).result, 'inserted')
  for (const id of t.ids) {
    const i = await f.ins(id)
    assertEquals([i.visibility, i.price_eur, i.release_price_cents, i.released_at], ['private', 900, null, null])
    assertEquals(new Date(String(i.private_until)).toISOString(), '2027-01-20T10:00:00.000Z')
  }
  const amounts = (await f.pg.query<{ a: number }>(`select amount_paid::int a from public.purchases where stripe_session_id = 'cs_timed'`)).rows
  assertEquals(amounts.map((x) => x.a), [3000, 3000], 'the buyer paid the private price')

  // Open: released for everyone right after the payment, at €0, with release_inquiry_insyt's writes.
  const qo = await f.inquiry(req, { wanted: 5, mode: 'open' })
  const o = await f.bundle(qo, ana, 2, { price: 2000 })
  const r = await f.settle(o.pid, 'cs_open')
  assertEquals(r.result, 'inserted')
  assertEquals((r.released as string[]).sort(), [...o.ids].sort())
  for (const id of o.ids) {
    const i = await f.ins(id)
    assertEquals([i.visibility, i.price_eur, i.release_price_cents, i.status], ['public', 0, 0, 'live'])
    assert(i.released_at !== null && i.published_at !== null)
  }
  assertEquals((await one<{ n: number }>(f.pg, `select count(*)::int n from public.release_due_open_candidates(100)`)).n, 0, 'nothing left for the safety net')
})

// ── Rules confirmations ─────────────────────────────────────────────────────

Deno.test('rules: submit_bundle_proposal records one delivery confirmation per listed insyt; refuses without ticks', async () => {
  const f = await db()
  const req = await f.user('req@x.test')
  const ana = await f.insyter('ana')
  const q = await f.inquiry(req, { wanted: 5 })
  const ids = [await f.draft(ana, q), await f.draft(ana, q), await f.draft(ana, q)]
  const lines = ids.map((id) => ({ insyt_uuid: id, price_cents: 1000 }))
  const count = async (table: string) => (await one<{ n: number }>(f.pg, `select count(*)::int n from public.${table}`)).n

  const none = await f.submit(q, ana, lines, null)
  assertEquals([none.result, none.current_version], ['rules_confirmation_required', 'v1.0'])
  assertEquals((await f.submit(q, ana, lines, { version: 'v0.9', ticks: TICKS })).result, 'rules_changed')
  assertEquals((await f.submit(q, ana, lines, { version: 'v1.0', ticks: TICKS.slice(1) })).result, 'rules_ticks_invalid')
  assertEquals([await count('inquiry_proposals'), await count('insyt_rules_confirmations')], [0, 0], 'nothing written')

  const ok = await f.submit(q, ana, lines)
  assertEquals(ok.result, 'ok')
  const rows = (await f.pg.query<Row>(
    `select insyt_row_id, auth_user_id, context, rules_version, ticks, content_rev from public.insyt_rules_confirmations order by confirmed_at, id`)).rows
  assertEquals(rows.length, 3)
  assertEquals(new Set(rows.map((r) => r.insyt_row_id)), new Set(ids))
  for (const r of rows) {
    assertEquals([r.auth_user_id, r.context, r.rules_version, r.content_rev], [ana, 'delivery', 'v1.0', 0])
    assertEquals(r.ticks, [...TICKS].sort())
  }
  // …and the Insyter Agreement ledger row, like an outline proposal.
  const ledger = await one<Row>(f.pg, `select context, reference_id, document_type from public.terms_acceptances where auth_user_id = $1`, [ana])
  assertEquals([ledger.context, ledger.reference_id, ledger.document_type], ['proposal', (ok.proposal as Row).id, 'insyter_agreement'])
  const prop = ok.proposal as Row
  assertEquals([prop.kind, prop.outline_html, prop.deliver_by, prop.read_time_min, prop.abstract, prop.agreement_version],
    ['bundle', null, null, null, 'Three ready reports.', 'v1.0'])
})

Deno.test('rules: while no content_rules version is current, nothing is required or recorded (null-current)', async () => {
  const f = await db({ rulesLive: false })
  const req = await f.user('req@x.test')
  const ana = await f.insyter('ana')
  const q = await f.inquiry(req)
  assertEquals((await f.submit(q, ana, [{ insyt_uuid: await f.draft(ana, q), price_cents: 1000 }], null)).result, 'ok')
  assertEquals((await one<{ n: number }>(f.pg, `select count(*)::int n from public.insyt_rules_confirmations`)).n, 0)
})

Deno.test('submit_bundle_proposal: line refusals (not a bundle draft, blank Preview, duplicate, price, empty)', async () => {
  const f = await db()
  const req = await f.user('req@x.test')
  const [ana, bo] = [await f.insyter('ana'), await f.insyter('bo')]
  const q = await f.inquiry(req, { wanted: 5 })
  const other = await f.inquiry(req, { wanted: 5 })
  const reason = async (lines: { insyt_uuid: string; price_cents: number }[]) => {
    const r = await f.submit(q, ana, lines)
    return r.reason ?? r.result
  }
  const mine = await f.draft(ana, q)
  assertEquals(await reason([]), 'lines_empty')
  assertEquals(await reason([{ insyt_uuid: await f.draft(bo, q), price_cents: 1000 }]), 'not_bundle_draft', "someone else's")
  assertEquals(await reason([{ insyt_uuid: await f.draft(ana, other), price_cents: 1000 }]), 'not_bundle_draft', 'another inquiry')
  assertEquals(await reason([{ insyt_uuid: await f.draft(ana, null), price_cents: 1000 }]), 'not_bundle_draft', 'an ordinary draft')
  assertEquals(await reason([{ insyt_uuid: await f.draft(ana, q, { abstract: ' ' }), price_cents: 1000 }]), 'no_preview', "' ' is the empty sentinel")
  assertEquals(await reason([{ insyt_uuid: mine, price_cents: 1000 }, { insyt_uuid: mine, price_cents: 1000 }]), 'duplicate')
  assertEquals(await reason([{ insyt_uuid: mine, price_cents: 1050 }]), 'price')
  assertEquals(await reason([{ insyt_uuid: mine, price_cents: 1000 }]), 'ok')
})

// ── update_bundle_lines (the PATCH's one transaction) ───────────────────────

Deno.test('update_bundle_lines: message + price change + add + remove in one write, ONE version bump; added insyt confirmed', async () => {
  const f = await db()
  const req = await f.user('req@x.test')
  const ana = await f.insyter('ana')
  const q = await f.inquiry(req, { wanted: 5 })
  const b = await f.bundle(q, ana, 2) // 2 × 1000
  const added = await f.draft(ana, q)
  const before = await f.prop(b.pid)
  const confirmations = async () =>
    (await f.pg.query<Row>(`select insyt_row_id, context, ip::text ip, user_agent from public.insyt_rules_confirmations
                            where insyt_row_id = $1`, [added])).rows

  const r = await f.edit(b.pid, ana, [
    { insyt_uuid: added, price_cents: 3000 },     // added, first
    { insyt_uuid: b.ids[0], price_cents: 2500 },  // kept, new price and position
  ], { message: 'Updated message' })              // b.ids[1] removed
  assertEquals(r.result, 'ok', JSON.stringify(r))
  const after = await f.prop(b.pid)
  assertEquals([after.abstract, after.price_cents, after.version, after.lines_rev],
    ['Updated message', 5500, (before.version as number) + 1, (before.lines_rev as number) + 1], 'one bump for the whole edit')
  assertEquals((await f.lines(b.pid)).map((l) => [l.insyt_uuid, l.position, l.price_cents]), [[added, 0, 3000], [b.ids[0], 1, 2500]])
  assertEquals((r.lines as Row[]).length, 2)
  assertEquals([(await f.ins(added)).inquiry_proposal_id, (await f.ins(b.ids[1])).inquiry_proposal_id], [b.pid, null], 'listed / unlisted')
  const c = await confirmations()
  assertEquals(c.map((x) => [x.context, x.user_agent]), [['delivery', 'Insyter/1.0']], 'only the added insyt, with the request meta')

  // A no-op save writes nothing and bumps nothing.
  const same = await f.edit(b.pid, ana, [{ insyt_uuid: added, price_cents: 3000 }, { insyt_uuid: b.ids[0], price_cents: 2500 }], { message: 'Updated message' })
  assertEquals([same.result, (await f.prop(b.pid)).version], ['ok', after.version])
  // Message only (lines null): one bump, lines untouched, no rules needed.
  assertEquals((await f.edit(b.pid, ana, null, { message: 'Again', rules: null })).result, 'ok')
  assertEquals([(await f.prop(b.pid)).abstract, (await f.prop(b.pid)).version, (await f.lines(b.pid)).length], ['Again', (after.version as number) + 1, 2])

  // Every line replaced (none kept): never drops to 0 on the way.
  const [n1, n2] = [await f.draft(ana, q), await f.draft(ana, q)]
  const all = await f.edit(b.pid, ana, [{ insyt_uuid: n1, price_cents: 1000 }, { insyt_uuid: n2, price_cents: 1000 }])
  assertEquals(all.result, 'ok', JSON.stringify(all))
  assertEquals((await f.lines(b.pid)).map((l) => l.insyt_uuid), [n1, n2])
  assertEquals([(await f.prop(b.pid)).price_cents, (await f.prop(b.pid)).version], [2000, (after.version as number) + 2])
})

Deno.test('update_bundle_lines: a refusal halfway leaves NOTHING written (lines, price, version, message, listings)', async () => {
  const f = await db()
  const req = await f.user('req@x.test')
  const [ana, bo] = [await f.insyter('ana'), await f.insyter('bo')]
  const q = await f.inquiry(req, { wanted: 10 })
  const b = await f.bundle(q, ana, 2)
  const ok = await f.draft(ana, q)
  const elsewhere = await f.bundle(q, ana, 1) // its insyt is on another pending bundle
  const noReadTime = await f.draft(ana, q, { readTime: null })
  const snapshot = async () => {
    const p = await f.prop(b.pid)
    return {
      p: [p.abstract, p.price_cents, p.version, p.lines_rev],
      lines: (await f.lines(b.pid)).map((l) => [l.insyt_uuid, l.position, l.price_cents]),
      listed: [(await f.ins(b.ids[0])).inquiry_proposal_id, (await f.ins(b.ids[1])).inquiry_proposal_id, (await f.ins(ok)).inquiry_proposal_id],
      confirmations: (await one<{ n: number }>(f.pg, `select count(*)::int n from public.insyt_rules_confirmations`)).n,
    }
  }
  const s0 = await snapshot()

  // The new line that fails comes after one that succeeds, a price change and a removal.
  const listed = await rejects(f.pg.query(
    `select public.update_bundle_lines($1, $2, $3::jsonb, 'Changed', $4::jsonb)`,
    [b.pid, ana, JSON.stringify([
      { insyt_uuid: b.ids[0], price_cents: 9900 },
      { insyt_uuid: ok, price_cents: 1000 },
      { insyt_uuid: elsewhere.ids[0], price_cents: 1000 },
    ]), JSON.stringify(RULES)],
  ))
  assertEquals([listed.code, listed.message], ['P0001', 'bundle_line_listed'])
  assertEquals(await snapshot(), s0)

  const rt = await rejects(f.pg.query(
    `select public.update_bundle_lines($1, $2, $3::jsonb, 'Changed', $4::jsonb)`,
    [b.pid, ana, JSON.stringify([{ insyt_uuid: ok, price_cents: 1000 }, { insyt_uuid: noReadTime, price_cents: 1000 }]), JSON.stringify(RULES)],
  ))
  assertEquals([rt.code, rt.message], ['P0001', 'bundle_line_read_time'])
  assertEquals(await snapshot(), s0)

  // Clean refusals, before any write.
  const lines = [{ insyt_uuid: b.ids[0], price_cents: 1000 }, { insyt_uuid: ok, price_cents: 1000 }]
  const need = await f.edit(b.pid, ana, lines, { message: 'Changed', rules: null })
  assertEquals([need.result, need.current_version], ['rules_confirmation_required', 'v1.0'])
  assertEquals((await f.edit(b.pid, ana, lines, { rules: { version: 'v0.9', ticks: TICKS } })).result, 'rules_changed')
  assertEquals((await f.edit(b.pid, ana, lines, { rules: { version: 'v1.0', ticks: TICKS.slice(1) } })).result, 'rules_ticks_invalid')
  assertEquals((await f.edit(b.pid, ana, [])).result, 'lines_empty')
  const dup = await f.edit(b.pid, ana, [{ insyt_uuid: ok, price_cents: 1000 }, { insyt_uuid: ok, price_cents: 2000 }])
  assertEquals([dup.result, dup.reason, dup.insyt_uuid], ['line_invalid', 'duplicate', ok])
  assertEquals(await snapshot(), s0)
  // Only kept lines → no rules needed (nothing added).
  assertEquals((await f.edit(b.pid, ana, [{ insyt_uuid: b.ids[0], price_cents: 1000 }], { rules: null })).result, 'ok')

  // Someone else's bundle → not_found; max lines = remaining slots.
  assertEquals((await f.edit(b.pid, bo, null, { message: 'x' })).result, 'not_found')
  const small = await f.inquiry(req, { wanted: 1 })
  const sb = await f.bundle(small, ana, 1)
  const too = await f.edit(sb.pid, ana, [{ insyt_uuid: sb.ids[0], price_cents: 1000 }, { insyt_uuid: await f.draft(ana, small), price_cents: 1000 }])
  assertEquals([too.result, too.max], ['too_many_lines', 1])
})

Deno.test('update_bundle_lines: locked → checkout_in_progress, decided → bundle_not_editable; the attachment rides the same write', async () => {
  const f = await db()
  const req = await f.user('req@x.test')
  const ana = await f.insyter('ana')
  const q = await f.inquiry(req, { wanted: 5 })
  const b = await f.bundle(q, ana, 1)
  const v = (await f.prop(b.pid)).version as number
  const call = (pid: string) =>
    f.pg.query(`select public.update_bundle_lines($1, $2, null, 'Edited', null)`, [pid, ana])

  assertEquals((await f.lock(b.pid, req, v)).result, 'ok')
  assertEquals((await rejects(call(b.pid))).message, 'checkout_in_progress')
  assertEquals((await f.prop(b.pid)).abstract, 'Three ready reports.')
  assertEquals((await f.release(b.pid, null)).result, 'ok')

  // Attach one of the Insyter's own published insyts, with the message, in one bump.
  const pub = (await one<{ id: string }>(f.pg,
    `insert into public.insyts (title, abstract, price_eur, status, visibility, creator_auth_user_id, creator_email, insyt_id)
     values ('Pub', 'a', 500, 'live', 'public', $1, 'x@x.test', 'pub-1') returning id`, [ana])).id
  const att = await f.edit(b.pid, ana, null, { message: 'With a sample', attach: { id: pub } })
  assertEquals(att.result, 'ok', JSON.stringify(att))
  assertEquals([(await f.prop(b.pid)).attached_insyt_id, (await f.prop(b.pid)).version], [pub, v + 1])
  assertEquals((await f.edit(b.pid, ana, null, { attach: { id: null } })).result, 'ok')
  assertEquals((await f.prop(b.pid)).attached_insyt_id, null, 'detached')

  await f.pg.query(`update public.inquiry_proposals set status = 'withdrawn' where id = $1`, [b.pid])
  assertEquals((await rejects(call(b.pid))).message, 'bundle_not_editable')
  const p = await f.outline(q, ana)
  assertEquals((await rejects(call(p))).message, 'bundle_not_editable', 'an outline proposal')
})

// ── The checkout lock on every path (§5.2) ──────────────────────────────────

Deno.test('lock: the requester\'s decline / cancel / unpublish / archive / close and the Insyter\'s withdraw / edit raise checkout_in_progress', async () => {
  const f = await db()
  const req = await f.user('req@x.test')
  const [ana, bo] = [await f.insyter('ana'), await f.insyter('bo')]
  const q = await f.inquiry(req, { wanted: 5 })
  const b = await f.bundle(q, ana, 1)
  const pending = await f.outline(q, bo)
  // An accepted, overdue outline proposal the requester could cancel.
  const overdue = await f.outline(q, bo)
  await one(f.pg, `select public.accept_inquiry_proposal($1, $2, $3)`, [overdue, req, (await f.prop(overdue)).version])
  await f.pg.query(`update public.inquiry_proposals set deliver_by = current_date - 1 where id = $1`, [overdue])
  assertEquals((await f.lock(b.pid, req, (await f.prop(b.pid)).version as number)).result, 'ok')
  await f.pg.query(`update public.inquiry_proposals set checkout_session_id = 'cs_open' where id = $1`, [b.pid])

  const refused = async (label: string, sql: string, params: unknown[]) => {
    const e = await rejects(f.pg.query(sql, params))
    assertEquals([e.code, e.message], ['P0001', 'checkout_in_progress'], label)
  }
  await refused('decline another proposal', `select public.decline_inquiry_proposal($1, $2, 'no')`, [pending, req])
  await refused('decline the locked bundle', `select public.decline_inquiry_proposal($1, $2)`, [b.pid, req])
  await refused('requester cancel (overdue)', `select public.cancel_inquiry_proposal($1, $2, null)`, [overdue, req])
  await refused('unpublish', `update public.inquiries set status = 'unpublished' where id = $1`, [q])
  await refused('archive', `update public.inquiries set status = 'archived' where id = $1`, [q])
  await refused('close by requester', `select public.inquiry_close_by_requester($1, $2)`, [q, req])
  await refused('Insyter withdraw', `update public.inquiry_proposals set status = 'withdrawn' where id = $1`, [b.pid])
  await refused('declined, any writer', `update public.inquiry_proposals set status = 'declined' where id = $1`, [b.pid])
  await refused('Insyter message edit', `update public.inquiry_proposals set abstract = 'sneaky' where id = $1`, [b.pid])
  await refused('price', `update public.inquiry_proposals set price_cents = 100 where id = $1`, [b.pid])

  assertEquals([(await f.inq(q)).status, (await f.inq(q)).closed_by_requester_at], ['in_progress', null])
  assertEquals([(await f.prop(b.pid)).status, (await f.prop(pending)).status, (await f.prop(overdue)).status], ['submitted', 'submitted', 'accepted'])

  // Not content: still writable while locked (the requester opening it, the route's session id).
  await f.pg.query(`update public.inquiry_proposals set owner_seen_at = now(), checkout_session_id = 'cs_open' where id = $1`, [b.pid])

  // The lock expires → every one of them goes through again.
  await f.pg.query(`update public.inquiry_proposals set checkout_locked_until = now() - interval '1 minute' where id = $1`, [b.pid])
  assertEquals((await one<{ r: Res }>(f.pg, `select public.decline_inquiry_proposal($1, $2, 'no') as r`, [pending, req])).r.result, 'ok')
  assertEquals((await one<{ r: Res }>(f.pg, `select public.cancel_inquiry_proposal($1, $2, null) as r`, [overdue, req])).r.result, 'ok')
  await f.pg.query(`update public.inquiry_proposals set abstract = 'Edited after' where id = $1`, [b.pid])
  await f.pg.query(`update public.inquiries set status = 'unpublished' where id = $1`, [q])
})

Deno.test('lock exemptions: settle completing the inquiry, release, admin takedown + system cancel, account deletion', async () => {
  const f = await db()
  const req = await f.user('req@x.test')
  const [ana, bo] = [await f.insyter('ana'), await f.insyter('bo')]
  const lockIt = async (pid: string, session: string) => {
    assertEquals((await f.lock(pid, req, (await f.prop(pid)).version as number)).result, 'ok')
    await f.pg.query(`update public.inquiry_proposals set checkout_session_id = $2 where id = $1`, [pid, session])
  }

  // bundle_settle on a locked bundle; its reevaluate completes the inquiry while ANOTHER bundle
  // is still locked (the automatic completion is not the requester's close).
  const q1 = await f.inquiry(req, { wanted: 1 })
  const a = await f.bundle(q1, ana, 1)
  const other = await f.bundle(q1, bo, 1)
  await lockIt(a.pid, 'cs_a')
  await lockIt(other.pid, 'cs_other')
  assertEquals((await f.settle(a.pid, 'cs_a')).result, 'inserted')
  assertEquals([(await f.prop(a.pid)).status, (await f.inq(q1)).status], ['delivered', 'completed'])
  assertEquals((await f.prop(other.pid)).status, 'submitted', 'still locked: skipped')
  // …and its release (the session expired) cancels it.
  assertEquals((await f.release(other.pid, 'cs_other')).result, 'ok')
  assertEquals((await f.prop(other.pid)).status, 'cancelled')

  // Admin takedown: the moderated_at + unpublished write, then the system cancel of the locked bundle.
  const q2 = await f.inquiry(req, { wanted: 3 })
  const t = await f.bundle(q2, ana, 1)
  await lockIt(t.pid, 'cs_t')
  await f.pg.query(`update public.inquiries set status = 'unpublished', moderated_at = now() where id = $1`, [q2])
  assertEquals((await one<{ r: Res }>(f.pg, `select public.cancel_inquiry_proposal($1, null, 'moderation') as r`, [t.pid])).r.result, 'ok')
  assertEquals([(await f.inq(q2)).status, (await f.prop(t.pid)).status], ['unpublished', 'cancelled'])

  // Account deletion (the RN path: public.users deleted → retire): archived, the locked bundle cancelled.
  const q3 = await f.inquiry(req, { wanted: 3 })
  const d = await f.bundle(q3, ana, 1)
  await lockIt(d.pid, 'cs_d')
  // The exemption covers the retire's own write only: a status write right after it, in the
  // same transaction, is guarded again (the whole transaction rolls back).
  const leak = await rejects(f.pg.exec(`do $$ begin
    perform public.inquiry_retire_for_deleted_requester('${q3}');
    update public.inquiries set status = 'unpublished' where id = '${q3}';
  end $$;`))
  assertEquals(leak.message, 'checkout_in_progress')
  assertEquals((await f.inq(q3)).status, 'open')
  await f.pg.query(`delete from public.users where auth_user_id = $1`, [req])
  assertEquals([(await f.inq(q3)).status, (await f.inq(q3)).title], ['archived', '[deleted]'])
  assertEquals([(await f.prop(d.pid)).status, (await f.prop(d.pid)).cancel_reason], ['cancelled', 'requester_deleted'])
  assertEquals((await f.inq(q2)).status, 'archived', 'the taken-down inquiry too, its cancelled bundle\'s session still open')
})

Deno.test('read time: a listed insyt needs read_time_min > 0 (bundle_line_read_time), at submit and on a raw insert', async () => {
  const f = await db()
  const req = await f.user('req@x.test')
  const ana = await f.insyter('ana')
  const q = await f.inquiry(req, { wanted: 5 })
  for (const readTime of [null, 0, -3]) {
    const id = await f.draft(ana, q, { readTime })
    const e = await rejects(f.pg.query(
      `select public.submit_bundle_proposal($1, $2, 'msg', $3::jsonb, $4::jsonb, $5)`,
      [q, ana, JSON.stringify([{ insyt_uuid: id, price_cents: 1000 }]), JSON.stringify(RULES), DAILY_CAP],
    ))
    assertEquals([e.code, e.message], ['P0001', 'bundle_line_read_time'], String(readTime))
  }
  assertEquals((await one<{ n: number }>(f.pg, `select count(*)::int n from public.inquiry_proposals`)).n, 0, 'the submit rolled back whole')
  const b = await f.bundle(q, ana, 1)
  const raw = await rejects(f.pg.query(`insert into public.inquiry_proposal_lines (proposal_id, insyt_uuid, price_cents) values ($1, $2, 1000)`,
    [b.pid, await f.draft(ana, q, { readTime: null })]))
  assertEquals(raw.message, 'bundle_line_read_time')
  // Set → listable.
  assertEquals((await f.submit(q, ana, [{ insyt_uuid: await f.draft(ana, q, { readTime: 1 }), price_cents: 1000 }])).result, 'ok')
})

Deno.test('publish validation: a listed insyt needs a title (not the save placeholder) and a sport, at submit, on edit and on a raw insert', async () => {
  const f = await db()
  const req = await f.user('req@x.test')
  const ana = await f.insyter('ana')
  const q = await f.inquiry(req, { wanted: 10 })
  const reason = async (id: string) => {
    const r = await f.submit(q, ana, [{ insyt_uuid: id, price_cents: 1000 }])
    return r.reason ?? r.result
  }
  // save_draft stores a blank title as 'Untitled draft' and a blank sport as 'soccer'.
  assertEquals(await reason(await f.draft(ana, q, { title: 'Untitled draft' })), 'not_publishable', 'the save placeholder')
  assertEquals(await reason(await f.draft(ana, q, { title: '   ' })), 'not_publishable', 'a blank title')
  assertEquals(await reason(await f.draft(ana, q, { sport: null })), 'not_publishable', 'no sport')
  assertEquals(await reason(await f.draft(ana, q, { sport: ' ' })), 'not_publishable', 'a blank sport')
  assertEquals((await one<{ n: number }>(f.pg, `select count(*)::int n from public.inquiry_proposals`)).n, 0, 'nothing written')
  // The 150-character cap (the column caps it on this schema; the rule says it anyway).
  const capped = (t: string) => one<{ r: boolean }>(f.pg, `select public.bundle_insyt_publishable($1, 'soccer') r`, [t]).then((x) => x.r)
  assertEquals([await capped('x'.repeat(150)), await capped('x'.repeat(151)), await capped('  Untitled draft  ')], [true, false, false])

  // The lines guard is the backstop for both RPCs: an edit adding one, and a raw insert.
  const b = await f.bundle(q, ana, 1)
  const before = (await f.prop(b.pid)).version
  const bad = await f.draft(ana, q, { title: 'Untitled draft' })
  const e = await rejects(f.pg.query(
    `select public.update_bundle_lines($1, $2, $3::jsonb, null, $4::jsonb, null, null, false, null)`,
    [b.pid, ana, JSON.stringify([{ insyt_uuid: b.ids[0], price_cents: 1000 }, { insyt_uuid: bad, price_cents: 1000 }]), JSON.stringify(RULES)],
  ))
  assertEquals([e.code, e.message], ['P0001', 'bundle_line_publish'])
  assertEquals([(await f.lines(b.pid)).length, (await f.prop(b.pid)).version], [1, before], 'the edit rolled back whole')
  const raw = await rejects(f.pg.query(`insert into public.inquiry_proposal_lines (proposal_id, insyt_uuid, price_cents) values ($1, $2, 1000)`,
    [b.pid, await f.draft(ana, q, { sport: null })]))
  assertEquals(raw.message, 'bundle_line_publish')
  // Fixed → listable.
  await f.pg.query(`update public.insyts set title = 'Left back, U19' where id = $1`, [bad])
  assertEquals(await reason(bad), 'ok')
})

Deno.test('unpublish releases the unlisted bundle drafts; a pending bundle keeps its lines; expiry writes nothing', async () => {
  const f = await db()
  const req = await f.user('req@x.test')
  const ana = await f.insyter('ana')
  const released = async (id: string) => {
    const r = await f.ins(id)
    return [r.inquiry_proposal_id, r.bundle_inquiry_id, r.visibility, r.status]
  }
  const PUBLIC_DRAFT = [null, null, 'public', 'draft']

  const q = await f.inquiry(req, { wanted: 10 })
  const unlisted = await f.draft(ana, q)
  const pending = await f.bundle(q, ana, 2)
  const declined = await f.bundle(q, ana, 1)
  await one(f.pg, `select public.decline_inquiry_proposal($1, $2, 'no')`, [declined.pid, req])
  assertEquals((await f.ins(declined.ids[0])).bundle_inquiry_id, q, 'declined while live: still a bundle draft')

  await f.pg.query(`update public.inquiries set status = 'unpublished' where id = $1`, [q])
  for (const id of [unlisted, declined.ids[0]]) assertEquals(await released(id), PUBLIC_DRAFT, id)
  // The pending bundle is still acceptable after an unpublish: untouched.
  assertEquals((await f.prop(pending.pid)).status, 'submitted')
  assertEquals((await f.lines(pending.pid)).length, 2)
  for (const id of pending.ids) {
    const r = await f.ins(id)
    assertEquals([r.inquiry_proposal_id, r.bundle_inquiry_id, r.visibility], [pending.pid, q, 'private'], id)
  }
  // Withdrawn while unpublished → released straight away, not stranded.
  await f.pg.query(`update public.inquiry_proposals set status = 'withdrawn' where id = $1`, [pending.pid])
  for (const id of pending.ids) assertEquals(await released(id), PUBLIC_DRAFT, id)
  // Re-publishing doesn't re-attach anything.
  await f.pg.query(`update public.inquiries set status = 'open' where id = $1`, [q])
  assertEquals(await released(unlisted), PUBLIC_DRAFT)

  // Expiry is derived (open_until passed), never a status write: the drafts stay bundle drafts.
  const q2 = await f.inquiry(req, { wanted: 10 })
  const d2 = await f.draft(ana, q2)
  await f.pg.query(`update public.inquiries set open_until = now() - interval '1 day' where id = $1`, [q2])
  const r2 = await f.ins(d2)
  assertEquals([r2.bundle_inquiry_id, r2.visibility], [q2, 'private'])
})

// ── purchases indexes ───────────────────────────────────────────────────────

Deno.test('indexes: two N-row sessions coexist; a single-insyt duplicate is still refused by both', async () => {
  const f = await db()
  const ins = (session: string, slug: string, writer: string | null, blob: string | null) =>
    f.pg.query(`insert into public.purchases (stripe_session_id, insyt_id, writer, stripe_blob, buyer_email) values ($1, $2, $3, $4::json, 'b@x.test')`,
      [session, slug, writer, blob])
  for (const s of ['cs_a', 'cs_b']) for (const slug of ['one', 'two', 'three']) await ins(s, slug, 'rn_webhook', null)
  assertEquals((await one<{ n: number }>(f.pg, `select count(*)::int n from public.purchases`)).n, 6)
  assertEquals((await rejects(ins('cs_a', 'two', 'rn_webhook', null))).code, '23505')
  // purchases_rn_session_uidx alone (no writer marker, stripe_blob null)…
  await ins('cs_c', 'x', null, null)
  assertEquals((await rejects(ins('cs_c', 'x', null, null))).code, '23505')
  // …and purchases_rn_session_once alone (writer marker, a blob).
  await ins('cs_d', 'x', 'rn_webhook', '{}')
  assertEquals((await rejects(ins('cs_d', 'x', 'rn_webhook', '{}'))).code, '23505')
  // n8n's twin (blob, no marker) stays outside both.
  await ins('cs_c', 'x', 'n8n', '{}')
})

Deno.test('creator_own_sales: one row per (session, insyt); twin rows of one single-insyt checkout still collapse', async () => {
  const f = await db()
  const add = (session: string, slug: string, writer: string, blob: string | null) =>
    f.pg.query(`insert into public.purchases (stripe_session_id, insyt_id, writer, stripe_blob, buyer_email, creator_email, amount_paid)
                values ($1, $2, $3, $4::json, 'b@x.test', 'ana@x.test', 1000)`, [session, slug, writer, blob])
  for (const slug of ['one', 'two', 'three']) await add('cs_bundle', slug, 'rn_webhook', null)
  await add('cs_single', 'solo', 'rn_webhook', null)
  await add('cs_single', 'solo', 'n8n', '{}')
  await f.pg.query(`select set_config('request.jwt.claims', '{"email":"ana@x.test"}', false)`)
  const rows = (await f.pg.query<{ insyt_id: string }>(`select insyt_id from public.creator_own_sales() order by insyt_id`)).rows
  assertEquals(rows.map((r) => r.insyt_id), ['one', 'solo', 'three', 'two'])
})

// ── Privileges, compatibility, re-run ───────────────────────────────────────

Deno.test('privileges: RPCs service_role only; the lines table and the recreated get496 views closed to the API roles', async () => {
  const f = await db()
  const fn = async (role: string, sig: string) =>
    (await one<{ r: boolean }>(f.pg, `select has_function_privilege($1, $2, 'execute') as r`, [role, sig])).r
  const tbl = async (role: string, t: string) =>
    (await one<{ r: boolean }>(f.pg, `select has_table_privilege($1, $2, 'select') as r`, [role, t])).r
  for (const sig of [
    'public.submit_bundle_proposal(uuid, uuid, text, jsonb, jsonb, integer, uuid, text, text, text)',
    'public.update_bundle_lines(uuid, uuid, jsonb, text, jsonb, text, text, boolean, uuid)',
    'public.decline_inquiry_proposal(uuid, uuid, text)',
    'public.cancel_inquiry_proposal(uuid, uuid, text)',
    'public.bundle_checkout_lock(uuid, uuid, integer)',
    'public.bundle_checkout_release(uuid, text)',
    'public.bundle_settle(text, uuid, text, uuid, boolean, jsonb, jsonb, jsonb, timestamptz)',
    'public.inquiry_proposal_slots(public.inquiry_proposals)',
    'public.accept_inquiry_proposal(uuid, uuid, integer)',
    'public.inquiry_reevaluate(uuid)',
    'public.inquiry_close_by_requester(uuid, uuid)',
    'public.submit_inquiry_proposal(uuid, uuid, text, text, integer, integer, date, integer, uuid, text, text, text)',
  ]) {
    assertEquals([await fn('anon', sig), await fn('authenticated', sig), await fn('service_role', sig)], [false, false, true], sig)
  }
  for (const sig of [
    'public.inquiry_proposal_lines_guard()', 'public.inquiry_proposal_lines_sync()', 'public.insyts_proposal_kind_sync()',
    'public.insyts_bundle_freeze()', 'public.insyt_attachments_bundle_freeze()', 'public.insyts_bundle_version()',
    'public.inquiry_proposals_bundle_status()', 'public.inquiries_bundle_drafts_release()', 'public.creator_own_sales()',
    'public.inquiries_bundle_checkout_guard()', 'public.inquiry_bundle_checkout_open(uuid)',
    'public.inquiry_retire_for_deleted_requester(uuid)', 'public.bundle_insyt_publishable(text, text)',
  ]) {
    assertEquals([await fn('anon', sig), await fn('authenticated', sig)], [false, false], sig)
  }
  for (const t of ['public.admin_inquiry_stats_v', 'public.admin_inquiry_proposal_signals_v', 'public.inquiry_proposal_lines']) {
    assertEquals([await tbl('anon', t), await tbl('authenticated', t), await tbl('service_role', t)], [false, false, true], t)
  }
  assertEquals((await one<{ r: boolean }>(f.pg, `select relrowsecurity r from pg_class where oid = 'public.inquiry_proposal_lines'::regclass`)).r, true)
  assertEquals((await one<{ n: number }>(f.pg, `select count(*)::int n from pg_policies where tablename = 'inquiry_proposal_lines'`)).n, 0)
  // The new insyts columns aren't readable by the API roles.
  for (const col of ['inquiry_proposal_kind', 'bundle_inquiry_id', 'edit_frozen_until']) {
    const r = await one<{ r: boolean }>(f.pg, `select has_column_privilege('anon', 'public.insyts', $1, 'select') r`, [col])
    assertEquals(r.r, false, col)
  }
})

Deno.test('get496 view: a paid bundle takes one slot per line in is_awaiting; service_role reads it', async () => {
  const f = await db()
  const req = await f.user('req@x.test')
  const [ana, bo] = [await f.insyter('ana'), await f.insyter('bo')]
  const q = await f.inquiry(req, { wanted: 2 })
  const b = await f.bundle(q, ana, 2)
  const waiting = await f.outline(q, bo)
  await f.pg.query(`update public.inquiry_proposals set created_at = now() - interval '4 days' where id = $1`, [waiting])
  await f.pg.exec(`set role service_role`)
  const sig = async () => (await one<Row>(f.pg, `select is_awaiting from public.admin_inquiry_proposal_signals_v where id = $1`, [waiting])).is_awaiting
  assertEquals(await sig(), true)
  await f.pg.exec(`reset role`)
  // Paid: 2 of 2 slots → the waiting outline proposal is no longer acceptable (it was cancelled
  // as the inquiry completed; force it back to submitted to read the slot count alone).
  assertEquals((await f.settle(b.pid, 'cs_view')).result, 'inserted')
  await f.pg.query(`update public.inquiry_proposals set status = 'submitted', cancel_reason = null where id = $1`, [waiting])
  await f.pg.exec(`set role service_role`)
  assertEquals(await sig(), false)
  await f.pg.exec(`reset role`)
})

Deno.test('outline compatibility: submit → accept → deliver works exactly as before', async () => {
  const f = await db()
  const req = await f.user('req@x.test')
  const ana = await f.insyter('ana')
  const q = await f.inquiry(req, { wanted: 1 })
  const p = await f.outline(q, ana)
  const before = await f.prop(p)
  assertEquals([before.kind, before.lines_rev, before.version], ['outline', 0, 1])
  await f.pg.query(`update public.inquiry_proposals set abstract = 'Edited' where id = $1`, [p])
  assertEquals((await f.prop(p)).version, 2)
  assertEquals((await one<{ r: Res }>(f.pg, `select public.accept_inquiry_proposal($1, $2, 1) as r`, [p, req])).r.result, 'stale')
  assertEquals((await one<{ r: Res }>(f.pg, `select public.accept_inquiry_proposal($1, $2, 2) as r`, [p, req])).r.result, 'ok')
  const i = (await one<{ id: string }>(f.pg, `insert into public.insyts (title, abstract, price_eur, status, inquiry_proposal_id) values ('t', 'a', 1000, 'draft', $1) returning id`, [p])).id
  await f.pg.query(`update public.insyts set status = 'live' where id = $1`, [i])
  const after = await f.prop(p)
  assertEquals([after.status, after.insyt_id], ['delivered', i])
  assertEquals((await f.inq(q)).status, 'completed')
  // The outline check still holds.
  const e = await rejects(f.pg.query(`insert into public.inquiry_proposals (inquiry_id, abstract, price_cents, terms_accepted_at) values ($1, 'a', 100, now())`, [q]))
  assertEquals(e.code, '23514')
})

Deno.test('the migration re-runs (idempotent)', async () => {
  const f = await db()
  const req = await f.user('req@x.test')
  const ana = await f.insyter('ana')
  const q = await f.inquiry(req)
  const b = await f.bundle(q, ana, 2)
  await f.pg.exec(MIGRATION)
  assertEquals((await f.lines(b.pid)).length, 2)
  assertEquals((await f.ins(b.ids[0])).inquiry_proposal_kind, 'bundle')
  assertEquals((await f.settle(b.pid, 'cs_rerun')).result, 'inserted')
})
