-- ============================================================================
-- Netlodge Migration 0013
-- Server-authoritative price calculation + availability search
-- ============================================================================
-- Purpose:
--   The client NEVER determines the final booking price. calculate_price() is
--   the single source of truth for pricing; search_availability() wraps it for
--   the marketplace. Both are SECURITY DEFINER so they can read rate plans and
--   inventory for PUBLISHED properties regardless of the caller's org
--   membership (guests browse across organizations).
--
--   calculate_price resolves each night's rate by precedence:
--     1. nightly_rates (specific date)
--     2. seasonal_rates (date range)
--     3. weekend_rate_amount (if DOW in weekend_dow)
--     4. rate_plans.base_rate
--   then applies occupancy charges, discounts, and taxes. All money math is
--   integer (kobo); tax rates are basis points (750 = 7.5%).
--
-- Dependencies:
--   * 0012_rate_plans_pricing.sql (rate_plans, nightly_rates, seasonal_rates,
--     rate_plan_restrictions, discounts, taxes, rate_plan_org_id)
--   * 0011_inventory_days_functions.sql (inventory_days, active_unit_count)
--   * 0010_room_types_units_maintenance.sql (room_types, properties)
--
-- Rollback guidance:
--   DROP FUNCTION IF EXISTS public.search_availability(uuid, date, date, int, int);
--   DROP FUNCTION IF EXISTS public.calculate_price(uuid, date, date, int, int, text);
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. calculate_price(rate_plan_id, check_in, check_out, adults, children, discount_code)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.calculate_price(
  p_rate_plan_id uuid,
  p_check_in date,
  p_check_out date,
  p_adults int DEFAULT 2,
  p_children int DEFAULT 0,
  p_discount_code text DEFAULT NULL
)
RETURNS TABLE(
  rate_plan_id uuid,
  check_in date,
  check_out date,
  nights int,
  currency text,
  accommodation_subtotal bigint,
  extra_guest_total bigint,
  discount_amount bigint,
  tax_amount bigint,
  grand_total bigint,
  breakdown jsonb,
  errors text[]
)
LANGUAGE plpgsql
SECURITY DEFINER
STABLE
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE
  v_rp record;
  v_rt record;
  v_org_id uuid;
  v_property_status text;
  v_nights int;
  v_date date;
  v_rate bigint;
  v_extra_adults int;
  v_extra_charge bigint;
  v_nightly_total bigint;
  v_accom_subtotal bigint := 0;
  v_extra_total bigint := 0;
  v_breakdown jsonb := '[]'::jsonb;
  v_errors text[] := ARRAY[]::text[];
  v_disc record;
  v_discount_amount bigint := 0;
  v_tax_amount bigint := 0;
  v_taxable bigint;
  v_tax record;
  v_restr record;
  v_min_stay int;
  v_max_stay int;
  v_cta boolean := false;
  v_ctd boolean := false;
