-- ============================================================================
-- Netlodge Migration 0003
-- Platform administrators + admin helper functions + admin profile access
-- ============================================================================
-- Purpose:
--   Platform administrators are SEPARATE from organization memberships. They
--   moderate the platform, review properties, manage operators, and can
--   read any profile for support/abuse handling.
--
--   This migration:
--     * Creates `public.platform_admins` (source of truth for admin status).
--     * Adds `is_platform_admin()` / `is_platform_super_admin()` helpers
--       (SECURITY DEFINER, bypass RLS, no recursion).
--     * Adds a profiles SELECT policy so platform admins can read any profile.
--     * Provides `grant_platform_admin()` / `revoke_platform_admin()`
--       SECURITY DEFINER functions — the ONLY sanctioned way to manage admins
--       once bootstrapped. Only an existing super_admin may call them.
--     * Provides `bootstrap_first_platform_admin()` — callable only by the
--       service role, only succeeds if no admins exist yet. Solves the
--       bootstrap problem without trusting any client.
--
-- Bootstrap procedure (run once, by the project owner, via the Supabase SQL
-- editor or `supabase db execute` with the service role):
--   1. Sign up the intended first admin via the app (creates auth.users +
--      profiles rows).
--   2. Find their id:  SELECT id, email FROM auth.users WHERE email = '...';
--   3. Bootstrap:
--        SELECT public.bootstrap_first_platform_admin(
--                 '<user-uuid>'::uuid
--               );
--   After this, that user is super_admin and can grant/revoke others via the
--   app's admin console (Phase 14) or via grant_platform_admin().
--
-- Dependencies:
--   * 0001_extensions_enums_helpers.sql
--   * 0002_profiles_auth.sql (profiles table, auth.users)
--
-- Rollback guidance:
--   DROP POLICY IF EXISTS profiles_select_platform_admin ON public.profiles;
--   DROP FUNCTION IF EXISTS public.bootstrap_first_platform_admin(uuid);
--   DROP FUNCTION IF EXISTS public.revoke_platform_admin(uuid);
--   DROP FUNCTION IF EXISTS public.grant_platform_admin(uuid, text);
--   DROP FUNCTION IF EXISTS public.is_platform_super_admin();
--   DROP FUNCTION IF EXISTS public.is_platform_admin();
--   DROP TABLE IF EXISTS public.platform_admins;
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. platform_admins table
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.platform_admins (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id     uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  role        text NOT NULL DEFAULT 'admin'
              CHECK (role IN ('super_admin','admin','support')),
  granted_by  uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  granted_at  timestamptz NOT NULL DEFAULT now(),
  revoked_at  timestamptz,
  revoked_by  uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS platform_admins_active_user_key
  ON public.platform_admins (user_id)
  WHERE revoked_at IS NULL;

CREATE INDEX IF NOT EXISTS platform_admins_active_idx
  ON public.platform_admins (role)
  WHERE revoked_at IS NULL;

DROP TRIGGER IF EXISTS platform_admins_set_updated_at ON public.platform_admins;
CREATE TRIGGER platform_admins_set_updated_at
  BEFORE UPDATE ON public.platform_admins
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 2. Admin helper functions (SECURITY DEFINER, bypass RLS, no recursion)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.is_platform_admin()
RETURNS boolean
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.platform_admins a
    WHERE a.user_id = auth.uid()
      AND a.revoked_at IS NULL
  )
$$;
REVOKE EXECUTE ON FUNCTION public.is_platform_admin() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_platform_admin() TO authenticated;

CREATE OR REPLACE FUNCTION public.is_platform_super_admin()
RETURNS boolean
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.platform_admins a
    WHERE a.user_id = auth.uid()
      AND a.role = 'super_admin'
      AND a.revoked_at IS NULL
  )
$$;
REVOKE EXECUTE ON FUNCTION public.is_platform_super_admin() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_platform_super_admin() TO authenticated;

-- ----------------------------------------------------------------------------
-- 3. Row Level Security — platform_admins
-- ----------------------------------------------------------------------------
ALTER TABLE public.platform_admins ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.platform_admins FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS platform_admins_select_visible ON public.platform_admins;
CREATE POLICY platform_admins_select_visible
  ON public.platform_admins
  FOR SELECT
  USING (
    user_id = auth.uid()
    OR public.is_platform_admin()
  );

-- No INSERT / UPDATE / DELETE policies: denied by RLS. Admin records are
-- managed ONLY by grant_platform_admin() / revoke_platform_admin() /
-- bootstrap_first_platform_admin() (all SECURITY DEFINER).

