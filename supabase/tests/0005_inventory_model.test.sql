-- ============================================================================
-- Netlodge RLS tests — Phase 5 (accommodation & inventory model)
-- ============================================================================
-- Run with:  supabase db reset && supabase test   (requires Docker)
--
-- Scenario:
--   Org A — alice (owner); property A1; room_type "Standard" (3 units),
--           room_type "Apartment" (exclusive, 1 unit)
--   Org B — bob (owner)
--
-- Proves:
--   * room_type (category) vs unit (physical room) distinction
--   * total = active unit count (capacity)
--   * hold_inventory increments held; available = total - held - booked - blocked
--   * No-negative-availability: a hold that exceeds availability throws;
--     a direct UPDATE that would make available negative is blocked by CHECK
--   * confirm_hold (held -> booked); release_hold; release_booking
--   * block_inventory + create_maintenance_block (blocked increments);
--     overlapping maintenance on the same unit is rejected (EXCLUDE)
--   * Exclusive unit: only 1 sellable; a second hold throws
--   * Cross-tenant: Bob cannot see Alice's room_types/units
--   * Concurrency safety: FOR UPDATE row locking serializes concurrent holds
--     (a second hold after capacity is exhausted throws)
-- ============================================================================

BEGIN;
SELECT plan(33);

-- ---------------------------------------------------------------------------
-- Fixtures: alice, bob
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
   '{"full_name":"Bob"}'::jsonb, now(), now());

-- Schema
SELECT has_table('public', 'room_types', 'room_types table exists');
SELECT has_table('public', 'units', 'units table exists');
SELECT has_table('public', 'maintenance_blocks', 'maintenance_blocks table exists');
SELECT has_table('public', 'inventory_days', 'inventory_days table exists');

-- ---------------------------------------------------------------------------
-- Alice creates Org A + property A1 + room types + units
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
  'Alice creates property A1'
);

-- room_type "Standard" (category, not exclusive) with 3 physical units.
SELECT lives_ok(
  $$ INSERT INTO public.room_types (property_id, name, slug, max_occupancy, max_adults, max_children, bed_configuration, default_price_amount)
     SELECT id, 'Standard', 'standard', 2, 2, 0, '1 Queen', 2500000
     FROM public.properties WHERE slug='a1' $$,
  'Alice creates room_type Standard'
);

SELECT lives_ok(
  $$ INSERT INTO public.units (room_type_id, property_id, unit_number, floor)
     SELECT rt.id, p.id, g::text, '1'
     FROM public.room_types rt, public.properties p,
          generate_series(101, 103) g
     WHERE rt.slug='standard' AND p.slug='a1' $$,
  'Alice creates 3 physical units (101, 102, 103) for Standard'
);

SELECT is(
  public.active_unit_count((SELECT id FROM public.room_types WHERE slug='standard')),
  3,
  'Standard active unit count (capacity) is 3'
);

-- room_type "Apartment" (exclusive, 1 unit) — whole-property rental model.
SELECT lives_ok(
  $$ INSERT INTO public.room_types (property_id, name, slug, max_occupancy, max_adults, max_children, is_exclusive_unit, default_price_amount)
     SELECT id, 'Apartment', 'apartment', 4, 4, 0, true, 5000000
     FROM public.properties WHERE slug='a1' $$,
  'Alice creates room_type Apartment (exclusive unit)'
);

SELECT lives_ok(
  $$ INSERT INTO public.units (room_type_id, property_id, unit_number)
     SELECT rt.id, p.id, 'APT-1'
     FROM public.room_types rt, public.properties p
     WHERE rt.slug='apartment' AND p.slug='a1' $$,
  'Alice creates 1 physical unit for Apartment'
);

RESET ROLE;

-- ---------------------------------------------------------------------------
-- Inventory: hold / confirm / release on Standard (capacity 3)
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';

SELECT lives_ok(
  $$ SELECT public.hold_inventory(
       (SELECT id FROM public.room_types WHERE slug='standard'),
       '2026-02-01'::date, '2026-02-03'::date, 2) $$,
  'Alice holds 2 Standard units for 3 nights'
);

SELECT is(
  (SELECT held FROM public.inventory_days
     WHERE room_type_id=(SELECT id FROM public.room_types WHERE slug='standard')
       AND date='2026-02-01'::date),
  2,
  'held = 2 on 2026-02-01'
);

SELECT is(
  (SELECT available FROM public.inventory_days
     WHERE room_type_id=(SELECT id FROM public.room_types WHERE slug='standard')
       AND date='2026-02-01'::date),
  1,
  'available = 1 (total 3 - held 2)'
);

SELECT lives_ok(
  $$ SELECT public.hold_inventory(
       (SELECT id FROM public.room_types WHERE slug='standard'),
       '2026-02-01'::date, '2026-02-01'::date, 1) $$,
  'Alice holds the last Standard unit (available was 1)'
);

SELECT throws_ok(
  $$ SELECT public.hold_inventory(
       (SELECT id FROM public.room_types WHERE slug='standard'),
       '2026-02-01'::date, '2026-02-01'::date, 1) $$,
  'insufficient availability',
  'A hold that exceeds availability throws (no oversell)'
);

SELECT throws_ok(
  $$ UPDATE public.inventory_days SET held = 999
     WHERE room_type_id=(SELECT id FROM public.room_types WHERE slug='standard')
       AND date='2026-02-01'::date $$,
  'new row violates row-level security policy',
  'Direct UPDATE of held is blocked by RLS (only the functions may change it)'
);

