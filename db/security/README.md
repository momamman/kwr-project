# Security remediation — steps 1–4

Run order matters. Steps 1 and 3 are **read-only diagnostics**; step 2 and 4 are
code changes already applied in this repository.

## Step 1 — Forensics (do this first)

Run `01_forensics.sql` in the Supabase Dashboard → SQL Editor (as `postgres`).
All statements are `SELECT`s. Save the output.

Then check the dashboard, which SQL cannot see:

| Where | Check |
|---|---|
| Authentication → Users | Unknown accounts, signups you did not create |
| Authentication → Providers → Email | **"Allow new users to sign up" must be OFF** |
| Logs → Auth | Login spikes, failed-login bursts, unknown IPs |
| Logs → API / Postgres | Writes outside working hours |
| Settings → API | Confirm `js/db.js` holds the **anon/publishable** key, never `service_role` |

Triage:

- Q1/Q2/Q3 return unexpected rows → treat as account compromise; disable those
  accounts and rotate credentials.
- Q4 returns rows → the demo bypass was used against production; review every
  order those sessions touched.
- Q8 returns rows → financial tampering; reconcile against bank records.

## Step 2 — Demo bypass and public signup (code done, dashboard pending)

Code (done in this commit):

- `js/auth.js` — `?demo=` handling, the `kwr_demo_user` override and
  `loginAsDemo()` are removed. Stale demo keys are purged on load and logout.
- `js/login.js` — demo buttons/redirect removed.
- `js/palette.js`, `js/app.js` — demo commands and dispatch removed.
- `index.html`, `login.html` — demo switcher UI removed.
- Cache-busters bumped so returning browsers cannot keep the old script.

Dashboard (you must do):

- **Disable public sign-up** (Authentication → Providers → Email). Until step 7
  there is no admin-provisioning Edge Function, so create staff through
  Dashboard → Authentication → Users → *Add user*, then set the role in the
  `profiles` table. `admin-users.html`'s in-app create form will stop working
  once sign-up is disabled — that is expected; it is replaced in step 7.

> Note: `admin-users.js` still calls `db.auth.signUp()`. Do not re-enable public
> sign-up to make it work. Replace it with an admin-only Edge Function (step 7).

## Step 3 — Verify live RLS

Run `02_verify_rls.sql` in the SQL Editor. The migration files are **not**
proof of production state.

The run is a FAIL today if any of these are true:

- `relrowsecurity = false` for a protected table (Q1).
- A policy returns in Q3 (a `true` policy).
- `anon` holds `INSERT`/`UPDATE`/`DELETE` (Q4).
- `next_invoice_no` / `next_legacy_no` / sequence USAGE is granted to `anon` (Q5).
- Q6 returns no rows (the role helper is not used anywhere).

Any FAIL means `C1` is still exploitable and step 5 (RLS rewrite) is the next
priority. Do not treat step 2/4 as sufficient on their own.

**Live probe (2026-12-08):** an unauthenticated request using the key from
`js/db.js` returned `Content-Range` row counts for `profiles` (3), `orders`
(11), `audit_logs` (37), `app_settings` (2), `reminder_log` (5) and
`inventory_catalog` (8). No PII was read — only counts. This confirms **C1 is
live in production**: `anon` can SELECT every table.

## Step 4 — CSP, SRI and security headers (code done)

- All three CDN scripts are pinned to exact versions with SRI hashes:
  - Chart.js `4.6.3` (UMD)
  - `@supabase/supabase-js` `2.120.0` (UMD)
  - `qrcode-generator` `1.4.4`
- A `Content-Security-Policy` meta tag was added to `index.html`, `login.html`
  and `admin-users.html`.
- `_headers` (repo root) carries the authoritative headers: CSP with
  `frame-ancestors 'none'`, HSTS, `X-Frame-Options: DENY`, `nosniff`,
  `Referrer-Policy`, `Permissions-Policy`.

Deployment note: `_headers` is consumed by Netlify and Cloudflare Pages. On
nginx/CloudFront/Firebase/Vercel, copy the same headers into that platform's
config — meta-tag CSP cannot enforce `frame-ancestors`.

After deploying, confirm in the browser devtools console that there are **no**
CSP violations on load, login, invoice save, print and the alerts tab.

## Step 5 — RLS rewrite (`db/migrations/05_harden_rls.sql`)

Written 2026-12-15, pending application. It:

- Drops **every** policy on `orders`, `customers`, `profiles`, `audit_logs`,
  `inventory_catalog`, `app_settings`, `reminder_log` (including the drifted
  policies found in the live Q3 output: `Users can view orders`,
  `Users can insert orders`, `Allow all` on customers,
  `Public profiles are viewable by everyone`).
- Revokes all `anon` table grants and `anon` EXECUTE/USAGE on the invoice
  number functions and sequences.
- Replaces policies with role-based rules built on `get_current_user_role()`.
- Locks `profiles.role` via column grants + `protect_profile_fields` trigger.
- Makes `audit_logs` append-only; inserts go through `log_audit()` RPC, which
  derives actor id/email/role from `auth.uid()`.
- Hardens `handle_new_user()` (role hard-coded to `user`, INSERT-only trigger)
  and backfills `profiles.email`.

Apply order: run the migration in the SQL Editor, then deploy the updated
`js/state.js` (calls `log_audit`) so audit writes keep working. Test:

1. Log in as an admin — all tabs load, save an invoice, audit row appears.
2. Log in as `data_entry` / `invoicing` / `analyst` — their tabs still work.
3. Anon-key probe (read-only) should now return `content-range: */0` for every
   protected table.
4. `02_verify_rls.sql` Q3 must return **zero** rows.
