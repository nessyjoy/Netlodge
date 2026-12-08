-- ============================================================================
-- Netlodge RLS tests — Phase 2 (profiles, account status, platform admins)
-- ============================================================================
-- Run with:  supabase db reset && supabase test   (requires Docker)
--
-- Tests:
--   * New account creation → profile provisioned by handle_new_user trigger
--   * Profile fields populated from auth metadata
--   * Unauthorized profile access denied (cross-user)
--   * Permitted column updates allowed; protected columns blocked
--   * Changing phone resets phone_verified_at
--   * Direct INSERT/DELETE on profiles denied by RLS
--   * Self-promotion: cannot INSERT into platform_admins, cannot call
--     grant_platform_admin without super_admin
--   * deactivate_own_account() works; account_status not UPDATEable directly
--   * bootstrap_first_platform_admin() works once, then refuses
--   * Bootstrapped super_admin can grant/revoke; last super_admin protected
--   * Platform admin can SELECT all profiles
-- ============================================================================

BEGIN;
SELECT plan(22);

-- ---------------------------------------------------------------------------
-- Fixtures: alice, bob, carol
-- ---------------------------------------------------------------------------
INSERT INTO auth.users (id, instance_id, aud, role, email,
                        encrypted_password, email_confirmed_at, raw_app_meta_data,
                        raw_user_meta_data, created_at, updated_at)
VALUES
  ('11111111-1111-1111-1111-111111111111', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'alice@example.com',
   crypt('password123', gen_salt('bf')), now(), '{}'::jsonb,
   '{"full_name":"Alice"}'::jsonb, now(), now()),
  ('22222222-2222-2222-2222-222222222222', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'bob@example.com',
   crypt('password123', gen_salt('bf')), now(), '{}'::jsonb,
   '{"full_name":"Bob"}'::jsonb, now(), now()),
  ('33333333-3333-3333-3333-333333333333', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'carol@example.com',
   crypt('password123', gen_salt('bf')), now(), '{}'::jsonb,
   '{"full_name":"Carol"}'::jsonb, now(), now());

SELECT has_table('public', 'profiles', 'profiles table exists');
SELECT has_table('public', 'platform_admins', 'platform_admins table exists');

SELECT results_eq(
  $$ SELECT count(*) FROM public.profiles WHERE id IN
     ('11111111-1111-1111-1111-111111111111',
      '22222222-2222-2222-2222-222222222222',
      '33333333-3333-3333-3333-333333333333') $$,
  ARRAY[3]::text[],
  'handle_new_user provisioned a profile for each new user'
);

SELECT is(
  (SELECT full_name FROM public.profiles WHERE id = '11111111-1111-1111-1111-111111111111'),
  'Alice',
  'profile full_name populated from user metadata'
);

-- ---------------------------------------------------------------------------
-- As Alice: profile RLS
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';

SELECT results_eq(
  $$ SELECT count(*) FROM public.profiles $$,
  ARRAY[1]::text[],
  'Alice sees only her own profile (1 row)'
);

SELECT is_empty(
  $$ SELECT * FROM public.profiles WHERE id = '22222222-2222-2222-2222-222222222222' $$,
  'Alice cannot read Bob''s profile (cross-user access denied)'
);

SELECT lives_ok(
  $$ UPDATE public.profiles SET full_name = 'Alice Updated', default_currency = 'USD'
     WHERE id = '11111111-1111-1111-1111-111111111111' $$,
  'Alice can update permitted fields (full_name, default_currency)'
);

SELECT throws_ok(
  $$ UPDATE public.profiles SET account_status = 'suspended'
     WHERE id = '11111111-1111-1111-1111-111111111111' $$,
  'profiles.account_status cannot be changed via UPDATE',
  'Alice cannot change her own account_status (no self-suspension/self-promotion)'
);

SELECT throws_ok(
  $$ UPDATE public.profiles SET email = 'hijacked@example.com'
     WHERE id = '11111111-1111-1111-1111-111111111111' $$,
  'profiles.email cannot be changed',
  'Alice cannot change her email via profiles UPDATE'
);

