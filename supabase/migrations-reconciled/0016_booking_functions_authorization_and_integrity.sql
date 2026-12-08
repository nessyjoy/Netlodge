-- ============================================================================
-- Netlodge Migration 0015
-- Booking transaction functions (create/confirm/cancel/expire/check-in/out)
-- ============================================================================
-- Purpose:
--   The booking engine's trusted functions. All are SECURITY DEFINER and use
--   the inventory hold/confirm/release functions (row-locked) so two
--   simultaneous guests cannot both reserve the last room.
--
--   create_booking:
--     1. idempotency check (user_id + key)
--     2. validate property published + dates
--     3. recalculate price via calculate_price (server-authoritative)
--     4. hold_inventory (SELECT FOR UPDATE — serializes concurrency)
--     5. insert booking + items + nights (snapshot) + guests + idempotency key
--     6. status = awaiting_payment, hold_expires_at = now + TTL
--
--   The price is snapshotted: booking_nights stores immutable per-night rates.
--   A later rate-plan change does NOT alter the booking.
--
-- Dependencies:
--   * 0014_bookings_tables.sql (bookings, booking_items, booking_nights, etc.)
--   * 0013_pricing_availability_functions.sql (calculate_price)
--   * 0011_inventory_days_functions.sql (hold/confirm/release_inventory)
--
-- Rollback guidance:
--   DROP FUNCTION IF EXISTS public.mark_no_show(uuid);
--   DROP FUNCTION IF EXISTS public.check_out_booking(uuid);
--   DROP FUNCTION IF EXISTS public.check_in_booking(uuid);
--   DROP FUNCTION IF EXISTS public.release_expired_holds();
--   DROP FUNCTION IF EXISTS public.cancel_booking(uuid, text);
--   DROP FUNCTION IF EXISTS public.confirm_booking(uuid);
--   DROP FUNCTION IF EXISTS public.create_booking(text, uuid, uuid, uuid, date, date, int, int, text, text, text, text, int);
--   DROP SEQUENCE IF EXISTS public.booking_reference_seq;
-- ============================================================================

-- Sequence for human-readable booking references.
CREATE SEQUENCE IF NOT EXISTS public.booking_reference_seq START 1;

-- ----------------------------------------------------------------------------
-- 1. create_booking — the idempotent, transactional booking creator
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.create_booking(
  p_idempotency_key text,
  p_property_id uuid,
  p_room_type_id uuid,
  p_rate_plan_id uuid,
  p_check_in date,
  p_check_out date,
  p_adults int,
  p_children int DEFAULT 0,
  p_discount_code text DEFAULT NULL,
  p_guest_name text DEFAULT NULL,
  p_guest_email text DEFAULT NULL,
  p_guest_phone text DEFAULT NULL,
  p_hold_ttl_minutes int DEFAULT 15
)
RETURNS TABLE(booking_id uuid, reference text, grand_total bigint, currency text, status text, errors text[])
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_existing_booking_id uuid;
  v_existing record;
  v_property record;
  v_room_type record;
  v_rate_plan record;
  v_org_id uuid;
  v_price record;
  v_booking_id uuid;
  v_reference text;
  v_item_id uuid;
  v_night jsonb;
  v_hold_end date;
  v_errors text[] := ARRAY[]::text[];
