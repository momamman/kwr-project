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
-- ACL note: every REVOKE below names anon explicitly, not just PUBLIC. Default
-- privileges can grant EXECUTE to anon directly, and REVOKE ... FROM PUBLIC
-- does not remove that direct grant; the initial 07 failed its verification
-- that way (2 trigger functions still executable by anon). The verification
-- asserts 0 of the 14 audited functions are executable by anon.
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

-- log_audit: authenticated only for its allowlisted non-privileged events.
REVOKE ALL ON FUNCTION public.log_audit(text, text, jsonb) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.log_audit(text, text, jsonb) TO authenticated;

-- Trigger functions: keep EXECUTE for the roles that fire them, and revoke
-- both PUBLIC and any direct anon grant. Default privileges can grant EXECUTE
-- to anon directly; REVOKE ... FROM PUBLIC does not remove that. They are
-- RETURNS trigger and cannot be called directly as functions.
REVOKE ALL ON FUNCTION public.guard_return_payout_updates() FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.guard_return_payout_updates() TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.handle_new_user() FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.handle_new_user() TO authenticated, service_role;

-- Internal helpers: only service_role may call them directly. The SECURITY
-- DEFINER RPCs/trigger run as postgres and call them internally, so removing
-- anon/authenticated EXECUTE does not affect the privileged paths. This stops
-- any authenticated/anon user from inserting arbitrary audit rows or calling
-- helpers directly.
REVOKE ALL ON FUNCTION public.insert_order_audit(text, text, jsonb) FROM anon, authenticated, PUBLIC;
GRANT EXECUTE ON FUNCTION public.insert_order_audit(text, text, jsonb) TO service_role;

REVOKE ALL ON FUNCTION public.actor_email() FROM anon, authenticated, PUBLIC;
GRANT EXECUTE ON FUNCTION public.actor_email() TO service_role;

REVOKE ALL ON FUNCTION public.assert_return_admin() FROM anon, authenticated, PUBLIC;
GRANT EXECUTE ON FUNCTION public.assert_return_admin() TO service_role;

-- get_current_user_role: RLS policies call it as the authenticated user; it
-- must not be exposed to anon. service_role does not need direct execute.
REVOKE ALL ON FUNCTION public.get_current_user_role() FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_current_user_role() TO authenticated;

-- The seven return/payout RPCs: authenticated + service_role only. Explicitly
-- revoke anon/PUBLIC so direct default-privilege grants cannot reopen the
-- client-facing surface.
REVOKE ALL ON FUNCTION public.approve_return_review(text, jsonb, timestamptz) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.approve_return_review(text, jsonb, timestamptz) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.revoke_return_review(text, text, timestamptz) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.revoke_return_review(text, text, timestamptz) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.save_return_audit(text, jsonb, timestamptz) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.save_return_audit(text, jsonb, timestamptz) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.record_deposit_payout(text, numeric, jsonb, timestamptz, jsonb) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.record_deposit_payout(text, numeric, jsonb, timestamptz, jsonb) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.update_deposit_payout(text, numeric, jsonb, timestamptz, jsonb) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.update_deposit_payout(text, numeric, jsonb, timestamptz, jsonb) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.close_payout(text, timestamptz, numeric) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.close_payout(text, timestamptz, numeric) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.update_order_status(text, text, timestamptz) FROM anon, PUBLIC;
GRANT EXECUTE ON FUNCTION public.update_order_status(text, text, timestamptz) TO authenticated, service_role;

-- -----------------------------------------------------------------------------
-- Verification: none of the 14 audited functions is executable by anon, the
-- internal helpers are service_role-only, the RPCs/triggers retain their
-- intended roles, and log_audit remains available to the client for its
-- allowlisted non-privileged events.
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_anon_functions int;
  v_auth_helpers int;
  v_svc_helpers int;
  v_log_auth boolean;
  v_rpc_auth int;
  v_rpc_svc int;
  v_trigger_auth int;
  v_trigger_svc int;
  v_role_auth boolean;
