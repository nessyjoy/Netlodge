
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
  IF NOT public.is_active_account(auth.uid()) AND auth.role() <> 'service_role' THEN
    RAISE EXCEPTION 'account is deactivated';
  END IF;

  SELECT * INTO v_row FROM public.bookings WHERE id = p_booking_id FOR UPDATE;
  IF v_row.id IS NULL THEN RAISE EXCEPTION 'booking not found'; END IF;

  v_is_guest := (v_row.guest_user_id = auth.uid());
  v_can_manage := public.has_property_permission(v_row.property_id, 'manage_reservations');
  IF NOT v_is_guest AND NOT v_can_manage AND NOT public.is_platform_admin() THEN
    RAISE EXCEPTION 'forbidden: not authorized to cancel this booking';
  END IF;

  IF v_row.status NOT IN ('awaiting_payment', 'confirmed') THEN
    RAISE EXCEPTION 'only awaiting_payment or confirmed bookings can be cancelled (current: %)', v_row.status;
  END IF;

  IF v_row.status = 'awaiting_payment' THEN
    PERFORM public.release_hold(v_row.room_type_id, v_row.check_in, v_row.check_out - 1, 1);
  ELSE
    PERFORM public.release_booking(v_row.room_type_id, v_row.check_in, v_row.check_out - 1, 1);
  END IF;

  PERFORM set_config('netlodge.bypass_guard', 'true', true);
  UPDATE public.bookings SET status = 'cancelled', cancelled_at = now() WHERE id = p_booking_id;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.cancel_booking(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.cancel_booking(uuid, text) TO authenticated;
