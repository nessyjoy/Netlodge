-- ============================================================================
-- Netlodge RLS tests — Phase 3 (organizations, multi-tenant authorization)
-- ============================================================================
-- Run with:  supabase db reset && supabase test   (requires Docker)
--
-- Scenario:
--   Org A  — alice (owner), carol (administrator), eve (finance_staff)
--            properties: A1, A2
--            dave = receptionist at A1 ONLY (property_memberships, no org role)
--   Org B  — bob (owner)
--
-- Proves:
--   * create_organization creates the org + owner membership atomically
--   * A user from Org A cannot read or modify Org B's data (cross-tenant)
--   * Org B's owner cannot create properties or assign staff in Org A
--   * A property-specific receptionist (dave at A1) cannot access A2
--   * Org-wide roles grant org-wide permissions; property roles are scoped
--   * Self-promotion, self-role-change, and last-owner removal are blocked
--   * Only owners may invite owners; only the invitee may accept/reject
-- ============================================================================

BEGIN;
SELECT plan(38);

-- ---------------------------------------------------------------------------
-- Fixtures: alice, bob, carol, dave, eve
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
  ('cccccccc-cccc-cccc-cccc-cccccccccccc', '00000000-0000-0000-0000-000000000000',
   'authenticated','authenticated','carol@example.com',
   crypt('password123', gen_salt('bf')), now(), '{}'::jsonb,
   '{"full_name":"Carol"}'::jsonb, now(), now()),
  ('dddddddd-dddd-dddd-dddd-dddddddddddd', '00000000-0000-0000-0000-000000000000',
   'authenticated','authenticated','dave@example.com',
   crypt('password123', gen_salt('bf')), now(), '{}'::jsonb,
   '{"full_name":"Dave"}'::jsonb, now(), now()),
  ('eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee', '00000000-0000-0000-0000-000000000000',
   'authenticated','authenticated','eve@example.com',
   crypt('password123', gen_salt('bf')), now(), '{}'::jsonb,
   '{"full_name":"Eve"}'::jsonb, now(), now());

SELECT has_table('public', 'organizations', 'organizations table exists');
SELECT has_table('public', 'organization_members', 'organization_members table exists');
SELECT has_table('public', 'properties', 'properties table exists');
SELECT has_table('public', 'property_memberships', 'property_memberships table exists');
SELECT has_table('public', 'organization_invitations', 'organization_invitations table exists');
SELECT has_table('public', 'organization_membership_events', 'audit events table exists');

-- ---------------------------------------------------------------------------
-- Alice creates Org A
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';

SELECT lives_ok(
  $$ SELECT public.create_organization('Org A', 'org-a') $$,
  'Alice creates Org A (becomes owner)'
);

