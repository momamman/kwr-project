-- =============================================================================
-- Kitchenware Rentals (KWR) ERP Database Migration: 05
-- Purpose: Replace the open ("USING (true)") Row-Level Security policies with
--          least-privilege, role-based access. Closes C1, C3, H3 and N1/N2.
--
-- Scope:
--   1. Drop every existing policy on the 7 protected tables (including the
--      drifted policies found in production that are not in the migrations).
--   2. Revoke all anon access; give authenticated only the grants the UI needs.
--   3. Role-based policies using get_current_user_role() (SECURITY DEFINER).
--   4. Lock profiles.role so a client can never self-promote.
--   5. Make audit_logs append-only via a SECURITY DEFINER RPC (log_audit) that
--      derives the actor from auth.uid() — client-supplied actor fields are gone.
--   6. Harden handle_new_user: ignore metadata.role, fire on INSERT only.
--   7. Backfill profiles.email from auth.users.
--   8. Revoke anon EXECUTE/USAGE on the invoice-number functions and sequences.
--
-- Roles in this app: super_admin, admin (treated as super_admin in the UI),
-- data_entry, invoicing, analyst, user (no access).
--
-- Safe to run more than once. Run this AFTER migrations 02, 03 and 04.
-- APPLY WITH THE NEW FRONTEND (js/state.js calls the log_audit RPC).
-- Take a backup / export first. Run in the Supabase SQL Editor as postgres.
-- =============================================================================

BEGIN;

-- -----------------------------------------------------------------------------
-- 1. ROLE HELPER (harden + least-privilege execute)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_current_user_role()
RETURNS TEXT
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT role FROM public.profiles WHERE id = auth.uid();
$$;

REVOKE ALL ON FUNCTION public.get_current_user_role() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_current_user_role() TO authenticated;


-- -----------------------------------------------------------------------------
-- 2. DROP EVERY EXISTING POLICY ON THE PROTECTED TABLES (idempotent, catches
--    policies added outside the migrations, e.g. "Users can view orders")
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  pol record;
BEGIN
  FOR pol IN
    SELECT tablename, policyname
    FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename IN (
        'orders', 'customers', 'profiles', 'audit_logs',
        'inventory_catalog', 'app_settings', 'reminder_log'
      )
  LOOP
    EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', pol.policyname, pol.tablename);
  END LOOP;
END $$;


-- -----------------------------------------------------------------------------
-- 3. ENSURE RLS IS ENABLED ON ALL PROTECTED TABLES
-- -----------------------------------------------------------------------------
ALTER TABLE public.orders            ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.customers         ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.profiles          ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.audit_logs        ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.inventory_catalog ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.app_settings      ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.reminder_log      ENABLE ROW LEVEL SECURITY;


-- -----------------------------------------------------------------------------
-- 4. TABLE / SEQUENCE / FUNCTION GRANTS
--    anon gets nothing. authenticated gets only what the app calls directly.
-- -----------------------------------------------------------------------------
REVOKE ALL ON TABLE
  public.orders,
  public.customers,
  public.profiles,
  public.audit_logs,
  public.inventory_catalog,
  public.app_settings,
  public.reminder_log
FROM anon;

REVOKE ALL ON TABLE
  public.orders,
  public.customers,
  public.profiles,
  public.audit_logs,
  public.inventory_catalog,
  public.app_settings,
  public.reminder_log
FROM authenticated;

-- Authenticated staff: fine-grained grants; RLS then filters by role.
GRANT SELECT, INSERT, UPDATE, DELETE ON public.orders            TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.customers         TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.inventory_catalog TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.app_settings      TO authenticated;

-- reminder_log is append-only from the UI (no update/delete needed).
GRANT SELECT, INSERT ON public.reminder_log TO authenticated;

-- audit_logs is read-only to clients; inserts go through log_audit() only.
GRANT SELECT ON public.audit_logs TO authenticated;

-- profiles: read, and self-service update of non-sensitive columns only.
-- role / id are NOT grantable to authenticated, so a client cannot self-promote.
GRANT SELECT ON public.profiles TO authenticated;
GRANT UPDATE (full_name, email, updated_at) ON public.profiles TO authenticated;

-- Invoice-number functions/sequences must not be callable anonymously (N2).
REVOKE ALL ON FUNCTION public.next_invoice_no() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.next_legacy_no()  FROM PUBLIC, anon;
REVOKE ALL ON SEQUENCE public.orders_invoice_seq FROM anon;
REVOKE ALL ON SEQUENCE public.orders_legacy_seq  FROM anon;


