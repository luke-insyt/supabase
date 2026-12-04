// GET-520 — GDPR soft delete on a real Postgres (PGlite, in-process; no Docker, no network, no
// secrets). Runs 20261204120000_get520_gdpr_user_deletion.sql over a stand-in of every table it
// touches (column shapes copied from the staging catalog, 2026-12-04) and asserts
// feature.md §3.5 / §4 and requirements S1–S8: the scrub, every email column, recounts, the
// retention row, report sums unchanged, the trigger-replay order (insyter_deleted, not
// insyter_demoted), auth sessions/identities gone, blockers, idempotency, the column guard,
// is_active_user + the restrictive RLS, the hard-delete refactor, and the two guard tests.
// Destructive checks run here, never on staging.
//
// Run (from the supabase repo root):
//   DENO_NO_PACKAGE_JSON=1 npx -y deno@2.1.4 test -A supabase/tests/get520_gdpr_user_deletion_test.ts
import { assert, assertEquals, assertRejects } from 'jsr:@std/assert@1'
import { PGlite } from 'npm:@electric-sql/pglite@0.2.17'

type Db = PGlite
const MIG = await Deno.readTextFile(new URL('../migrations/20261204120000_get520_gdpr_user_deletion.sql', import.meta.url))

// Every text column holding an email on staging (information_schema, 2026-12-04), with the
// disposition soft_delete_user applies. A new *email* column must be added here AND handled in
// the migration — guard (a) below fails otherwise. Mirrors feature.md §3.5 step 5.
export const EMAIL_COLUMNS: Record<string, string> = {
  'auth.identities.email': 'auth api (server) / non-email identities deleted',
  'auth.saml_relay_states.for_email': 'unused (no SAML)',
  'auth.users.email': 'auth api (server)',
  'auth.users.email_change': 'auth api (server)',
  'auth.users.email_change_token_current': 'auth api (server)',
  'auth.users.email_change_token_new': 'auth api (server)',
  'public.creator_payouts.paid_by_email': 'kept — the paying admin, admins cannot be deleted',
  'public.inquiry_email_invites.email': 'placeholder',
  'public.insyt_reports.reporter_email': 'anonymise_user_followups',
  'public.insyt_status.creator_email': 'placeholder',
  'public.insyt_update_notifications.creator_email': 'placeholder',
  'public.insyts.creator_email': 'placeholder',
  'public.purchases.buyer_email': 'placeholder',
  'public.purchases.creator_email': 'placeholder',
  'public.share_refs.recipient_email': 'null',
  'public.social_search_budgets.user_email': 'placeholder',
  'public.social_search_clarify_rounds.user_email': 'placeholder',
  'public.social_search_reviews.user_email': 'placeholder',
  'public.social_searches.user_email': 'placeholder',
  'public.terms_acceptances.email': 'anonymise_terms_acceptances',
  'public.users.email': 'placeholder',
  'public.waitlist.email': 'row deleted',
}

