-- ============================================================================
-- Netlodge RLS tests — Phase 4 (property management)
-- ============================================================================
-- Run with:  supabase db reset && supabase test   (requires Docker)
--
-- Scenario:
--   Org A — alice (owner); property A1 (created by alice)
--   Org B — bob (owner); property B1 (created by bob)
--   dave  — receptionist at A1 only (property_memberships, no org role)
--
-- Proves:
--   * Properties belong to an organization (FK + RLS)
--   * Org members see their properties; non-members don't (cross-tenant)
--   * Property-specific staff see only their assigned property
--   * Publication lifecycle: submit_for_review, archive, revive (status guard
--     blocks direct status UPDATE)
--   * Property child tables (amenities, policies, contacts) respect the same
--     ownership scoping
--   * Amenities catalog is readable by all authenticated users
--   * The Phase 2 guard-bypass fix: deactivate_own_account() now works
-- ============================================================================

BEGIN;
SELECT plan(33);

-- ---------------------------------------------------------------------------
-- Fixtures: alice, bob, dave
-- ---------------------------------------------------------------------------
INSERT INTO auth.users (id, instance_id, aud, role, email,
                        encrypted_password, email_confirmed_at, raw_app_meta_data,
                        raw_user_meta_data, created_at, updated_at)
VALUES
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '00000000-0000-0000-0000-000000000000',
   'authenticated','authenticated','alice@example.com',
   crypt('password123', gen_salt('bf')), now(), '{}'::jsonb,
   '{"full_name":"Alice"}'::jsonb, now(), now()),
  ('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', '00000000-0000-0000-0000-000000000000',
   'authenticated','authenticated','bob@example.com',
   crypt('password123', gen_salt('bf')), now(), '{}'::jsonb,
   '{"full_name":"Bob"}'::jsonb, now(), now()),
  ('dddddddd-dddd-dddd-dddd-dddddddddddd', '00000000-0000-0000-0000-000000000000',
   'authenticated','authenticated','dave@example.com',
   crypt('password123', gen_salt('bf')), now(), '{}'::jsonb,
   '{"full_name":"Dave"}'::jsonb, now(), now());

-- Schema checks
SELECT has_table('public', 'amenities', 'amenities table exists');
SELECT has_table('public', 'property_amenities', 'property_amenities table exists');
SELECT has_table('public', 'property_policies', 'property_policies table exists');
SELECT has_table('public', 'property_contacts', 'property_contacts table exists');
SELECT has_table('public', 'property_images', 'property_images table exists');
SELECT has_column('public', 'properties', 'description', 'properties has description column');
SELECT has_column('public', 'properties', 'latitude', 'properties has latitude column');

-- ---------------------------------------------------------------------------
-- Alice creates Org A + property A1; assigns Dave as receptionist at A1
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';

SELECT lives_ok(
  $$ SELECT public.create_organization('Org A', 'org-a') $$,
  'Alice creates Org A'
);

SELECT lives_ok(
  $$ SELECT public.create_property(
       (SELECT id FROM public.organizations WHERE slug='org-a'),
       'Property A1', 'a1', 'hotel') $$,
  'Alice creates property A1 in Org A'
);

SELECT lives_ok(
  $$ SELECT public.add_property_member(
       (SELECT id FROM public.properties WHERE slug='a1'),
       'dddddddd-dddd-dddd-dddd-dddddddddddd', 'receptionist') $$,
  'Alice assigns Dave as receptionist at A1'
);

SELECT lives_ok(
  $$ UPDATE public.properties SET description = 'A lovely hotel',
        city = 'Lagos', country = 'Nigeria', check_in_time = '14:00', check_out_time = '11:00'
     WHERE id = (SELECT id FROM public.properties WHERE slug='a1') $$,
  'Alice can update property details'
);

SELECT lives_ok(
  $$ SELECT public.submit_property_for_review(
       (SELECT id FROM public.properties WHERE slug='a1')) $$,
  'Alice submits A1 for review'
);

SELECT is(
  (SELECT status FROM public.properties WHERE slug='a1'),
  'pending_review',
  'A1 status is now pending_review'
);

SELECT throws_ok(
  $$ UPDATE public.properties SET status = 'published'
     WHERE id = (SELECT id FROM public.properties WHERE slug='a1') $$,
  'properties.status cannot be changed via direct UPDATE',
  'Direct status UPDATE is blocked by the guard trigger'
);

SELECT throws_ok(
  $$ UPDATE public.properties SET organization_id = gen_random_uuid()
     WHERE id = (SELECT id FROM public.properties WHERE slug='a1') $$,
  'properties.organization_id cannot be changed',
  'Cannot move a property to another organization'
);

