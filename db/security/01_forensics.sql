-- =============================================================================
-- KWR SECURITY FORENSICS  (STEP 1)  —  READ ONLY
-- =============================================================================
-- Run in the Supabase Dashboard -> SQL Editor (executes as `postgres`).
-- Every statement below is a SELECT. Nothing is written, updated or deleted.
-- Save the output as evidence before changing any policy.
--
-- Goal: decide whether the open RLS policies (C1), the demo-role bypass (C2)
-- or the signup privilege escalation (C3) have ALREADY been abused.
--
-- Interpretation notes are inline. Triage rule of thumb:
--   * any unexpected row in Q1/Q2/Q3  -> assume account compromise
--   * any row in Q4                   -> someone used the demo bypass
--   * any row in Q7/Q8                -> financial tampering
-- =============================================================================


-- -----------------------------------------------------------------------------
-- Q1. Elevated accounts. Every super_admin/admin should be a person you know.
--     Look at created_at / last_sign_in_at, not just the count.
-- -----------------------------------------------------------------------------
SELECT p.id,
       p.email,
       p.role,
       p.created_at        AS profile_created,
       p.updated_at        AS profile_updated,
       u.created_at        AS auth_signup,
       u.last_sign_in_at
FROM public.profiles p
LEFT JOIN auth.users u ON u.id = p.id
WHERE p.role IN ('super_admin', 'admin')
ORDER BY p.created_at DESC;


-- -----------------------------------------------------------------------------
-- Q2. Accounts that supplied their own role in signup metadata.
--     The vulnerable trigger trusted raw_user_meta_data->>'role'. Any hit here
--     is a client that tried (or succeeded) to choose its own role.
-- -----------------------------------------------------------------------------
SELECT u.id,
       u.email,
       u.created_at,
       u.raw_user_meta_data ->> 'role' AS supplied_role
FROM auth.users u
WHERE u.raw_user_meta_data ? 'role'
ORDER BY u.created_at DESC;


-- -----------------------------------------------------------------------------
-- Q3. Recently created accounts and their resolved role.
--     Unknown signups in the last 90 days are suspicious while sign-up is open.
-- -----------------------------------------------------------------------------
SELECT u.id,
       u.email,
       u.created_at,
       u.last_sign_in_at,
       COALESCE(p.role, '(no profile)') AS role
FROM auth.users u
LEFT JOIN public.profiles p ON p.id = u.id
WHERE u.created_at > now() - interval '90 days'
ORDER BY u.created_at DESC;


-- -----------------------------------------------------------------------------
-- Q4. Audit rows written by a demo identity.
--     Demo sessions used the emails <role>@kitchenwarerentals.com. Their
--     presence proves the C2 bypass was used against production data.
-- -----------------------------------------------------------------------------
SELECT id, order_no, action, actor_id, actor_email, actor_role, created_at, details
FROM public.audit_logs
WHERE actor_email IN (
        'super_admin@kitchenwarerentals.com',
        'admin@kitchenwarerentals.com',
        'data_entry@kitchenwarerentals.com',
        'invoicing@kitchenwarerentals.com',
        'analyst@kitchenwarerentals.com',
        'user@kitchenwarerentals.com'
      )
   OR actor_id IS NULL
ORDER BY created_at DESC
LIMIT 500;


-- -----------------------------------------------------------------------------
-- Q5. Audit activity summary: who did what, and over what period.
--     A role/email you do not recognise here is the fastest anomaly signal.
-- -----------------------------------------------------------------------------
SELECT COALESCE(actor_role, '(null)')  AS actor_role,
       COALESCE(actor_email, '(null)') AS actor_email,
       action,
       COUNT(*)                        AS events,
       MIN(created_at)                 AS first_seen,
       MAX(created_at)                 AS last_seen
FROM public.audit_logs
GROUP BY 1, 2, 3
ORDER BY last_seen DESC;