const STAND_IN = `
create role anon; create role authenticated; create role service_role bypassrls;
create schema auth;
create table auth.users (id uuid primary key default gen_random_uuid(), email text,
  email_change text, email_change_token_current text, email_change_token_new text);
create table auth.identities (id uuid primary key default gen_random_uuid(), user_id uuid, provider text, email text);
create table auth.sessions (id uuid primary key default gen_random_uuid(), user_id uuid);
create table auth.refresh_tokens (id bigserial primary key, user_id varchar, session_id uuid references auth.sessions(id) on delete cascade);
create table auth.one_time_tokens (id uuid primary key default gen_random_uuid(), user_id uuid);
create table auth.flow_state (id uuid primary key default gen_random_uuid(), user_id uuid);
create table auth.audit_log_entries (id uuid primary key default gen_random_uuid(), payload json);
create table auth.saml_relay_states (id uuid primary key default gen_random_uuid(), for_email text);
create function auth.uid() returns uuid language sql stable as
  $$ select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid $$;
grant usage on schema auth to anon, authenticated, service_role;
grant execute on function auth.uid() to anon, authenticated, service_role;

alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant execute on functions to anon, authenticated, service_role;

create table public.users (
  id uuid primary key default gen_random_uuid(), auth_user_id uuid unique,
  email varchar not null unique, username varchar unique, display_name varchar,
  profile_image_url varchar, bio text, organization varchar, organization_type text,
  role text not null default 'user', roles text[] not null default '{}',
  is_creator boolean default false, creator_activated_at timestamptz, creator_terms_accepted_at timestamptz,
  credentials text, experience_years integer, specializations text[],
  stripe_subscription_price_id varchar, stripe_customer_id varchar, stripe_connect_id varchar,
  stripe_connect_onboarded boolean, follower_count integer default 0, following_count integer default 0,
  report_count integer default 0, last_logged_in_at timestamptz, created_at timestamptz default now(),
  agreement_version varchar, signature_name varchar, signature_ip varchar, signed_at timestamptz,
  webflow_creator_id text, headline text, location text, website text, cover_image_url text,
  search_vector tsvector generated always as (to_tsvector('simple', coalesce(display_name,'') || ' ' || coalesce(headline,'') || ' ' || coalesce(bio,''))) stored,
  sports text[] not null default '{}', content_types text[] not null default '{}',
  hide_location boolean not null default false, hide_website boolean not null default false,
  sponsor_links jsonb not null default '[]'::jsonb);
create table public.purchases (id bigserial primary key, buyer_email text, creator_email text, insyt_id text, amount_paid numeric, vat_amount_cents integer);
create table public.insyts (id uuid primary key default gen_random_uuid(), insyt_id text, creator_email text,
  creator_auth_user_id uuid, creator_display_name text, is_hidden boolean default false);
create table public.insyt_status (id uuid primary key default gen_random_uuid(), creator_email text);
create table public.insyt_update_notifications (id bigserial primary key, creator_email text);
create table public.social_searches (id uuid primary key default gen_random_uuid(), user_email text, cost_cents integer);
create table public.social_search_clarify_rounds (id uuid primary key default gen_random_uuid(), user_email text);
create table public.social_search_reviews (id uuid primary key default gen_random_uuid(), user_email text);
create table public.social_search_budgets (id uuid primary key default gen_random_uuid(), user_email text);
create table public.social_search_saved_players (id uuid primary key default gen_random_uuid(), auth_user_id uuid, name text);
create table public.inquiry_email_invites (id uuid primary key default gen_random_uuid(), email text);
create table public.share_refs (id uuid primary key default gen_random_uuid(), owner_id uuid, recipient_email text, opens_count integer default 0);
create table public.waitlist (id uuid primary key default gen_random_uuid(), email text);
create table public.creator_payouts (id uuid primary key default gen_random_uuid(),
  creator_auth_user_id uuid references public.users(auth_user_id), amount_cents integer, paid_by_email text);
create table public.subscription_invoices (id uuid primary key default gen_random_uuid(), subscriber_id uuid, amount_cents integer);
create table public.creator_subscriptions (id uuid primary key default gen_random_uuid(), subscriber_id uuid, creator_id uuid,
  status text, amount_cents integer, started_at timestamptz, created_at timestamptz default now());
create table public.user_social_links (id uuid primary key default gen_random_uuid(), user_id uuid, handle text);
create table public.user_content_preferences (user_id uuid primary key, sports text[], content_types text[], interests text[], intent text[], interest_note text);
create table public.expertise_tags (id uuid primary key default gen_random_uuid(), label text, slug text);
create table public.creator_expertise (user_id uuid, tag_id uuid);
create table public.admin_user_crm (user_id uuid primary key, organization text);
create table public.admin_user_notes (id uuid primary key default gen_random_uuid(), user_id uuid, author_name text, body text, created_at timestamptz default now());
create table public.crm_derived_attributes (user_id uuid primary key, club_name text, league_name text, league_tier smallint,
  country text, derived_interests text[], confidence text, computed_at timestamptz, role text, organization_name text, is_agent boolean);
create table public.user_activity_days (user_id uuid, day date);
create table public.follows (follower_id uuid, creator_id uuid);
create table public.weekly_digest_state (user_id uuid primary key, is_active boolean default true);
create table public.terms_acceptances (id uuid primary key default gen_random_uuid(), auth_user_id uuid, email text,
  signature_name text, ip inet, user_agent text, anonymised_at timestamptz);
create table public.insyt_rules_confirmations (id uuid primary key default gen_random_uuid(), auth_user_id uuid, ip inet, user_agent text, anonymised_at timestamptz);
create table public.insyt_reports (id uuid primary key default gen_random_uuid(), reporter_auth_user_id uuid, reporter_email text,
  reporter_ip inet, reporter_deleted_at timestamptz, note text);
create table public.inquiries (id uuid primary key default gen_random_uuid(), requester_auth_user_id uuid, title text,
  description_html text, tags text[], expertise_slugs text[], status text default 'open');
create table public.inquiry_proposals (id uuid primary key default gen_random_uuid(), inquiry_id uuid, insyter_auth_user_id uuid,
  status text default 'submitted', cancel_reason text);

-- Existing functions/triggers (bodies from staging, 2026-12-04; inquiry_reevaluate stubbed).
create function public.inquiry_reevaluate(p uuid) returns void language sql as $$ select $$;
create function public.inquiry_cancel_insyter_proposals(p_insyter uuid, p_reason text) returns void
language plpgsql security definer set search_path to 'public' as $$
begin
  if p_insyter is null then return; end if;
  update public.inquiry_proposals set status = 'cancelled', cancel_reason = p_reason
   where insyter_auth_user_id = p_insyter and status in ('submitted', 'accepted');
end $$;
create function public.inquiry_retire_for_deleted_requester(p_inquiry_id uuid) returns void
language plpgsql security definer set search_path to 'public' as $$
begin
  update public.inquiries set title = '[deleted]', description_html = '', tags = '{}', expertise_slugs = '{}', status = 'archived'
   where id = p_inquiry_id;
  update public.inquiry_proposals set status = 'cancelled', cancel_reason = 'requester_deleted'
   where inquiry_id = p_inquiry_id and status in ('submitted', 'accepted');
end $$;
create function public.anonymise_terms_acceptances(p_user uuid) returns integer
language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare n integer;
begin
  update public.terms_acceptances set email = null, signature_name = null, ip = null, user_agent = null, anonymised_at = now()
   where auth_user_id = p_user and anonymised_at is null;
  get diagnostics n = row_count; return n;
end $$;
create function public.users_inquiries_on_demote() returns trigger
language plpgsql security definer set search_path to 'public' as $$
begin perform public.inquiry_cancel_insyter_proposals(new.auth_user_id, 'insyter_demoted'); return null; end $$;
create trigger users_inquiries_on_demote after update of is_creator on public.users
  for each row when (old.is_creator and not new.is_creator) execute function public.users_inquiries_on_demote();
-- Pre-GET-520 trigger functions (the migration re-creates them as thin wrappers).
create function public.users_inquiries_on_delete() returns trigger language plpgsql as $$ begin return old; end $$;
create trigger users_inquiries_on_delete before delete on public.users for each row execute function public.users_inquiries_on_delete();
create function public.auth_user_deleted_anonymise_followup() returns trigger language plpgsql as $$ begin return old; end $$;
create trigger on_auth_user_deleted_anonymise_followup after delete on auth.users for each row execute function public.auth_user_deleted_anonymise_followup();
create function public.guard_users_privileged_cols() returns trigger language plpgsql as $$ begin return new; end $$;
create trigger guard_users_privileged_cols before update on public.users for each row execute function public.guard_users_privileged_cols();

-- Views the migration replaces (staging shape).
create view public.creator_search as select auth_user_id, display_name from public.users where is_creator = true;
create view public.admin_user_crm_v as select u.auth_user_id from public.users u;

-- auth.uid()-keyed RLS, so the restrictive loop has something to cover.
alter table public.follows enable row level security;
create policy follows_own on public.follows for all to authenticated
  using (follower_id = auth.uid()) with check (follower_id = auth.uid());
alter table public.users enable row level security;
create policy users_self on public.users for all to authenticated
  using (auth_user_id = auth.uid()) with check (auth_user_id = auth.uid());
`

