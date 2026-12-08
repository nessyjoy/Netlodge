
CREATE OR REPLACE FUNCTION public.is_active_account(p_user_id uuid DEFAULT auth.uid())
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.profiles p
    WHERE p.id = p_user_id AND p.account_status = 'active' AND p.deactivated_at IS NULL
  )
$$;
REVOKE EXECUTE ON FUNCTION public.is_active_account(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_active_account(uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.current_user_is_org_member(p_org_id uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
  SELECT public.is_active_account(auth.uid()) AND EXISTS (
    SELECT 1 FROM public.organization_members m
    WHERE m.organization_id = p_org_id AND m.user_id = auth.uid()
  )
$$;

CREATE OR REPLACE FUNCTION public.current_user_is_property_member(p_property_id uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
  SELECT public.is_active_account(auth.uid()) AND EXISTS (
    SELECT 1 FROM public.property_memberships pm
    WHERE pm.property_id = p_property_id AND pm.user_id = auth.uid()
  )
$$;

CREATE OR REPLACE FUNCTION public.has_org_permission(p_org_id uuid, p_permission text)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
  SELECT public.is_active_account(auth.uid()) AND EXISTS (
    SELECT 1 FROM public.organization_members m
    WHERE m.organization_id = p_org_id AND m.user_id = auth.uid()
      AND public.role_has_permission(m.role, p_permission)
  )
$$;

CREATE OR REPLACE FUNCTION public.has_property_permission(p_property_id uuid, p_permission text)
RETURNS boolean
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_org_id uuid;
BEGIN
  IF NOT public.is_active_account(auth.uid()) THEN RETURN FALSE; END IF;
  SELECT organization_id INTO v_org_id FROM public.properties WHERE id = p_property_id;
  IF v_org_id IS NULL THEN RETURN FALSE; END IF;
  IF public.has_org_permission(v_org_id, p_permission) THEN RETURN TRUE; END IF;
  RETURN EXISTS (
    SELECT 1 FROM public.property_memberships pm
    WHERE pm.property_id = p_property_id AND pm.user_id = auth.uid()
      AND public.role_has_permission(pm.role, p_permission)
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.is_platform_admin()
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
  SELECT public.is_active_account(auth.uid()) AND EXISTS (
    SELECT 1 FROM public.platform_admins a
    WHERE a.user_id = auth.uid() AND a.revoked_at IS NULL
  )
$$;

CREATE OR REPLACE FUNCTION public.is_platform_super_admin()
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
  SELECT public.is_active_account(auth.uid()) AND EXISTS (
    SELECT 1 FROM public.platform_admins a
    WHERE a.user_id = auth.uid() AND a.role = 'super_admin' AND a.revoked_at IS NULL
  )
$$;

CREATE OR REPLACE FUNCTION public.revoke_sessions_on_deactivation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
BEGIN
  IF NEW.account_status = 'deactivated'
     AND OLD.account_status IS DISTINCT FROM NEW.account_status THEN
    DELETE FROM auth.sessions WHERE user_id = NEW.id;
  END IF;
  RETURN NEW;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.revoke_sessions_on_deactivation() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS profiles_revoke_sessions_on_deactivation ON public.profiles;
CREATE TRIGGER profiles_revoke_sessions_on_deactivation
AFTER UPDATE OF account_status ON public.profiles
FOR EACH ROW EXECUTE FUNCTION public.revoke_sessions_on_deactivation();

CREATE OR REPLACE FUNCTION public.deactivate_own_account()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  PERFORM set_config('netlodge.bypass_guard', 'true', true);
  UPDATE public.profiles
    SET account_status = 'deactivated', deactivated_at = now()
    WHERE id = v_uid AND account_status = 'active';
END;
$$;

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

  IF NOT public.is_active_account(v_uid) THEN
    RAISE EXCEPTION 'account is deactivated';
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
  IF NOT public.is_active_account(auth.uid()) THEN RAISE EXCEPTION 'account is deactivated'; END IF;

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

REVOKE EXECUTE ON FUNCTION public.is_active_account(uuid) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.current_user_is_org_member(uuid) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.current_user_is_property_member(uuid) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.has_org_permission(uuid, text) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.has_property_permission(uuid, text) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.is_platform_admin() FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.is_platform_super_admin() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.current_user_is_org_member(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.current_user_is_property_member(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.has_org_permission(uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.has_property_permission(uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_platform_admin() TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_platform_super_admin() TO authenticated;