BEGIN
  IF v_uid IS NULL THEN
    v_errors := array_append(v_errors, 'unauthenticated');
    RETURN QUERY SELECT NULL::uuid, NULL::text, 0::bigint, 'NGN'::text, NULL::text, v_errors;
    RETURN;
  END IF;

  IF p_idempotency_key IS NULL OR char_length(p_idempotency_key) NOT BETWEEN 8 AND 128 THEN
    RAISE EXCEPTION 'idempotency key must be 8–128 characters';
  END IF;
  IF p_hold_ttl_minutes IS NULL OR p_hold_ttl_minutes NOT BETWEEN 1 AND 60 THEN
    RAISE EXCEPTION 'hold TTL must be between 1 and 60 minutes';
  END IF;
  IF p_guest_email IS NULL OR position('@' in p_guest_email) < 2 THEN
    RAISE EXCEPTION 'valid guest email required';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(v_uid::text || ':' || p_idempotency_key, 0));

  -- 1. Idempotency: if this (user, key) already produced a booking, return it.
  SELECT bik.booking_id INTO v_existing_booking_id
    FROM public.booking_idempotency_keys bik
    WHERE bik.user_id = v_uid AND bik.key = p_idempotency_key;
  IF v_existing_booking_id IS NOT NULL THEN
    SELECT id, reference, grand_total, currency::text, status INTO v_existing
      FROM public.bookings WHERE id = v_existing_booking_id;
    RETURN QUERY SELECT v_existing.id, v_existing.reference, v_existing.grand_total,
      v_existing.currency, v_existing.status, ARRAY[]::text[];
    RETURN;
  END IF;

  -- 2. Validate.
  SELECT * INTO v_property FROM public.properties
    WHERE id = p_property_id AND status = 'published' FOR SHARE;
  IF v_property.id IS NULL THEN
    v_errors := array_append(v_errors, 'property not found or not published');
  END IF;

  SELECT * INTO v_room_type FROM public.room_types
    WHERE id = p_room_type_id AND property_id = p_property_id FOR SHARE;
  IF v_room_type.id IS NULL THEN
    v_errors := array_append(v_errors, 'room type not found in this property');
  END IF;

  SELECT * INTO v_rate_plan FROM public.rate_plans
    WHERE id = p_rate_plan_id AND room_type_id = p_room_type_id AND is_active FOR SHARE;
  IF v_rate_plan.id IS NULL THEN
    v_errors := array_append(v_errors, 'rate plan not found or inactive');
  END IF;

  IF p_check_in < current_date THEN
    v_errors := array_append(v_errors, 'check-in cannot be in the past');
  END IF;
  IF p_check_out - p_check_in > 365 THEN
    v_errors := array_append(v_errors, 'stay cannot exceed 365 nights');
  END IF;
  IF p_check_out <= p_check_in THEN
    v_errors := array_append(v_errors, 'check-out must be after check-in');
  END IF;
  IF p_adults < 1 THEN
    v_errors := array_append(v_errors, 'at least one adult required');
  END IF;
  IF p_guest_name IS NULL OR char_length(p_guest_name) < 2 THEN
    v_errors := array_append(v_errors, 'guest name required');
  END IF;

  IF array_length(v_errors, 1) IS NOT NULL THEN
    RETURN QUERY SELECT NULL::uuid, NULL::text, 0::bigint, 'NGN'::text, NULL::text, v_errors;
    RETURN;
  END IF;

  v_org_id := v_property.organization_id;

  -- 3. Recalculate price (server-authoritative; the client never sets the price).
  SELECT * INTO v_price FROM public.calculate_price(
    p_rate_plan_id, p_check_in, p_check_out, p_adults, p_children, p_discount_code);
  IF array_length(v_price.errors, 1) IS NOT NULL THEN
    RETURN QUERY SELECT NULL::uuid, NULL::text, 0::bigint, v_price.currency::text, NULL::text, v_price.errors;
    RETURN;
  END IF;

  -- 4. Hold inventory (row-locked; throws if insufficient — caught below).
  v_hold_end := p_check_out - 1;
  BEGIN
    PERFORM public.hold_inventory(p_room_type_id, p_check_in, v_hold_end, 1);
  EXCEPTION WHEN OTHERS THEN
    v_errors := array_append(v_errors, 'insufficient availability for the selected dates');
    RETURN QUERY SELECT NULL::uuid, NULL::text, 0::bigint, v_price.currency::text, NULL::text, v_errors;
    RETURN;
  END;

  -- 5. Create the booking + snapshot.
  v_reference := 'NET-' || lpad(nextval('public.booking_reference_seq')::text, 8, '0');

  INSERT INTO public.bookings (
    reference, property_id, organization_id, guest_user_id,
    room_type_id, room_type_name, rate_plan_id, rate_plan_name, plan_type, is_refundable,
    check_in, check_out, nights, adults, children,
    currency, accommodation_total, extra_guest_total, discount_amount, tax_amount,
    grand_total, price_breakdown, cancellation_terms,
    status, hold_expires_at
  ) VALUES (
    v_reference, p_property_id, v_org_id, v_uid,
    p_room_type_id, v_room_type.name, p_rate_plan_id, v_rate_plan.name, v_rate_plan.plan_type, v_rate_plan.is_refundable,
    p_check_in, p_check_out, v_price.nights, p_adults, p_children,
    v_price.currency::public.currency_code, v_price.accommodation_subtotal, v_price.extra_guest_total,
    v_price.discount_amount, v_price.tax_amount, v_price.grand_total, v_price.breakdown, NULL,
    'awaiting_payment', now() + (p_hold_ttl_minutes || ' minutes')::interval
  )
  RETURNING id INTO v_booking_id;

  -- Booking item.
  INSERT INTO public.booking_items (booking_id, room_type_id, room_type_name, rate_plan_id, rate_plan_name, plan_type, is_refundable, quantity)
  VALUES (v_booking_id, p_room_type_id, v_room_type.name, p_rate_plan_id, v_rate_plan.name, v_rate_plan.plan_type, v_rate_plan.is_refundable, 1)
  RETURNING id INTO v_item_id;

  -- Booking nights (immutable snapshot from the price breakdown).
  FOR v_night IN SELECT jsonb_array_elements(v_price.breakdown) LOOP
    INSERT INTO public.booking_nights (booking_id, booking_item_id, night_date, rate, extra_charge, nightly_total, is_weekend)
    VALUES (
      v_booking_id, v_item_id,
      (v_night->>'date')::date,
      (v_night->>'rate')::bigint,
      (v_night->>'extra_charge')::bigint,
      (v_night->>'nightly_total')::bigint,
      (v_night->>'is_weekend')::boolean
    );
  END LOOP;

  -- Lead guest.
  INSERT INTO public.booking_guests (booking_id, name, email, phone, is_primary)
  VALUES (v_booking_id, p_guest_name, p_guest_email, p_guest_phone, true);

  -- Idempotency key.
  INSERT INTO public.booking_idempotency_keys (key, user_id, booking_id)
  VALUES (p_idempotency_key, v_uid, v_booking_id);

  -- Initial status event (null -> awaiting_payment).
  INSERT INTO public.booking_status_events (booking_id, from_status, to_status, actor_id)
  VALUES (v_booking_id, NULL, 'awaiting_payment', v_uid);

  RETURN QUERY SELECT v_booking_id, v_reference, v_price.grand_total, v_price.currency::text, 'awaiting_payment'::text, ARRAY[]::text[];