const SERVICE = `select set_config('request.jwt.claims', '{"role":"service_role"}', false)`

async function db(): Promise<Db> {
  const pg = new PGlite()
  await pg.exec(STAND_IN)
  await pg.exec(MIG)
  await pg.query(SERVICE)
  return pg
}

const one = async <T>(pg: Db, sql: string, params: unknown[] = []) => (await pg.query<T>(sql, params)).rows[0]
const val = async <T>(pg: Db, sql: string, params: unknown[] = []) => Object.values((await one<Record<string, T>>(pg, sql, params)) ?? {})[0]

async function user(pg: Db, email: string, opts: { creator?: boolean; roles?: string[]; username?: string; name?: string } = {}) {
  const id = crypto.randomUUID()
  const name = opts.name ?? `Person ${id.slice(0, 6)}`
  await pg.query(`insert into auth.users (id, email) values ($1, $2)`, [id, email.toLowerCase()])
  await pg.query(
    `insert into public.users (auth_user_id, email, username, display_name, bio, headline, location, website,
       profile_image_url, cover_image_url, is_creator, roles, signature_name, signature_ip, signed_at, agreement_version,
       sports, sponsor_links)
     values ($1,$2,$3,$6,'bio','headline','Berlin','https://x.test','https://img/a.jpg','https://img/c.jpg',
             $4,$5,$6,'1.2.3.4',now(),'v1.0','{football}','[{"url":"https://s"}]')`,
    [id, email, opts.username ?? `u-${id.slice(0, 6)}`, opts.creator ?? false, opts.roles ?? [], name],
  )
  return id
}