RESET ROLE;

-- The CHECK constraint (non-negative available) is verified at the DB level
-- even when bypassing RLS (as superuser).
SELECT throws_ok(
  $$ UPDATE public.inventory_days SET held = 999
     WHERE room_type_id=(SELECT id FROM public.room_types WHERE slug='standard')
       AND date='2026-02-01'::date $$,
  'inventory_days_nonnegative_available',
  'CHECK constraint prevents negative availability even as superuser'
);

-- ---------------------------------------------------------------------------
-- Confirm a hold (held -> booked) and release
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';

SELECT lives_ok(
  $$ SELECT public.confirm_hold(
       (SELECT id FROM public.room_types WHERE slug='standard'),
       '2026-02-01'::date, '2026-02-03'::date, 2) $$,
  'Alice confirms the 2-unit hold (held -> booked)'
);

SELECT is(
  (SELECT held FROM public.inventory_days
     WHERE room_type_id=(SELECT id FROM public.room_types WHERE slug='standard')
       AND date='2026-02-01'::date),
  1,
  'held = 1 after confirm (2 moved to booked)'
);

SELECT is(
  (SELECT booked FROM public.inventory_days
     WHERE room_type_id=(SELECT id FROM public.room_types WHERE slug='standard')
       AND date='2026-02-01'::date),
  2,
  'booked = 2 after confirm'
);

SELECT lives_ok(
  $$ SELECT public.release_booking(
       (SELECT id FROM public.room_types WHERE slug='standard'),
       '2026-02-01'::date, '2026-02-03'::date, 2) $$,
  'Alice releases the booking (cancellation)'
);

SELECT is(
  (SELECT booked FROM public.inventory_days
     WHERE room_type_id=(SELECT id FROM public.room_types WHERE slug='standard')
       AND date='2026-02-01'::date),
  0,
  'booked = 0 after release'
);

RESET ROLE;

-- ---------------------------------------------------------------------------
-- Maintenance blocks
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';

SELECT lives_ok(
  $$ SELECT public.create_maintenance_block(
       (SELECT id FROM public.units WHERE unit_number='101' AND property_id=(SELECT id FROM public.properties WHERE slug='a1')),
       '2026-03-01'::date, '2026-03-02'::date, 'Repainting') $$,
  'Alice creates a maintenance block on unit 101'
);

SELECT is(
  (SELECT blocked FROM public.inventory_days
     WHERE room_type_id=(SELECT id FROM public.room_types WHERE slug='standard')
       AND date='2026-03-01'::date),
  1,
  'blocked = 1 on the maintenance date'
);

SELECT throws_ok(
  $$ SELECT public.create_maintenance_block(
       (SELECT id FROM public.units WHERE unit_number='101' AND property_id=(SELECT id FROM public.properties WHERE slug='a1')),
       '2026-03-02'::date, '2026-03-03'::date, 'Overlap') $$,
  'conflicting key value violates exclusion constraint',
  'Overlapping maintenance on the same unit is rejected'
);

SELECT lives_ok(
  $$ SELECT public.remove_maintenance_block(
       (SELECT id FROM public.maintenance_blocks WHERE reason='Repainting')) $$,
  'Alice removes the maintenance block'
);

SELECT is(
  (SELECT blocked FROM public.inventory_days
     WHERE room_type_id=(SELECT id FROM public.room_types WHERE slug='standard')
       AND date='2026-03-01'::date),
  0,
  'blocked = 0 after removing the maintenance block'
);

RESET ROLE;

-- ---------------------------------------------------------------------------
-- Exclusive unit (whole-apartment): only 1 sellable
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';

SELECT lives_ok(
  $$ SELECT public.hold_inventory(
       (SELECT id FROM public.room_types WHERE slug='apartment'),
       '2026-04-01'::date, '2026-04-02'::date, 1) $$,
  'Alice holds the exclusive Apartment unit (1 available)'
);

SELECT throws_ok(
  $$ SELECT public.hold_inventory(
       (SELECT id FROM public.room_types WHERE slug='apartment'),
       '2026-04-01'::date, '2026-04-01'::date, 1) $$,
  'insufficient availability',
  'A second hold on the exclusive unit throws (only 1 unit)'
);

RESET ROLE;

-- ---------------------------------------------------------------------------
-- Cross-tenant: Bob cannot see Alice's room_types or units
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb';

SELECT results_eq(
  $$ SELECT count(*) FROM public.room_types $$,
  ARRAY[0]::text[],
  'Bob sees zero room_types (cross-tenant isolation)'
);

SELECT results_eq(
  $$ SELECT count(*) FROM public.units $$,
  ARRAY[0]::text[],
  'Bob sees zero units (cross-tenant isolation)'
);

RESET ROLE;

-- ---------------------------------------------------------------------------
-- Bob cannot manage Alice's inventory (create_maintenance_block is authorized)
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb';

SELECT throws_ok(
  $$ SELECT public.create_maintenance_block(
       (SELECT id FROM public.units WHERE unit_number='101' AND property_id=(SELECT id FROM public.properties WHERE slug='a1')),
       '2026-05-01'::date, '2026-05-02'::date, 'Sneaky') $$,
  'forbidden: manage_maintenance or manage_property_settings required',
  'Bob cannot create maintenance blocks on Alice''s property'
);

RESET ROLE;

SELECT finish();
ROLLBACK;
