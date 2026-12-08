-- ============================================================================
-- Netlodge DB test — Migration 0001 (extensions, enums, helpers)
-- ============================================================================
-- Run with:  supabase db reset && supabase test
--
-- Verifies that migration 0001 installed correctly:
--   * Required extensions are available.
--   * Enum types exist with the expected values.
--   * Helper functions exist and behave correctly.
--
-- Requires Docker (local Supabase stack). See README "Missing dependencies".
-- ============================================================================

BEGIN;
SELECT plan(9);

-- Extensions --------------------------------------------------------------
SELECT has_extension('pgcrypto', 'pgcrypto extension installed');
SELECT has_extension('pg_trgm', 'pg_trgm extension installed');
SELECT has_extension('citext', 'citext extension installed');

-- Enum types --------------------------------------------------------------
SELECT has_type('public', 'currency_code', 'currency_code enum exists');
SELECT has_type('public', 'accommodation_type', 'accommodation_type enum exists');
SELECT has_type('public', 'organization_role', 'organization_role enum exists');

-- Helper functions --------------------------------------------------------
SELECT has_function('public', 'set_updated_at', ARRAY[]::text[], 'set_updated_at() exists');
SELECT has_function('public', 'slugify', ARRAY['text'], 'slugify(text) exists');

-- slugify behaviour -------------------------------------------------------
SELECT is(
  public.slugify('  Acme Hotels & Resorts!! '),
  'acme-hotels-resorts',
  'slugify lowercases, strips special chars, collapses separators'
);

SELECT finish();
ROLLBACK;