BEGIN
  -- Load rate plan + room type + org.
  SELECT rp.* INTO v_rp FROM public.rate_plans rp WHERE rp.id = p_rate_plan_id AND rp.is_active;
  IF v_rp.id IS NULL THEN
    v_errors := array_append(v_errors, 'rate plan not found or inactive');
    RETURN QUERY SELECT p_rate_plan_id, p_check_in, p_check_out, 0, 'NGN',
      0, 0, 0, 0, 0, '[]'::jsonb, v_errors;
    RETURN;
  END IF;

  SELECT rt.* INTO v_rt FROM public.room_types rt WHERE rt.id = v_rp.room_type_id;
  SELECT p.organization_id, p.status INTO v_org_id, v_property_status
    FROM public.properties p WHERE p.id = v_rt.property_id;
  IF v_property_status IS DISTINCT FROM 'published' THEN
    v_errors := array_append(v_errors, 'property is not published');
    RETURN QUERY SELECT p_rate_plan_id, p_check_in, p_check_out, 0, v_rp.currency::text,
      0, 0, 0, 0, 0, '[]'::jsonb, v_errors;
    RETURN;
  END IF;

  -- Validate inputs.
  IF p_check_out <= p_check_in THEN
    v_errors := array_append(v_errors, 'check-out must be after check-in');
  END IF;
  IF p_adults < 1 THEN
    v_errors := array_append(v_errors, 'at least one adult required');
  END IF;
  IF p_children < 0 THEN
    v_errors := array_append(v_errors, 'children cannot be negative');
  END IF;
  IF p_adults > v_rt.max_occupancy THEN
    v_errors := array_append(v_errors, 'adults exceed max occupancy');
  END IF;

  v_nights := p_check_out - p_check_in;

  -- Restrictions: date-scoped override for the check-in date, else defaults.
  SELECT min_stay_nights, max_stay_nights, closed_to_arrival, closed_to_departure
    INTO v_min_stay, v_max_stay, v_cta, v_ctd
    FROM public.rate_plan_restrictions
    WHERE rate_plan_id = p_rate_plan_id
      AND p_check_in BETWEEN start_date AND end_date
    LIMIT 1;
  v_min_stay := COALESCE(v_min_stay, v_rp.min_stay_nights);
  v_max_stay := COALESCE(v_max_stay, v_rp.max_stay_nights);

  IF v_nights < v_min_stay THEN
    v_errors := array_append(v_errors, 'minimum stay is ' || v_min_stay || ' nights');
  END IF;
  IF v_max_stay IS NOT NULL AND v_nights > v_max_stay THEN
    v_errors := array_append(v_errors, 'maximum stay is ' || v_max_stay || ' nights');
  END IF;
  IF v_cta THEN
    v_errors := array_append(v_errors, 'closed to arrival on ' || p_check_in);
  END IF;
  IF v_ctd THEN
    v_errors := array_append(v_errors, 'closed to departure on ' || p_check_out);
  END IF;

  -- Per-night rate resolution.
  v_date := p_check_in;
  WHILE v_date < p_check_out LOOP
    v_rate := NULL;
    -- 1. nightly_rates (specific date)
    SELECT nr.rate INTO v_rate FROM public.nightly_rates nr
      WHERE nr.rate_plan_id = p_rate_plan_id AND nr.date = v_date;
    -- 2. seasonal_rates (date range)
    IF v_rate IS NULL THEN
      SELECT sr.rate INTO v_rate FROM public.seasonal_rates sr
        WHERE sr.rate_plan_id = p_rate_plan_id
          AND v_date BETWEEN sr.start_date AND sr.end_date
        ORDER BY sr.created_at LIMIT 1;
    END IF;
    -- 3. weekend_rate_amount
    IF v_rate IS NULL AND v_rp.weekend_rate_amount IS NOT NULL
       AND extract(dow FROM v_date)::int = ANY(v_rp.weekend_dow) THEN
      v_rate := v_rp.weekend_rate_amount;
    END IF;
    -- 4. base_rate fallback
    IF v_rate IS NULL THEN
      v_rate := v_rp.base_rate;
    END IF;

    -- Occupancy charges.
    v_extra_adults := GREATEST(p_adults - v_rp.base_occupancy, 0);
    v_extra_charge := v_extra_adults * v_rp.extra_adult_charge
                    + p_children * v_rp.extra_child_charge;
    v_nightly_total := v_rate + v_extra_charge;
    v_accom_subtotal := v_accom_subtotal + v_nightly_total;
    v_extra_total := v_extra_total + v_extra_charge;

    v_breakdown := v_breakdown || jsonb_build_array(jsonb_build_object(
      'date', to_char(v_date, 'YYYY-MM-DD'),
      'rate', v_rate,
      'extra_adults', v_extra_adults,
      'extra_charge', v_extra_charge,
      'nightly_total', v_nightly_total,
      'is_weekend', (extract(dow FROM v_date)::int = ANY(v_rp.weekend_dow))
    ));

    v_date := v_date + 1;
  END LOOP;

  -- Discount.
  IF p_discount_code IS NOT NULL THEN
    SELECT d.* INTO v_disc FROM public.discounts d
      WHERE d.organization_id = v_org_id
        AND d.code = p_discount_code
        AND d.is_active
        AND (d.start_date IS NULL OR p_check_in >= d.start_date)
        AND (d.end_date IS NULL OR p_check_in <= d.end_date)
        AND (d.max_uses IS NULL OR d.uses_count < d.max_uses);
    IF v_disc.id IS NOT NULL THEN
      IF v_disc.discount_type = 'percent' THEN
        v_discount_amount := (v_accom_subtotal * v_disc.value) / 10000;
      ELSE
        v_discount_amount := LEAST(v_disc.value, v_accom_subtotal);
      END IF;
    ELSE
      v_errors := array_append(v_errors, 'invalid or expired discount code');
    END IF;
  END IF;

  -- Taxes (integer math: taxable * rate_bps / 10000).
  v_taxable := v_accom_subtotal - v_discount_amount;
  FOR v_tax IN SELECT t.* FROM public.taxes t
                 WHERE t.organization_id = v_org_id AND t.is_active
                 ORDER BY t.sort_order
  LOOP
    IF NOT v_tax.is_inclusive THEN
      v_tax_amount := v_tax_amount + (v_taxable * v_tax.rate_bps) / 10000;
    END IF;
  END LOOP;

  RETURN QUERY SELECT
    p_rate_plan_id,
    p_check_in,
    p_check_out,
    v_nights,
    v_rp.currency::text,
    v_accom_subtotal,
    v_extra_total,
    v_discount_amount,
    v_tax_amount,
    v_accom_subtotal - v_discount_amount + v_tax_amount,
    v_breakdown,
    v_errors;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.calculate_price(uuid, date, date, int, int, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.calculate_price(uuid, date, date, int, int, text) TO authenticated;

-- ----------------------------------------------------------------------------
-- 2. search_availability(property_id, check_in, check_out, adults, children)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.search_availability(
  p_property_id uuid,
  p_check_in date,
  p_check_out date,
  p_adults int DEFAULT 2,
  p_children int DEFAULT 0
)
RETURNS TABLE(
  room_type_id uuid,
  room_type_name text,
  rate_plan_id uuid,
  rate_plan_name text,
  available_units int,
  grand_total bigint,
  currency text,
  breakdown jsonb,
  errors text[]
)
LANGUAGE plpgsql
SECURITY DEFINER
STABLE
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE
  v_rt record;
  v_rp record;
  v_date date;
  v_avail int;
  v_min_avail int;
  v_active int;
  v_price record;
BEGIN
  -- Only published properties appear in marketplace search.
  IF NOT EXISTS (SELECT 1 FROM public.properties p
                 WHERE p.id = p_property_id AND p.status = 'published') THEN
    RETURN;
  END IF;

  FOR v_rt IN SELECT rt.* FROM public.room_types rt
                WHERE rt.property_id = p_property_id
                ORDER BY rt.sort_order, rt.name
  LOOP
    -- Compute min available across the stay (missing inventory row = full).
    v_min_avail := 2147483647;
    v_date := p_check_in;
    v_active := public.active_unit_count(v_rt.id);
    WHILE v_date < p_check_out LOOP
      SELECT (total - held - booked - blocked) INTO v_avail
        FROM public.inventory_days
        WHERE room_type_id = v_rt.id AND date = v_date;
      v_avail := COALESCE(v_avail, v_active);
      IF v_avail < v_min_avail THEN v_min_avail := v_avail; END IF;
      v_date := v_date + 1;
    END LOOP;

    -- Only include room types with at least 1 unit available every night.
    IF v_min_avail >= 1 THEN
      FOR v_rp IN SELECT rp.* FROM public.rate_plans rp
                    WHERE rp.room_type_id = v_rt.id AND rp.is_active
                    ORDER BY rp.sort_order, rp.base_rate
      LOOP
        SELECT * INTO v_price FROM public.calculate_price(
          v_rp.id, p_check_in, p_check_out, p_adults, p_children, NULL);
        RETURN QUERY SELECT
          v_rt.id, v_rt.name,
          v_rp.id, v_rp.name,
          v_min_avail,
          v_price.grand_total,
          v_price.currency,
          v_price.breakdown,
          v_price.errors;
      END LOOP;
    END IF;
  END LOOP;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.search_availability(uuid, date, date, int, int) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.search_availability(uuid, date, date, int, int) TO authenticated, anon;

-- ----------------------------------------------------------------------------
-- 3. Sanity check
-- ----------------------------------------------------------------------------
SELECT '0013 calculate_price + search_availability installed' AS migration;