const del = (pg: Db, id: string, actor: string, reason = 'GDPR request') =>
  one<{ r: { status: string; blockers?: unknown[] } }>(pg, `select public.soft_delete_user($1, $2, current_date, $3) as r`, [id, actor, reason])

async function world(pg: Db) {
  const admin = await user(pg, 'admin@x.test', { roles: ['admin'] })
  const reader = await user(pg, 'reader@x.test')
  // Case-drifted creator email on purpose (users has the mixed case, insyts the lower).
  const creator = await user(pg, 'Creator@X.test', { creator: true, username: 'creator1', name: 'Real Name' })
  const other = await user(pg, 'other@x.test', { creator: true })
  const cEmail = 'creator@x.test'
  await pg.exec(`
    insert into public.purchases (buyer_email, creator_email, insyt_id, amount_paid, vat_amount_cents) values
      ('reader@x.test', '${cEmail}', 'c-insyt', 10, 190),
      ('${cEmail}', 'other@x.test', 'o-insyt', 20, 380),
      ('CREATOR@x.test', 'other@x.test', 'o-insyt', 5, 95);
    insert into public.insyts (insyt_id, creator_email, creator_auth_user_id, creator_display_name) values
      ('c-insyt', '${cEmail}', '${creator}', 'Real Name'),
      ('c-drift', 'CREATOR@X.TEST', null, 'Real Name'),
      ('o-insyt', 'other@x.test', '${other}', 'Other');
    insert into public.insyt_status (creator_email) values ('${cEmail}');
    insert into public.insyt_update_notifications (creator_email) values ('${cEmail}');
    insert into public.social_searches (user_email, cost_cents) values ('${cEmail}', 42);
    insert into public.social_search_clarify_rounds (user_email) values ('${cEmail}');
    insert into public.social_search_reviews (user_email) values ('${cEmail}');
    insert into public.social_search_budgets (user_email) values ('${cEmail}');
    insert into public.social_search_saved_players (auth_user_id, name) values ('${creator}', 'A Player');
    insert into public.inquiry_email_invites (email) values ('${cEmail}');
    insert into public.share_refs (owner_id, recipient_email) values ('${creator}', 'friend@x.test'), ('${other}', '${cEmail}'), ('${other}', 'keep@x.test');
    insert into public.waitlist (email) values ('${cEmail}'), ('keep@x.test');
    insert into public.creator_payouts (creator_auth_user_id, amount_cents, paid_by_email) values ('${creator}', 900, 'admin@x.test');
    insert into public.subscription_invoices (subscriber_id, amount_cents) values ('${creator}', 500);
    insert into public.creator_subscriptions (subscriber_id, creator_id, status, amount_cents) values ('${creator}', '${other}', 'canceled', 500);
    insert into public.user_social_links (user_id, handle) values ('${creator}', '@real');
    insert into public.user_content_preferences (user_id, sports) values ('${creator}', '{football}');
    insert into public.creator_expertise (user_id, tag_id) values ('${creator}', gen_random_uuid());
    insert into public.admin_user_crm (user_id, organization) values ('${creator}', 'FC Real');
    insert into public.admin_user_notes (user_id, author_name, body) values ('${creator}', 'Admin', 'met Real Name');
    insert into public.crm_derived_attributes (user_id, club_name) values ('${creator}', 'FC Real');
    insert into public.follows (follower_id, creator_id) values ('${reader}', '${creator}'), ('${creator}', '${other}'), ('${reader}', '${other}');
    update public.users set follower_count = 1 where auth_user_id = '${creator}';
    update public.users set follower_count = 2 where auth_user_id = '${other}';
    update public.users set following_count = 2 where auth_user_id = '${reader}';
    update public.users set following_count = 1 where auth_user_id = '${creator}';
    insert into public.weekly_digest_state (user_id) values ('${creator}');
    insert into public.terms_acceptances (auth_user_id, email, signature_name, ip) values ('${creator}', '${cEmail}', 'Real Name', '1.2.3.4');
    insert into public.insyt_rules_confirmations (auth_user_id, ip, user_agent) values ('${creator}', '1.2.3.4', 'UA');
    insert into public.insyt_reports (reporter_auth_user_id, reporter_email, reporter_ip, note) values ('${creator}', '${cEmail}', '1.2.3.4', 'n');
    insert into public.inquiries (id, requester_auth_user_id, title) values ('00000000-0000-4000-8000-000000000001', '${creator}', 'Find me a 9');
    insert into public.inquiries (id, requester_auth_user_id, title) values ('00000000-0000-4000-8000-000000000002', '${other}', 'Other asks');
    insert into public.inquiry_proposals (inquiry_id, insyter_auth_user_id) values ('00000000-0000-4000-8000-000000000002', '${creator}');
    insert into auth.sessions (id, user_id) values ('00000000-0000-4000-8000-0000000000aa', '${creator}');
    insert into auth.refresh_tokens (user_id, session_id) values ('${creator}', '00000000-0000-4000-8000-0000000000aa');
    insert into auth.one_time_tokens (user_id) values ('${creator}');
    insert into auth.flow_state (user_id) values ('${creator}');
    insert into auth.identities (user_id, provider, email) values ('${creator}', 'email', '${cEmail}'), ('${creator}', 'google', '${cEmail}');
    insert into auth.audit_log_entries (payload) values ('{"actor_id":"${creator}","actor_username":"${cEmail}"}'::json);
  `)
  return { admin, reader, creator, other, cEmail }
}

