-- =============================================================================
-- KWR RLS VERIFICATION  (STEP 3)  —  READ ONLY
-- =============================================================================
-- Run in the Supabase Dashboard -> SQL Editor (executes as `postgres`).
-- Compares the LIVE database against the intended rules. Migration files are
-- not the truth — production may differ.
--
-- PASS criteria, per protected table (orders, customers, profiles, audit_logs,
-- inventory_catalog, app_settings, reminder_log):
--   1. relrowsecurity = true
--   2. every policy is role-scoped (roles <> {public}) and references
--      auth.uid() / get_current_user_role(); no policy has qual/with_check = true
--   3. `anon` has NO INSERT/UPDATE/DELETE privilege on any table
--   4. profiles.role is not writable by the client
--
-- Today (expected FAIL): every table below has a `true` policy.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- Q1. Is RLS actually enabled?
--     Any rls_enabled = false row is an immediate critical finding.
-- -----------------------------------------------------------------------------
SELECT n.nspname        AS schema,
       c.relname        AS table_name,
       c.relrowsecurity AS rls_enabled,
       c.relforcerowsecurity AS force_rls
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public'
  AND c.relkind = 'r'
  AND c.relname IN ('orders', 'customers', 'profiles', 'audit_logs',
                    'inventory_catalog', 'app_settings', 'reminder_log')
ORDER BY c.relname;


-- -----------------------------------------------------------------------------
-- Q2. All live policies on the protected tables.
--     Read the `roles` column: {public} means both anon and authenticated.
-- -----------------------------------------------------------------------------
SELECT tablename, policyname, cmd, roles, qual, with_check
FROM pg_policies
WHERE schemaname = 'public'
  AND tablename IN ('orders', 'customers', 'profiles', 'audit_logs',
                    'inventory_catalog', 'app_settings', 'reminder_log')
ORDER BY tablename, policyname;


-- -----------------------------------------------------------------------------
-- Q3. PUBLIC BYPASS DETECTOR — the C1 finding, in one query.
--     Any row returned here lets `anon` read and/or write the whole table.
-- -----------------------------------------------------------------------------
SELECT tablename, policyname, cmd, roles, qual, with_check
FROM pg_policies
WHERE schemaname = 'public'
  AND (COALESCE(qual, '') ILIKE '%true%' OR COALESCE(with_check, '') ILIKE '%true%')
  AND tablename IN ('orders', 'customers', 'profiles', 'audit_logs',
                    'inventory_catalog', 'app_settings', 'reminder_log')
ORDER BY tablename, policyname;


-- -----------------------------------------------------------------------------
-- Q4. Table privileges held by anon / authenticated / service_role.
--     `anon` should have SELECT only where the public genuinely needs it
--     (usually nowhere), and never INSERT/UPDATE/DELETE.
-- -----------------------------------------------------------------------------
SELECT table_name, grantee,
       STRING_AGG(privilege_type, ', ' ORDER BY privilege_type) AS privileges
FROM information_schema.role_table_grants
WHERE table_schema = 'public'
  AND grantee IN ('anon', 'authenticated', 'service_role')
  AND table_name IN ('orders', 'customers', 'profiles', 'audit_logs',
                     'inventory_catalog', 'app_settings', 'reminder_log')
GROUP BY table_name, grantee
ORDER BY table_name, grantee;


-- -----------------------------------------------------------------------------
-- Q5. Function + sequence grants (N2).
--     next_invoice_no / next_legacy_no / get_current_user_role should NOT be
--     executable by `anon`. Sequence USAGE should not be granted to `anon`.
-- -----------------------------------------------------------------------------
SELECT routine_name, grantee, privilege_type
FROM information_schema.role_routine_grants
WHERE routine_schema = 'public'
  AND routine_name IN ('next_invoice_no', 'next_legacy_no', 'get_current_user_role')
ORDER BY routine_name, grantee;

SELECT object_name AS sequence_name, grantee, privilege_type
FROM information_schema.usage_privileges
WHERE object_schema = 'public'
  AND object_type = 'SEQUENCE'
ORDER BY object_name, grantee;


-- -----------------------------------------------------------------------------
-- Q6. Is the role helper actually wired into any policy? (N1)
--     Empty result = every policy ignores it.
-- -----------------------------------------------------------------------------
SELECT tablename, policyname, cmd, qual, with_check
FROM pg_policies
WHERE schemaname = 'public'
  AND (COALESCE(qual, '')         ILIKE '%get_current_user_role%'
    OR COALESCE(with_check, '')   ILIKE '%get_current_user_role%');


-- -----------------------------------------------------------------------------
-- Q7. Profiles write path. Confirm clients cannot set role/email freely.
--     Look for INSERT/UPDATE/ALL policies on profiles whose WITH CHECK is true.
-- -----------------------------------------------------------------------------
SELECT policyname, cmd, roles, qual, with_check
FROM pg_policies
WHERE schemaname = 'public'
  AND tablename = 'profiles'
ORDER BY cmd, policyname;


-- -----------------------------------------------------------------------------
-- Q8. Signup trigger shape (C3 / N4).
--     It should be AFTER INSERT only, and must not trust metadata for `role`.
-- -----------------------------------------------------------------------------
SELECT tgname,
       tgenabled,
       pg_get_triggerdef(t.oid) AS definition
FROM pg_trigger t
JOIN pg_class c     ON c.oid = t.tgrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'auth'
  AND c.relname = 'users'
  AND NOT t.tgisinternal;

-- Show the live function body to confirm the role source.
SELECT p.proname, pg_get_functiondef(p.oid) AS definition
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND p.proname IN ('handle_new_user', 'get_current_user_role');


-- -----------------------------------------------------------------------------
-- Q9. Any unexpected SECURITY DEFINER function in public?
--     These run with the owner's privileges; review each one.
-- -----------------------------------------------------------------------------
SELECT p.proname AS function_name,
       pg_get_userbyid(p.proowner) AS owner,
       p.prosecdef AS security_definer
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND p.prosecdef
ORDER BY p.proname;