-- -----------------------------------------------------------------------------
-- 5. ROLE-BASED POLICIES
-- -----------------------------------------------------------------------------

-- ── ORDERS ──────────────────────────────────────────────────────────────────
-- Read: every staff role (analyst needs it for dashboards).
CREATE POLICY orders_select_staff
  ON public.orders FOR SELECT TO authenticated
  USING (public.get_current_user_role() IN
         ('super_admin', 'admin', 'data_entry', 'invoicing', 'analyst'));

-- Write: super_admin, admin, data_entry (legacy ingestion), invoicing.
CREATE POLICY orders_insert_staff
  ON public.orders FOR INSERT TO authenticated
  WITH CHECK (public.get_current_user_role() IN
              ('super_admin', 'admin', 'data_entry', 'invoicing'));

CREATE POLICY orders_update_staff
  ON public.orders FOR UPDATE TO authenticated
  USING (public.get_current_user_role() IN
         ('super_admin', 'admin', 'data_entry', 'invoicing'))
  WITH CHECK (public.get_current_user_role() IN
              ('super_admin', 'admin', 'data_entry', 'invoicing'));

-- Delete: admins only.
CREATE POLICY orders_delete_admin
  ON public.orders FOR DELETE TO authenticated
  USING (public.get_current_user_role() IN ('super_admin', 'admin'));


-- ── CUSTOMERS ───────────────────────────────────────────────────────────────
CREATE POLICY customers_select_staff
  ON public.customers FOR SELECT TO authenticated
  USING (public.get_current_user_role() IN
         ('super_admin', 'admin', 'data_entry', 'invoicing', 'analyst'));

CREATE POLICY customers_insert_staff
  ON public.customers FOR INSERT TO authenticated
  WITH CHECK (public.get_current_user_role() IN
              ('super_admin', 'admin', 'data_entry', 'invoicing'));

CREATE POLICY customers_update_staff
  ON public.customers FOR UPDATE TO authenticated
  USING (public.get_current_user_role() IN
         ('super_admin', 'admin', 'data_entry', 'invoicing'))
  WITH CHECK (public.get_current_user_role() IN
              ('super_admin', 'admin', 'data_entry', 'invoicing'));

CREATE POLICY customers_delete_admin
  ON public.customers FOR DELETE TO authenticated
  USING (public.get_current_user_role() IN ('super_admin', 'admin'));


-- ── PROFILES ────────────────────────────────────────────────────────────────
-- A user can read their own profile; admins can read all (user management).
CREATE POLICY profiles_select_self_or_admin
  ON public.profiles FOR SELECT TO authenticated
  USING (id = auth.uid()
         OR public.get_current_user_role() IN ('super_admin', 'admin'));

-- A user can update only their own row (column grants above limit which
-- columns; the trigger below blocks role/id changes as a second layer).
CREATE POLICY profiles_update_self
  ON public.profiles FOR UPDATE TO authenticated
  USING (id = auth.uid())
  WITH CHECK (id = auth.uid());

-- No INSERT / DELETE policies: profiles are created by the signup trigger and
-- removed by the auth.users cascade. Clients cannot create or delete profiles.


-- ── AUDIT LOGS ──────────────────────────────────────────────────────────────
-- Read: admins and analysts. No INSERT/UPDATE/DELETE policies: inserts happen
-- only through public.log_audit() (SECURITY DEFINER), rows are immutable.
CREATE POLICY audit_logs_select_admin_analyst
  ON public.audit_logs FOR SELECT TO authenticated
  USING (public.get_current_user_role() IN ('super_admin', 'admin', 'analyst'));


-- ── INVENTORY CATALOG ───────────────────────────────────────────────────────
CREATE POLICY inventory_select_staff
  ON public.inventory_catalog FOR SELECT TO authenticated
  USING (public.get_current_user_role() IN
         ('super_admin', 'admin', 'data_entry', 'invoicing', 'analyst'));

CREATE POLICY inventory_write_admin
  ON public.inventory_catalog FOR ALL TO authenticated
  USING (public.get_current_user_role() IN ('super_admin', 'admin'))
  WITH CHECK (public.get_current_user_role() IN ('super_admin', 'admin'));