const SUMS = `select (select sum(amount_paid) from public.purchases) p, (select sum(vat_amount_cents) from public.purchases) v,
  (select sum(amount_cents) from public.subscription_invoices) i, (select sum(amount_cents) from public.creator_payouts) o,
  (select sum(amount_cents) from public.creator_subscriptions) s, (select sum(cost_cents) from public.social_searches) c`

Deno.test('soft delete: scrub, emails, hide, rows, counts, auth, retention, audit, report sums (S2–S8)', async () => {
  const pg = await db()
  const w = await world(pg)
  const before = await one(pg, SUMS)
  const ph = `deleted+${w.creator}@getinsyts.invalid`

  assertEquals((await del(pg, w.creator, w.admin)).r.status, 'deleted')

  // S5-AC1 profile scrub
  const u = await one<Record<string, unknown>>(pg, `select * from public.users where auth_user_id = $1`, [w.creator])
  assertEquals(u.display_name, 'Deleted user')
  assertEquals(u.email, ph)
  assert(String(u.username).startsWith('deleted-'))
  for (const c of ['bio', 'headline', 'location', 'website', 'profile_image_url', 'cover_image_url', 'signature_name', 'signature_ip']) {
    assertEquals(u[c], null, c)
  }
  assertEquals(u.sports, [])
  assertEquals(u.sponsor_links, [])
  assertEquals(u.is_creator, false)
  assertEquals(u.deleted_reason, 'gdpr_request')
  assert(u.deleted_at)
  assertEquals(u.signed_at !== null && u.agreement_version, 'v1.0') // not personal on their own

  // S3-AC2 / D1 — every email column (case-insensitive)
  assertEquals(await val(pg, `select count(*)::int from public.purchases where buyer_email = $1`, [ph]), 2)
  assertEquals(await val(pg, `select count(*)::int from public.purchases where creator_email = $1`, [ph]), 1)
  assertEquals(await val(pg, `select count(*)::int from public.insyts where creator_email = $1`, [ph]), 2)
  for (const t of ['insyt_status', 'insyt_update_notifications']) {
    assertEquals(await val(pg, `select creator_email from public.${t}`), ph, t)
  }
  for (const t of ['social_searches', 'social_search_clarify_rounds', 'social_search_reviews', 'social_search_budgets']) {
    assertEquals(await val(pg, `select user_email from public.${t}`), ph, t)
  }
  assertEquals(await val(pg, `select email from public.inquiry_email_invites`), ph)
  assertEquals(await val(pg, `select count(*)::int from public.share_refs where recipient_email is null`), 2) // D4: sent + received
  assertEquals(await val(pg, `select recipient_email from public.share_refs where recipient_email is not null`), 'keep@x.test')
  assertEquals(await val(pg, `select string_agg(email, ',') from public.waitlist`), 'keep@x.test')
  assertEquals(await val(pg, `select paid_by_email from public.creator_payouts`), 'admin@x.test')

  // D3 — both insyts hidden (incl. the drifted, unlinked one), name shows Deleted user
  assertEquals(await val(pg, `select count(*)::int from public.insyts where creator_email = $1 and is_hidden and creator_display_name = 'Deleted user'`, [ph]), 2)
  assertEquals(await val(pg, `select is_hidden from public.insyts where insyt_id = 'o-insyt'`), false)

  // S5-AC2 linked rows
  for (const t of ['user_social_links', 'user_content_preferences', 'creator_expertise', 'admin_user_crm', 'admin_user_notes', 'crm_derived_attributes']) {
    assertEquals(await val(pg, `select count(*)::int from public.${t} where user_id = $1`, [w.creator]), 0, t)
  }
  assertEquals(await val(pg, `select count(*)::int from public.social_search_saved_players`), 0)

  // S4-AC3 counts recount without the deleted user; follow rows kept (S5-AC5)
  assertEquals(await val(pg, `select follower_count from public.users where auth_user_id = $1`, [w.other]), 1)
  assertEquals(await val(pg, `select following_count from public.users where auth_user_id = $1`, [w.reader]), 1)
  assertEquals(await val(pg, `select count(*)::int from public.follows`), 3)
  assertEquals(await val(pg, `select is_active from public.weekly_digest_state where user_id = $1`, [w.creator]), false)

  // S5-AC6 replay — order: insyter_deleted (not demoted); own inquiry retired; followups anonymised
  assertEquals(await val(pg, `select cancel_reason from public.inquiry_proposals`), 'insyter_deleted')
  assertEquals(await val(pg, `select status from public.inquiries where requester_auth_user_id = $1`, [w.creator]), 'archived')
  assertEquals(await val(pg, `select email from public.terms_acceptances`), null)
  assertEquals(await val(pg, `select ip from public.insyt_rules_confirmations`), null)
  assertEquals(await val(pg, `select reporter_email from public.insyt_reports`), null)

  // S2-AC1/AC4 auth
  for (const t of ['sessions', 'one_time_tokens', 'flow_state']) {
    assertEquals(await val(pg, `select count(*)::int from auth.${t} where user_id = $1`, [w.creator]), 0, t)
  }
  assertEquals(await val(pg, `select count(*)::int from auth.refresh_tokens`), 0)
  assertEquals(await val(pg, `select string_agg(provider, ',') from auth.identities where user_id = $1`, [w.creator]), 'email')
  assertEquals(await val(pg, `select count(*)::int from auth.audit_log_entries`), 0)

  // S8 retention + S6 audit
  const r = await one<Record<string, unknown>>(pg, `select * from public.retained_legal_records where user_id = $1`, [w.creator])
  assertEquals(r.original_email, 'creator@x.test')
  assertEquals(r.signature_name, 'Real Name')
  assertEquals(r.agreement_version, 'v1.0')
  assert(r.retain_until)
  const a = await one<Record<string, unknown>>(pg, `select * from public.user_deletion_audit where user_id = $1`, [w.creator])
  assertEquals(a.actor_id, w.admin)
  assert(a.db_done_at)
  assertEquals(a.completed_at, null)

  // S5-AC8 report parity
  assertEquals(await one(pg, SUMS), before)

  // S5-AC9 — no old email / name / handle in any public or auth text column, outside the store
  const cols = (await pg.query<{ s: string; t: string; c: string }>(
    `select c.table_schema s, c.table_name t, c.column_name c from information_schema.columns c
       join information_schema.tables t on t.table_schema = c.table_schema and t.table_name = c.table_name and t.table_type = 'BASE TABLE'
      where c.table_schema in ('public','auth') and c.data_type in ('text','character varying','json','jsonb')
        and c.table_name <> 'retained_legal_records'`,
  )).rows
  for (const needle of ['creator@x.test', 'real name', '@real', 'creator1']) {
    for (const { s, t, c } of cols) {
      const n = await val<number>(pg, `select count(*)::int from ${s}.${t} where lower(${c}::text) like '%' || $1 || '%'`, [needle])
      // auth.users.email + the email identity are changed by the server's Auth step (§6.1).
      if (s === 'auth' && (t === 'users' || t === 'identities') && needle === 'creator@x.test') continue
      assertEquals(n, 0, `${needle} left in ${s}.${t}.${c}`)
    }
  }
  await pg.close()
})

