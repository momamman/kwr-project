# Kitchenware Rentals — Tracked Issue Checklist

| Field | Detail |
|---|---|
| **Source** | [`ANALYSIS.md`](ANALYSIS.md) — Codebase Review Report, 2 Dec 2026 |
| **Created** | 3 Dec 2026 |
| **Format** | One `- [ ]` per work item, sized to become one GitHub issue |
| **ID scheme** | `KWR-###` for defects/hardening, `KWR-F##` for feature backlog |
| **Status** | All items open unless ticked |

## How to use this file

- Tick an item only when its **Done when** criteria are met **and** the change is deployed.
- Use the ID in branch names and commit messages, e.g. `fix/KWR-001-demo-auth`.
- Each item is intentionally self-contained: severity, references, problem, fix, and acceptance criteria.
- When migrating to GitHub Issues, use the item title and prefix the issue title with the ID. Suggested labels are listed at the end.

## Summary

| ID | Priority | Area | Item |
|---|---|---|---|
| KWR-001 | P0 | Auth | Remove demo authentication and role escalation |
| KWR-002 | P0 | Security | Replace open RLS with role-based policies |
| KWR-003 | P0 | Data | Remove demo seed invoices from production state |
| KWR-004 | P0 | Data | Paginate invoice fetch beyond 1000 rows |
| KWR-005 | P1 | Numbering | Use server RPC for invoice/legacy numbers |
| KWR-006 | P1 | Database | Make `order_no` uniqueness mandatory |
| KWR-007 | P1 | Data | Make status/payout/close writes DB-first and remove `order_no` fallbacks |
| KWR-008 | P1 | Data | Await fire-and-forget syncs in report/invoice flows |
| KWR-009 | P1 | Compliance | Make the audit log transactional and append-only |
| KWR-010 | P2 | Money | Centralize VAT/money math and rounding |
| KWR-011 | P2 | Billing | Confirm and codify the rental-day rule |
| KWR-012 | P2 | Reporting | Replace hardcoded dashboard charts with real metrics |
| KWR-013 | P2 | Data | Fix local-cache vs remote merge precedence |
| KWR-014 | P2 | Data | Harden customer fetch/sync |
| KWR-015 | P2 | Auth | Fix auth/session error handling and missing-profile states |
| KWR-016 | P2 | Settings | Add optimistic concurrency to alert settings |
| KWR-017 | P2 | Alerts | Clean up alert settings/ticker lifecycle |
| KWR-018 | P2 | Frontend | Pin CDN versions, add SRI, unify cache-busting |
| KWR-019 | P2 | Config | Externalize Supabase configuration |
| KWR-020 | P2 | Payouts | Add payout idempotency/double-submit protection |
| KWR-021 | P2 | DX | Add tests, lint, type-check, and CI |
| KWR-022 | P2 | UX | Accessibility pass for modals, toasts, and tables |
| KWR-023 | P2 | Print | Complete print letterhead and verify logo/assets |
| KWR-024 | P2 | Numbering | Add tests for number normalization and dedupe |
| KWR-025 | P2 | Performance | Debounce filters and paginate/virtualize tables |
| KWR-026 | P2 | UX | Replace `alert()`/`confirm()` with in-app UI |
| KWR-027 | P3 | Architecture | Split CSS/JS and introduce modules/build step |
| KWR-028 | P3 | Data | Add Realtime sync and an offline write queue |
| KWR-029 | P3 | Ops | Add monitoring/error reporting |
| KWR-030 | P3 | Ops | Configure backups/PITR and a staging project |
| KWR-031 | P3 | Data | Trim `select('*')` and add missing indexes |
| KWR-F01 | Feature | Inventory | Stock availability and double-booking prevention |
| KWR-F02 | Feature | Notifications | Real reminder delivery (WhatsApp/SMS/email) |
| KWR-F03 | Feature | Payments | Deposit and balance payment integration |
| KWR-F04 | Feature | Payouts | Server-enforced payout state machine |
| KWR-F05 | Feature | Portal | Customer self-service portal |
| KWR-F06 | Feature | Returns | Partial returns and damage invoicing |
| KWR-F07 | Feature | Operations | Multi-branch / multi-location support |
| KWR-F08 | Feature | Reporting | Reporting, exports, and scheduled digests |
| KWR-F09 | Feature | Offline | Offline-first field mode |
| KWR-F10 | Feature | Operations | QR/barcode dispatch and return workflow |
| KWR-F11 | Feature | Admin | Safe role-management UI |
| KWR-F12 | Feature | Documents | Contract/e-signature and terms versioning |
| KWR-F13 | Feature | Platform | i18n / multi-currency |
| KWR-F14 | Feature | Mobile | PWA and push notifications for due returns |
| KWR-F15 | Feature | Analytics | Data warehouse / BI integration |