-- ----------------------------------------------------------------------------
-- 4. Grants (separate from RLS)
-- ----------------------------------------------------------------------------
GRANT SELECT ON public.platform_admins TO authenticated;

-- ----------------------------------------------------------------------------
-- 5. grant_platform_admin() — add or re-grant an admin
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.grant_platform_admin(p_user_id uuid, p_role text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor uuid := auth.uid();
BEGIN
  IF v_actor IS NULL THEN
    RAISE EXCEPTION 'unauthenticated';
  END IF;
  IF NOT public.is_platform_super_admin() THEN
    RAISE EXCEPTION 'forbidden: only super_admin may grant platform admin';
  END IF;
  IF p_user_id IS NULL THEN
    RAISE EXCEPTION 'invalid_user_id';
  END IF;
  IF p_role NOT IN ('super_admin','admin','support') THEN
    RAISE EXCEPTION 'invalid_role';
  END IF;
  IF p_user_id = v_actor THEN
    RAISE EXCEPTION 'cannot grant platform admin to yourself';
  END IF;

  INSERT INTO public.platform_admins (user_id, role, granted_by)
  VALUES (p_user_id, p_role, v_actor)
  ON CONFLICT (user_id) DO UPDATE
    SET role            = EXCLUDED.role,
        granted_by      = EXCLUDED.granted_by,
        granted_at      = now(),
        revoked_at      = NULL,
        revoked_by      = NULL;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.grant_platform_admin(uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.grant_platform_admin(uuid, text) TO authenticated;

-- ----------------------------------------------------------------------------
-- 6. revoke_platform_admin() — revoke an admin
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.revoke_platform_admin(p_user_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor uuid := auth.uid();
  v_target_role text;
  v_super_count int;
BEGIN
  IF v_actor IS NULL THEN
    RAISE EXCEPTION 'unauthenticated';
  END IF;
  IF NOT public.is_platform_super_admin() THEN
    RAISE EXCEPTION 'forbidden: only super_admin may revoke platform admin';
  END IF;
  IF p_user_id IS NULL THEN
    RAISE EXCEPTION 'invalid_user_id';
  END IF;

  SELECT role INTO v_target_role
    FROM public.platform_admins
    WHERE user_id = p_user_id AND revoked_at IS NULL;

  IF v_target_role IS NULL THEN
    RAISE EXCEPTION 'no active admin record for that user';
  END IF;

  -- Guard: never remove the last super_admin.
  IF v_target_role = 'super_admin' THEN
    SELECT count(*) INTO v_super_count
      FROM public.platform_admins
      WHERE role = 'super_admin' AND revoked_at IS NULL;
    IF v_super_count <= 1 THEN
      RAISE EXCEPTION 'cannot revoke the last super_admin';
    END IF;
  END IF;

  UPDATE public.platform_admins
    SET revoked_at = now(),
        revoked_by = v_actor
    WHERE user_id = p_user_id AND revoked_at IS NULL;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.revoke_platform_admin(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.revoke_platform_admin(uuid) TO authenticated;

-- ----------------------------------------------------------------------------
-- 7. bootstrap_first_platform_admin() — one-time, service-role only
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.bootstrap_first_platform_admin(p_user_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_count int;
BEGIN
  IF p_user_id IS NULL THEN
    RAISE EXCEPTION 'invalid_user_id';
  END IF;
  SELECT count(*) INTO v_count
    FROM public.platform_admins
    WHERE revoked_at IS NULL;
  IF v_count > 0 THEN
    RAISE EXCEPTION 'already bootstrapped: platform admins already exist';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM auth.users u WHERE u.id = p_user_id) THEN
    RAISE EXCEPTION 'user not found';
  END IF;
  INSERT INTO public.platform_admins (user_id, role, granted_by)
  VALUES (p_user_id, 'super_admin', p_user_id);
END;
$$;

REVOKE EXECUTE ON FUNCTION public.bootstrap_first_platform_admin(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.bootstrap_first_platform_admin(uuid) TO service_role;

-- ----------------------------------------------------------------------------
-- 8. Platform-admin SELECT policy on profiles
-- ----------------------------------------------------------------------------
DROP POLICY IF EXISTS profiles_select_platform_admin ON public.profiles;
CREATE POLICY profiles_select_platform_admin
  ON public.profiles
  FOR SELECT
  USING (public.is_platform_admin());

-- ----------------------------------------------------------------------------
-- 9. Sanity check
-- ----------------------------------------------------------------------------
SELECT '0003 platform_admins + admin helpers + bootstrap installed' AS migration;