Deno.test('idempotent: a second call is already_deleted, changes nothing, keeps the audit fields (S1-AC5)', async () => {
  const pg = await db()
  const w = await world(pg)
  await del(pg, w.creator, w.admin, 'first')
  const snap = await one(pg, `select * from public.user_deletion_audit`)
  assertEquals((await del(pg, w.creator, w.reader, 'second')).r.status, 'already_deleted')
  assertEquals(await one(pg, `select * from public.user_deletion_audit`), snap)
  await pg.close()
})

Deno.test('blockers: admin, and every billing status incl. incomplete; canceled does not block (S1-AC3/AC4, D2)', async () => {
  const pg = await db()
  const w = await world(pg)
  const b = await del(pg, w.admin, w.reader)
  assertEquals(b.r.status, 'blocked')
  assertEquals((b.r.blockers as { kind: string }[])[0].kind, 'admin')
  for (const status of ['active', 'trialing', 'past_due', 'unpaid', 'incomplete']) {
    await pg.query(`update public.creator_subscriptions set status = $1`, [status])
    const r = await del(pg, w.other, w.admin)
    assertEquals(r.r.status, 'blocked', status)
    assertEquals(await val(pg, `select deleted_at from public.users where auth_user_id = $1`, [w.other]), null)
  }
  await pg.query(`update public.creator_subscriptions set status = 'canceled'`)
  assertEquals((await del(pg, w.other, w.admin)).r.status, 'deleted')
  await pg.close()
})