-- ── APP SETTINGS (late-fee policy + reminder schedule) ──────────────────────
CREATE POLICY app_settings_select_staff
  ON public.app_settings FOR SELECT TO authenticated
  USING (public.get_current_user_role() IN
         ('super_admin', 'admin', 'data_entry', 'invoicing', 'analyst'));

CREATE POLICY app_settings_write_admin
  ON public.app_settings FOR ALL TO authenticated
  USING (public.get_current_user_role() IN ('super_admin', 'admin'))
  WITH CHECK (public.get_current_user_role() IN ('super_admin', 'admin'));


-- ── REMINDER LOG ────────────────────────────────────────────────────────────
CREATE POLICY reminder_log_select_staff
  ON public.reminder_log FOR SELECT TO authenticated
  USING (public.get_current_user_role() IN
         ('super_admin', 'admin', 'data_entry', 'invoicing', 'analyst'));

CREATE POLICY reminder_log_insert_staff
  ON public.reminder_log FOR INSERT TO authenticated
  WITH CHECK (public.get_current_user_role() IN
              ('super_admin', 'admin', 'data_entry', 'invoicing'));


-- -----------------------------------------------------------------------------
-- 6. PROFILE SELF-PROMOTION GUARD (second layer behind column grants)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.protect_profile_fields()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NEW.id IS DISTINCT FROM OLD.id THEN
    RAISE EXCEPTION 'profiles.id is immutable' USING ERRCODE = 'insufficient_privilege';
  END IF;
  -- auth.uid() is NULL for the SQL editor / service role, and non-NULL for any
  -- client session (including an authenticated user). Clients can never change
  -- the role.
  IF NEW.role IS DISTINCT FROM OLD.role AND auth.uid() IS NOT NULL THEN
    RAISE EXCEPTION 'profiles.role cannot be changed from a client session'
      USING ERRCODE = 'insufficient_privilege';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_profiles_protect ON public.profiles;
CREATE TRIGGER trg_profiles_protect
  BEFORE UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.protect_profile_fields();


-- -----------------------------------------------------------------------------
-- 7. SERVER-ATTRIBUTED AUDIT INSERT
--    The browser no longer inserts into audit_logs. It calls this RPC; the
--    actor id/email/role are derived from auth.uid() + profiles, so they
--    cannot be spoofed.
-- -----------------------------------------------------------------------------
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


-- -----------------------------------------------------------------------------
-- 8. SIGNUP TRIGGER: NEVER TRUST CLIENT METADATA FOR ROLE; INSERT ONLY
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  INSERT INTO public.profiles (id, email, full_name, role)
  VALUES (
    NEW.id,
    NEW.email,
    COALESCE(NEW.raw_user_meta_data ->> 'full_name', split_part(NEW.email, '@', 1)),
    'user'  -- role is NEVER taken from signup metadata
  )
  ON CONFLICT (id) DO UPDATE
    SET email     = EXCLUDED.email,
        full_name = COALESCE(EXCLUDED.full_name, public.profiles.full_name),
        updated_at = now();
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
CREATE TRIGGER on_auth_user_created
  AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.handle_new_user();


-- -----------------------------------------------------------------------------
-- 9. BACKFILL profiles.email (currently NULL for existing rows)
-- -----------------------------------------------------------------------------
UPDATE public.profiles p
   SET email = u.email
  FROM auth.users u
 WHERE u.id = p.id
   AND (p.email IS NULL OR p.email = '');


-- -----------------------------------------------------------------------------
-- 10. VERIFICATION SUMMARY (informational notices)
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  open_policies integer;
  missing_rls   integer;
BEGIN
  SELECT COUNT(*) INTO open_policies
  FROM pg_policies
  WHERE schemaname = 'public'
    AND tablename IN ('orders', 'customers', 'profiles', 'audit_logs',
                      'inventory_catalog', 'app_settings', 'reminder_log')
    AND roles && ARRAY['public', 'anon']::name[]
    AND (COALESCE(qual, '') ILIKE '%true%' OR COALESCE(with_check, '') ILIKE '%true%');

  SELECT COUNT(*) INTO missing_rls
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public'
    AND c.relkind = 'r'
    AND c.relname IN ('orders', 'customers', 'profiles', 'audit_logs',
                      'inventory_catalog', 'app_settings', 'reminder_log')
    AND c.relrowsecurity = false;

  RAISE NOTICE 'Migration 05 complete. Public/true policies remaining: % (must be 0). Tables without RLS: % (must be 0).', open_policies, missing_rls;
END $$;

COMMIT;
