-- ============================================================================
-- Netlodge RLS tests — Phase 6 (pricing & availability engine)
-- ============================================================================
-- Run with:  supabase db reset && supabase test   (requires Docker)
--
-- Scenario:
--   Org A — alice (owner); property A1 (set to published for search);
--   room_type "Standard" (3 units); rate_plan "Standard Rate"
--     base_rate=1,000,000 kobo (₦10,000), base_occupancy=2,
--     extra_adult_charge=200,000, extra_child_charge=100,000,
--     weekend_rate=1,500,000 (Sat/Sun), min_stay=2 nights, NGN
--   nightly_rates override: 2026-03-10 = 1,200,000
--   seasonal_rates: 2026-04-01..2026-04-30 = 1,300,000
--   tax: 7.5% (750 bps), not inclusive
--   discount: SAVE10 = 10% (1000 bps)
--
-- Proves: weekday/weekend/seasonal/nightly precedence, occupancy charges,
--   child pricing, min-stay errors, discount, tax, currency, leap-year dates,
--   availability search (available + sold-out), and pricing consistency.
-- ============================================================================

BEGIN;
SELECT plan(30);

-- ---------------------------------------------------------------------------
-- Fixtures
-- ---------------------------------------------------------------------------
INSERT INTO auth.users (id, instance_id, aud, role, email,
                        encrypted_password, email_confirmed_at, raw_app_meta_data,
                        raw_user_meta_data, created_at, updated_at)
VALUES
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '00000000-0000-0000-0000-000000000000',
   'authenticated','authenticated','alice@example.com',
   crypt('password123', gen_salt('bf')), now(), '{}'::jsonb,
   '{"full_name":"Alice"}'::jsonb, now(), now());

SELECT has_table('public', 'rate_plans', 'rate_plans table exists');
SELECT has_table('public', 'nightly_rates', 'nightly_rates table exists');
SELECT has_table('public', 'seasonal_rates', 'seasonal_rates table exists');
SELECT has_table('public', 'discounts', 'discounts table exists');
SELECT has_table('public', 'taxes', 'taxes table exists');

-- Alice sets up Org A, property, room type, 3 units, rate plan, pricing rules.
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
SELECT lives_ok(
  $$ INSERT INTO public.room_types (property_id, name, slug, max_occupancy, max_adults, max_children, bed_configuration, default_price_amount)
     SELECT id, 'Standard', 'standard', 4, 4, 2, '1 Queen', 1000000
     FROM public.properties WHERE slug='a1' $$,
  'Alice creates room_type Standard'
);
SELECT lives_ok(
  $$ INSERT INTO public.units (room_type_id, property_id, unit_number)
     SELECT rt.id, p.id, g::text FROM public.room_types rt, public.properties p,
          generate_series(101, 103) g
     WHERE rt.slug='standard' AND p.slug='a1' $$,
  'Alice creates 3 units'
);
SELECT lives_ok(
  $$ INSERT INTO public.rate_plans (room_type_id, name, slug, plan_type, base_rate, base_occupancy, extra_adult_charge, extra_child_charge, weekend_rate_amount, weekend_dow, min_stay_nights, currency)
     SELECT rt.id, 'Standard Rate', 'standard-rate', 'refundable', 1000000, 2, 200000, 100000, 1500000, '{6,0}', 2, 'NGN'
     FROM public.room_types rt WHERE rt.slug='standard' $$,
  'Alice creates rate_plan Standard Rate'
);
SELECT lives_ok(
  $$ INSERT INTO public.nightly_rates (rate_plan_id, date, rate)
     SELECT rp.id, '2026-03-10'::date, 1200000 FROM public.rate_plans rp WHERE rp.slug='standard-rate' $$,
  'Alice sets a nightly rate override for 2026-03-10'
);
SELECT lives_ok(
  $$ INSERT INTO public.seasonal_rates (rate_plan_id, name, start_date, end_date, rate)
     SELECT rp.id, 'Peak', '2026-04-01'::date, '2026-04-30'::date, 1300000 FROM public.rate_plans rp WHERE rp.slug='standard-rate' $$,
  'Alice sets a seasonal rate for April 2026'
);
SELECT lives_ok(
  $$ INSERT INTO public.taxes (organization_id, name, rate_bps, applies_to, is_inclusive)
     SELECT id, 'VAT', 750, 'accommodation', false FROM public.organizations WHERE slug='org-a' $$,
  'Alice sets a 7.5% VAT tax'
);
SELECT lives_ok(
  $$ INSERT INTO public.discounts (organization_id, code, discount_type, value)
     SELECT id, 'SAVE10', 'percent', 1000 FROM public.organizations WHERE slug='org-a' $$,
  'Alice creates a 10% discount code SAVE10'
);