Deno.test('input checks: self-delete, empty reason, future date, unknown user', async () => {
  const pg = await db()
  const w = await world(pg)
  await assertRejects(() => del(pg, w.admin, w.admin))
  await assertRejects(() => del(pg, w.reader, w.admin, '   '))
  await assertRejects(() => pg.query(`select public.soft_delete_user($1, $2, current_date + 1, 'x')`, [w.reader, w.admin]))
  await assertRejects(() => del(pg, crypto.randomUUID(), w.admin))
  await pg.close()
})

Deno.test('grants: authenticated cannot run the deletion functions or read the new tables', async () => {
  const pg = await db()
  const w = await world(pg)
  await pg.exec(`set role authenticated`)
  await pg.query(`select set_config('request.jwt.claim.sub', $1, false)`, [w.reader])
  await assertRejects(() => del(pg, w.creator, w.reader))
  await assertRejects(() => pg.query(`select public.deletion_blockers($1)`, [w.creator]))
  await assertRejects(() => pg.query(`select public.revoke_user_sessions($1)`, [w.creator]))
  await assertRejects(() => pg.query(`select * from public.retained_legal_records`))
  await assertRejects(() => pg.query(`select * from public.user_deletion_audit`))
  await pg.close()
})

Deno.test('column guard: a non-service caller cannot set deleted_at / deleted_reason', async () => {
  const pg = await db()
  const w = await world(pg)
  await pg.query(`select set_config('request.jwt.claims', '{"role":"authenticated"}', false)`)
  await assertRejects(() => pg.query(`update public.users set deleted_at = now() where auth_user_id = $1`, [w.reader]))
  await pg.close()
})

