-- -----------------------------------------------------------------------------
-- 07_function_acl_and_audit_allowlist.sql
--
-- Purpose: least-privilege exposure for the SECURITY DEFINER helpers/triggers
-- added by migrations 05/06, and an allowlist for client audit logging.
--
-- Authorized roles:
--   * guard_return_payout_updates / handle_new_user: trigger functions. They
--     need EXECUTE for the roles that fire them (authenticated/service_role)
--     but must not be exposed to anon/PUBLIC. They cannot be called directly
--     as functions (RETURNS trigger), so the grant does not create a write path.
--   * insert_order_audit / actor_email / assert_return_admin: internal helpers
--     called by the SECURITY DEFINER RPCs and trigger as postgres. Only
--     service_role needs direct EXECUTE; authenticated must not be able to
--     forge audit rows or call the helpers directly.
--   * log_audit: remains executable by authenticated because the client writes
--     non-privileged business events (ORDER_CREATED / ORDER_UPDATED /
--     LEGACY_INGESTION / LATE_FEE_POLICY_UPDATED). It now allowlists those
--     actions and roles; privileged events must use the server-side RPCs.
--
-- Audit actions:
--   Client allowlist: ORDER_CREATED, ORDER_UPDATED, LEGACY_INGESTION,
--   LATE_FEE_POLICY_UPDATED (Super Admin/Admin only).
--   Privileged actions (approvals, revocations, audits, payouts, closures,
--   status changes) are written by the SECURITY DEFINER RPCs via
--   insert_order_audit() in the same transaction as the business change.
--
-- Idempotent: CREATE OR REPLACE and REVOKE/GRANT are safe to re-run.
-- -----------------------------------------------------------------------------

BEGIN;

CREATE OR REPLACE FUNCTION public.log_audit(
  p_order_no text,
  p_action   text,
  p_details  jsonb DEFAULT '{}'::jsonb
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_role  text;
  v_email text;
  v_allowed boolean;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'log_audit requires an authenticated session'
      USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT p.role, COALESCE(p.email, u.email)
    INTO v_role, v_email
  FROM public.profiles p
  LEFT JOIN auth.users u ON u.id = p.id
  WHERE p.id = auth.uid();

  IF v_role IS NULL THEN
    RAISE EXCEPTION 'No profile found for the current user'
      USING ERRCODE = 'insufficient_privilege';
  END IF;

  -- Client audit logging is limited to non-privileged business events.
  -- Approvals, revocations, audits, payouts, closures and status changes are
  -- written only by the server-side SECURITY DEFINER RPCs (insert_order_audit)
  -- in the same transaction as the business change.
  v_allowed := CASE p_action
    WHEN 'ORDER_CREATED' THEN v_role IN ('super_admin','admin','data_entry','invoicing')
    WHEN 'ORDER_UPDATED' THEN v_role IN ('super_admin','admin','data_entry','invoicing')
    WHEN 'LEGACY_INGESTION' THEN v_role IN ('super_admin','admin','data_entry','invoicing')
    WHEN 'LATE_FEE_POLICY_UPDATED' THEN v_role IN ('super_admin','admin')
    ELSE false
  END;

  IF NOT v_allowed THEN
    RAISE EXCEPTION 'Action % is not permitted for client audit logging; privileged events must use the server-side RPC', p_action
      USING ERRCODE = 'insufficient_privilege';
  END IF;

  INSERT INTO public.audit_logs
    (order_no, action, actor_id, actor_email, actor_role, details)
  VALUES (
    NULLIF(left(COALESCE(p_order_no, ''), 64), ''),
    left(COALESCE(p_action, 'UNKNOWN'), 64),
    auth.uid(),
    v_email,
    v_role,
    COALESCE(p_details, '{}'::jsonb)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.log_audit(text, text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.log_audit(text, text, jsonb) TO authenticated;

-- Trigger functions: keep EXECUTE for the roles that fire them, remove the
-- default PUBLIC/anon exposure. They cannot be called directly as functions.
REVOKE ALL ON FUNCTION public.guard_return_payout_updates() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.guard_return_payout_updates() TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.handle_new_user() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.handle_new_user() TO authenticated, service_role;

-- Internal helpers: only service_role may call them directly. The SECURITY
-- DEFINER RPCs/trigger run as postgres and call them internally, so removing
-- authenticated EXECUTE does not affect the privileged paths. This stops any
-- authenticated user from inserting arbitrary audit rows or calling helpers.
REVOKE ALL ON FUNCTION public.insert_order_audit(text, text, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.insert_order_audit(text, text, jsonb) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.insert_order_audit(text, text, jsonb) TO service_role;

REVOKE ALL ON FUNCTION public.actor_email() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.actor_email() FROM authenticated;
GRANT EXECUTE ON FUNCTION public.actor_email() TO service_role;

REVOKE ALL ON FUNCTION public.assert_return_admin() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.assert_return_admin() FROM authenticated;
GRANT EXECUTE ON FUNCTION public.assert_return_admin() TO service_role;

-- -----------------------------------------------------------------------------
-- Verification: no anon/trigger exposure, no authenticated internal-helper
-- exposure, and log_audit still available to the client for its allowlisted
-- non-privileged events.
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_anon_helpers int;
  v_auth_helpers int;
  v_log_auth boolean;
BEGIN
  SELECT COUNT(*) INTO v_anon_helpers
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.proname IN ('guard_return_payout_updates', 'handle_new_user')
    AND has_function_privilege('anon', p.oid, 'EXECUTE');

  SELECT COUNT(*) INTO v_auth_helpers
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.proname IN ('insert_order_audit', 'actor_email', 'assert_return_admin')
    AND has_function_privilege('authenticated', p.oid, 'EXECUTE');

  SELECT has_function_privilege('authenticated', 'public.log_audit(text,text,jsonb)', 'EXECUTE')
    INTO v_log_auth;

  IF v_anon_helpers > 0 THEN
    RAISE EXCEPTION 'Migration 07 failed: % helper/trigger function(s) still executable by anon', v_anon_helpers;
  END IF;
  IF v_auth_helpers > 0 THEN
    RAISE EXCEPTION 'Migration 07 failed: % internal helper(s) still executable by authenticated', v_auth_helpers;
  END IF;
  IF NOT v_log_auth THEN
    RAISE EXCEPTION 'Migration 07 failed: log_audit is not executable by authenticated';
  END IF;

  RAISE NOTICE 'Migration 07 complete. anon-executable helpers: % (must be 0). authenticated-executable internal helpers: % (must be 0). log_audit authenticated: % (must be true).',
    v_anon_helpers, v_auth_helpers, v_log_auth;
END $$;

COMMIT;