RESET ROLE;

-- Publish the property (platform-admin action; done as superuser for the test).
UPDATE public.properties SET status = 'published'
  WHERE slug = 'a1';

-- ---------------------------------------------------------------------------
-- Test 6: weekday pricing — 2 nights Mon→Wed, 2 adults
--   Mar 2 (Mon) + Mar 3 (Tue) = 2 * 1,000,000 = 2,000,000
--   tax 7.5% on 2,000,000 = 150,000 ; grand = 2,150,000
-- ---------------------------------------------------------------------------
SELECT is(
  (SELECT grand_total FROM public.calculate_price(
     (SELECT id FROM public.rate_plans WHERE slug='standard-rate'),
     '2026-03-02'::date, '2026-03-04'::date, 2, 0, NULL)),
  2150000::bigint,
  'Weekday 2-night stay: grand_total = 2,150,000 (2M accom + 150k tax)'
);

SELECT is(
  (SELECT array_length(errors, 1) FROM public.calculate_price(
     (SELECT id FROM public.rate_plans WHERE slug='standard-rate'),
     '2026-03-02'::date, '2026-03-04'::date, 2, 0, NULL)),
  NULL::int,
  'Weekday 2-night stay has no errors (min_stay=2 satisfied)'
);

-- ---------------------------------------------------------------------------
-- Test 7: weekend pricing — Sat→Mon (2 weekend nights)
--   Mar 7 (Sat) + Mar 8 (Sun) = 2 * 1,500,000 = 3,000,000
-- ---------------------------------------------------------------------------
SELECT is(
  (SELECT accommodation_subtotal FROM public.calculate_price(
     (SELECT id FROM public.rate_plans WHERE slug='standard-rate'),
     '2026-03-07'::date, '2026-03-09'::date, 2, 0, NULL)),
  3000000::bigint,
  'Weekend 2-night stay: accommodation = 3,000,000 (weekend rate)'
);

-- ---------------------------------------------------------------------------
-- Test 8: seasonal pricing — Apr 1→3 (2 nights at seasonal 1,300,000)
-- ---------------------------------------------------------------------------
SELECT is(
  (SELECT accommodation_subtotal FROM public.calculate_price(
     (SELECT id FROM public.rate_plans WHERE slug='standard-rate'),
     '2026-04-01'::date, '2026-04-03'::date, 2, 0, NULL)),
  2600000::bigint,
  'Seasonal 2-night stay: accommodation = 2,600,000 (seasonal rate)'
);

-- ---------------------------------------------------------------------------
-- Test 9: nightly override + min-stay violation — Mar 10→11 (1 night)
--   nightly rate 1,200,000; nights=1 < min_stay 2 → error
-- ---------------------------------------------------------------------------
SELECT is(
  (SELECT (breakdown->0->>'rate')::bigint FROM public.calculate_price(
     (SELECT id FROM public.rate_plans WHERE slug='standard-rate'),
     '2026-03-10'::date, '2026-03-11'::date, 2, 0, NULL)),
  1200000::bigint,
  'Nightly override: rate for 2026-03-10 = 1,200,000 (overrides base/weekend/seasonal)'
);

SELECT ok(
  (SELECT array_to_string(errors, ',') FROM public.calculate_price(
     (SELECT id FROM public.rate_plans WHERE slug='standard-rate'),
     '2026-03-10'::date, '2026-03-11'::date, 2, 0, NULL))
    LIKE '%minimum stay%',
  '1-night stay with min_stay=2 produces a minimum-stay error'
);

-- ---------------------------------------------------------------------------
-- Test 10: occupancy — 3 adults (1 extra) for 2 nights
--   extra = 1 * 200,000 * 2 = 400,000 ; accom = 2,000,000 + 400,000 = 2,400,000
-- ---------------------------------------------------------------------------
SELECT is(
  (SELECT extra_guest_total FROM public.calculate_price(
     (SELECT id FROM public.rate_plans WHERE slug='standard-rate'),
     '2026-03-02'::date, '2026-03-04'::date, 3, 0, NULL)),
  400000::bigint,
  '3 adults (1 extra): extra_guest_total = 400,000'
);

-- ---------------------------------------------------------------------------
-- Test 11: child pricing — 2 adults + 1 child for 2 nights
--   extra_child = 1 * 100,000 * 2 = 200,000 ; accom = 2,200,000
-- ---------------------------------------------------------------------------
SELECT is(
  (SELECT accommodation_subtotal FROM public.calculate_price(
     (SELECT id FROM public.rate_plans WHERE slug='standard-rate'),
     '2026-03-02'::date, '2026-03-04'::date, 2, 1, NULL)),
  2200000::bigint,
  '2 adults + 1 child: accommodation = 2,200,000 (base + child charge)'
);

