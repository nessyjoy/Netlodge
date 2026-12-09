
CREATE OR REPLACE FUNCTION public.check_in_booking(p_booking_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_row record;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  IF NOT public.is_active_account(auth.uid()) THEN RAISE EXCEPTION 'account is deactivated'; END IF;
  SELECT * INTO v_row FROM public.bookings WHERE id = p_booking_id FOR UPDATE;
  IF v_row.id IS NULL THEN RAISE EXCEPTION 'booking not found'; END IF;
  IF NOT public.has_property_permission(v_row.property_id, 'manage_reservations') AND NOT public.is_platform_admin() THEN
    RAISE EXCEPTION 'forbidden: manage_reservations required';
  END IF;
  IF v_row.status <> 'confirmed' THEN
    RAISE EXCEPTION 'only confirmed bookings can be checked in (current: %)', v_row.status;
  END IF;
  PERFORM set_config('netlodge.bypass_guard', 'true', true);
  UPDATE public.bookings SET status = 'checked_in', checked_in_at = now() WHERE id = p_booking_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.check_out_booking(p_booking_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_row record;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  IF NOT public.is_active_account(auth.uid()) THEN RAISE EXCEPTION 'account is deactivated'; END IF;
  SELECT * INTO v_row FROM public.bookings WHERE id = p_booking_id FOR UPDATE;
  IF v_row.id IS NULL THEN RAISE EXCEPTION 'booking not found'; END IF;
  IF NOT public.has_property_permission(v_row.property_id, 'manage_reservations') AND NOT public.is_platform_admin() THEN
    RAISE EXCEPTION 'forbidden: manage_reservations required';
  END IF;
  IF v_row.status <> 'checked_in' THEN
    RAISE EXCEPTION 'only checked_in bookings can be checked out (current: %)', v_row.status;
  END IF;
  PERFORM set_config('netlodge.bypass_guard', 'true', true);
  UPDATE public.bookings SET status = 'checked_out', checked_out_at = now() WHERE id = p_booking_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.mark_no_show(p_booking_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_row record;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  IF NOT public.is_active_account(auth.uid()) THEN RAISE EXCEPTION 'account is deactivated'; END IF;
  SELECT * INTO v_row FROM public.bookings WHERE id = p_booking_id FOR UPDATE;
  IF v_row.id IS NULL THEN RAISE EXCEPTION 'booking not found'; END IF;
  IF NOT public.has_property_permission(v_row.property_id, 'manage_reservations') AND NOT public.is_platform_admin() THEN
    RAISE EXCEPTION 'forbidden: manage_reservations required';
  END IF;
  IF v_row.status <> 'checked_in' THEN
    RAISE EXCEPTION 'only checked_in bookings can be marked no_show (current: %)', v_row.status;
  END IF;
  PERFORM set_config('netlodge.bypass_guard', 'true', true);
  UPDATE public.bookings SET status = 'no_show' WHERE id = p_booking_id;
END;
$$;
DO $$
DECLARE v_def text;
BEGIN
  SELECT pg_get_functiondef('public.confirm_booking_if_paid(uuid,text,bigint,text,bigint,text,text,text)'::regprocedure) INTO v_def;
  v_def := replace(v_def, 'public.payments.provider_transaction_id', 'payments.provider_transaction_id');
  v_def := replace(v_def, 'public.payments.provider_channel', 'payments.provider_channel');
  v_def := replace(v_def, 'public.payments.provider_response', 'payments.provider_response');
  EXECUTE v_def;
END;
$$;

DO $$
DECLARE v_def text;
BEGIN
  SELECT pg_get_functiondef('public.complete_refund_after_provider_success(uuid,bigint,text)'::regprocedure) INTO v_def;
  v_def := replace(v_def,
    'IF v_refund.amount = v_payment.amount THEN',
    'IF (SELECT COALESCE(SUM(amount),0) FROM public.refunds WHERE payment_id = v_payment.id AND status = ''processed'') >= v_payment.amount THEN');
  EXECUTE v_def;
END;
$$;

DO $$
DECLARE v_def text;
BEGIN
  SELECT pg_get_functiondef('public.accept_invitation(uuid)'::regprocedure) INTO v_def;
  v_def := replace(v_def,
    'IF auth.uid() IS NULL THEN RAISE EXCEPTION ''unauthenticated''; END IF;',
    'IF auth.uid() IS NULL THEN RAISE EXCEPTION ''unauthenticated''; END IF; IF NOT public.is_active_account(auth.uid()) THEN RAISE EXCEPTION ''account is deactivated''; END IF;');
  EXECUTE v_def;
  SELECT pg_get_functiondef('public.reject_invitation(uuid)'::regprocedure) INTO v_def;
  v_def := replace(v_def,
    'IF auth.uid() IS NULL THEN RAISE EXCEPTION ''unauthenticated''; END IF;',
    'IF auth.uid() IS NULL THEN RAISE EXCEPTION ''unauthenticated''; END IF; IF NOT public.is_active_account(auth.uid()) THEN RAISE EXCEPTION ''account is deactivated''; END IF;');
  EXECUTE v_def;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.check_in_booking(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.check_in_booking(uuid) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.check_out_booking(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.check_out_booking(uuid) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.mark_no_show(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.mark_no_show(uuid) TO authenticated;
