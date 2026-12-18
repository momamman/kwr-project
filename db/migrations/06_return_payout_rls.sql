-- =============================================================================
-- Kitchenware Rentals (KWR) ERP Database Migration: 06
-- Purpose: Enforce the return-review / payout authorization boundary in the
--          database, and centralize privileged transitions in admin-only
--          SECURITY DEFINER RPCs with server-attributed audit rows.
--
-- Closes P0-1 (return approval and payout authorization is client-only) and
-- P0-2 (return-audit editor has no role gate) for every client, including a
-- direct PostgREST write with a data_entry/invoicing/analyst token.
--
-- Design:
--   * BEFORE INSERT OR UPDATE trigger on public.orders:
--       - non-admins cannot write return_review, return_report, payout fields,
--         or edit a RETURNED invoice at all;
--       - admins/super_admins remain able to maintain the gate.
--   * RPCs (SECURITY DEFINER, role-checked, row-locked, expected_updated_at
--     optimistic concurrency, audit row in the same transaction):
--       approve_return_review, revoke_return_review, save_return_audit,
--       record_deposit_payout, update_deposit_payout, close_payout,
--       update_order_status.
--
-- Safe to run more than once. Run AFTER migration 05.
-- Take a backup / export first. Run in the Supabase SQL Editor as postgres.
-- =============================================================================

BEGIN;

-- -----------------------------------------------------------------------------
-- 1. Small helpers
-- -----------------------------------------------------------------------------

-- Treat NULL and the JSONB default '{}' as the same "empty" value. The app
-- sends null for an empty report/bank while older rows may hold '{}'; without
-- this, a normal non-admin edit would look like a gate-column change.
CREATE OR REPLACE FUNCTION public.jsonb_or_empty(v jsonb)
RETURNS jsonb
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT CASE
    WHEN v IS NULL OR v = '{}'::jsonb THEN '{}'::jsonb
    ELSE v
  END;
$$;

