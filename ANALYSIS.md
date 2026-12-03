# Kitchenware Rentals — Codebase Review Report

| Field | Detail |
|---|---|
| **Project** | Kitchenware Rentals Ltd — ERP & Order Management System |
| **Repository** | `/Users/a1/kitchenware-rentals` |
| **Report date** | 2 December 2026 |
| **Scope** | Full static review of HTML/JS/CSS, Supabase schema migrations, print/report/alert modules |
| **Method** | Manual code reading and targeted searches. No runtime tests were executed (the local Node install is broken — `libsimdjson` missing — so `node --check` could not run; syntax review was done by reading). |
| **Deliverable** | Analysis only — no application code changed |
| **Tracked work items** | [`ISSUES.md`](ISSUES.md) — prioritized checklist with IDs and acceptance criteria |

---

## Verdict

The business logic is surprisingly thoughtful: a return-review gate, id-keyed updates, optimistic concurrency, a print/audit trail, and a late-fee policy engine. The **security model is effectively absent**, and several write paths can show success while the database write failed. Those two themes dominate the risk and should be addressed before any real customer use.

**Severity legend**

| Level | Meaning |
|---|---|
| **P0 / Critical** | Exploitable now, or causes silent data corruption. Fix before production. |
| **P1 / High** | Wrong data, lost writes, or a control that does not actually enforce what it claims. |
| **P2 / Medium** | Correctness, UX, and maintainability issues that will bite at scale. |
| **P3 / Low** | Polish, performance, and code-health improvements. |

---

## 1. Critical — fix before any real customer use

### C1. Anyone can become Super Admin (auth bypass)

`js/auth.js:2-15` reads `?demo=super_admin` from the URL and writes a demo session to `localStorage`. `js/auth.js:17-30` then trusts that localStorage object completely, including its `role`. `js/auth.js:89-99` also exposes `loginAsDemo()`, and `login.html:42-48` ships visible "Quick Demo Access by Role" buttons including **Super Admin**.

Consequences:

- Visiting `index.html?demo=super_admin` grants full access with no password.
- The demo session persists across refreshes and is not tied to a real Supabase session.
- `admin` is silently upgraded to `super_admin` (`auth.js:11,90`), so there is no real admin tier.
- `auth.js:68-80` (`canAccessTab`) is the *only* gate; it can be bypassed by editing localStorage in devtools.

**Fix:** delete demo mode from production, or compile it behind an explicit `DEMO_MODE` flag that is false in production. Never derive authorization from localStorage. Resolve role from `profiles`/JWT server-side on every request.

### C2. Row-Level Security is wide open

Every table is protected by `USING (true) WITH CHECK (true)`:

| Table | Policy | File |
|---|---|---|
| `orders` | SELECT + ALL (insert/update/delete) | `db/migrations/02_returns_payouts_audit_and_rls.sql:184-196` |
| `customers` | ALL | `02...:198-204` |
| `inventory_catalog` | ALL (write) | `02...:206-217` |
| `audit_logs` | SELECT + INSERT | `02...:219-229` |
| `profiles` | SELECT + ALL | `02...:231-241` |
| `app_settings` | ALL | `04_return_alerts_and_late_fees.sql:107-111` |
| `reminder_log` | INSERT + SELECT | `04...:113-121` |

Because the Supabase anon/publishable key is public by design (`js/db.js:1-4`), **RLS is the only access control**. Right now any person with the URL can read, insert, update or delete every order, customer, profile, setting, and audit row via the Supabase REST API — without ever opening the app.

Worst case: `profiles` is writable, so an attacker can set their own `role = 'super_admin'` and then the UI agrees they are an admin.

**Fix:** rewrite policies around `auth.uid()` and `get_current_user_role()`:

- `orders`/`customers`: staff-only SELECT; INSERT/UPDATE restricted to `admin`, `super_admin`, `data_entry`, `invoicing`; DELETE admin-only.
- `profiles`: users read/update their own row; admins manage all; **users must not be able to change `role`** (use a trigger or column-level grant).
- `audit_logs`: INSERT for staff, SELECT admin/analyst only, no UPDATE/DELETE.
- `app_settings`: SELECT staff, write admin only.
- `reminder_log`: INSERT staff, SELECT staff.
- Revoke direct grants where possible and route sensitive writes through `SECURITY DEFINER` RPCs.

### C3. Demo seed invoices are merged into live data

`js/state.js:16-125` defines five realistic fake invoices; `:127` makes them the initial `MASTER_INVOICES`; `:194-208` merges them with localStorage; `js/app.js:418` loads them before the remote fetch.