---

## P0 — Critical (fix before real customer use)

- [ ] **KWR-001 · Remove demo authentication and role escalation** — `P0` · Auth
  - **Refs:** `js/auth.js:2-30, 68-80, 89-99`; `login.html:42-48`; `js/login.js:44,52`
  - **Problem:** `?demo=super_admin` writes a trusted localStorage session; visible demo buttons grant Super Admin with no password; `admin` is silently promoted to `super_admin`.
  - **Fix:** Remove URL/localStorage role trust and demo buttons from production. If demos are required, gate them behind a build-time `DEMO_MODE` and never map demo roles to real privileges. Resolve roles from `profiles`/JWT on every request.
  - **Done when:**
    - `index.html?demo=...` and `loginAsDemo()` cannot authenticate in a production build.
    - Role checks use the server session, not `localStorage`.
    - `admin` and `super_admin` are genuinely distinct where the UI claims they are.
    - A test asserts that editing `kwr_demo_user` grants no access.

- [ ] **KWR-002 · Replace open RLS with role-based policies** — `P0` · Security
  - **Refs:** `db/migrations/02_returns_payouts_audit_and_rls.sql:184-241`; `db/migrations/04_return_alerts_and_late_fees.sql:107-121`; `js/state.js:370-388`
  - **Problem:** Every table uses `USING (true) WITH CHECK (true)`. With the public anon key, anyone can read/write orders, customers, profiles (including `role`), settings, and audit rows without opening the app.
  - **Fix:** Write a new migration replacing every policy with `auth.uid()`/`get_current_user_role()` checks. Lock `profiles.role` against self-escalation. Restrict `app_settings` writes to admins, audit inserts to staff, and delete operations to admins. Route sensitive writes through `SECURITY DEFINER` RPCs.
  - **Done when:**
    - Anon requests can read only what is explicitly public (ideally nothing).
    - A normal user cannot update their own `role` or another user's profile.
    - Non-admins cannot change late-fee settings or delete orders.
    - `audit_logs` has no UPDATE/DELETE policy.
    - A checklist of table × role × operation is documented and tested.

- [ ] **KWR-003 · Remove demo seed invoices from production state** — `P0` · Data
  - **Refs:** `js/state.js:16-127, 194-208`; `js/app.js:418`
  - **Problem:** Five fake invoices are merged into live state on every load. They inflate dashboards and, because they lack `dbId`, editing one inserts a real row into the database.
  - **Fix:** Delete `INITIAL_MASTER_INVOICES` from production, or load it only under `DEMO_MODE`. Merge cached invoices by `dbId`, never by `invoiceNo`.
  - **Done when:**
    - A fresh production load with an empty database shows zero invoices.
    - `loadMasterInvoices` merges by `dbId` and keeps number as display-only.
    - A smoke test confirms no seed record can be saved into `orders`.

- [ ] **KWR-004 · Paginate invoice fetch beyond 1000 rows** — `P0` · Data
  - **Refs:** `js/state.js:637-639, 147-160`
  - **Problem:** `select('*', { count: 'exact' })` is capped by PostgREST (default 1000). Older invoices vanish from the UI after a refresh once the table grows. The prune guard then keeps stale local rows forever.
  - **Fix:** Loop `.range(from, from + 999)` until a short page, or move to a server-side view/RPC with explicit pagination. Remove the exact count from the hot path.
  - **Done when:**
    - A test dataset of 1,500+ orders loads completely.
    - The UI can state how many rows were fetched.
    - Stale-row pruning behaves correctly with and without a count.