REVOKE ALL ON FUNCTION public.jsonb_or_empty(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.jsonb_or_empty(jsonb) TO authenticated, service_role;

-- The caller must be a human administrator (not a signed-in 'user').
CREATE OR REPLACE FUNCTION public.assert_return_admin()
RETURNS TEXT
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_role text := public.get_current_user_role();
BEGIN
  IF v_role NOT IN ('super_admin', 'admin') THEN
    RAISE EXCEPTION 'Only Super Admin can perform this return/payout operation'
      USING ERRCODE = 'insufficient_privilege';
  END IF;
  RETURN v_role;
END;
$$;

REVOKE ALL ON FUNCTION public.assert_return_admin() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.assert_return_admin() TO authenticated, service_role;

-- Actor email for audit rows (profiles first, auth.users fallback).
CREATE OR REPLACE FUNCTION public.actor_email()
RETURNS TEXT
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT COALESCE(
    (SELECT p.email FROM public.profiles p WHERE p.id = auth.uid()),
    (SELECT u.email FROM auth.users u WHERE u.id = auth.uid())
  );
$$;

REVOKE ALL ON FUNCTION public.actor_email() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.actor_email() TO authenticated, service_role;

-- Append a server-attributed audit row. SECURITY DEFINER so it can write the
-- append-only audit_logs table; the actor comes from auth.uid(), never a
-- client-supplied value.
CREATE OR REPLACE FUNCTION public.insert_order_audit(
  p_order_no text,
  p_action text,
  p_details jsonb DEFAULT '{}'::jsonb
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'An authenticated session is required for audit'
      USING ERRCODE = 'insufficient_privilege';
  END IF;

  INSERT INTO public.audit_logs (order_no, action, actor_id, actor_email, actor_role, details)
  VALUES (
    left(COALESCE(p_order_no, ''), 64),
    left(COALESCE(p_action, 'UNKNOWN'), 64),
    auth.uid(),
    public.actor_email(),
    public.get_current_user_role(),
    COALESCE(p_details, '{}'::jsonb)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.insert_order_audit(text, text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.insert_order_audit(text, text, jsonb) TO authenticated, service_role;


-- -----------------------------------------------------------------------------
-- 2. DATABASE TRIGGER: gate-column and returned-invoice immutability
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.guard_return_payout_updates()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_role text := public.get_current_user_role();
BEGIN
  -- SQL editor / service role / migrations have auth.uid() NULL. They still
  -- respect table privileges and RLS when they are not the table owner; the
  -- app's authenticated sessions always carry a subject, so this cannot be
  -- used by a user token to bypass the gate.
  IF auth.uid() IS NULL THEN
    RETURN NEW;
  END IF;

  -- Admins/super_admins maintain the gate and payouts.
  IF v_role IN ('super_admin', 'admin') THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'INSERT' THEN
    IF public.jsonb_or_empty(NEW.return_review) <> '{}'::jsonb THEN
      RAISE EXCEPTION 'Only Super Admin can record a return review'
        USING ERRCODE = 'insufficient_privilege';
    END IF;
    IF public.jsonb_or_empty(NEW.return_report) <> '{}'::jsonb THEN
      RAISE EXCEPTION 'Only Super Admin can record a return audit'
        USING ERRCODE = 'insufficient_privilege';
    END IF;
    IF NEW.deposit_status = 'REFUNDED' OR NEW.payout_closed THEN
      RAISE EXCEPTION 'Only Super Admin can record a deposit payout or closure'
        USING ERRCODE = 'insufficient_privilege';
    END IF;
    IF NEW.refund_amount <> 0 OR NEW.refunded_at IS NOT NULL OR NEW.refunded_by IS NOT NULL
       OR NEW.payout_adjustment IS NOT NULL THEN
      RAISE EXCEPTION 'Only Super Admin can record payout details on a new invoice'
        USING ERRCODE = 'insufficient_privilege';
    END IF;
    RETURN NEW;
  END IF;

  -- UPDATE: gate columns are admin-only.
  IF public.jsonb_or_empty(NEW.return_review) IS DISTINCT FROM public.jsonb_or_empty(OLD.return_review) THEN
    RAISE EXCEPTION 'Only Super Admin can approve or revoke a return review'
      USING ERRCODE = 'insufficient_privilege';
  END IF;

  IF public.jsonb_or_empty(NEW.return_report) IS DISTINCT FROM public.jsonb_or_empty(OLD.return_report) THEN
    RAISE EXCEPTION 'Only Super Admin can record or edit a return audit'
      USING ERRCODE = 'insufficient_privilege';
  END IF;

  IF NEW.deposit_status IS DISTINCT FROM OLD.deposit_status
     OR NEW.refund_amount IS DISTINCT FROM OLD.refund_amount
     OR NEW.refunded_at IS DISTINCT FROM OLD.refunded_at
     OR NEW.refunded_by IS DISTINCT FROM OLD.refunded_by
     OR NEW.payout_closed IS DISTINCT FROM OLD.payout_closed
     OR NEW.payout_closed_at IS DISTINCT FROM OLD.payout_closed_at
     OR NEW.payout_closed_by IS DISTINCT FROM OLD.payout_closed_by
     OR public.jsonb_or_empty(NEW.refund_bank) IS DISTINCT FROM public.jsonb_or_empty(OLD.refund_bank)
     OR public.jsonb_or_empty(NEW.payout_adjustment) IS DISTINCT FROM public.jsonb_or_empty(OLD.payout_adjustment)
     OR public.jsonb_or_empty(NEW.review_revocations) IS DISTINCT FROM public.jsonb_or_empty(OLD.review_revocations)
  THEN
    RAISE EXCEPTION 'Only Super Admin can record or change a deposit payout'
      USING ERRCODE = 'insufficient_privilege';
  END IF;

  -- A RETURNED invoice is immutable for non-admins: no item, financial, date,
  -- customer, status, audit or payout edits. Admins remain able to correct it.
  IF OLD.status = 'RETURNED' THEN
    IF (to_jsonb(NEW) - 'updated_at') IS DISTINCT FROM (to_jsonb(OLD) - 'updated_at') THEN
      RAISE EXCEPTION 'Returned invoices can only be edited by Super Admin'
        USING ERRCODE = 'insufficient_privilege';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_orders_return_payout_guard ON public.orders;
CREATE TRIGGER trg_orders_return_payout_guard
  BEFORE INSERT OR UPDATE ON public.orders
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_return_payout_updates();


-- -----------------------------------------------------------------------------
-- 3. APPROVE A RETURN (admin-only, audited, row-locked)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.approve_return_review(
  p_order_no text,
  p_review jsonb,
  p_expected_updated_at timestamptz DEFAULT NULL
)
RETURNS public.orders
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_role text := public.assert_return_admin();
  o public.orders;
  v_refund numeric;
BEGIN
  IF p_review IS NULL OR jsonb_typeof(p_review) <> 'object' THEN
    RAISE EXCEPTION 'Return review must be a JSON object'
      USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF p_review->>'status' IS DISTINCT FROM 'APPROVED' THEN
    RAISE EXCEPTION 'Return review status must be APPROVED'
      USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF coalesce(p_review->>'auditSignature', '') = '' THEN
    RAISE EXCEPTION 'Return review is missing its audit signature'
      USING ERRCODE = 'invalid_parameter_value';
  END IF;

  v_refund := coalesce((p_review->>'refundDue')::numeric, 0);
  IF v_refund < 0 THEN
    RAISE EXCEPTION 'refundDue cannot be negative'
      USING ERRCODE = 'invalid_parameter_value';
  END IF;

  SELECT * INTO o
    FROM public.orders
   WHERE order_no = p_order_no
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invoice % not found', p_order_no;
  END IF;
  IF p_expected_updated_at IS NOT NULL AND o.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'Invoice changed elsewhere; reload the latest version and retry'
      USING ERRCODE = 'serialization_failure';
  END IF;
  IF o.status <> 'RETURNED' THEN
    RAISE EXCEPTION 'Only RETURNED invoices can be reviewed';
  END IF;
  IF o.deposit_status = 'REFUNDED' THEN
    RAISE EXCEPTION 'This deposit has already been refunded';
  END IF;
  IF o.return_review IS NOT NULL
     AND o.return_review <> '{}'::jsonb
     AND o.return_review->>'status' = 'APPROVED' THEN
    RAISE EXCEPTION 'This return is already approved'
      USING ERRCODE = 'unique_violation';
  END IF;

  o.return_review := p_review;
  o.refund_amount := v_refund;
  o.updated_at := now();

  UPDATE public.orders
     SET return_review = o.return_review,
         refund_amount = o.refund_amount,
         updated_at = o.updated_at
   WHERE order_no = o.order_no
  RETURNING * INTO o;

  PERFORM public.insert_order_audit(o.order_no, 'RETURN_REVIEW_APPROVED', jsonb_build_object(
    'refundDue', o.refund_amount,
    'review', p_review
  ));

  RETURN o;
END;
$$;


-- -----------------------------------------------------------------------------
-- 4. REVOKE A RETURN APPROVAL (admin-only, audited)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.revoke_return_review(
  p_order_no text,
  p_reason text,
  p_expected_updated_at timestamptz DEFAULT NULL
)
RETURNS public.orders
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_role text := public.assert_return_admin();
  o public.orders;
  v_previous jsonb;
BEGIN
  IF coalesce(trim(p_reason), '') = '' THEN
    RAISE EXCEPTION 'A reason is required to revoke a return approval'
      USING ERRCODE = 'check_violation';
  END IF;

  SELECT * INTO o FROM public.orders WHERE order_no = p_order_no FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invoice % not found', p_order_no;
  END IF;
  IF p_expected_updated_at IS NOT NULL AND o.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'Invoice changed elsewhere; reload the latest version and retry'
      USING ERRCODE = 'serialization_failure';
  END IF;
  IF o.status <> 'RETURNED' THEN
    RAISE EXCEPTION 'Only RETURNED invoices can be reviewed';
  END IF;
  IF o.return_review IS NULL
     OR o.return_review = '{}'::jsonb
     OR o.return_review->>'status' IS DISTINCT FROM 'APPROVED' THEN
    RAISE EXCEPTION 'This return is not approved';
  END IF;

  v_previous := o.return_review;
  o.review_revocations := coalesce(o.review_revocations, '[]'::jsonb) || jsonb_build_object(
    'at', now(),
    'by', public.actor_email(),
    'reason', p_reason,
    'previous', v_previous
  );
  o.return_review := null;
  o.refund_amount := 0;
  o.updated_at := now();

  UPDATE public.orders
     SET review_revocations = o.review_revocations,
         return_review = o.return_review,
         refund_amount = o.refund_amount,
         updated_at = o.updated_at
   WHERE order_no = o.order_no
  RETURNING * INTO o;

  PERFORM public.insert_order_audit(o.order_no, 'RETURN_REVIEW_REVOKED', jsonb_build_object(
    'reason', p_reason,
    'revokedReview', v_previous
  ));

  RETURN o;
END;
$$;


-- -----------------------------------------------------------------------------
-- 5. SAVE / UPDATE A RETURN AUDIT (admin-only, validated, audited)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.save_return_audit(
  p_order_no text,
  p_report jsonb,
  p_expected_updated_at timestamptz DEFAULT NULL
)
RETURNS public.orders
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_role text := public.assert_return_admin();
  o public.orders;
  v_item jsonb;
  v_qty numeric;
  v_good numeric;
  v_damaged numeric;
  v_had boolean;
BEGIN
  IF p_report IS NULL OR jsonb_typeof(p_report) <> 'object' THEN
    RAISE EXCEPTION 'Return report must be a JSON object'
      USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF jsonb_typeof(coalesce(p_report->'items', '[]'::jsonb)) <> 'array' THEN
    RAISE EXCEPTION 'Return report items must be an array'
      USING ERRCODE = 'invalid_parameter_value';
  END IF;

  FOR v_item IN
    SELECT value FROM jsonb_array_elements(coalesce(p_report->'items', '[]'::jsonb))
  LOOP
    v_qty := coalesce((v_item->>'qty')::numeric, 0);
    v_good := coalesce((v_item->>'goodQty')::numeric, 0);
    v_damaged := coalesce((v_item->>'damagedQty')::numeric, 0);
    IF v_qty < 0 OR v_good < 0 OR v_damaged < 0 THEN
      RAISE EXCEPTION 'Return audit quantities cannot be negative'
        USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF coalesce((v_item->>'damageCharge')::numeric, 0) < 0
       OR coalesce((v_item->>'lostCharge')::numeric, 0) < 0 THEN
      RAISE EXCEPTION 'Return audit charges cannot be negative'
        USING ERRCODE = 'invalid_parameter_value';
    END IF;
  END LOOP;

  IF coalesce((p_report->>'lateFee')::numeric, 0) < 0
     OR coalesce((p_report->>'cleaningFee')::numeric, 0) < 0
     OR coalesce((p_report->>'otherAmount')::numeric, 0) < 0 THEN
    RAISE EXCEPTION 'Return audit fees cannot be negative'
      USING ERRCODE = 'invalid_parameter_value';
  END IF;

  SELECT * INTO o FROM public.orders WHERE order_no = p_order_no FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invoice % not found', p_order_no;
  END IF;
  IF p_expected_updated_at IS NOT NULL AND o.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'Invoice changed elsewhere; reload the latest version and retry'
      USING ERRCODE = 'serialization_failure';
  END IF;
  IF o.status <> 'RETURNED' THEN
    RAISE EXCEPTION 'The return audit is available only for RETURNED invoices';
  END IF;
  IF o.deposit_status = 'REFUNDED' THEN
    RAISE EXCEPTION 'This return is settled — the audit is locked after payout';
  END IF;

  -- Reconcile every audit line against the invoice's own item quantities.
  FOR v_item IN
    SELECT value FROM jsonb_array_elements(coalesce(p_report->'items', '[]'::jsonb))
  LOOP
    SELECT coalesce((i.value->>'qty')::numeric, 0)
      INTO v_qty
      FROM jsonb_array_elements(o.items) i
     WHERE i.value->>'desc' = v_item->>'desc'
     LIMIT 1;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Return audit line "%" does not match any invoice item',
        coalesce(v_item->>'desc', '')
        USING ERRCODE = 'check_violation';
    END IF;
    v_good := coalesce((v_item->>'goodQty')::numeric, 0);
    v_damaged := coalesce((v_item->>'damagedQty')::numeric, 0);
    IF v_good + v_damaged > v_qty THEN
      RAISE EXCEPTION 'Good + damaged cannot exceed quantity for %',
        coalesce(v_item->>'desc', 'item')
        USING ERRCODE = 'check_violation';
    END IF;
  END LOOP;

  v_had := o.return_review IS NOT NULL
           AND o.return_review <> '{}'::jsonb
           AND o.return_review->>'status' = 'APPROVED';

  IF v_had THEN
    o.review_revocations := coalesce(o.review_revocations, '[]'::jsonb) || jsonb_build_object(
      'at', now(),
      'by', public.actor_email(),
      'reason', 'Return audit revised; prior approval reset',
      'previous', o.return_review
    );
    o.return_review := null;
    o.refund_amount := 0;
  END IF;

  o.return_report := p_report;
  IF o.returned_at IS NULL THEN
    o.returned_at := now();
  END IF;
  o.updated_at := now();

  UPDATE public.orders
     SET review_revocations = o.review_revocations,
         return_review = o.return_review,
         refund_amount = o.refund_amount,
         return_report = o.return_report,
         returned_at = o.returned_at,
         updated_at = o.updated_at
   WHERE order_no = o.order_no
  RETURNING * INTO o;

  PERFORM public.insert_order_audit(o.order_no, 'RETURN_AUDIT_SAVED', jsonb_build_object(
    'hadApprovalReset', v_had,
    'items', jsonb_array_length(coalesce(p_report->'items', '[]'::jsonb))
  ));

  RETURN o;
END;
$$;


-- -----------------------------------------------------------------------------
-- 6. RECORD A DEPOSIT PAYOUT (admin-only, audited, capped unless adjusted)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.record_deposit_payout(
  p_order_no text,
  p_amount numeric,
  p_bank jsonb DEFAULT NULL,
  p_expected_updated_at timestamptz DEFAULT NULL,
  p_adjustment jsonb DEFAULT NULL
)
RETURNS public.orders
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_role text := public.assert_return_admin();
  o public.orders;
BEGIN
  IF p_amount IS NULL OR p_amount < 0 THEN
    RAISE EXCEPTION 'Refund amount must be zero or greater'
      USING ERRCODE = 'invalid_parameter_value';
  END IF;

  SELECT * INTO o FROM public.orders WHERE order_no = p_order_no FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invoice % not found', p_order_no;
  END IF;
  IF p_expected_updated_at IS NOT NULL AND o.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'Invoice changed elsewhere; reload the latest version and retry'
      USING ERRCODE = 'serialization_failure';
  END IF;
  IF o.status <> 'RETURNED' THEN
    RAISE EXCEPTION 'Only RETURNED invoices can be paid out';
  END IF;
  IF o.return_review IS NULL
     OR o.return_review = '{}'::jsonb
     OR o.return_review->>'status' IS DISTINCT FROM 'APPROVED' THEN
    RAISE EXCEPTION 'Approve the return report before recording a payout';
  END IF;
  IF o.deposit_status = 'REFUNDED' THEN
    RAISE EXCEPTION 'This deposit has already been refunded';
  END IF;
  IF p_amount > o.caution_dep
     AND (p_adjustment IS NULL
          OR p_adjustment->>'reason' IS NULL
          OR trim(p_adjustment->>'reason') = '') THEN
    RAISE EXCEPTION 'Refund exceeds the caution deposit; provide an adjustment reason'
      USING ERRCODE = 'check_violation';
  END IF;

  o.deposit_status := 'REFUNDED';
  o.refund_amount := p_amount;
  o.refund_bank := coalesce(p_bank, '{}'::jsonb);
  o.refunded_at := now();
  o.refunded_by := public.actor_email();
  o.payout_adjustment := p_adjustment;
  o.updated_at := now();

  UPDATE public.orders
     SET deposit_status = o.deposit_status,
         refund_amount = o.refund_amount,
         refund_bank = o.refund_bank,
         refunded_at = o.refunded_at,
         refunded_by = o.refunded_by,
         payout_adjustment = o.payout_adjustment,
         updated_at = o.updated_at
   WHERE order_no = o.order_no
  RETURNING * INTO o;

  PERFORM public.insert_order_audit(o.order_no, 'PAYOUT_RECORDED', jsonb_build_object(
    'amount', p_amount,
    'bank', p_bank,
    'adjustment', p_adjustment
  ));

  RETURN o;
END;
$$;


-- -----------------------------------------------------------------------------
-- 7. CORRECT A PAYOUT AFTER IT WAS RECORDED (admin-only, audited)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.update_deposit_payout(
  p_order_no text,
  p_amount numeric,
  p_bank jsonb DEFAULT NULL,
  p_expected_updated_at timestamptz DEFAULT NULL,
  p_adjustment jsonb DEFAULT NULL
)
RETURNS public.orders
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_role text := public.assert_return_admin();
  o public.orders;
BEGIN
  IF p_amount IS NULL OR p_amount < 0 THEN
    RAISE EXCEPTION 'Refund amount must be zero or greater'
      USING ERRCODE = 'invalid_parameter_value';
  END IF;

  SELECT * INTO o FROM public.orders WHERE order_no = p_order_no FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invoice % not found', p_order_no;
  END IF;
  IF p_expected_updated_at IS NOT NULL AND o.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'Invoice changed elsewhere; reload the latest version and retry'
      USING ERRCODE = 'serialization_failure';
  END IF;
  IF o.status <> 'RETURNED' THEN
    RAISE EXCEPTION 'Only RETURNED invoices can have payout details edited'
      USING ERRCODE = 'check_violation';
  END IF;
  IF o.deposit_status NOT IN ('HELD', 'REFUNDED') THEN
    RAISE EXCEPTION 'Only a payout that is planned or completed can have its details edited'
      USING ERRCODE = 'check_violation';
  END IF;

  o.refund_amount := p_amount;
  o.refund_bank := coalesce(p_bank, o.refund_bank);
  o.payout_adjustment := p_adjustment;
  o.updated_at := now();

  UPDATE public.orders
     SET refund_amount = o.refund_amount,
         refund_bank = o.refund_bank,
         payout_adjustment = o.payout_adjustment,
         updated_at = o.updated_at
   WHERE order_no = o.order_no
  RETURNING * INTO o;

  PERFORM public.insert_order_audit(o.order_no, 'PAYOUT_DETAILS_UPDATED', jsonb_build_object(
    'amount', p_amount,
    'bank', p_bank,
    'adjustment', p_adjustment
  ));

  RETURN o;
END;
$$;


-- -----------------------------------------------------------------------------
-- 8. CLOSE A COMPLETED PAYOUT (admin-only, audited)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.close_payout(
  p_order_no text,
  p_expected_updated_at timestamptz DEFAULT NULL,
  p_balance_due numeric DEFAULT 0
)
RETURNS public.orders
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_role text := public.assert_return_admin();
  o public.orders;
BEGIN
  SELECT * INTO o FROM public.orders WHERE order_no = p_order_no FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invoice % not found', p_order_no;
  END IF;
  IF p_expected_updated_at IS NOT NULL AND o.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'Invoice changed elsewhere; reload the latest version and retry'
      USING ERRCODE = 'serialization_failure';
  END IF;
  IF o.deposit_status <> 'REFUNDED' THEN
    RAISE EXCEPTION 'Only a completed payout can be closed';
  END IF;

  o.payout_closed := true;
  o.payout_closed_at := now();
  o.payout_closed_by := public.actor_email();
  o.updated_at := now();

  UPDATE public.orders
     SET payout_closed = o.payout_closed,
         payout_closed_at = o.payout_closed_at,
         payout_closed_by = o.payout_closed_by,
         updated_at = o.updated_at
   WHERE order_no = o.order_no
  RETURNING * INTO o;

  PERFORM public.insert_order_audit(o.order_no, 'PAYOUT_CLOSED', jsonb_build_object(
    'balanceDue', coalesce(p_balance_due, 0)
  ));

  RETURN o;
END;
$$;


-- -----------------------------------------------------------------------------
-- 9. ORDER STATUS CHANGE (staff may move into RETURNED; admins may leave it)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.update_order_status(
  p_order_no text,
  p_status text,
  p_expected_updated_at timestamptz DEFAULT NULL
)
RETURNS public.orders
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_role text := public.get_current_user_role();
  o public.orders;
  v_old_status text;
BEGIN
  IF v_role IS NULL OR v_role NOT IN ('super_admin', 'admin', 'data_entry', 'invoicing') THEN
    RAISE EXCEPTION 'Your role cannot change order status'
      USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF p_status NOT IN ('CONFIRMED', 'OUT_ON_HIRE', 'RETURNED', 'PENDING') THEN
    RAISE EXCEPTION 'Invalid status: %', p_status
      USING ERRCODE = 'invalid_parameter_value';
  END IF;

  SELECT * INTO o FROM public.orders WHERE order_no = p_order_no FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invoice % not found', p_order_no;
  END IF;
  IF p_expected_updated_at IS NOT NULL AND o.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION 'Invoice changed elsewhere; reload the latest version and retry'
      USING ERRCODE = 'serialization_failure';
  END IF;

  v_old_status := o.status;

  IF v_old_status = 'RETURNED' AND p_status <> 'RETURNED'
     AND v_role NOT IN ('super_admin', 'admin') THEN
    RAISE EXCEPTION 'Only Super Admin can move a returned invoice out of RETURNED'
      USING ERRCODE = 'insufficient_privilege';
  END IF;

  IF p_status = 'RETURNED' AND v_old_status <> 'RETURNED' THEN
    o.returned_at := coalesce(o.returned_at, now());
  END IF;

  IF p_status <> 'RETURNED' AND v_old_status = 'RETURNED' THEN
    -- Money already paid stays recorded; the review gate must be rebuilt.
    o.return_review := null;
    IF o.deposit_status <> 'REFUNDED' THEN
      o.refund_amount := 0;
    END IF;
  END IF;

  o.status := p_status;
  o.updated_at := now();

  UPDATE public.orders
     SET status = o.status,
         returned_at = o.returned_at,
         return_review = o.return_review,
         refund_amount = o.refund_amount,
         updated_at = o.updated_at
   WHERE order_no = o.order_no
  RETURNING * INTO o;

  PERFORM public.insert_order_audit(o.order_no, 'STATUS_CHANGE', jsonb_build_object(
    'oldStatus', v_old_status,
    'newStatus', p_status
  ));

  RETURN o;
END;
$$;


-- -----------------------------------------------------------------------------
-- 10. LOCK DOWN DIRECT EXECUTION OF THE HELPERS / PUBLISH THE RPCs
-- -----------------------------------------------------------------------------
REVOKE ALL ON FUNCTION public.approve_return_review(text, jsonb, timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.approve_return_review(text, jsonb, timestamptz) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.revoke_return_review(text, text, timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.revoke_return_review(text, text, timestamptz) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.save_return_audit(text, jsonb, timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.save_return_audit(text, jsonb, timestamptz) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.record_deposit_payout(text, numeric, jsonb, timestamptz, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.record_deposit_payout(text, numeric, jsonb, timestamptz, jsonb) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.update_deposit_payout(text, numeric, jsonb, timestamptz, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.update_deposit_payout(text, numeric, jsonb, timestamptz, jsonb) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.close_payout(text, timestamptz, numeric) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.close_payout(text, timestamptz, numeric) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.update_order_status(text, text, timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.update_order_status(text, text, timestamptz) TO authenticated, service_role;


-- -----------------------------------------------------------------------------
-- 11. VERIFICATION NOTICE
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_trigger boolean;
  v_rpcs integer;
BEGIN
  SELECT EXISTS (
    SELECT 1 FROM pg_trigger
    WHERE tgrelid = 'public.orders'::regclass
      AND tgname = 'trg_orders_return_payout_guard'
      AND NOT tgisinternal
  ) INTO v_trigger;

  SELECT COUNT(*) INTO v_rpcs
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.proname IN (
      'approve_return_review', 'revoke_return_review', 'save_return_audit',
      'record_deposit_payout', 'update_deposit_payout', 'close_payout',
      'update_order_status'
    );

  RAISE NOTICE 'Migration 06 complete. Guard trigger: % (must be true). Admin return/payout RPCs: % (must be 7).',
    v_trigger, v_rpcs;
END $$;

COMMIT;