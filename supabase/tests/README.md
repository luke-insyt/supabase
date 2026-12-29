# Edge-function integration tests

## price_change_test.py — creator price changes (§13)

Drives the deployed **staging** edge functions and asserts the DB side effects.
Self-cleaning (creates throwaway `*@getinsyt.test` users + rows, deletes them in
teardown). 20 assertions; verified green 2026-06-09.

```bash
SUPABASE_SERVICE_ROLE_KEY=<staging service-role key> \
  python3 supabase/tests/price_change_test.py
```
`SUPABASE_URL` and `SUPABASE_ANON_KEY` default to staging. Exit 0 = all passed.

**Covers** (no Stripe test key needed — the functions hold their own key):
set-subscription-price (initial + raise → Stripe Price create, `subscription_prices`
mirror, `subscription_price_changes` log, pending stamp), confirm decline+keep_old
→ `subscription_price_change_results` outcome, the `creator_subscription_revenue`
RPC, and RLS isolation.

**Not yet covered — needs a real Stripe TEST subscription** (these paths call the
Stripe API on the subscriber's live subscription, so a fake `stripe_subscription_id`
won't do): accept (item swap), decline+cancel, and the deadline sweep's
decrease/cancel branches. To add:
1. With a Stripe **test** secret key, create a test customer + subscription on the
   creator's product/price (attach `pm_card_visa`), and use a **Stripe test clock**
   to advance past the deadline for the sweep.
2. Insert the matching `creator_subscriptions` row with that real
   `stripe_subscription_id` (instead of the fake one in step 2 of the script).
3. Call `confirm` with `accept` and assert the Stripe item swapped + outcome
   `accepted`; advance the test clock and POST `process-price-change-deadlines`,
   asserting the decrease/cancel outcomes.
4. Teardown: cancel/delete the Stripe sub + customer + test clock.

Note: each run creates harmless Stripe **test-mode** Price objects (not cleaned up).

## rating_subscriber_test.py — subscribers can rate paid insyts (§ ratings)

Verifies the `submit-insyt-rating` eligibility change (2026-06-10): a paid insyt
is rateable by a purchaser **or** an active subscriber to the creator. Creates a
throwaway user, asserts **403 before** subscribing → **200 after**, and that the
rating row lands; self-cleaning (deleting the user cascades the sub + rating, and
the aggregate trigger recomputes). 4 assertions; verified green.

```bash
SUPABASE_SERVICE_ROLE_KEY=<staging service-role key> \
  python3 supabase/tests/rating_subscriber_test.py
```
Override `RATING_CREATOR_ID` / `RATING_INSYT_ID` to target a different paid insyt.

## insyt_search_reader_test.ts — GET-340: Player search never sees paid insyt content

Runs the two GET-340 migrations (`20261017220908_get340_insyt_search_reader`,
`20261018114553_get340_insyt_reviews`) on a **real Postgres in-process** (PGlite, no Docker,
no network, no secrets) over a minimal stand-in of the tables they touch, and asserts the wall:
the reader role can read no table or view; anon/authenticated can't call `match` / `by_ids`;
only the free-field allow-list leaves (never a `GET340_PAID_*` marker); eligibility + dedupe;
exact-phrase player matching first (never the Insyter's name, never a prefix); tsquery operators
can't break or widen a query; the definer functions the reader can run are exactly the two;
both migrations idempotent; the area-save function keeps its old call shape; reviews take
`insyt` (±1). 10 tests, ~3 s. Verified 2026-10-18 that adding a table grant to the reader
fails it.

```bash
deno test -A supabase/tests/insyt_search_reader_test.ts
# no local Deno:
npx -y deno@2.1.4 test -A supabase/tests/insyt_search_reader_test.ts
```
In the side-by-side checkout (this repo nested inside `webflow-code`), prefix
`DENO_NO_PACKAGE_JSON=1` so Deno ignores webflow-code's `package.json` / `node_modules`.

## insyt_search_reader_live_test.ts — the same wall, live on staging

Connects as the real `insyt_search_reader` through the Supavisor pooler and checks: refused on
`insyts` (incl. `title`), `insyt_attachments`, `users`, the view, `storage.objects`; `match` /
`by_ids` return exactly the allow-list with no `GET340_PAID_*` marker (uses the `get340-test`
fixtures); and the SECURITY DEFINER functions the reader can execute are exactly the **reviewed
list pinned in the file** — a new one fails until it's reviewed and added. Skipped (ignored)
without `INSYT_SEARCH_DB_URL`; refuses to run against the prod ref. Load the URL from an env
file, never inline (it holds the reader's password):

```bash
DENO_NO_PACKAGE_JSON=1 npx -y deno@2.1.4 test -A \
  --env-file=../getinsyts-native/server/.env supabase/tests/insyt_search_reader_live_test.ts
```
Re-run after any migration touching `insyts`, `users`, storage or `insyt_search`, and before
a release. 3 tests; green on staging 2026-10-18.

## inquiry_email_invites_test.ts + inquiry_email_invites_live_test.ts — GET-373 email invites

**Offline (PGlite, no network/secrets):** runs `20261120090000_get373_inquiry_email_invites.sql`
on a stand-in (with Supabase's default privileges, so the server-only revokes are really tested)
and asserts the add/claim RPC refusals, the redefined `inquiry_targets_cap` trigger, the rolling
24 h cap, the account-deletion cascade and the grants. 18 tests.

```bash
DENO_NO_PACKAGE_JSON=1 deno test -A supabase/tests/inquiry_email_invites_test.ts
```

**Live (staging only, after the migration is applied):** PGlite is a single connection, so the
row-lock / advisory-lock serialisation is proven here with real parallel RPC calls — two adds
racing at a total of 8 (exactly one wins) and three adds racing the 20/24 h cap (exactly two win).
Skipped unless `SUPABASE_URL` + `SUPABASE_SERVICE_ROLE_KEY` are set; refuses the prod ref;
self-cleaning (`get373-*@getinsyts.test` throwaways).

```bash
deno test -A --env-file=<path to getinsyts-native/server/.env> supabase/tests/inquiry_email_invites_live_test.ts
```

## get459_open_mode_test.ts — GET-459 "Open for everyone" migration

**Offline (PGlite, no network/secrets):** runs `20261121120000_get459_open_mode.sql` on a stand-in
with pre-existing rows and asserts the `access_mode` backfill (drafts too, `updated_at` untouched),
the `released_at` backfill (public inquiry insyts only, GET-73's `updated_at` untouched), every
branch of the `inquiries_access_mode_sync` trigger, the two checks, `release_inquiry_insyt`
(€0 for open, Insyter's price for timed, second call → no row, unpublished / public / non-inquiry
rows skipped), the service_role-only EXECUTE grant, the partial index, and that the file is
idempotent. 12 tests.

```bash
DENO_NO_PACKAGE_JSON=1 deno test -A supabase/tests/get459_open_mode_test.ts
```

The edge-fn side (mode-aware `privateUntil`, `release_price_cents`, the released-open price lock)
is unit-tested in `supabase/functions/submit-create-insyt/inquiry_test.ts`:

```bash
DENO_NO_PACKAGE_JSON=1 deno test --allow-env supabase/functions/submit-create-insyt/
```

## GET-470 — legal registry + acceptance ledger

**Offline (PGlite, no network/secrets):** `get470_legal_registry_test.ts` runs the three GET-470
migrations (`20261125120000` P0, `20261125121000` migration A, `20261125122000` migration B) on a
stand-in built from the real GET-330 / GET-357 / GET-332 §1 migrations and asserts the v1.1 guard,
per-type uniqueness + one current per type, registry immutability (incl. delete/truncate), API
grants, every RPC (sha copy, `terms_changed`, `ref_once`, null-current), append-only ledger +
anonymise path, user deletion anonymising legacy + ledger rows, purchase stamps in both insert
orders (GET-332 anonymity still green), `purchases_rn_session_once`, notices per type,
`submit_inquiry_proposal` (D-8) and the legacy backfill. Since GET-486 A1 it also applies
`20261126120000_get470_drop_legacy_acceptances.sql` (every current-state test runs on the
ledger-only schema) and checks the drop's guard (unmatched legacy row → raises, nothing dropped),
the anonymising of pre-GET-470 orphan twins, the tokenised ↔ anonymised pair passing, and that
`prod-ops/get486-legacy-precheck.sql` agrees with the guard. 27 tests, ~9 s.

```bash
DENO_NO_PACKAGE_JSON=1 npx -y deno@2.1.4 test -A supabase/tests/get470_legal_registry_test.ts
```

**Live on staging (PostgREST, after migration B is applied):** `legal_registry_test.py`
(read-mostly: shape, pinned v1.0 hash = served bytes, grants, 42501 on every RPC) and
`legal_ledger_test.py` (writes PERMANENT ledger rows for throwaway users, deleted — i.e.
anonymised — in teardown). Both refuse the prod ref.

```bash
SUPABASE_SERVICE_ROLE_KEY=<staging service-role key> python3 supabase/tests/legal_registry_test.py
SUPABASE_SERVICE_ROLE_KEY=<staging service-role key> python3 supabase/tests/legal_ledger_test.py
```

**psql:** `sql/legal_v11_guard.sql` (read-only; safe on prod for the P0 dry-run) and
`sql/legal_destructive.sql` (Supabase branch / local DB only — refuses the staging and prod hosts;
rolled back at the end).

## GET-486 B3 — deductions & holds ledger (`insyter_deductions`)

**Offline (PGlite, no network/secrets):** `get486_insyter_deductions_test.ts` runs
`20261126160000_get486_insyter_deductions.sql` on a stand-in (users, insyts, purchases,
subscription_invoices, creator_payouts + items with their unique indexes) and asserts
`record_insyter_deduction` (ownership, reason 1–500, `rule_ref` for claims, hold release = same
amount + once, correction ≤ remaining, refund/chargeback once per sale, GET-487's `stripe` shape),
immutability (no update except settle-once, no delete/truncate, service role SELECT-only), the
derived status of `insyter_deductions_for`, `create_payout_with_settlement` (one transaction; a
hold / settled / foreign row rolls the payout back; 23505 stays), the grants, AC5.8 (no FK to
users) and idempotency. 12 tests, ~3 s.

```bash
DENO_NO_PACKAGE_JSON=1 npx -y deno@2.1.4 test -A supabase/tests/get486_insyter_deductions_test.ts
```

**Live on staging (PostgREST, after the migration is applied):** `legal_deductions_test.py` —
hold/release/claim/correction rules, derived status, PATCH/DELETE refused with the service key,
42501 for anon/authenticated on every RPC, no RLS read with a real token, and the account delete
leaving the rows unchanged. It never records a payout (a payout references `users` with no
ON DELETE, so the throwaway would become undeletable). Rows are immutable, so the throwaway's rows
stay; refuses the prod ref.

```bash
SUPABASE_SERVICE_ROLE_KEY=<staging service-role key> python3 supabase/tests/legal_deductions_test.py
```

`sql/legal_destructive.sql` gained a B3 block (delete/truncate/update refused, user delete keeps
the row); it skips until the table exists on the branch.

## GET-486 B4 — insyt_reports (Report an Insyt)

- `get486_insyt_reports_test.ts` — offline (PGlite): check constraints, the two open-duplicate
  indexes, no client grants, and the D-9 order-proof deletion trigger with and without B2's
  `insyt_rules_confirmations` (reporter delete keeps the note, nulls id/email/IP, sets
  `reporter_deleted_at`).
  `DENO_NO_PACKAGE_JSON=1 npx -y deno@2.1.4 test -A supabase/tests/get486_insyt_reports_test.ts`
- `legal_reports_test.py` — live on staging after the migration merges (open-duplicate indexes,
  constraints, anon/authenticated locked out). Throwaway `get486-reporter-*@getinsyts.test` user.
- `sql/legal_destructive.sql` — the AC4.10 block (branch/local DB only).

## GET-486 B2 — Content & Image Rules confirmations

**Offline (PGlite, no network/secrets):** `get486_content_rules_test.ts` runs
`20261126180000_get486_content_rules.sql` on the GET-470 legal schema (shared stand-in
`_legal_pglite.ts`, also used by `get470_legal_registry_test.ts`) and asserts the `content_rules`
registry type (immutability still holds), the append-only `insyt_rules_confirmations` + its one
anonymise path, `record_rules_confirmation` (`rules_changed`, `rules_ticks_invalid`, `not_owner`,
`rules_not_live`, legacy rows without `correlation_id`/`creator_auth_user_id`),
`rules_confirmation_needed` (null-current, owner filter, `content_rev` and version moves),
42501 for `authenticated` on every new RPC, and the D-9 deletion trigger with and without
`insyt_reports`. 14 tests, ~4 s.

```bash
DENO_NO_PACKAGE_JSON=1 npx -y deno@2.1.4 test -A supabase/tests/get486_content_rules_test.ts
```

Edge-fn side (`submit-create-insyt/rules.ts`, `set-insyt-published/logic.ts`):

```bash
DENO_NO_PACKAGE_JSON=1 npx -y deno@2.1.4 test --allow-env --allow-read \
  supabase/functions/submit-create-insyt/ supabase/functions/set-insyt-published/
```

**Live on staging (PostgREST, after the merge applies the migration):** `legal_rules_test.py`
adapts to whether `content_rules` is current (null-current checks before the make-current, the
full record/needed/append-only/RLS/deletion checks after). Confirmation rows are permanent;
the throwaway users are deleted (which anonymises them). Refuses the prod ref.

```bash
SUPABASE_SERVICE_ROLE_KEY=<staging service-role key> python3 supabase/tests/legal_rules_test.py
```

`sql/legal_destructive.sql` gained a B2 block (confirmations truncate/delete/update refused; user
delete keeps + anonymises them; with `insyt_reports` present, the reporter too).

## get520_gdpr_user_deletion_test.ts — GET-520: GDPR soft delete

Runs `20261204120000_get520_gdpr_user_deletion.sql` on PGlite over a stand-in of every table it
touches and asserts the soft delete: the profile scrub, every email column (`EMAIL_COLUMNS`
mirrors the 22 staging email columns, guard (a)), hidden insyts, linked rows, follower recounts,
the trigger replay order (`insyter_deleted`), auth sessions/identities, the retention row and
audit, unchanged report sums, "nothing identifying left", blockers (incl. `incomplete`),
idempotency, grants, the column guard, the restrictive RLS (guard (b)) and the hard-delete
refactor. 12 tests.

```bash
DENO_NO_PACKAGE_JSON=1 npx -y deno@2.1.4 test -A supabase/tests/get520_gdpr_user_deletion_test.ts
```

## get553_social_discovery_data_test.ts — GET-553: social discovery data model

Replays the earlier migrations the GET-553 files touch over a stand-in, seeds classic rows,
applies the nine `20261218120000…120800_get553_*.sql` files **twice** (re-runnable) and checks:
R3 (RLS on, no policies, no anon/authenticated table or function grants), R5 (no jsonb
columns), today's CHECK values still accepted (S5-AC8), the saved-players backfill + classic
upsert + snapshot RPC, and the functions (create_or_get, persist_batch, refresh_summary,
feedback hold/release, merge, remove + tombstones, quotas/hashtags, setups, persist claim,
save_area, prune). 16 tests. PGlite is one connection: lock behaviour under real concurrency is
covered by the native `server/src/data/*.staging.test.ts` (`npm run test:staging`).

```bash
DENO_NO_PACKAGE_JSON=1 npx -y deno@2.1.4 test -A supabase/tests/get553_social_discovery_data_test.ts
```

## get559_social_rollup_test.ts — GET-559: monthly social activity roll-up

Replays the historic + GET-553 migrations over the same stand-in, applies
`20261219150000_get559_social_rollup.sql` twice and checks `player_social_rollup`: latest check per post per
month, null stays null, merged players get no rows, followers_end from the last account check; the fold rebuilds a
never-rolled month older than 24 months before deleting its checks, and never rebuilds an old month that already
has monthly rows; a second call writes the same rows; EXECUTE for service_role only (anon / authenticated
refused), invoker rights, search_path pinned. 5 tests.

```bash
DENO_NO_PACKAGE_JSON=1 npx -y deno@2.1.4 test -A supabase/tests/get559_social_rollup_test.ts
```

## get539_bundle_proposals_test.ts — GET-539: bundle proposals (Phase 1)

**Offline (PGlite, no network/secrets):** replays the real migration chain GET-539 builds on
(GET-318 → 328 → 332 §1 → 318 attach → 370 → 375 → 330/357 → 459 ×3 → 470 → 486 content rules →
467 ×2 → 496) over a stand-in of the pre-GET-318 tables with Supabase's default privileges, then
applies `20261221200000_get539_bundle_proposals.sql` and asserts: the outline 23505 kept (and
the kind backfill) while a bundle holds N, one pending/paid proposal per insyt; the lines guard
(lock, status, cascade, set-null, attachments cascade); versioning (lines, title/Preview/read
time bump, body doesn't, all refused while locked, the full banner cleared); the freeze for the
service role too; slots and caps (N slots per paid bundle, outline = 1, a bundle = 1 against the
per-Insyter cap, reevaluate skipping a locked bundle, close-by-requester skipping a delivered
bundle); the status triggers and the unlisted-draft release; accept refusing a bundle; the
checkout lock/release; `bundle_settle` (inserted, duplicate, orphaned, exclusive/timed/open
maps); one rules confirmation per listed insyt; the widened purchase indexes; `creator_own_sales`;
the grants; outline compatibility; re-runnable. 23 tests, ~13 s.

```bash
DENO_NO_PACKAGE_JSON=1 deno test -A supabase/tests/get539_bundle_proposals_test.ts
```