---

## P1 — High (wrong data or controls that do not enforce)

- [ ] **KWR-005 · Use server RPC for invoice/legacy numbers** — `P1` · Numbering
  - **Refs:** `js/state.js:409-461, 541-580`; `db/migrations/03_server_invoice_numbers_and_concurrency.sql:54-76`
  - **Problem:** `next_invoice_no()` / `next_legacy_no()` exist but are never called. The client scans the whole table and returns `max + 1`, then rescans on every retry. Cost grows forever and the comment claiming server allocation is false.
  - **Fix:** Call `db.rpc('next_invoice_no')` / `next_legacy_no` at save time. Keep `insertOrderRow`'s unique-violation retry only as a fallback.
  - **Done when:**
    - Saving calls the RPC exactly once per attempt.
    - No full-table `order_no` scan remains on the save path.
    - Concurrent saves in two tabs produce distinct numbers.

- [ ] **KWR-006 · Make `order_no` uniqueness mandatory** — `P1` · Database
  - **Refs:** `db/migrations/03...:84-110`
  - **Problem:** The unique index is skipped when duplicates exist; the migration still succeeds with only a `NOTICE`. The client's retry logic assumes the index exists.
  - **Fix:** Make duplicate cleanup a hard prerequisite (fail the migration), or add a documented cleanup step followed by a mandatory unique index. Add a startup/health check that asserts the index exists.
  - **Done when:**
    - Migration fails loudly if duplicates are present.
    - `ux_orders_order_no` is present in every environment.
    - A health check reports its status.

- [ ] **KWR-007 · Make status/payout/close writes DB-first and remove `order_no` fallbacks** — `P1` · Data
  - **Refs:** `js/invoices.js:851-889, 1269-1350, 1360-1400`
  - **Problem:** These flows mutate state, persist, re-render, then ignore the sync result; success is shown even when the write failed. Fallbacks still update by `order_no`, which can hit the wrong row.
  - **Fix:** Follow `saveInvoice` (`js/invoices.js:730-760`): write to the database first, abort/rollback on `{ error }`, then update local state and toast. Delete every `.eq('order_no')` write.
  - **Done when:**
    - A forced DB/RLS failure leaves local state unchanged.
    - No `.eq('order_no')` write remains in `js/`.
    - Conflict responses show a retry/reload message, not success.

- [ ] **KWR-008 · Await fire-and-forget syncs in report/invoice flows** — `P1` · Data
  - **Refs:** `js/report.js:806-807, 920-921, 1233-1234`; `js/invoices.js:1264`
  - **Problem:** Audit saves, review approvals/revocations, and one payout path call `syncInvoiceToSupabase` without awaiting. Navigating away can lose the write while the UI says it succeeded.
  - **Fix:** `await` each call, check `{ error }`, keep the modal open until confirmed, and surface failures. Prefer an atomic RPC for review approval.
  - **Done when:**
    - Every state-changing sync is awaited and error-handled.
    - A failed approval does not leave the review gate visually approved.
    - No `.catch(e => console.warn(...))`-only writes remain for critical state.

- [ ] **KWR-009 · Make the audit log transactional and append-only** — `P1` · Compliance
  - **Refs:** `js/state.js:370-388`; `db/migrations/02...:219-229`
  - **Problem:** Audit inserts are best-effort (`catch` → warn) and writable by anyone. The "compliance trail" can be missing or forged.
  - **Fix:** Write audit rows in the same transaction/RPC as the business change; make the table append-only; add a hash chain or trigger-based auditing. Do not claim compliance until this is server-enforced.
  - **Done when:**
    - Every critical mutation has an audit row or fails atomically.
    - `audit_logs` rejects UPDATE/DELETE from all client roles.
    - Forged inserts from the anon key are rejected.