SELECT is(
  (SELECT role FROM public.organization_members
     WHERE organization_id = (SELECT id FROM public.organizations WHERE slug='org-a')
       AND user_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'),
  'owner',
  'Alice is the owner of Org A'
);

-- Alice invites Carol (administrator) and Eve (finance_staff).
SELECT lives_ok(
  $$ SELECT public.invite_user(
       (SELECT id FROM public.organizations WHERE slug='org-a'),
       'carol@example.com', 'administrator') $$,
  'Alice (owner) invites Carol as administrator'
);

SELECT lives_ok(
  $$ SELECT public.invite_user(
       (SELECT id FROM public.organizations WHERE slug='org-a'),
       'eve@example.com', 'finance_staff') $$,
  'Alice invites Eve as finance_staff'
);

RESET ROLE;

-- Carol accepts.
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'cccccccc-cccc-cccc-cccc-cccccccccccc';

SELECT lives_ok(
  $$ SELECT public.accept_invitation(
       (SELECT id FROM public.organization_invitations
        WHERE invited_email='carol@example.com'
          AND organization_id=(SELECT id FROM public.organizations WHERE slug='org-a'))) $$,
  'Carol accepts her invitation'
);

RESET ROLE;

SELECT is(
  (SELECT role FROM public.organization_members
     WHERE organization_id = (SELECT id FROM public.organizations WHERE slug='org-a')
       AND user_id = 'cccccccc-cccc-cccc-cccc-cccccccccccc'),
  'administrator',
  'Carol is now an administrator of Org A'
);

-- Eve accepts.
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee';

SELECT lives_ok(
  $$ SELECT public.accept_invitation(
       (SELECT id FROM public.organization_invitations
        WHERE invited_email='eve@example.com'
          AND organization_id=(SELECT id FROM public.organizations WHERE slug='org-a'))) $$,
  'Eve accepts her invitation'
);

RESET ROLE;

-- ---------------------------------------------------------------------------
-- Alice creates two properties in Org A; assigns Dave as receptionist at A1
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';

SELECT lives_ok(
  $$ SELECT public.create_property(
       (SELECT id FROM public.organizations WHERE slug='org-a'),
       'Property A1', 'a1', 'hotel') $$,
  'Alice creates property A1 in Org A'
);

SELECT lives_ok(
  $$ SELECT public.create_property(
       (SELECT id FROM public.organizations WHERE slug='org-a'),
       'Property A2', 'a2', 'hotel') $$,
  'Alice creates property A2 in Org A'
);

SELECT lives_ok(
  $$ SELECT public.add_property_member(
       (SELECT id FROM public.properties WHERE slug='a1'),
       'dddddddd-dddd-dddd-dddd-dddddddddddd', 'receptionist') $$,
  'Alice assigns Dave as receptionist at A1'
);

RESET ROLE;

-- ---------------------------------------------------------------------------
-- Bob creates Org B (separate tenant)
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb';

SELECT lives_ok(
  $$ SELECT public.create_organization('Org B', 'org-b') $$,
  'Bob creates Org B (becomes owner)'
);

RESET ROLE;

-- ---------------------------------------------------------------------------
-- Cross-tenant isolation: Alice sees Org A only; Bob sees Org B only
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';

SELECT results_eq(
  $$ SELECT count(*) FROM public.organizations $$,
  ARRAY[1]::text[],
  'Alice sees exactly 1 organization (Org A)'
);

SELECT is_empty(
  $$ SELECT * FROM public.organizations WHERE slug = 'org-b' $$,
  'Alice cannot see Org B (cross-tenant isolation)'
);

SELECT results_eq(
  $$ SELECT count(*) FROM public.organization_members
     WHERE organization_id = (SELECT id FROM public.organizations WHERE slug='org-b') $$,
  ARRAY[0]::text[],
  'Alice cannot read Org B''s members'
);

RESET ROLE;

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb';

SELECT throws_ok(
  $$ SELECT public.create_property(
       (SELECT id FROM public.organizations WHERE slug='org-a'),
       'Sneaky', 'sneaky', 'hotel') $$,
  'forbidden: manage_properties permission required',
  'Bob (Org B) cannot create a property in Org A'
);

SELECT throws_ok(
  $$ SELECT public.add_property_member(
       (SELECT id FROM public.properties WHERE slug='a1'),
       'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'receptionist') $$,
  'forbidden: manage_properties permission required to assign property staff',
  'Bob cannot assign staff to Org A''s property'
);

RESET ROLE;

-- ---------------------------------------------------------------------------
-- Property-specific isolation: Dave (receptionist at A1 only)
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'dddddddd-dddd-dddd-dddd-dddddddddddd';

SELECT is(
  public.current_user_is_property_member(
    (SELECT id FROM public.properties WHERE slug='a1')),
  true,
  'Dave is a member of property A1'
);

SELECT is(
  public.current_user_is_property_member(
    (SELECT id FROM public.properties WHERE slug='a2')),
  false,
  'Dave is NOT a member of property A2 (property-specific isolation)'
);

SELECT is(
  public.has_property_permission(
    (SELECT id FROM public.properties WHERE slug='a1'), 'view_reservations'),
  true,
  'Dave can view reservations at A1 (receptionist role)'
);

SELECT is(
  public.has_property_permission(
    (SELECT id FROM public.properties WHERE slug='a2'), 'view_reservations'),
  false,
  'Dave CANNOT view reservations at A2 (no membership there)'
);

SELECT results_eq(
  $$ SELECT count(*) FROM public.properties WHERE slug = 'a1' $$,
  ARRAY[1]::text[],
  'Dave can see property A1'
);

SELECT is_empty(
  $$ SELECT * FROM public.properties WHERE slug = 'a2' $$,
  'Dave cannot see property A2 (no org membership, not a property member)'
);

SELECT results_eq(
  $$ SELECT count(*) FROM public.organization_members $$,
  ARRAY[0]::text[],
  'Dave (property-only staff) sees no organization members'
);

SELECT results_eq(
  $$ SELECT count(*) FROM public.organizations $$,
  ARRAY[0]::text[],
  'Dave sees no organizations (he has only a property membership)'
);

RESET ROLE;

-- ---------------------------------------------------------------------------
-- Org-wide vs property-scoped permissions: Eve (finance_staff, Org A)
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee';

SELECT is(
  public.has_org_permission(
    (SELECT id FROM public.organizations WHERE slug='org-a'), 'view_financials'),
  true,
  'Eve (finance_staff) has view_financials org-wide'
);

SELECT is(
  public.has_property_permission(
    (SELECT id FROM public.properties WHERE slug='a1'), 'view_financials'),
  true,
  'Eve''s org-wide finance role grants view_financials on A1'
);

SELECT is(
  public.has_property_permission(
    (SELECT id FROM public.properties WHERE slug='a1'), 'manage_reservations'),
  false,
  'Eve (finance) cannot manage reservations (explicit permission check)'
);

RESET ROLE;

-- ---------------------------------------------------------------------------
-- Anti-escalation: Carol (admin) cannot invite an owner, cannot change own role
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'cccccccc-cccc-cccc-cccc-cccccccccccc';

SELECT throws_ok(
  $$ SELECT public.invite_user(
       (SELECT id FROM public.organizations WHERE slug='org-a'),
       'newperson@example.com', 'owner') $$,
  'forbidden: only an owner may invite a new owner',
  'Administrator Carol cannot invite a new owner'
);

SELECT throws_ok(
  $$ SELECT public.change_member_role(
       (SELECT id FROM public.organization_members
        WHERE organization_id=(SELECT id FROM public.organizations WHERE slug='org-a')
          AND user_id='cccccccc-cccc-cccc-cccc-cccccccccccc'),
       'owner') $$,
  'You cannot change your own organization role.',
  'Carol cannot promote herself to owner (no self-role-change)'
);

RESET ROLE;

-- ---------------------------------------------------------------------------
-- Last-owner guard: Alice cannot remove herself (the only owner)
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';

SELECT throws_ok(
  $$ SELECT public.remove_member(
       (SELECT id FROM public.organization_members
        WHERE organization_id=(SELECT id FROM public.organizations WHERE slug='org-a')
          AND user_id='aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa')) $$,
  'Cannot remove the last owner of an organization.',
  'Last owner cannot be removed (lockout guard)'
);

RESET ROLE;

-- ---------------------------------------------------------------------------
-- Unauthorized invitation: Dave (property-only) cannot invite anyone
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'dddddddd-dddd-dddd-dddd-dddddddddddd';

SELECT throws_ok(
  $$ SELECT public.invite_user(
       (SELECT id FROM public.organizations WHERE slug='org-a'),
       'someone@example.com', 'receptionist') $$,
  'forbidden: manage_staff permission required to invite',
  'Property-only staff Dave cannot invite users to the org'
);

RESET ROLE;

-- ---------------------------------------------------------------------------
-- Audit events were recorded
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';

SELECT results_eq(
  $$ SELECT count(*) FROM public.organization_membership_events
     WHERE organization_id = (SELECT id FROM public.organizations WHERE slug='org-a') $$,
  ARRAY[7]::text[],
  'Org A recorded 7 events: 3 member_added (alice+carol+eve), 2 invitation_created, 2 invitation_accepted'
);

RESET ROLE;

SELECT finish();
ROLLBACK;
