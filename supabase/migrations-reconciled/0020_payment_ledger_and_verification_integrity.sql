
CREATE OR REPLACE FUNCTION public.confirm_booking_if_paid(
  p_booking_id uuid,
  p_provider_reference text,
  p_amount bigint,
  p_currency text,
  p_provider_transaction_id bigint DEFAULT NULL,
  p_provider_channel text DEFAULT NULL,
  p_provider_response text DEFAULT NULL,
  p_verified_by text DEFAULT 'verify_api'
)
RETURNS TABLE(payment_id uuid, booking_status text, outcome text, error text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE
  v_booking record;
  v_payment record;
  v_attempt record;
  v_amount_matches boolean;
  v_currency_matches boolean;
  v_outcome text;
  v_payment_id uuid;
BEGIN
  SELECT * INTO v_booking FROM public.bookings WHERE id = p_booking_id FOR UPDATE;
  IF v_booking.id IS NULL THEN
    RETURN QUERY SELECT NULL::uuid, NULL::text, 'unmatched_reference'::text, 'booking not found'::text;
    RETURN;
  END IF;

  SELECT * INTO v_attempt FROM public.payment_attempts
    WHERE provider_reference = p_provider_reference FOR UPDATE;
  IF v_attempt.id IS NULL
     OR v_attempt.booking_id IS DISTINCT FROM p_booking_id
     OR v_attempt.amount IS DISTINCT FROM p_amount
     OR v_attempt.currency::text IS DISTINCT FROM p_currency THEN
    RETURN QUERY SELECT NULL::uuid, v_booking.status, 'reference_mismatch'::text,
      'payment attempt does not match this booking, amount, and currency'::text;
    RETURN;
  END IF;

  IF p_amount IS NULL OR p_amount <= 0 OR p_currency IS NULL OR btrim(p_provider_reference) = '' THEN
    RETURN QUERY SELECT NULL::uuid, v_booking.status, 'invalid_payment_data'::text,
      'invalid amount, currency, or provider reference'::text;
    RETURN;
  END IF;

  SELECT * INTO v_payment FROM public.payments
    WHERE provider_reference = p_provider_reference FOR UPDATE;
  IF v_payment.id IS NOT NULL AND (
       v_payment.booking_id IS DISTINCT FROM p_booking_id
       OR v_payment.amount IS DISTINCT FROM p_amount
       OR v_payment.currency::text IS DISTINCT FROM p_currency
     ) THEN
    RETURN QUERY SELECT NULL::uuid, v_booking.status, 'reference_conflict'::text,
      'payment reference is already linked to different payment details'::text;
    RETURN;
  END IF;

  v_amount_matches := (p_amount = v_booking.grand_total);
  v_currency_matches := (p_currency = v_booking.currency::text);
  IF NOT v_amount_matches OR NOT v_currency_matches THEN
    v_outcome := CASE WHEN NOT v_amount_matches THEN 'amount_mismatch' ELSE 'currency_mismatch' END;
    INSERT INTO public.payment_reconciliation
      (booking_id, provider_reference, expected_amount, actual_amount,
       expected_currency, actual_currency, amount_matches, currency_matches, outcome)
    VALUES (p_booking_id, p_provider_reference, v_booking.grand_total, p_amount,
      v_booking.currency::text, p_currency, v_amount_matches, v_currency_matches, v_outcome);
    RETURN QUERY SELECT NULL::uuid, v_booking.status, v_outcome, 'amount or currency mismatch'::text;
    RETURN;
  END IF;

  INSERT INTO public.payments (
    booking_id, organization_id, guest_user_id, provider_reference, amount, currency,
    provider_transaction_id, provider_channel, provider_response, status, verified_at, verified_by
  )
  VALUES (
    p_booking_id, v_booking.organization_id, v_booking.guest_user_id, p_provider_reference,
    p_amount, p_currency::public.currency_code, p_provider_transaction_id,
    p_provider_channel, p_provider_response, 'success', now(), p_verified_by
  )
  ON CONFLICT (provider_reference) DO UPDATE
    SET status = 'success',
        verified_at = now(),
        verified_by = p_verified_by,
        provider_transaction_id = COALESCE(EXCLUDED.provider_transaction_id, public.payments.provider_transaction_id),
        provider_channel = COALESCE(EXCLUDED.provider_channel, public.payments.provider_channel),
        provider_response = COALESCE(EXCLUDED.provider_response, public.payments.provider_response)
  RETURNING id INTO v_payment_id;

  IF v_booking.status = 'awaiting_payment'
     AND (v_booking.hold_expires_at IS NULL OR v_booking.hold_expires_at >= now()) THEN
    PERFORM set_config('request.jwt.claim.sub', v_booking.guest_user_id::text, true);
    PERFORM public.confirm_booking(p_booking_id);
    v_booking.status := 'confirmed';
    v_outcome := 'verified_success';
  ELSIF v_booking.status = 'confirmed' THEN
    v_outcome := 'duplicate';
  ELSIF v_booking.status = 'awaiting_payment'
        AND v_booking.hold_expires_at IS NOT NULL
        AND v_booking.hold_expires_at < now() THEN
    v_outcome := 'late_payment_hold_expired';
  ELSE
    v_outcome := 'hold_expired';
  END IF;

  INSERT INTO public.payment_reconciliation (
    payment_id, booking_id, provider_reference, expected_amount, actual_amount,
    expected_currency, actual_currency, amount_matches, currency_matches, outcome
  )
  VALUES (
    v_payment_id, p_booking_id, p_provider_reference, v_booking.grand_total, p_amount,
    v_booking.currency::text, p_currency, v_amount_matches, v_currency_matches, v_outcome
  );

  RETURN QUERY SELECT v_payment_id, v_booking.status, v_outcome, NULL::text;
END;
$$;

CREATE OR REPLACE FUNCTION public.on_payment_success_post_ledger()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
BEGIN
  IF NEW.status = 'success'
     AND (TG_OP = 'INSERT' OR OLD.status IS DISTINCT FROM NEW.status) THEN
    PERFORM public.post_payment_to_ledger(NEW.id);
  END IF;
  RETURN NEW;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.on_payment_success_post_ledger() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS payments_post_ledger_on_success ON public.payments;
CREATE TRIGGER payments_post_ledger_on_success
AFTER INSERT OR UPDATE OF status ON public.payments
FOR EACH ROW EXECUTE FUNCTION public.on_payment_success_post_ledger();

REVOKE EXECUTE ON FUNCTION public.record_booking_status_event() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.sync_total_on_unit_change() FROM PUBLIC, anon, authenticated;