---

## P2 — Medium (correctness, UX, maintainability)

- [ ] **KWR-010 · Centralize VAT/money math and rounding** — `P2` · Money
  - **Refs:** `js/invoices.js:648, 836, 969`; `js/legacy.js:141, 235`; `js/print.js:117, 160, 207`
  - **Problem:** 7.5% is hardcoded in eight places with floating-point arithmetic and inconsistent fallbacks. Kobo drift is possible between screen, database, and print.
  - **Fix:** One `money.js` with `VAT_RATE`, `roundKobo`, and `computeTotals`. Store integer kobo or round consistently at defined boundaries; print/report consume stored totals.
  - **Done when:**
    - One VAT constant and one totals function are used everywhere.
    - Unit tests cover rounding, deposits, transport, and edits.

- [ ] **KWR-011 · Confirm and codify the rental-day rule** — `P2` · Billing
  - **Refs:** `js/invoices.js:892-898`
  - **Problem:** `getRentalDays` adds `+1`, so same-day hire is one day. The rule is implicit, applies to legacy too, and silently returns 1 for invalid dates.
  - **Fix:** Confirm the business rule (inclusive days vs 24-hour periods), make it a named constant/function, validate missing dates, and test timezone/DST behavior.
  - **Done when:**
    - The rule is documented in code and in the help text.
    - Edge cases (same day, one day, invalid, DST) are tested.

- [ ] **KWR-012 · Replace hardcoded dashboard charts with real metrics** — `P2` · Reporting
  - **Refs:** `js/charts.js:16-45`
  - **Problem:** Revenue and category charts are hardcoded sample values, making the dashboard misleading.
  - **Fix:** Compute from `MASTER_INVOICES` by month/status/category, or label the chart explicitly as sample data.
  - **Done when:**
    - Charts reflect the loaded dataset.
    - Empty datasets render an honest empty state.

- [ ] **KWR-013 · Fix local-cache vs remote merge precedence** — `P2` · Data
  - **Refs:** `js/state.js:700-730`; `js/app.js:417-426`
  - **Problem:** Local data masks newer server values for many fields because "local wins" rather than comparing `updatedAt`.
  - **Fix:** Merge per field using the server `updatedAt`; replace-on-remote when the server row is newer. Make offline/stale state visible.
  - **Done when:**
    - A newer server edit wins over a stale local copy.
    - Conflict/staleness is visible to the user.

- [ ] **KWR-014 · Harden customer fetch/sync** — `P2` · Data
  - **Refs:** `js/state.js:218-228`
  - **Problem:** Customer fetch errors are swallowed, then customers are re-derived from invoices, causing drift and duplicates.
  - **Fix:** Surface/log fetch failures, dedupe by normalized phone/email, and write back new customers through one path.
  - **Done when:**
    - Fetch failures are visible and retryable.
    - Duplicate customers are not created from the invoice fallback.

- [ ] **KWR-015 · Fix auth/session error handling and missing-profile states** — `P2` · Auth
  - **Refs:** `js/auth.js:32-70`
  - **Problem:** `getSession()` errors are ignored, and a missing profile returns `null` with only a console error, leaving the page stuck.
  - **Fix:** Handle session/profile errors explicitly; show a retry or sign-out screen; distinguish "not signed in" from "profile missing".
  - **Done when:**
    - A transient session failure does not silently redirect or hang.
    - A missing profile shows an actionable message.

- [ ] **KWR-016 · Add optimistic concurrency to alert settings** — `P2` · Settings
  - **Refs:** `js/alerts.js:522-546, 862-868`
  - **Problem:** Two admins can silently overwrite each other's late-fee policy; "Reset" writes defaults to the server without confirmation.
  - **Fix:** Send `updated_at` as a precondition, detect conflicts, confirm destructive resets, and show who changed what.
  - **Done when:**
    - Concurrent edits produce a conflict message.
    - Reset requires confirmation and is audit-logged.