END;
$$;
REVOKE EXECUTE ON FUNCTION public.create_booking(text, uuid, uuid, uuid, date, date, int, int, text, text, text, text, int) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.create_booking(text, uuid, uuid, uuid, date, date, int, int, text, text, text, text, int) TO authenticated;

-- ----------------------------------------------------------------------------
-- 2. confirm_booking — held -> booked; awaiting_payment -> confirmed
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.confirm_booking(p_booking_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE
  v_row record;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;

  SELECT * INTO v_row FROM public.bookings
    WHERE id = p_booking_id FOR UPDATE;

  IF v_row.id IS NULL THEN RAISE EXCEPTION 'booking not found'; END IF;
  IF v_row.status <> 'awaiting_payment' THEN
    RAISE EXCEPTION 'only awaiting_payment bookings can be confirmed (current: %)', v_row.status;
  END IF;
  IF v_row.hold_expires_at IS NOT NULL AND v_row.hold_expires_at < now() THEN
    RAISE EXCEPTION 'hold has expired';
  END IF;

  -- Move held -> booked inventory.
  PERFORM public.confirm_hold(v_row.room_type_id, v_row.check_in, v_row.check_out - 1, 1);

  PERFORM set_config('netlodge.bypass_guard', 'true', true);
  UPDATE public.bookings
    SET status = 'confirmed', confirmed_at = now()
    WHERE id = p_booking_id;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.confirm_booking(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.confirm_booking(uuid) TO service_role;

-- ----------------------------------------------------------------------------
-- 3. cancel_booking — release inventory; awaiting_payment|confirmed -> cancelled
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.cancel_booking(p_booking_id uuid, p_reason text DEFAULT NULL)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE
  v_row record;
  v_is_guest boolean;
  v_can_manage boolean;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;

  SELECT * INTO v_row FROM public.bookings WHERE id = p_booking_id FOR UPDATE;
  IF v_row.id IS NULL THEN RAISE EXCEPTION 'booking not found'; END IF;

  -- Authorization: the guest who booked, or staff with manage_reservations.
  v_is_guest := (v_row.guest_user_id = auth.uid());
  v_can_manage := public.has_property_permission(v_row.property_id, 'manage_reservations');
  IF NOT v_is_guest AND NOT v_can_manage AND NOT public.is_platform_admin() THEN
    RAISE EXCEPTION 'forbidden: not authorized to cancel this booking';
  END IF;

  IF v_row.status NOT IN ('awaiting_payment', 'confirmed') THEN
    RAISE EXCEPTION 'only awaiting_payment or confirmed bookings can be cancelled (current: %)', v_row.status;
  END IF;

  -- Release inventory (held if awaiting_payment, booked if confirmed).
  IF v_row.status = 'awaiting_payment' THEN
    PERFORM public.release_hold(v_row.room_type_id, v_row.check_in, v_row.check_out - 1, 1);
  ELSE
    PERFORM public.release_booking(v_row.room_type_id, v_row.check_in, v_row.check_out - 1, 1);
  END IF;

  PERFORM set_config('netlodge.bypass_guard', 'true', true);
  UPDATE public.bookings
    SET status = 'cancelled', cancelled_at = now()
    WHERE id = p_booking_id;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.cancel_booking(uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.cancel_booking(uuid, text) TO authenticated;

-- ----------------------------------------------------------------------------
-- 4. release_expired_holds — awaiting_payment + past hold_expires_at -> expired
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.release_expired_holds()
RETURNS int
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE
  v_count int := 0;
  v_row record;
BEGIN
  FOR v_row IN SELECT * FROM public.bookings
    WHERE status = 'awaiting_payment'
      AND hold_expires_at IS NOT NULL
      AND hold_expires_at < now()
    FOR UPDATE SKIP LOCKED
  LOOP
    PERFORM public.release_hold(v_row.room_type_id, v_row.check_in, v_row.check_out - 1, 1);
    PERFORM set_config('netlodge.bypass_guard', 'true', true);
    UPDATE public.bookings SET status = 'expired' WHERE id = v_row.id;
    v_count := v_count + 1;
  END LOOP;
  RETURN v_count;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.release_expired_holds() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.release_expired_holds() TO service_role;
GRANT EXECUTE ON FUNCTION public.release_expired_holds() TO service_role;

-- ----------------------------------------------------------------------------
-- 5. check_in_booking — confirmed -> checked_in (staff)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.check_in_booking(p_booking_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_row record;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  SELECT * INTO v_row FROM public.bookings WHERE id = p_booking_id FOR UPDATE;
  IF v_row.id IS NULL THEN RAISE EXCEPTION 'booking not found'; END IF;
  IF NOT public.has_org_permission(v_row.organization_id, 'manage_reservations') AND NOT public.is_platform_admin() THEN
    RAISE EXCEPTION 'forbidden: manage_reservations required';
  END IF;
  IF v_row.status <> 'confirmed' THEN
    RAISE EXCEPTION 'only confirmed bookings can be checked in (current: %)', v_row.status;
  END IF;
  PERFORM set_config('netlodge.bypass_guard', 'true', true);
  UPDATE public.bookings SET status = 'checked_in', checked_in_at = now() WHERE id = p_booking_id;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.check_in_booking(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.check_in_booking(uuid) TO authenticated;

-- ----------------------------------------------------------------------------
-- 6. check_out_booking — checked_in -> checked_out (staff)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.check_out_booking(p_booking_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_row record;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  SELECT * INTO v_row FROM public.bookings WHERE id = p_booking_id FOR UPDATE;
  IF v_row.id IS NULL THEN RAISE EXCEPTION 'booking not found'; END IF;
  IF NOT public.has_org_permission(v_row.organization_id, 'manage_reservations') AND NOT public.is_platform_admin() THEN
    RAISE EXCEPTION 'forbidden: manage_reservations required';
  END IF;
  IF v_row.status <> 'checked_in' THEN
    RAISE EXCEPTION 'only checked_in bookings can be checked out (current: %)', v_row.status;
  END IF;
  PERFORM set_config('netlodge.bypass_guard', 'true', true);
  UPDATE public.bookings SET status = 'checked_out', checked_out_at = now() WHERE id = p_booking_id;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.check_out_booking(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.check_out_booking(uuid) TO authenticated;

-- ----------------------------------------------------------------------------
-- 7. mark_no_show — checked_in -> no_show (staff)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.mark_no_show(p_booking_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_row record;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  SELECT * INTO v_row FROM public.bookings WHERE id = p_booking_id FOR UPDATE;
  IF v_row.id IS NULL THEN RAISE EXCEPTION 'booking not found'; END IF;
  IF NOT public.has_org_permission(v_row.organization_id, 'manage_reservations') AND NOT public.is_platform_admin() THEN
    RAISE EXCEPTION 'forbidden: manage_reservations required';
  END IF;
  IF v_row.status <> 'checked_in' THEN
    RAISE EXCEPTION 'only checked_in bookings can be marked no_show (current: %)', v_row.status;
  END IF;
  PERFORM set_config('netlodge.bypass_guard', 'true', true);
  UPDATE public.bookings SET status = 'no_show' WHERE id = p_booking_id;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.mark_no_show(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mark_no_show(uuid) TO authenticated;

-- ----------------------------------------------------------------------------
-- 8. Sanity check
-- ----------------------------------------------------------------------------
SELECT '0015 booking transaction functions installed' AS migration;