-- -----------------------------------------------------------------------------
-- Q6. Order volume by status / origin. Sanity-check against your own records.
-- -----------------------------------------------------------------------------
SELECT COALESCE(status, '(null)')        AS status,
       COALESCE(deposit_status, '(null)') AS deposit_status,
       is_legacy,
       COUNT(*)                          AS orders,
       SUM(grand_total)                  AS grand_total,
       MIN(created_at)                   AS first_created,
       MAX(created_at)                   AS last_created
FROM public.orders
GROUP BY 1, 2, 3
ORDER BY orders DESC;


-- -----------------------------------------------------------------------------
-- Q7. Duplicate invoice numbers (pre-migration collisions or later tampering).
-- -----------------------------------------------------------------------------
SELECT order_no,
       COUNT(*)                          AS copies,
       ARRAY_AGG(id ORDER BY created_at) AS order_ids,
       MIN(created_at)                   AS first_seen,
       MAX(updated_at)                   AS last_written
FROM public.orders
WHERE order_no IS NOT NULL
GROUP BY order_no
HAVING COUNT(*) > 1
ORDER BY copies DESC, order_no;


-- -----------------------------------------------------------------------------
-- Q8. Refund / payout anomalies.
--     Refund above the deposit, negative amounts, refund on a non-returned
--     order, or a refund/payout with no operator recorded.
-- -----------------------------------------------------------------------------
SELECT id, order_no, status, deposit_status,
       caution_dep, refund_amount, refunded_at, refunded_by,
       payout_closed, payout_closed_at, payout_closed_by,
       returned_at, updated_at
FROM public.orders
WHERE refund_amount <> 0
  AND (refund_amount < 0
       OR refund_amount > caution_dep
       OR status <> 'RETURNED'
       OR refunded_at IS NULL
       OR refunded_by IS NULL)
ORDER BY updated_at DESC
LIMIT 500;

-- Orders closed for payout with no recorded return.
SELECT id, order_no, status, payout_closed, payout_closed_at, payout_closed_by, returned_at
FROM public.orders
WHERE payout_closed IS TRUE
  AND returned_at IS NULL
ORDER BY payout_closed_at DESC;


-- -----------------------------------------------------------------------------
-- Q9. Invoice-number sequence burn (N2).
--     The sequences/next_* RPCs were executable by `anon`, but the app never
--     calls them. If last_value is far ahead of the highest stored number,
--     somebody else has been consuming numbers.
-- -----------------------------------------------------------------------------
SELECT (SELECT last_value FROM public.orders_invoice_seq) AS invoice_seq_last,
       (SELECT COUNT(*)
          FROM public.orders
         WHERE order_no ~ '^#?(INV-)?[0-9]+$')             AS invoice_rows,
       (SELECT MAX((regexp_replace(order_no, '\D', '', 'g'))::BIGINT)
          FROM public.orders
         WHERE order_no ~ '^#?(INV-)?[0-9]+$')             AS max_invoice_no,
       (SELECT last_value FROM public.orders_legacy_seq)   AS legacy_seq_last,
       (SELECT COUNT(*)
          FROM public.orders
         WHERE order_no ~ '^#?LEG-[0-9]+$')                AS legacy_rows;


-- -----------------------------------------------------------------------------
-- Q10. Bank/refund data exposure footprint (how much PII is stored at all).
-- -----------------------------------------------------------------------------
SELECT COUNT(*) FILTER (WHERE refund_bank IS NOT NULL
                          AND refund_bank::text NOT IN ('{}', 'null')) AS orders_with_bank_details,
       COUNT(*) FILTER (WHERE telephone <> '')                     AS orders_with_phone,
       COUNT(*) FILTER (WHERE email <> '')                         AS orders_with_email,
       COUNT(*)                                                    AS orders_total
FROM public.orders;


-- =============================================================================
-- ALSO CHECK THE DASHBOARD (not reachable from SQL):
--   Authentication -> Users        : unexpected accounts / signups
--   Authentication -> Policies     : "Allow new users to sign up" should be OFF
--   Logs -> Auth / API             : bursts of 4xx/5xx, requests from unknown IPs
--   Logs -> Postgres               : writes outside working hours
--   Settings -> API keys           : confirm the anon key was never replaced by
--                                    a service_role key in js/db.js
-- =============================================================================