- [ ] **KWR-017 · Clean up alert settings/ticker lifecycle** — `P2` · Alerts
  - **Refs:** `js/alerts.js:500-520, 932-940`
  - **Problem:** `loadAlertSettings` has a dangling empty block; the ticker and `visibilitychange` listener are never torn down, so repeated init adds duplicates.
  - **Fix:** Remove the dead block; guard init to bind once or use an `AbortController`.
  - **Done when:**
    - Repeated init does not add duplicate listeners/intervals.
    - Settings load path has no dead code.

- [ ] **KWR-018 · Pin CDN versions, add SRI, unify cache-busting** — `P2` · Frontend
  - **Refs:** `index.html:15, 1153-1167`
  - **Problem:** Chart.js is unpinned; no SRI on Chart.js or qrcode; asset versions are inconsistent (`v=69`, `v=71`, `v=1`).
  - **Fix:** Pin exact versions, add `integrity`/`crossorigin`, self-host where possible, and use one build version for every asset.
  - **Done when:**
    - All external scripts are version-pinned and integrity-checked.
    - A deploy updates every asset to the same version.

- [ ] **KWR-019 · Externalize Supabase configuration** — `P2` · Config
  - **Refs:** `js/db.js:1-4`
  - **Problem:** URL and publishable key are hardcoded, so staging/prod cannot differ and rotation requires a code change.
  - **Fix:** Generate a config file at build/deploy time; document rotation. Keep the publishable key public but environment-specific.
  - **Done when:**
    - No environment-specific value is hardcoded in source.
    - A rotation runbook exists.

- [ ] **KWR-020 · Add payout idempotency/double-submit protection** — `P2` · Payouts
  - **Refs:** `js/invoices.js:1269-1352`
  - **Problem:** Beyond the client-side `depositStatus` check, there is no server-side guard against double submission or two tabs paying at once.
  - **Fix:** Add a conditional update/RPC (`WHERE deposit_status <> 'REFUNDED'`) and return a conflict on no-op; disable the button while in flight.
  - **Done when:**
    - Double submission records exactly one payout.
    - A conflict is shown instead of a duplicate success.

- [ ] **KWR-021 · Add tests, lint, type-check, and CI** — `P2` · DX
  - **Refs:** repository root (no `package.json`, no tests)
  - **Problem:** No automated safety net; recent history contains a regression that broke all UI.
  - **Fix:** Add `package.json`, ESLint, `tsc --checkJs` (or JSDoc), and Playwright smoke tests for login → create → save → reload → verify. Run in CI on push.
  - **Done when:**
    - CI runs lint, type-check, and smoke tests.
    - A broken module fails CI before deploy.

- [ ] **KWR-022 · Accessibility pass for modals, toasts, and tables** — `P2` · UX
  - **Refs:** `css/main.css` modal/toast rules; modal markup in `index.html`
  - **Problem:** Modals lack `role="dialog"`, focus traps, and Escape handling; toasts are not live regions; status relies on color.
  - **Fix:** Add dialog semantics, focus management, `aria-live`, keyboard handling, and non-color status cues.
  - **Done when:**
    - Modals are keyboard-operable and trap focus.
    - Toasts are announced by screen readers.

- [ ] **KWR-023 · Complete print letterhead and verify logo/assets** — `P2` · Print
  - **Refs:** `js/print.js:10-19`; `PRINT_COMPANY`
  - **Problem:** Address, phone, email, RC number, and bank details are empty; the relative logo path may not resolve inside the print window.
  - **Fix:** Fill the company details (or load them from settings), verify `src/logo-mark.png` in the print context, and add a print smoke test.
  - **Done when:**
    - A printed invoice shows complete company/payment details.
    - The logo renders in print preview.

- [ ] **KWR-024 · Add tests for number normalization and dedupe** — `P2` · Numbering
  - **Refs:** `js/state.js:395-397, 165-190`
  - **Problem:** Number formats (`#INV-0001`, `INV-0001`, `0001`, `#LEG-0001`, `LEG-0001`) and dedupe logic are critical but untested.
  - **Fix:** Add table-driven unit tests for `normalizeOrderNo`, `formatInvoiceNo`, and `dedupeMasterInvoices`.
  - **Done when:**
    - All historical formats round-trip correctly.
    - Duplicate `dbId` records collapse to the newest version.