SELECT lives_ok(
  $$ INSERT INTO public.property_amenities (property_id, amenity_id)
     SELECT p.id, a.id FROM public.properties p, public.amenities a
     WHERE p.slug='a1' AND a.slug='free-wifi' $$,
  'Alice can add an amenity to A1'
);

SELECT lives_ok(
  $$ INSERT INTO public.property_policies (property_id, policy_type, title, body)
     SELECT id, 'cancellation', 'Cancellation', 'Free cancellation up to 48h.'
     FROM public.properties WHERE slug='a1' $$,
  'Alice can add a cancellation policy to A1'
);

SELECT lives_ok(
  $$ INSERT INTO public.property_contacts (property_id, name, role, phone, is_primary)
     SELECT id, 'Front Desk', 'front_desk', '+2348000000000', true
     FROM public.properties WHERE slug='a1' $$,
  'Alice can add a contact to A1'
);

RESET ROLE;

-- ---------------------------------------------------------------------------
-- Bob creates Org B + property B1 (separate tenant)
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb';

SELECT lives_ok(
  $$ SELECT public.create_organization('Org B', 'org-b') $$,
  'Bob creates Org B'
);

SELECT lives_ok(
  $$ SELECT public.create_property(
       (SELECT id FROM public.organizations WHERE slug='org-b'),
       'Property B1', 'b1', 'lodge') $$,
  'Bob creates property B1 in Org B'
);

RESET ROLE;

-- ---------------------------------------------------------------------------
-- Cross-tenant: Bob cannot see or modify Org A's property A1
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb';

SELECT is_empty(
  $$ SELECT * FROM public.properties WHERE slug = 'a1' $$,
  'Bob cannot see Org A''s property A1 (cross-tenant isolation)'
);

SELECT throws_ok(
  $$ INSERT INTO public.property_amenities (property_id, amenity_id)
     SELECT p.id, a.id FROM public.properties p, public.amenities a
     WHERE p.slug='a1' AND a.slug='free-parking' $$,
  'new row violates row-level security policy',
  'Bob cannot add amenities to Org A''s property (RLS blocks the INSERT)'
);

RESET ROLE;

-- ---------------------------------------------------------------------------
-- Property-specific staff: Dave (receptionist at A1 only)
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'dddddddd-dddd-dddd-dddd-dddddddddddd';

SELECT results_eq(
  $$ SELECT count(*) FROM public.properties WHERE slug = 'a1' $$,
  ARRAY[1]::text[],
  'Dave can see property A1 (his assigned property)'
);

SELECT is_empty(
  $$ SELECT * FROM public.properties WHERE slug = 'b1' $$,
  'Dave cannot see property B1 (not assigned, different org)'
);

SELECT results_eq(
  $$ SELECT count(*) FROM public.property_amenities
     WHERE property_id = (SELECT id FROM public.properties WHERE slug='a1') $$,
  ARRAY[1]::text[],
  'Dave can see A1''s amenities (property member)'
);

SELECT throws_ok(
  $$ UPDATE public.properties SET description = 'hacked'
     WHERE id = (SELECT id FROM public.properties WHERE slug='a1') $$,
  'new row violates row-level security policy',
  'Dave (receptionist) cannot update property settings'
);

RESET ROLE;

-- ---------------------------------------------------------------------------
-- Amenities catalog is readable by any authenticated user
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb';

SELECT results_eq(
  $$ SELECT count(*) > 0 FROM public.amenities $$,
  ARRAY[true]::boolean[],
  'Amenities catalog is readable by any authenticated user'
);

RESET ROLE;

-- ---------------------------------------------------------------------------
-- Lifecycle: archive then revive (as Alice)
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';

SELECT lives_ok(
  $$ SELECT public.archive_property(
       (SELECT id FROM public.properties WHERE slug='a1')) $$,
  'Alice archives A1 (pending_review -> archived)'
);

SELECT is(
  (SELECT status FROM public.properties WHERE slug='a1'),
  'archived',
  'A1 status is archived'
);

SELECT lives_ok(
  $$ SELECT public.revive_property(
       (SELECT id FROM public.properties WHERE slug='a1')) $$,
  'Alice revives A1 (archived -> draft)'
);

SELECT is(
  (SELECT status FROM public.properties WHERE slug='a1'),
  'draft',
  'A1 status is draft after revive'
);

RESET ROLE;

-- ---------------------------------------------------------------------------
-- Guard-bypass fix: deactivate_own_account() now works (Phase 2 bug fix)
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';

SELECT lives_ok(
  $$ SELECT public.deactivate_own_account() $$,
  'deactivate_own_account() works (guard-bypass fix from migration 0007)'
);

SELECT is(
  (SELECT account_status FROM public.profiles WHERE id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'),
  'deactivated',
  'Alice''s account is deactivated (the guard no longer blocks the function)'
);

RESET ROLE;

SELECT finish();
ROLLBACK;
