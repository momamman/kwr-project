# Security & Code Review — KWR ERP

**Review date:** 2026-12-03
**Commit reviewed:** `579f595` ("Order list and Legacy transaction duplicate")
**Scope:** static review of `js/*.js`, `index.html`, `login.html`, `admin-users.html`, and `db/migrations/*.sql`.
**Method:** source reading and pattern search only — no runtime testing and no access to the live Supabase project. Confirm the deployed RLS policies match the migration files before acting.

**Architecture:** a static vanilla-JS single-page app that talks directly to Supabase with the publishable anon key. Roles, money, approvals and audit logic all run in the browser. That design choice is the root cause of most of the findings below.

**Priority legend:** 🔴 Critical → 🟠 High → 🟡 Medium → 🟢 Low/hygiene.

---

## 🔴 CRITICAL — fix before anything else

### C1. Row-Level Security is effectively disabled (full public read/write)

**Evidence:** `db/migrations/02_returns_payouts_audit_and_rls.sql:184-241` and `db/migrations/04_return_alerts_and_late_fees.sql:111-124` enable RLS but then add `USING (true) / WITH CHECK (true)` policies for `orders`, `customers`, `profiles`, `audit_logs`, `inventory_catalog`, `app_settings` and `reminder_log`.

**Impact:** anyone holding the anon key (shipped in the repo, `js/db.js:1-3`) can `SELECT`, `INSERT`, `UPDATE` **and `DELETE`** every order, customer, profile and audit row — no login required. This nullifies every `currentRole` check in the UI.

**Fix:** replace with least-privilege, role-based policies (using `auth.uid()` plus a `profiles.role` lookup via a `SECURITY DEFINER` helper), and **revoke `anon` access** on all write paths. Treat the browser as untrusted.

### C2. Demo-role authentication bypass

**Evidence:** `js/auth.js:1-31` — `checkAuth()` honours `?demo=super_admin`, writes `kwr_demo_user` to localStorage, and returns it **before** checking the real Supabase session. Also `js/auth.js:89-98` (`loginAsDemo`), `js/login.js:47-55`, `js/app.js:16`, `js/palette.js:14-16`.

**Impact:** appending `?demo=super_admin` (or setting one localStorage key) grants the full admin UI. Combined with C1 the "demo" user can write and delete real production data. A genuinely logged-in low-privilege user can also elevate this way.

**Fix:** remove demo mode from production builds (gate behind `localhost`/build flag), never derive role from localStorage, and always resolve role server-side.

### C3. Privilege escalation on signup / profile update

**Evidence:** `handle_new_user` trusts client metadata (`db/migrations/02_returns_payouts_audit_and_rls.sql:124-145`, specifically `raw_user_meta_data->>'role'`), `js/admin-users.js:58-64` passes `role` in `signUp` metadata, and the `profiles` policy is `FOR ALL USING(true)` (`db/migrations/02_returns_payouts_audit_and_rls.sql:231-241`).

**Impact:** any visitor can create an account with `role: super_admin`, or update any existing profile's role. Total account takeover of the admin tier.

**Fix:** disable public sign-ups in Supabase; create users through an admin-only Edge Function/service role; ignore `role` in metadata (hard-code `'user'`); make `profiles.role` immutable from the client and scope updates to `id = auth.uid()`.

---

## 🟠 HIGH

### H1. All authorization for money/approvals is browser-only

**Evidence:** payout/refund gating in `js/invoices.js:1112, 1177, 1191, 1255`; return approve/revoke in `js/report.js:700, 769, 832, 874`; alert settings in `js/alerts.js`.

**Impact:** role checks are cosmetic. A user can call Supabase directly to approve returns, edit refund amounts, record payouts, or change late-fee policy. No DB constraint prevents illegal state transitions.

**Fix:** enforce transitions and permissions in Postgres (RPC/`SECURITY DEFINER` functions or triggers), not JS. UI checks remain as UX only.

### H2. Financial totals are computed and trusted client-side

**Evidence:** `js/invoices.js:648-698` (subtotal/VAT/grand total built in the browser), `js/state.js:465-499` (`buildOrderPayload` stores them verbatim), `js/report.js` (`returnFinance`, refund amounts).