- [ ] **KWR-025 · Debounce filters and paginate/virtualize tables** — `P2` · Performance
  - **Refs:** `js/invoices.js:201+`; `js/alerts.js:876-877`
  - **Problem:** Some searches re-render full tables on every keystroke; long lists will stutter.
  - **Fix:** Debounce all filters and paginate or virtualize large tables.
  - **Done when:**
    - Typing in any filter does not rebuild the full table per keypress.
    - 1,000+ rows remain responsive.

- [ ] **KWR-026 · Replace `alert()`/`confirm()` with in-app UI** — `P2` · UX
  - **Refs:** `js/admin-users.js:67,69`; `js/auth.js:22,60`
  - **Problem:** Native dialogs break the design system and are not accessible.
  - **Fix:** Use the existing toast/modal components.
  - **Done when:**
    - No `alert()`/`confirm()` remains in `js/`.

---

## P3 — Low (architecture and operations)

- [ ] **KWR-027 · Split CSS/JS and introduce modules/build step** — `P3` · Architecture
  - **Refs:** `css/main.css` (4,738 lines); 14 global scripts in `index.html`
  - **Problem:** Monolithic CSS and `window`-global coupling make failures and changes risky.
  - **Fix:** Split CSS by layer/page; move JS to ES modules with explicit imports; add a bundler and content hashing.
  - **Done when:**
    - Modules fail loudly at build time, not silently at runtime.
    - CSS is split and unused rules are purged.

- [ ] **KWR-028 · Add Realtime sync and an offline write queue** — `P3` · Data
  - **Refs:** `js/state.js` sync layer
  - **Problem:** Two devices only converge on manual refresh; failed writes are dropped.
  - **Fix:** Subscribe to Supabase Realtime for orders/settings; queue failed writes in IndexedDB and retry.
  - **Done when:**
    - A change on device A appears on device B without a reload.
    - Failed writes are retried and visible.

- [ ] **KWR-029 · Add monitoring/error reporting** — `P3` · Ops
  - **Refs:** numerous `console.warn`/`console.error` paths
  - **Problem:** Silent sync failures are invisible in production.
  - **Fix:** Add Sentry (or Supabase logs + alerts) for client errors and failed writes.
  - **Done when:**
    - Client exceptions and sync failures are captured with context.

- [ ] **KWR-030 · Configure backups/PITR and a staging project** — `P3` · Ops
  - **Refs:** Supabase project configuration
  - **Problem:** No documented recovery path; migrations may be tested on production first.
  - **Fix:** Enable PITR/backups, create staging, document restore and migration promotion.
  - **Done when:**
    - A restore drill succeeds.
    - Migrations are applied to staging before production.

- [ ] **KWR-031 · Trim `select('*')` and add missing indexes** — `P3` · Data
  - **Refs:** `js/state.js:637`; `db/migrations/`
  - **Problem:** Wide rows are fetched for lists; common filters lack indexes.
  - **Fix:** Select only needed columns; add indexes for `status`, `deposit_status`, `end_date`, and report filters.
  - **Done when:**
    - List queries select explicit columns.
    - `EXPLAIN` shows index use for common filters.

---

## Feature backlog

- [ ] **KWR-F01 · Stock availability and double-booking prevention** — Inventory
  - Add quantities/reservations to `inventory_catalog`; warn on overlapping hires.
  - **Done when:** Saving an overlapping hire warns or blocks, with an override path.

- [ ] **KWR-F02 · Real reminder delivery (WhatsApp/SMS/email)** — Notifications
  - Supabase Edge Function + `pg_cron` sends on configured offsets and writes back `reminder_log.status = SENT`.
  - **Done when:** A scheduled reminder is delivered and logged end-to-end.