BEGIN
  SELECT COUNT(*) INTO v_anon_functions
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.proname IN (
      'actor_email','approve_return_review','assert_return_admin','close_payout',
      'get_current_user_role','guard_return_payout_updates','handle_new_user',
      'insert_order_audit','log_audit','record_deposit_payout','revoke_return_review',
      'save_return_audit','update_deposit_payout','update_order_status'
    )
    AND has_function_privilege('anon', p.oid, 'EXECUTE');

  SELECT COUNT(*) INTO v_auth_helpers
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.proname IN ('insert_order_audit', 'actor_email', 'assert_return_admin')
    AND has_function_privilege('authenticated', p.oid, 'EXECUTE');

  SELECT COUNT(*) INTO v_svc_helpers
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.proname IN ('insert_order_audit', 'actor_email', 'assert_return_admin')
    AND has_function_privilege('service_role', p.oid, 'EXECUTE');

  SELECT has_function_privilege('authenticated', 'public.log_audit(text,text,jsonb)', 'EXECUTE')
    INTO v_log_auth;

  SELECT COUNT(*) INTO v_rpc_auth
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.proname IN (
      'approve_return_review','revoke_return_review','save_return_audit',
      'record_deposit_payout','update_deposit_payout','close_payout','update_order_status'
    )
    AND has_function_privilege('authenticated', p.oid, 'EXECUTE');

  SELECT COUNT(*) INTO v_rpc_svc
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.proname IN (
      'approve_return_review','revoke_return_review','save_return_audit',
      'record_deposit_payout','update_deposit_payout','close_payout','update_order_status'
    )
    AND has_function_privilege('service_role', p.oid, 'EXECUTE');

  SELECT COUNT(*) INTO v_trigger_auth
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.proname IN ('guard_return_payout_updates', 'handle_new_user')
    AND has_function_privilege('authenticated', p.oid, 'EXECUTE');

  SELECT COUNT(*) INTO v_trigger_svc
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.proname IN ('guard_return_payout_updates', 'handle_new_user')
    AND has_function_privilege('service_role', p.oid, 'EXECUTE');

  SELECT has_function_privilege('authenticated', 'public.get_current_user_role()', 'EXECUTE')
    INTO v_role_auth;

  IF v_anon_functions > 0 THEN
    RAISE EXCEPTION 'Migration 07 failed: % of 14 audited function(s) still executable by anon', v_anon_functions;
  END IF;
  IF v_auth_helpers > 0 THEN
    RAISE EXCEPTION 'Migration 07 failed: % internal helper(s) still executable by authenticated', v_auth_helpers;
  END IF;
  IF v_svc_helpers <> 3 THEN
    RAISE EXCEPTION 'Migration 07 failed: internal helper service_role grants = % (must be 3)', v_svc_helpers;
  END IF;
  IF NOT v_log_auth THEN
    RAISE EXCEPTION 'Migration 07 failed: log_audit is not executable by authenticated';
  END IF;
  IF v_rpc_auth <> 7 OR v_rpc_svc <> 7 THEN
    RAISE EXCEPTION 'Migration 07 failed: RPC grants authenticated/service_role = %/% (must be 7/7)', v_rpc_auth, v_rpc_svc;
  END IF;
  IF v_trigger_auth <> 2 OR v_trigger_svc <> 2 THEN
    RAISE EXCEPTION 'Migration 07 failed: trigger grants authenticated/service_role = %/% (must be 2/2)', v_trigger_auth, v_trigger_svc;
  END IF;
  IF NOT v_role_auth THEN
    RAISE EXCEPTION 'Migration 07 failed: get_current_user_role is not executable by authenticated';
  END IF;

  RAISE NOTICE 'Migration 07 complete. anon-executable functions (of 14): % (must be 0). authenticated-executable internal helpers: % (must be 0). internal helpers service_role: %/3. log_audit authenticated: % (must be true). RPCs authenticated/service_role: %/7, %/7. Trigger functions authenticated/service_role: %/2, %/2. get_current_user_role authenticated: % (must be true).',
    v_anon_functions, v_auth_helpers, v_svc_helpers, v_log_auth,
    v_rpc_auth, v_rpc_svc, v_trigger_auth, v_trigger_svc, v_role_auth;
END $$;

COMMIT;