**Impact:** amounts, VAT, deposits and refunds can be manipulated via devtools or direct API calls. No server recomputation or `CHECK` constraints.

**Fix:** recompute totals server-side on write (trigger/function) and add `CHECK` constraints (non-negative, refund ≤ deposit, etc.).

### H3. Audit trail is forgeable and client-attributed

**Evidence:** `js/state.js:365-389` — `actor_email`/`actor_role` come from client state; `audit_logs` insert is open (`db/migrations/02_returns_payouts_audit_and_rls.sql:225-228`).

**Impact:** anyone can insert convincing audit entries with a spoofed actor/role. (Good news: no UPDATE/DELETE policy exists, so existing rows are immutable to anon — but forgery is enough to defeat compliance value.)

**Fix:** write audits via a `SECURITY DEFINER` function using `auth.uid()`; deny direct insert; consider a hash-chain for tamper evidence.

### H4. PII and financial data publicly readable

**Evidence:** `customers`, `orders`, `profiles`, `reminder_log` and `app_settings` are all readable with `USING (true)` (`db/migrations/02_returns_payouts_audit_and_rls.sql`, `db/migrations/04_return_alerts_and_late_fees.sql:120-124`).

**Impact:** names, phones, emails, addresses, bank/refund details and full order history are exposed to anyone with the anon key — a reportable data breach (NDPR/GDPR exposure).

**Fix:** same RLS rewrite as C1; minimise stored bank data; restrict `reminder_log` and `app_settings` to staff roles.

### H5. Third-party CDN scripts without integrity/CSP

**Evidence:** `index.html:15, 1153, 1162`; `login.html:57`; `admin-users.html:75` load Chart.js, Supabase and qrcode from `cdn.jsdelivr.net`; there is no `Content-Security-Policy` and no SRI hashes.

**Impact:** a compromised CDN or MITM can execute arbitrary JS with access to the Supabase session and PII.

**Fix:** pin versions with SRI hashes or self-host the libraries; add a strict CSP (`script-src 'self'` + hashes).

---

## 🟡 MEDIUM

### M1. Functional bug: "Save & Fulfill" never marks an order out on hire

**Evidence:** `index.html:230, 1109` pass `data-status="fulfilled"`; `js/palette.js:37` calls `saveInvoice('fulfilled')`; `js/invoices.js:709-711` only accepts `CONFIRMED | OUT_ON_HIRE | RETURNED | PENDING`, so `fulfilled` silently falls back to `CONFIRMED`.

**Impact:** the main save action never moves a rental to `OUT_ON_HIRE`, so return alerts, due dates and late fees may not trigger as intended until someone edits the status manually.

**Fix:** map `fulfilled → OUT_ON_HIRE` (or change the button value). Add a regression test.

### M2. Only the first ~1000 orders are ever loaded

**Evidence:** `js/state.js:639` — `db.from('orders').select('*', { count: 'exact' })` with no `.order()`/`.range()`. PostgREST caps a response at 1000 rows. `pruneMissingRemoteInvoices` (`js/state.js:147-160`) safely skips pruning when truncated, but older invoices are never fetched.

**Impact:** at scale, invoices silently disappear from the UI; edits/audits on those rows cannot be made. No stable ordering means *which* 1000 rows is arbitrary.

**Fix:** paginate like `nextNumberFromDatabase` does, or add server-side filtering/paging in the UI.

### M3. No server-side input validation

**Evidence:** amounts/quantities rely on HTML `min="0"` (e.g. `index.html` inputs, `js/invoices.js:615-632`); direct API writes bypass all of it.

**Impact:** negative/huge quantities, prices, refunds and malformed statuses can be written straight to the DB.

**Fix:** `CHECK` constraints plus a validation function/trigger on `orders`; reject unknown `status`/`deposit_status` values.

### M4. Hardcoded Supabase URL and key in source

**Evidence:** `js/db.js:1-3`.

**Impact:** the anon key is public by design, but hardcoding it makes rotation and environment separation hard; combined with C1 it is currently a master key.

**Fix:** move to build-time config/env; rotate the key if it was ever replaced with a service-role key. (Rotating alone does **not** fix C1.)

### M5. Return-review state machine is client-authored