- [ ] **KWR-F03 · Deposit and balance payment integration** — Payments
  - Paystack/Flutterwave collection and reconciliation.
  - **Done when:** A deposit payment updates the invoice and payout ledger automatically.

- [ ] **KWR-F04 · Server-enforced payout state machine** — Payouts
  - Enforce `HELD → REFUNDED → CLOSED` transitions and idempotency server-side.
  - **Done when:** Invalid transitions are rejected by the database, not just the UI.

- [ ] **KWR-F05 · Customer self-service portal** — Portal
  - View invoice, confirm return date, upload damage photos, request extension.
  - **Done when:** A customer can complete a return confirmation without staff help.

- [ ] **KWR-F06 · Partial returns and damage invoicing** — Returns
  - Return some items early; bill damage separately; keep the hire open for the rest.
  - **Done when:** A partially returned order keeps correct balances and due dates.

- [ ] **KWR-F07 · Multi-branch / multi-location support** — Operations
  - Branch on orders, per-branch stock and reporting.
  - **Done when:** Staff see only their branch by default and admins can compare branches.

- [ ] **KWR-F08 · Reporting, exports, and scheduled digests** — Reporting
  - Date-range revenue, utilization, late-fee aging, CSV/PDF export, email digest.
  - **Done when:** A date-range report exports and matches the ledger.

- [ ] **KWR-F09 · Offline-first field mode** — Offline
  - IndexedDB cache and background sync for poor connectivity.
  - **Done when:** Dispatch/return actions queue offline and reconcile later.

- [ ] **KWR-F10 · QR/barcode dispatch and return workflow** — Operations
  - Scan item/invoice at dispatch and return; reuse the existing QR generator.
  - **Done when:** A scan updates the correct order without manual search.

- [ ] **KWR-F11 · Safe role-management UI** — Admin
  - Create users and assign roles through a server-side flow with audit.
  - **Done when:** Roles cannot be changed by non-admins, even via the API.

- [ ] **KWR-F12 · Contract/e-signature and terms versioning** — Documents
  - Attach a versioned contract and capture acceptance.
  - **Done when:** Each order records which terms version the customer accepted.

- [ ] **KWR-F13 · i18n / multi-currency** — Platform
  - Extract strings and currency formatting; support additional locales.
  - **Done when:** A second locale/currency works without code changes.

- [ ] **KWR-F14 · PWA and push notifications for due returns** — Mobile
  - Installable app with push reminders.
  - **Done when:** A due return produces a push notification on a registered device.

- [ ] **KWR-F15 · Data warehouse / BI integration** — Analytics
  - Export to a warehouse/BI tool when Postgres analytics outgrow the app.
  - **Done when:** Dashboards query the warehouse on a schedule.

---

## Suggested sequencing

| Phase | Items | Goal |
|---|---|---|
| **Week 1** | KWR-001, KWR-002, KWR-003, KWR-004 | Close the takeover paths and stop silent data loss |
| **Week 2** | KWR-005, KWR-006, KWR-007, KWR-008, KWR-009 | Make writes and numbers trustworthy |
| **Week 3** | KWR-010, KWR-011, KWR-020, KWR-021 | Money correctness plus a safety net |
| **Week 4** | KWR-012–KWR-019, KWR-022–KWR-026 | UX, performance, and maintainability |
| **Then** | KWR-F02, KWR-F01, KWR-F03, KWR-F04 | Highest-value product features |

## Suggested GitHub labels

`p0`, `p1`, `p2`, `p3`, `feature`, `security`, `auth`, `data-integrity`, `payments`, `payouts`, `numbering`, `frontend`, `ux`, `accessibility`, `performance`, `database`, `ops`, `dx`, `reporting`, `inventory`, `notifications`, `compliance`.

## Definition of done (applies to every item)

- Acceptance criteria in the item are met.
- Change is covered by a test where the behavior is testable.
- No new `console.warn`-only failure path for a critical write.
- `ANALYSIS.md` or this checklist is updated if scope or severity changes.
- Deployed to staging, verified, then promoted.