Consequences:

- Fake revenue/customers appear on the dashboard, invoices table, and payouts screen.
- They have no `dbId`, so if someone edits/saves one, `syncInvoiceToSupabase` **inserts a new real order** (`state.js:624-631`) — fake data becomes permanent production data.
- `loadMasterInvoices` merges by `invoiceNo`, not `dbId`, contradicting the "identity = id" design (`state.js:198-200`).

**Fix:** remove the seed array, or load it only when `DEMO_MODE` is true. Merge local cache by `dbId`; treat the number only as display.

### C4. Invoice fetch silently truncates at 1000 rows

`js/state.js:637-639` does `select('*', { count: 'exact' })` with no `.range()` loop. Supabase/PostgREST caps a response (default 1000 rows). Once the orders table grows past that:

- Older invoices never load, so they disappear from the UI after a refresh.
- `pruneMissingRemoteInvoices` refuses to prune because `remoteRows.length !== totalCount` (`state.js:147-160`) — safe, but stale local rows then live forever.
- `count: 'exact'` on every page load is also an avoidable full-table count.

**Fix:** page with `.range(from, from + 999)` in a loop until a short page; or add a server-side view/RPC with server-side filtering and pagination. Drop the exact count or compute it once via a cheap count endpoint.

---

## 2. High — data integrity and "false success"

### H1. The server number sequences exist but are never used

Migration 03 carefully creates `orders_invoice_seq`, `next_invoice_no()`, `next_legacy_no()` and grants execute (`db/migrations/03_server_invoice_numbers_and_concurrency.sql:54-76`). The client never calls `.rpc()` — a repo-wide search finds zero RPC calls. Instead:

- `nextNumberFromDatabase()` (`js/state.js:416-443`) scans the **entire** orders table, page by page, parsing `order_no` with a regex, then returns `max + 1`.
- `insertOrderRow()` retries up to 3 times (`state.js:541-580`), and on each retry calls `allocateInvoiceNo()` again — another full-table scan.
- The comment at `state.js:409-415` claims server allocation; the code is client-side `max + 1`.

Risks: O(n) read cost per save that grows forever; number gaps; 3 retries may be exhausted under concurrency; `order_no` is text so `order` is lexicographic (harmless for equal-width padding, fragile if widths ever differ); and the true fix already exists in the database but is unused.

**Fix:** call `db.rpc('next_invoice_no')` / `next_legacy_no` at save time. Keep the retry only as a fallback. This also removes the full-table read.

### H2. Unique `order_no` guard can be silently skipped

`db/migrations/03...:84-110` only creates `ux_orders_order_no` when **no duplicates currently exist**; otherwise it raises a `NOTICE` and the migration still succeeds. The retry logic assumes that unique index. If the migration was run on dirty data, duplicate numbers remain possible and the client's "race is resolved by retry" comment is false.

**Fix:** make the duplicate cleanup a hard prerequisite (fail the migration), or enforce uniqueness via a partial unique index after a documented cleanup step. Add a health check that asserts the index exists.

### H3. Status/payout/close writes fake success and can update the wrong row

`updateInvoiceStatusFromModal` (`js/invoices.js:851-889`):

- Mutates `activeSelectedInvoice.status`, persists localStorage and re-renders **before** the database write (`:860-874`).
- Calls `await syncInvoiceToSupabase(...)` but ignores the returned `{ error }`; a conflict or RLS denial still shows "Updated …" and leaves local state diverged.
- Fallback branch updates by `order_no` (`:881`) — exactly the pattern migration 03 was written to eliminate.

`processPayout` (`js/invoices.js:1269-1350`) has the same shape: sets `depositStatus = 'REFUNDED'`, saves, renders, then ignores the sync result and always shows a success toast (`:1348-1352`). Fallback at `:1337` also updates by `order_no`.

`closePayoutTransaction` (`:1360-1400`) sets `payoutClosed` locally first, then syncs without checking the result.

**Fix:** follow the pattern already used correctly in `saveInvoice` (`:730-760`): database write first, abort/rollback on `{ error }`, only then mutate state and toast. Delete every `.eq('order_no')` write.

### H4. Fire-and-forget saves lose audit/review/payout data

`js/report.js:806-807`, `:920-921`, `:1233-1234` and `js/invoices.js:1264` call `syncInvoiceToSupabase(inv)` without `await`; `.catch` only logs a warning. A user can approve a return, close the modal, and navigate away before the write lands; the UI says "Approved" but the server has nothing. The return-review gate is the control that blocks payouts — losing it silently is serious.

