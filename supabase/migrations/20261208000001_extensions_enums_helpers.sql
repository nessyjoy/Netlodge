-- ============================================================================
-- Netlodge Migration 0001
-- Extensions, shared enum types, and helper functions
-- ============================================================================
-- Purpose:
--   Establish the foundation used by every later migration:
--     * Required Postgres extensions (pgcrypto, pg_trgm, citext)
--     * Domain enum types (currency, accommodation type, organization role)
--     * A reusable `set_updated_at()` trigger function
--     * A `slugify()` helper for safe slug generation server-side
--
-- IMPORTANT: This migration creates NO tables. Per the Phase 1 (Foundation)
-- scope, no business tables are created yet. Tables arrive in Phase 2+.
--
-- Dependencies:
--   * None. This is the first migration.
--
-- Assumptions:
--   * Runs on Supabase Postgres 15+ (pgcrypto is available).
--   * All application tables will live in the `public` schema.
--
-- Rollback guidance:
--   This migration is foundational. To revert, drop the types and functions:
--     DROP FUNCTION IF EXISTS public.set_updated_at();
--     DROP FUNCTION IF EXISTS public.slugify(text);
--     DROP TYPE IF EXISTS public.currency_code;
--     DROP TYPE IF EXISTS public.accommodation_type;
--     DROP TYPE IF EXISTS public.organization_role;
--   Extensions can be left installed; they are harmless if unused.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Extensions
-- ----------------------------------------------------------------------------
-- pgcrypto: provides gen_random_uuid() used as default PK for app tables.
-- pg_trgm:  trigram index support for fuzzy property/name search (later phases).
-- citext:   case-insensitive text for emails and slugs.
-- ----------------------------------------------------------------------------
CREATE EXTENSION IF NOT EXISTS pgcrypto;
CREATE EXTENSION IF NOT EXISTS pg_trgm;
CREATE EXTENSION IF NOT EXISTS citext;

-- ----------------------------------------------------------------------------
-- 2. Enum types
-- ----------------------------------------------------------------------------

-- ISO 4217-ish subset. NGN is the primary currency (100 kobo = 1 naira).
-- All money will be stored as integer minor units; the currency is recorded
-- explicitly on every financial row (enforced starting in the payment phase).
DO $$ BEGIN
  CREATE TYPE public.currency_code AS ENUM (
    'NGN', 'USD', 'GHS', 'EUR', 'GBP', 'KES', 'ZAR'
  );
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

-- Accommodation types supported by the marketplace. `entire_property_rental`
-- is the only whole-property type; the rest are room-based by default but
-- may also be listed as whole-property (e.g. a guest house rented entirely).
DO $$ BEGIN
  CREATE TYPE public.accommodation_type AS ENUM (
    'hotel',
    'lodge',
    'guest_house',
    'resort',
    'hostel',
    'serviced_apartment',
    'individual_apartment',
    'entire_property_rental',
    'other'
  );
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

-- Organization roles. Granular RBAC. `custom` is reserved for future
-- per-property custom roles. Order is NOT a privilege hierarchy — every
-- policy will check the exact role(s) allowed.
DO $$ BEGIN
  CREATE TYPE public.organization_role AS ENUM (
    'owner',
    'administrator',
    'property_manager',
    'receptionist',
    'reservation_staff',
    'finance_staff',
    'housekeeping_staff',
    'maintenance_staff',
    'custom'
  );
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

-- ----------------------------------------------------------------------------
-- 3. Helper: set_updated_at()
-- ----------------------------------------------------------------------------
-- Generic BEFORE UPDATE trigger that sets `updated_at = now()`. Attach to
-- every table that has an `updated_at` column so the value is always
-- trustworthy regardless of which client wrote the row.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.set_updated_at()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

COMMENT ON FUNCTION public.set_updated_at() IS
  'BEFORE UPDATE trigger helper: sets NEW.updated_at = now().';

-- ----------------------------------------------------------------------------
-- 4. Helper: slugify()
-- ----------------------------------------------------------------------------
-- Lowercases, strips non-alphanumerics, collapses whitespace/underscores/
-- hyphens to a single hyphen. Will be used by create_organization() and
-- property creation in later phases. Never trust a client-supplied slug
-- blindly; always re-slugify on the server.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.slugify(input text)
RETURNS text
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
AS $$
  SELECT
    regexp_replace(
      regexp_replace(
        lower(trim(coalesce(input, ''))),
        '[^a-z0-9\s_-]', '', 'g'
      ),
      '[\s_-]+', '-', 'g'
    )
$$;

COMMENT ON FUNCTION public.slugify(text) IS
  'Server-side slug generator. Always re-run on user-supplied slugs.';

-- ----------------------------------------------------------------------------
-- 5. Sanity check
-- ----------------------------------------------------------------------------
SELECT '0001 extensions, enums, helpers installed' AS migration;