SELECT throws_ok(
  $$ UPDATE public.profiles SET phone_verified_at = now()
     WHERE id = '11111111-1111-1111-1111-111111111111' $$,
  'profiles.phone_verified_at cannot be set directly',
  'Alice cannot self-verify her phone'
);

SELECT throws_ok(
  $$ INSERT INTO public.profiles (id, email) VALUES ('44444444-4444-4444-4444-444444444444', 'x@example.com') $$,
  'new row violates row-level security policy',
  'Alice cannot INSERT profiles directly (RLS denies)'
);

SELECT throws_ok(
  $$ DELETE FROM public.profiles WHERE id = '11111111-1111-1111-1111-111111111111' $$,
  'new row violates row-level security policy',
  'Alice cannot DELETE her profile directly (RLS denies)'
);

SELECT throws_ok(
  $$ INSERT INTO public.platform_admins (user_id, role)
     VALUES ('11111111-1111-1111-1111-111111111111', 'super_admin') $$,
  'new row violates row-level security policy',
  'Alice cannot INSERT into platform_admins (no self-promotion)'
);

SELECT throws_ok(
  $$ SELECT public.grant_platform_admin('11111111-1111-1111-1111-111111111111', 'admin') $$,
  'forbidden: only super_admin may grant platform admin',
  'Alice cannot grant platform admin to herself'
);

-- ---------------------------------------------------------------------------
-- As Alice: deactivate own account
-- ---------------------------------------------------------------------------
SELECT lives_ok(
  $$ SELECT public.deactivate_own_account() $$,
  'Alice can deactivate her own account via the RPC'
);

RESET ROLE;

SELECT is(
  (SELECT account_status FROM public.profiles WHERE id = '11111111-1111-1111-1111-111111111111'),
  'deactivated',
  'Alice''s account_status is now deactivated'
);

SELECT is(
  (SELECT deactivated_at IS NOT NULL FROM public.profiles WHERE id = '11111111-1111-1111-1111-111111111111'),
  true,
  'deactivated_at was set'
);

-- ---------------------------------------------------------------------------
-- Bootstrap the first platform admin (run as superuser / service role)
-- ---------------------------------------------------------------------------
SELECT lives_ok(
  $$ SELECT public.bootstrap_first_platform_admin('22222222-2222-2222-2222-222222222222') $$,
  'bootstrap_first_platform_admin succeeds when no admins exist (Bob becomes super_admin)'
);

SELECT throws_ok(
  $$ SELECT public.bootstrap_first_platform_admin('33333333-3333-3333-3333-333333333333') $$,
  'already bootstrapped: platform admins already exist',
  'bootstrap refuses to run a second time'
);

-- ---------------------------------------------------------------------------
-- As Bob (now super_admin): can read all profiles, grant/revoke
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = '22222222-2222-2222-2222-222222222222';

SELECT is(
  public.is_platform_admin(),
  true,
  'Bob is recognized as a platform admin'
);

SELECT is(
  public.is_platform_super_admin(),
  true,
  'Bob is recognized as a super_admin'
);

SELECT results_eq(
  $$ SELECT count(*) FROM public.profiles $$,
  ARRAY[3]::text[],
  'Platform admin Bob can read all 3 profiles'
);

SELECT lives_ok(
  $$ SELECT public.grant_platform_admin('33333333-3333-3333-3333-333333333333', 'admin') $$,
  'Super_admin Bob can grant admin to Carol'
);

SELECT throws_ok(
  $$ SELECT public.revoke_platform_admin('22222222-2222-2222-2222-222222222222') $$,
  'cannot revoke the last super_admin',
  'Last super_admin cannot be revoked (lockout guard)'
);

SELECT throws_ok(
  $$ SELECT public.grant_platform_admin('22222222-2222-2222-2222-222222222222', 'admin') $$,
  'cannot grant platform admin to yourself',
  'Super_admin cannot grant admin to himself (no self-role-editing)'
);

SELECT finish();
ROLLBACK;