**Fix:** await, check `{ error }`, surface failure, keep the modal open until confirmed. Or move approval into a dedicated RPC that is atomic and returns the new review fingerprint.

### H5. The audit log is best-effort and forgeable

`js/state.js:370-388` inserts into `audit_logs` inside a `try/catch` that only warns. Combined with the open INSERT policy (`02...:225-229`), the "compliance trail" can be:

- silently missing when the network/RLS fails, and
- forged by anyone with the anon key.

**Fix:** write audit rows in the same transaction/RPC as the business change; make the table append-only (no update/delete policies, revoke grants); ideally add a hash chain or `pg_audit` trigger. Do not claim compliance until this is server-enforced.

### H6. Money math is duplicated and floating-point

VAT 7.5% is hardcoded in at least eight places: `js/invoices.js:648, 836, 969`, `js/legacy.js:141, 235`, `js/print.js:117, 160, 207`, plus report calculations.

Risks:

- Changing the VAT rate requires editing every site; easy to miss one.
- `subtotal * 0.075` produces binary-float artifacts; `toLocaleString` can display a value that differs by a kobo from what is stored/printed.
- `print.js:117` prefers `inv.vat`, but `invoices.js:836` recomputes when undefined — different fallbacks can disagree.
- No explicit rounding policy (round half up? per line? per invoice?).

**Fix:** one `money.js` with `VAT_RATE`, `roundKobo`, `computeTotals(items, days, options)`; store integer kobo or round every boundary consistently; have print/report consume the stored totals only.

### H7. "Same day" rental is billed as one day

`getRentalDays` adds `+1` (`js/invoices.js:892-898`). Same-day hire returns 1 day, which may be correct — but the rule is implicit and applied to both new and legacy invoices, and the function silently returns 1 for missing/invalid dates. If the business rule is "24-hour periods", every hire is overcharged by a day. Confirm the policy and make it explicit (and test DST/timezone behavior; dates are parsed as local midnight).

### H8. Dashboard charts show fake data

`js/charts.js:16-45` hardcodes revenue `[420000 … 1280000]` for Jan–Jun and category percentages `[40,25,20,15]`. The dashboard looks like a live business view but is decorative. Either compute from `MASTER_INVOICES` (by month/category) or label it clearly as sample data.

---

## 3. Medium — correctness, UX, maintainability

1. **Local cache is the source of truth until the network answers.** `app.js:417-426` renders local data, then remote; if remote fails it shows an error toast but leaves the form usable. It also merges remote into local with "local wins" for many fields (`state.js:700-730`), so a stale local copy can mask a newer server value. Add `updatedAt` comparison per field or replace-on-remote when the server row is newer.
2. **`fetchCustomersFromSupabase` swallows errors** (`state.js:218-228`) and then re-derives customers from invoices, so the autocomplete can drift from the customers table and duplicate customers are created.
3. **`checkAuth` ignores session fetch errors** (`auth.js:32-40`). If `getSession()` fails transiently, the user is treated as logged out and redirected; if `profiles` has no row, it returns `null` with only a console error and the page spins.
4. **`saveAlertSettings` is last-write-wins** (`alerts.js:522-546`): no `updated_at` precondition, no conflict warning. Two admins editing the late-fee policy silently overwrite each other. "Reset" writes defaults straight to the server (`:866-868`) with no confirmation.
5. **`loadAlertSettings` has a dangling empty block** after the `catch` (`alerts.js:519-520`) — harmless but symptomatic of copy/paste.
6. **Reminder ticker/listener are never torn down** (`alerts.js:932-940`). If `initReturnAlerts` ever runs twice, duplicate `visibilitychange` listeners and intervals accumulate. Add an `AbortController` or a "bind once" guard.
7. **CDN supply-chain and cache-busting issues** (`index.html`):
   - `https://cdn.jsdelivr.net/npm/chart.js` is unpinned (`:15`) — a major release can break the app.
   - No SRI on Chart.js or `qrcode-generator` (`:15`, `:1162`).
   - Cache-buster versions are inconsistent (`v=69`, `v=71`, alerts `v=1`), so users can run mismatched modules after a deploy.
   **Fix:** pin exact versions, add `integrity` + `crossorigin`, self-host, and use one build version for every asset.