**Evidence:** approvals/checklists are stored in the `orders.return_review` JSON built in `js/report.js` (e.g. `:794, :904`); no DB guarantee the checklist was completed.

**Impact:** a forged `return_review: { status: 'APPROVED' }` unlocks payouts.

**Fix:** move approve/revoke/payout into DB functions that verify the checklist and caller role.

### M6. Late-fee / reminder policy is world-writable

**Evidence:** `app_settings` `FOR ALL USING(true)` (`db/migrations/04_return_alerts_and_late_fees.sql:110-114`); client-cached in `localStorage` (`js/alerts.js:479`).

**Impact:** anyone can change the global late-fee rate, grace period and reminder schedule.

**Fix:** restrict writes to `super_admin`; validate ranges.

---

## 🟢 LOW / HYGIENE

| # | Finding | Evidence | Fix |
|---|---------|----------|-----|
| L1 | Inconsistent cache-busters and unversioned scripts (`login v=45` vs `index v=71`, `alerts.js?v=1`, admin none) | `index.html:1154-1167`, `login.html:59-60` | Single build hash/version |
| L2 | No tests, lint, build or CI | no `package.json` / test files | Add ESLint + Playwright/Vitest smoke tests + CI |
| L3 | Migration 03 invoice-number sequence/RPC is dead code; the app instead does an O(n) max-scan per save | `js/state.js:416-442` vs `db/migrations/03_server_invoice_numbers_and_concurrency.sql:54-76` | Use the RPC sequence or delete it; avoids full-table scans |
| L4 | Sensitive data cached in `localStorage` (print archive, reminders, invoices) | `js/print.js:769-779`, `js/alerts.js:479`, `js/state.js:195-217` | Avoid persisting PII; clear on logout |
| L5 | Legacy detection duplicated across `is_legacy`, `order_type`, notes marker and `order_no` prefix | `js/state.js:645-648` | Pick one canonical flag |
| L6 | Mixed naming (`customerAddress` vs `address`) | `js/invoices.js:653-654` | Normalise schema names |
| L7 | Numeric fields formatted with `.toLocaleString()` assuming numbers; string data from JSON can throw | `js/print.js:312`, `js/report.js:351` | Coerce with `Number()` before formatting |
| L8 | Demo roles still advertised in the command palette | `js/palette.js:14-16` | Remove together with C2 |

---

## ✅ What is already done well

- Consistent `escapeHtml()` on most dynamic HTML sinks (`js/utils.js:10-20`); the main tables, print sheet and return report escape user text.
- Optimistic concurrency on edits via `updated_at` (`js/state.js:583-600`) and a unique `order_no` with insert retry (`js/state.js:541-580`).
- A real review/payout state machine with audit fingerprinting (`js/report.js`) — good design, just not enforced server-side.
- `postLoginUrl()` restricts redirects to internal pages (`js/login.js:10-14`).

---

## Recommended next steps (in priority order)

1. **Immediately (same day):** disable demo mode in production; disable public Supabase sign-ups; verify live RLS policies (they may not match the migrations); add CSP/SRI.
2. **Rewrite RLS (1–2 days):** role-based policies for every table; revoke `anon` writes; make `profiles.role` read-only to clients; lock down `audit_logs` inserts.
3. **Close privilege escalation:** admin-only user creation via Edge Function/service role; drop `role` from signup metadata; lock profile updates to self.
4. **Move money & state transitions server-side:** Postgres functions for approve/revoke/payout/status with role + checklist checks; recompute totals; add `CHECK` constraints.
5. **Fix functional bugs:** `fulfilled → OUT_ON_HIRE`; paginate `orders`; stabilise ordering.
6. **Hardening:** input validation, key/config management, tests + CI, cache-busting, remove PII from `localStorage`.
7. **Detect abuse:** review Supabase logs/DB for unauthorised rows or self-assigned `super_admin` profiles; rotate keys if there is any doubt.

---

## Traceability checklist