Deno.test('restrictive RLS: a deleted user’s token is refused; a user with no users row is active (S2-AC3)', async () => {
  const pg = await db()
  const w = await world(pg)
  await del(pg, w.reader, w.admin)
  await pg.exec(`set role authenticated`)
  await pg.query(`select set_config('request.jwt.claim.sub', $1, false)`, [w.reader])
  assertEquals(await val(pg, `select public.is_active_user()`), false)
  await assertRejects(() => pg.query(`insert into public.follows (follower_id, creator_id) values ($1, $2)`, [w.reader, w.other]))
  assertEquals(await val(pg, `select count(*)::int from public.follows`), 0) // can't even read own rows
  await pg.query(`select set_config('request.jwt.claim.sub', $1, false)`, [crypto.randomUUID()])
  assertEquals(await val(pg, `select public.is_active_user()`), true) // signup path
  await pg.query(`select set_config('request.jwt.claim.sub', $1, false)`, [w.other])
  await pg.query(`insert into public.follows (follower_id, creator_id) values ($1, $2)`, [w.other, w.creator]) // live users unaffected
  await pg.close()
})

Deno.test('hard-delete refactor: the triggers still anonymise followups and retire inquiries', async () => {
  const pg = await db()
  const w = await world(pg)
  await pg.query(`delete from public.creator_payouts`)
  await pg.query(`delete from public.users where auth_user_id = $1`, [w.creator])
  assertEquals(await val(pg, `select status from public.inquiries where requester_auth_user_id = $1`, [w.creator]), 'archived')
  assertEquals(await val(pg, `select cancel_reason from public.inquiry_proposals`), 'insyter_deleted')
  await pg.query(`delete from auth.users where id = $1`, [w.creator])
  assertEquals(await val(pg, `select reporter_deleted_at is not null from public.insyt_reports`), true)
  assertEquals(await val(pg, `select ip from public.insyt_rules_confirmations`), null)
  await pg.close()
})

Deno.test('admin CRM view lists deleted users with their state; creator_search drops them', async () => {
  const pg = await db()
  const w = await world(pg)
  await del(pg, w.creator, w.admin)
  const row = await one<{ deleted_at: string; deletion_status: string }>(pg, `select deleted_at, deletion_status from public.admin_user_crm_v where auth_user_id = $1`, [w.creator])
  assert(row.deleted_at)
  assertEquals(row.deletion_status, 'incomplete')
  await pg.query(`update public.user_deletion_audit set auth_error = 'x'`)
  assertEquals(await val(pg, `select deletion_status from public.admin_user_crm_v where auth_user_id = $1`, [w.creator]), 'auth_failed')
  await pg.query(`update public.user_deletion_audit set completed_at = now(), auth_error = null`)
  assertEquals(await val(pg, `select deletion_status from public.admin_user_crm_v where auth_user_id = $1`, [w.creator]), null)
  assertEquals(await val(pg, `select count(*)::int from public.creator_search where auth_user_id = $1`, [w.creator]), 0)
  await pg.close()
})

Deno.test('guard (a): every *email* column in the stand-in is in EMAIL_COLUMNS (mirrors staging)', async () => {
  const pg = await db()
  const found = (await pg.query<{ c: string }>(
    `select c.table_schema || '.' || c.table_name || '.' || c.column_name c from information_schema.columns c
       join information_schema.tables t on t.table_schema = c.table_schema and t.table_name = c.table_name and t.table_type = 'BASE TABLE'
      where c.table_schema in ('public','auth') and c.column_name ~* 'email' and c.data_type in ('text','character varying')
        and c.table_name not in ('retained_legal_records')`,
  )).rows.map((r) => r.c)
  for (const c of found) assert(c in EMAIL_COLUMNS, `unhandled email column ${c}`)
  await pg.close()
})

Deno.test('guard (b): every auth.uid()-policied table has the restrictive _active_user policy', async () => {
  const pg = await db()
  const missing = (await pg.query<{ t: string }>(
    `select distinct schemaname || '.' || tablename t from pg_policies p
      where (coalesce(qual,'') || coalesce(with_check,'')) ~ 'auth\\.uid\\(\\)'
        and not exists (select 1 from pg_policies q where q.schemaname = p.schemaname and q.tablename = p.tablename
                          and q.policyname = p.tablename || '_active_user' and q.permissive = 'RESTRICTIVE')`,
  )).rows
  assertEquals(missing, [])
  await pg.close()
})

Deno.test('the migration is re-runnable (idempotent)', async () => {
  const pg = await db()
  await pg.exec(MIG)
  await pg.close()
})