8. **`db.js` hardcodes the project URL and publishable key** (`js/db.js:1-4`). This is normal for a browser app, but it should come from a config file/env at build time so staging/prod can differ and the key can be rotated without code edits.
9. **Global namespace / load-order coupling.** Fourteen scripts share `window` (`state`, `invoices`, `report`, `alerts`, `print`, …) and call each other via `typeof fn === 'function'` guards. One failed script load produces confusing partial behavior. A module bundler or at least ES modules with explicit imports would make failures visible.
10. **No tests, lint, type-check, or CI.** There is no `package.json`, no ESLint config, no test folder. The recent commit history shows regressions that a syntax check or smoke test would have caught (for example "make closePayoutTransaction async — resolves SyntaxError that broke all UI").
11. **`alert()` / `confirm()` in admin flows** (`admin-users.js:67,69`, `auth.js:22,60`) break the visual system and are not accessible. Replace with the existing toast/modal components.
12. **Accessibility gaps.** Modals are `div`s without `role="dialog"`, focus trap, or Escape handling; toasts are not `aria-live`; tables rely on color alone for status. Add dialog semantics, focus management, and live-region announcements.
13. **Search re-renders the entire table on every keystroke** in places (`renderAllInvoicesTable` builds full HTML strings). Some inputs are debounced (`alerts.js:876-877`), others are not. For 1000+ rows this will stutter. Debounce all filters and paginate/virtualize the table.
14. **Print letterhead is incomplete.** `PRINT_COMPANY` (`print.js:10-19`) has empty address/phone/email/RC/bank, so invoices print without contact or payment details. Verify `src/logo-mark.png` exists in the build (the path is relative and used inside a print window — check it resolves when printing from `about:blank`).
15. **`normalizeOrderNo` strips `INV-` but legacy uses `LEG-`** (`state.js:395-397`). Confirm `formatInvoiceNo` round-trips all historical formats (`#INV-0001`, `INV-0001`, `0001`, `#LEG-0001`, `LEG-0001`). Add unit tests for this; it is the key to display and dedupe.
16. **`pruneMissingRemoteInvoices` uses `count` equality but `count` can be `null`** if the count header is unavailable; then it never prunes (safe) but the guard is implicit. Make the fallback explicit.
17. **`processPayout` has no visible idempotency/duplicate guard** beyond the `depositStatus` check. If the modal is double-submitted or two tabs pay simultaneously, two payouts can be recorded. Add a server-side `payout_closed`/`deposit_status` precondition in the update (`WHERE deposit_status <> 'REFUNDED'`) and return a conflict.

---

## 4. Optimizations

### Data layer

- Replace full-table scans with RPC sequences (`next_invoice_no`), and page reads with `.range()`.
- Select only needed columns instead of `select('*')` for lists (orders can get wide with JSON audit fields).
- Add indexes for the actual filters: `status`, `deposit_status`, `end_date` (partially exists), `customerName`/`order_date`, `order_no` unique.
- Cache customers and settings with a version/timestamp; refresh in the background.
- Use Supabase Realtime for `orders`/`app_settings` so two devices converge without a manual refresh.
- Add a lightweight write queue (IndexedDB) for offline/failed writes instead of silently dropping them.

### Frontend

- Split `css/main.css` (4,738 lines) into tokens/base/components/pages and purge unused rules; add `prefers-reduced-motion` and dark-mode tokens if desired.
- Introduce a tiny component helper for table rows/modals to remove the large inline HTML template strings and reduce XSS surface.
- Debounce all search inputs; virtualize or paginate long tables; avoid re-rendering the whole table on every state change.
- Lazy-load Chart.js/qrcode only on pages/tabs that need them.
- Use `Intl.NumberFormat` and a single `formatMoney` (already in `utils.js`) everywhere; avoid per-call `toLocaleString` option drift.

### Build and operations

- Add `package.json` + Vite/esbuild (or at minimum ESLint + `tsc --checkJs`), a `test` script with Playwright smoke tests, and CI on push.
- Add SRI/pinned CDN or self-host; one content hash for all assets.
- Add Sentry (or Supabase logs) for `console.error` paths so silent sync failures are visible.
- Configure Supabase backups/PITR and a staging project; never run migrations first on production.

---

## 5. Prioritized recommendations