-- ---------------------------------------------------------------------------
-- Test 13: discount — SAVE10 (10%) on 2-night weekday stay
--   accom=2,000,000; discount=200,000; taxable=1,800,000; tax=135,000; grand=1,935,000
-- ---------------------------------------------------------------------------
SELECT is(
  (SELECT grand_total FROM public.calculate_price(
     (SELECT id FROM public.rate_plans WHERE slug='standard-rate'),
     '2026-03-02'::date, '2026-03-04'::date, 2, 0, 'SAVE10')),
  1935000::bigint,
  '10% discount: grand_total = 1,935,000 (2M - 200k discount + 135k tax)'
);

-- ---------------------------------------------------------------------------
-- Test 14: currency — a USD rate plan returns currency USD
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
INSERT INTO public.rate_plans (room_type_id, name, slug, plan_type, base_rate, currency, base_occupancy)
SELECT rt.id, 'USD Rate', 'usd-rate', 'room_only', 5000, 'USD', 2
FROM public.room_types rt WHERE rt.slug='standard';
RESET ROLE;

SELECT is(
  (SELECT currency FROM public.calculate_price(
     (SELECT id FROM public.rate_plans WHERE slug='usd-rate'),
     '2026-03-02'::date, '2026-03-04'::date, 2, 0, NULL)),
  'USD',
  'USD rate plan returns currency = USD'
);

-- ---------------------------------------------------------------------------
-- Test 17: consistency — same inputs produce the same grand_total twice
-- ---------------------------------------------------------------------------
SELECT is(
  (SELECT grand_total FROM public.calculate_price(
     (SELECT id FROM public.rate_plans WHERE slug='standard-rate'),
     '2026-03-02'::date, '2026-03-04'::date, 2, 0, NULL)),
  (SELECT grand_total FROM public.calculate_price(
     (SELECT id FROM public.rate_plans WHERE slug='standard-rate'),
     '2026-03-02'::date, '2026-03-04'::date, 2, 0, NULL)),
  'Pricing consistency: same request produces the same total'
);

-- ---------------------------------------------------------------------------
-- Test 18: leap year — Feb 29 2028 (2028 is a leap year), 1 night
-- ---------------------------------------------------------------------------
SELECT is(
  (SELECT nights FROM public.calculate_price(
     (SELECT id FROM public.rate_plans WHERE slug='standard-rate'),
     '2028-02-29'::date, '2028-03-01'::date, 2, 0, NULL)),
  1,
  'Leap year: Feb 29 2028 is handled (1 night)'
);

-- ---------------------------------------------------------------------------
-- Test 15: search_availability — published property with available inventory
-- ---------------------------------------------------------------------------
SELECT results_eq(
  $$ SELECT count(*) FROM public.search_availability(
       (SELECT id FROM public.properties WHERE slug='a1'),
       '2026-03-02'::date, '2026-03-04'::date, 2, 0) $$,
  ARRAY[2]::text[],
  'search_availability returns 2 rate plans (Standard Rate + USD Rate) for available dates'
);

-- ---------------------------------------------------------------------------
-- Test 16: search_availability — sold-out inventory returns nothing
--   Hold all 3 units for Mar 2-4; search returns 0 rows.
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
SELECT lives_ok(
  $$ SELECT public.hold_inventory(
       (SELECT id FROM public.room_types WHERE slug='standard'),
       '2026-03-02'::date, '2026-03-03'::date, 3) $$,
  'Hold all 3 Standard units for Mar 2-3 (sold out)'
);
RESET ROLE;

SELECT results_eq(
  $$ SELECT count(*) FROM public.search_availability(
       (SELECT id FROM public.properties WHERE slug='a1'),
       '2026-03-02'::date, '2026-03-04'::date, 2, 0) $$,
  ARRAY[0]::text[],
  'search_availability returns 0 rows when inventory is sold out'
);

-- ---------------------------------------------------------------------------
-- Test: search on a non-published property returns nothing
-- ---------------------------------------------------------------------------
UPDATE public.properties SET status = 'draft' WHERE slug = 'a1';

SELECT results_eq(
  $$ SELECT count(*) FROM public.search_availability(
       (SELECT id FROM public.properties WHERE slug='a1'),
       '2026-05-02'::date, '2026-05-04'::date, 2, 0) $$,
  ARRAY[0]::text[],
  'search_availability returns nothing for a non-published property'
);

SELECT finish();
ROLLBACK;
