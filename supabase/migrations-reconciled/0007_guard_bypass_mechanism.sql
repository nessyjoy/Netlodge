-- ============================================================================
-- Netlodge Migration 0007
-- Guard-bypass mechanism for protected-field triggers
-- ============================================================================
-- Purpose:
--   In Phase 2, guard_profile_update() blocks ANY change to account_status,
--   deactivated_at, etc. — including changes made by the deactivate_own_account()
--   SECURITY DEFINER function. Triggers fire even inside SECURITY DEFINER
--   functions, so the function would raise. This migration introduces a
--   transaction-local bypass flag that trusted SECURITY DEFINER functions set
--   before updating a protected field, and recreates the guard to honor it.
--
--   The same mechanism is reused by the property-status guard (migration 0008)
--   so submit_property_for_review() / archive_property() can transition status
--   while direct client UPDATEs of status are blocked.
--
--   The bypass flag is transaction-local (set_config(..., true)), set ONLY
--   inside SECURITY DEFINER functions that run as the postgres owner. A client
--   cannot set it (they have no way to call set_config with is_local=true
--   inside a function they don't control; and even if they could, the flag is
--   only meaningful within the function's transaction).
--
-- Dependencies:
--   * 0002_profiles_auth.sql (guard_profile_update, deactivate_own_account)
--
-- Rollback guidance:
--   The original guard_profile_update and deactivate_own_account from 0002 are
--   superseded. To revert, recreate the 0002 versions (but then
--   deactivate_own_account would raise again — this fix is necessary).
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Recreate guard_profile_update() honoring the bypass flag
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.guard_profile_update()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public
AS $$
DECLARE
  v_bypass boolean := COALESCE(current_setting('netlodge.bypass_guard', true)::boolean, false);
BEGIN
  IF v_bypass THEN
    -- Trusted function path; still reset phone_verified_at when phone changes.
    IF NEW.phone IS DISTINCT FROM OLD.phone THEN
      NEW.phone_verified_at := NULL;
    END IF;
    RETURN NEW;
  END IF;

  -- Client path: enforce protected-field rules.
  IF NEW.phone IS DISTINCT FROM OLD.phone THEN
    NEW.phone_verified_at := NULL;
  END IF;
  IF NEW.id IS DISTINCT FROM OLD.id THEN
    RAISE EXCEPTION 'profiles.id cannot be changed';
  END IF;
  IF NEW.email IS DISTINCT FROM OLD.email THEN
    RAISE EXCEPTION 'profiles.email cannot be changed; use Supabase Auth email change';
  END IF;
  IF NEW.account_status IS DISTINCT FROM OLD.account_status THEN
    RAISE EXCEPTION 'profiles.account_status cannot be changed via UPDATE';
  END IF;
  IF NEW.deactivated_at IS DISTINCT FROM OLD.deactivated_at THEN
    RAISE EXCEPTION 'profiles.deactivated_at cannot be changed via UPDATE';
  END IF;
  IF NEW.phone IS NOT DISTINCT FROM OLD.phone
     AND NEW.phone_verified_at IS DISTINCT FROM OLD.phone_verified_at THEN
    RAISE EXCEPTION 'profiles.phone_verified_at cannot be set directly';
  END IF;

  RETURN NEW;
END;
$$;

-- ----------------------------------------------------------------------------
-- 2. Recreate deactivate_own_account() to set the bypass flag
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.deactivate_own_account()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'unauthenticated';
  END IF;
  -- Signal the guard trigger that this is a trusted mutation.
  PERFORM set_config('netlodge.bypass_guard', 'true', true);
  UPDATE public.profiles
    SET account_status = 'deactivated',
        deactivated_at = now()
    WHERE id = v_uid
      AND account_status = 'active';
END;
$$;

REVOKE EXECUTE ON FUNCTION public.deactivate_own_account() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.deactivate_own_account() TO authenticated;

-- ----------------------------------------------------------------------------
-- 3. Sanity check
-- ----------------------------------------------------------------------------
SELECT '0007 guard-bypass mechanism installed (fixes deactivate_own_account)' AS migration;