| Priority | Action | Why |
|---|---|---|
| **P0** | Remove demo auth + demo buttons; enforce role from server/JWT | Complete admin takeover today |
| **P0** | Rewrite RLS policies with role checks; lock `profiles.role` | Anon key can read/write everything |
| **P0** | Remove seed invoices from production state | Fake data can become real rows |
| **P1** | Paginate `fetchInvoicesFromSupabase` | Silent data loss past 1000 orders |
| **P1** | Wire `db.rpc('next_invoice_no')`; keep retry fallback | Performance + correctness; use the code you already wrote |
| **P1** | Make all writes DB-first and check `{ error }`; delete `eq('order_no')` writes | Stop false-success and wrong-row updates |
| **P1** | Await all `syncInvoiceToSupabase` in report/invoice flows | Review gate/payout can be lost |
| **P1** | Make `ux_orders_order_no` mandatory (fail migration on duplicates) | Retry safety depends on it |
| **P2** | Centralize money/VAT in one module; integer kobo; explicit rounding | Prevents kobo drift and rate drift |
| **P2** | Replace fake charts with computed metrics | Dashboard credibility |
| **P2** | Pin/SRI CDN assets; unify cache version | Supply chain + deploy consistency |
| **P2** | Add tests + lint + CI | Catch regressions like the async SyntaxError |
| **P3** | Accessibility pass, modal focus traps, toast live regions | Usability/compliance |
| **P3** | Split CSS/JS, add build step, reduce globals | Maintainability |

---

## 6. Next-step features (roadmap)

### Near term — make the current product trustworthy

1. **Server-enforced auth and roles** — Supabase Auth + JWT custom claims, RLS by role, admin-only RPCs. This is a prerequisite for everything else.
2. **Real audit trail** — append-only table written in the same transaction as the change; an admin "Activity" viewer with filters.
3. **Inventory availability** — `inventory_catalog` currently looks like a price list. Add stock quantities, reservations per date range, and a double-booking warning on save.
4. **Real reminders** — a Supabase Edge Function + `pg_cron` that sends WhatsApp Cloud API / SMS / email on the configured offsets, writing back `reminder_log.status = SENT`. The UI already has the queue, message builder, and log — only delivery is missing.
5. **Payments** — Paystack/Flutterwave for deposit collection and balance payment; reconcile payouts and refunds automatically.
6. **Immutable payout state machine** — enforce transitions server-side (`HELD → REFUNDED → CLOSED`), with idempotency keys.

### Medium term — product depth

7. **Customer self-service portal** — view invoice, confirm return date, upload damage photos, request extension.
8. **Partial returns and damage invoicing** — return some items early, bill damage separately, keep the hire open for the rest.
9. **Multi-branch / multi-location** — branch on orders, per-branch stock and reporting.
10. **Reporting and exports** — date-range revenue, utilization, late-fee aging, CSV/PDF export; scheduled email digest.
11. **Offline-first field mode** — IndexedDB cache + background sync for warehouses with poor connectivity.
12. **QR/barcode workflow** — scan an item/invoice at dispatch and return; the app already generates QR codes for verification.
13. **Role management UI** — the admin page creates users, but roles/claims need a safe server-side flow.

### Longer term

14. **Contract/e-signature** and terms versioning on the invoice.
15. **i18n / multi-currency** if expanding beyond Nigeria.
16. **Mobile/PWA** with push notifications for due returns.
17. **Data warehouse/BI** if analytics outgrow Postgres.

---

## 7. What to do this week (concrete order)

1. Delete `?demo=` handling, `loginAsDemo`, and the demo buttons from `login.html`; add a build-time `DEMO_MODE` guard if demos are still needed for sales.
2. Write and apply a migration that replaces every `USING (true)` policy with role-based policies; add a trigger preventing non-admins from changing `profiles.role`.
3. Remove `INITIAL_MASTER_INVOICES` from production state (or gate it), and change `loadMasterInvoices` to merge by `dbId`.
4. Add pagination to `fetchInvoicesFromSupabase`.
5. Replace `allocateInvoiceNo`/`allocateLegacyNo` internals with `db.rpc(...)`, keeping `insertOrderRow`'s retry.
6. Fix `updateInvoiceStatusFromModal`, `processPayout`, and `closePayoutTransaction` to check `{ error }` and roll back; delete the `order_no` fallbacks.
7. Await the four fire-and-forget syncs in `report.js` / `invoices.js:1264`.
8. Add `npm` + ESLint + a Playwright smoke test (login, create invoice, save, reload, verify row) so future regressions are caught.

---

## 8. Verification notes and limitations

- **Static review only.** No browser run, no Supabase project access, and no automated tests were executed.
- **Syntax check unavailable.** `node --check` fails in this environment because the Homebrew Node binary cannot load `libsimdjson.37.dylib`. Re-run syntax checks after repairing Node or using a CI runner.
- **Line numbers** refer to the working tree at the time of review and will drift as the code changes.
- **Not covered in depth:** `css/main.css` (4,738 lines) was sampled, not fully audited; `PROJECT_WORK_REPORT.md` was used as context only.
