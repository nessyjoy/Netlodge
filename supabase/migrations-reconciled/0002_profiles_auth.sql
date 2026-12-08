-- ============================================================================
-- Netlodge Migration 0002
-- Profiles, account status, RLS, and automatic profile provisioning
-- ============================================================================
-- Purpose:
--   Create the `public.profiles` table — one row per authenticated user,
--   the application's identity record. Supabase auth.users remains the
--   authoritative authentication identity; profiles is the application
--   profile that stores display data, account status, and phone-verification
--   state.
--
--   A SECURITY DEFINER trigger creates a profile row automatically whenever
--   Supabase Auth inserts a new user, so the application never creates
--   profiles client-side (which would be unsafe under RLS).
--
-- Account types supported (all are just auth.users + a profile row):
--   * Guest accounts               — default, no special flag
--   * Property owner accounts      — become owners via org membership (Phase 3)
--   * Staff accounts               — become staff via org/property membership
--   * Platform administrator       — via platform_admins table (migration 0003)
--
-- Dependencies:
--   * 0001_extensions_enums_helpers.sql (currency_code enum, set_updated_at)
--   * Supabase Auth schema (`auth.users`) — always present on Supabase.
--
-- Authorization model:
--   * SELECT: your own profile, OR a platform admin (policy added in 0003).
--   * UPDATE: your own profile, but ONLY the permitted columns
--     (full_name, avatar_url, phone, default_currency). A trigger blocks
--     changes to id, email, account_status, deactivated_at, and
--     phone_verified_at. Changing phone automatically resets
--     phone_verified_at to NULL (a new number is unverified).
--   * INSERT / DELETE: denied at the RLS layer. Inserts happen only via the
--     handle_new_user trigger; deletes cascade from auth.users.
--
-- Rollback guidance:
--   DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
--   DROP TRIGGER IF EXISTS on_auth_user_updated_phone ON auth.users;
--   DROP FUNCTION IF EXISTS public.handle_new_user();
--   DROP FUNCTION IF EXISTS public.sync_phone_verified();
--   DROP FUNCTION IF EXISTS public.guard_profile_update();
--   DROP FUNCTION IF EXISTS public.deactivate_own_account();
--   DROP FUNCTION IF EXISTS public.mark_phone_verified(uuid);
--   DROP TABLE IF EXISTS public.profiles;
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. profiles table
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.profiles (
  id                  uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  email               citext NOT NULL,
  full_name           text,
  avatar_url          text,
  -- Phone verification is OPTIONAL (planned, not a mandatory dependency).
  -- Enable Supabase Auth phone provider to use OTP; the mirror trigger below
  -- copies auth.users.phone_confirmed_at into phone_verified_at.
  phone               text,
  phone_verified_at   timestamptz,
  default_currency    public.currency_code NOT NULL DEFAULT 'NGN',
  -- Account status is a PROTECTED field: users cannot change it via UPDATE.
  -- It is changed only by SECURITY DEFINER functions (deactivate_own_account,
  -- and later platform-admin functions). RLS + a trigger enforce this.
  account_status      text NOT NULL DEFAULT 'active'
                      CHECK (account_status IN ('active','deactivated','suspended')),
  deactivated_at      timestamptz,
  created_at          timestamptz NOT NULL DEFAULT now(),
  updated_at          timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS profiles_email_key
  ON public.profiles (email);

CREATE INDEX IF NOT EXISTS profiles_account_status_idx
  ON public.profiles (account_status);

CREATE INDEX IF NOT EXISTS profiles_created_at_idx
  ON public.profiles (created_at DESC);

-- ----------------------------------------------------------------------------
-- 2. updated_at trigger
-- ----------------------------------------------------------------------------
DROP TRIGGER IF EXISTS profiles_set_updated_at ON public.profiles;
CREATE TRIGGER profiles_set_updated_at
  BEFORE UPDATE ON public.profiles
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 3. guard_profile_update() — enforce which columns a user may change
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.guard_profile_update()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public
AS $$
BEGIN
  -- If the user is changing their phone number, the new number is unverified.
  IF NEW.phone IS DISTINCT FROM OLD.phone THEN
    NEW.phone_verified_at := NULL;
  END IF;

  -- Protected fields — a client may never change these via UPDATE.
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
  -- phone_verified_at may only move when phone changed (handled above).
  IF NEW.phone IS NOT DISTINCT FROM OLD.phone
     AND NEW.phone_verified_at IS DISTINCT FROM OLD.phone_verified_at THEN
    RAISE EXCEPTION 'profiles.phone_verified_at cannot be set directly';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS profiles_guard_update ON public.profiles;
CREATE TRIGGER profiles_guard_update
  BEFORE UPDATE ON public.profiles
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_profile_update();

-- ----------------------------------------------------------------------------
-- 4. Row Level Security
-- ----------------------------------------------------------------------------
ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.profiles FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS profiles_select_own ON public.profiles;
CREATE POLICY profiles_select_own
  ON public.profiles
  FOR SELECT
  USING (auth.uid() = id);

DROP POLICY IF EXISTS profiles_update_own ON public.profiles;
CREATE POLICY profiles_update_own
  ON public.profiles
  FOR UPDATE
  USING (auth.uid() = id)
  WITH CHECK (auth.uid() = id);

-- No INSERT or DELETE policies: denied by default under RLS + FORCE.

-- ----------------------------------------------------------------------------
-- 5. Grants (separate from RLS)
-- ----------------------------------------------------------------------------
GRANT SELECT, UPDATE ON public.profiles TO authenticated;

-- ----------------------------------------------------------------------------
-- 6. handle_new_user() — SECURITY DEFINER trigger function
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  INSERT INTO public.profiles (id, email, full_name)
  VALUES (
    NEW.id,
    NEW.email,
    coalesce(NEW.raw_user_meta_data->>'full_name', NEW.raw_user_meta_data->>'name')
  )
  ON CONFLICT (id) DO NOTHING;
  RETURN NEW;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.handle_new_user() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.handle_new_user() TO authenticator;

DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
CREATE TRIGGER on_auth_user_created
  AFTER INSERT ON auth.users
  FOR EACH ROW
  EXECUTE FUNCTION public.handle_new_user();

-- ----------------------------------------------------------------------------
-- 7. sync_phone_verified() — mirror auth.users.phone_confirmed_at
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.sync_phone_verified()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.phone_confirmed_at IS DISTINCT FROM OLD.phone_confirmed_at THEN
    UPDATE public.profiles
      SET phone_verified_at = NEW.phone_confirmed_at
      WHERE id = NEW.id;
  END IF;
  RETURN NEW;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.sync_phone_verified() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.sync_phone_verified() TO authenticator;

DROP TRIGGER IF EXISTS on_auth_user_updated_phone ON auth.users;
CREATE TRIGGER on_auth_user_updated_phone
  AFTER UPDATE OF phone_confirmed_at ON auth.users
  FOR EACH ROW
  EXECUTE FUNCTION public.sync_phone_verified();

-- ----------------------------------------------------------------------------
-- 8. mark_phone_verified() — service-role hook for custom OTP flows
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.mark_phone_verified(p_user_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  UPDATE public.profiles
    SET phone_verified_at = now()
    WHERE id = p_user_id;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.mark_phone_verified(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mark_phone_verified(uuid) TO service_role;

-- ----------------------------------------------------------------------------
-- 9. deactivate_own_account() — user-initiated, server-side, no client user id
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
-- 10. Backfill profiles for any existing auth.users (safe, idempotent)
-- ----------------------------------------------------------------------------
INSERT INTO public.profiles (id, email, full_name, phone, phone_verified_at)
SELECT
  u.id,
  u.email,
  coalesce(u.raw_user_meta_data->>'full_name', u.raw_user_meta_data->>'name'),
  u.phone,
  u.phone_confirmed_at
FROM auth.users u
WHERE NOT EXISTS (SELECT 1 FROM public.profiles p WHERE p.id = u.id);

-- ----------------------------------------------------------------------------
-- 11. Sanity check
-- ----------------------------------------------------------------------------
SELECT '0002 profiles + account status + RLS + signup trigger installed' AS migration;