| ID | Area | Severity | Status |
|----|------|----------|--------|
| C1 | Database access control (RLS) | Critical | **Fixed** 2026-12-16 (migration 05 applied) |
| C2 | Authentication (demo bypass) | Critical | **Fixed** 2026-12-08 |
| C3 | Authorization (privilege escalation) | Critical | **Fixed** 2026-12-16 (role lock + signup hardening) |
| H1 | Authorization (money/approvals) | High | Open |
| H2 | Financial integrity | High | Open |
| H3 | Audit logging | High | **Fixed** 2026-12-16 (`log_audit` RPC) |
| H4 | Data exposure (PII) | High | **Fixed** 2026-12-16 (anon access revoked) |
| H5 | Supply chain / CSP | High | **Mitigated** 2026-12-08 |
| M1 | Functional — invoice status | Medium | Open |
| M2 | Scalability — order pagination | Medium | Open |
| M3 | Input validation | Medium | Open |
| M4 | Secrets/config management | Medium | Open |
| M5 | Return-review integrity | Medium | Open |
| M6 | Settings integrity | Medium | **Fixed** 2026-12-16 |
| L1–L8 | Hygiene / maintainability | Low | Open |

---

## Remediation log

### 2026-12-08 — plan steps 1–4

| Step | Change | Status |
|---|---|---|
| 1 | Forensics script `db/security/01_forensics.sql` (read-only) + dashboard checklist | **Awaiting operator run** |
| 2 | Demo bypass removed from `auth.js`, `login.js`, `palette.js`, `app.js`, `index.html`, `login.html`; stale `kwr_demo_user` purged on load/logout; cache-busters bumped | **Code fixed** — **live `disable_signup` is still `false`**; turn it OFF in the Supabase dashboard (see `db/security/README.md`) |
| 3 | Verification script `db/security/02_verify_rls.sql` (RLS state, policies, grants, trigger) | **Awaiting operator run** — a 2026-12-08 anon-key probe already confirmed C1 is live (row counts returned for all six tables) |
| 4 | CDN scripts pinned + SRI (Chart.js 4.6.3, supabase-js 2.120.0, qrcode-generator 1.4.4); CSP meta tag on all pages; `_headers` with CSP/HSTS/`frame-ancestors`/`nosniff`/`Referrer-Policy`/`Permissions-Policy` | **Mitigated** — confirm the headers are actually served by the host |

New findings recorded during this pass (see conversation / to be folded in):
N1 unused `get_current_user_role()`, N2 sequence/RPC grants to `anon`,
N3 seed customer PII in `js/state.js`, N4 `handle_new_user` fires on UPDATE,
N5 admin knows user passwords, N6 no login throttle/audit, N7 no security
headers (now added), N8 customer screenshots committed to git,
N9 no tests/lint/CI, N10 CDN failure has no fallback.

Still required before this is "done": step 5 (RLS rewrite) is the only thing
that closes C1/C3/H4. Steps 2 and 4 reduce exposure but do not make the
publishable anon key safe.

### 2026-12-15 — steps 1–3 outputs received; step 5 written

- Forensics Q1–Q4, Q8, Q9 reviewed: no `super_admin` exists; two `admin`
  accounts (`admin@kwr.com`, `test@kwr.com`) to be confirmed by the owner;
  37 audit rows from the demo identity between 17–26 Nov 2026; two RETURNED
  orders awaiting payout (not tampering); sequences not burned.
- RLS check Q3 confirmed C1 live on all 7 tables, plus **policy drift** not in
  the migrations: `orders` (`Users can insert/view orders`), `customers`
  (`Allow all`, `Users can insert/view customers`), `profiles`
  (`Public profiles are viewable by everyone`).
- Wrote `db/migrations/05_harden_rls.sql` (drops all policies, revokes anon,
  role policies, role lock, `log_audit()` RPC, hardened signup trigger).
- Updated `js/state.js` `logAuditAction()` to call the `log_audit` RPC.
  **Pending operator application.**


### 2026-12-16 — migration 05 applied and verified

- Operator ran `db/migrations/05_harden_rls.sql` successfully.
- Live probe with the public anon key now returns **HTTP 401 / 42501
  (permission denied)** on `profiles`, `orders`, `audit_logs`, `app_settings`,
  `reminder_log`, `inventory_catalog` and `customers`. C1 is closed.
- `disable_signup` is now **true** (C2 entry point closed).
- Remaining: deploy updated `js/state.js` (`log_audit` RPC), test each role,
  then step 6 (server-side money/state transitions) and step 7 (admin-only user
  creation).
