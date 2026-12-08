-- ============================================================================
-- Netlodge Migration 0016
-- Payments, payment_attempts, webhook events, provider configs, reconciliation
-- ============================================================================
-- Purpose:
--   Paystack payment infrastructure. All money is integer minor units (kobo
--   for NGN). The booking grand_total is the authoritative amount — the
--   client NEVER supplies a payment amount.
--
--   Payment confirmation, booking state transition, and inventory conversion
--   are handled atomically by the confirm_booking_if_paid() function, which
--   is called by the verify-payment and paystack-webhook edge functions after
--   server-side Paystack verification.
--
-- Dependencies:
--   * 0014_bookings_tables.sql (bookings, confirm_booking)
--   * 0015_booking_functions.sql (confirm_booking, release_expired_holds)
--   * 0011_inventory_days_functions.sql (confirm_hold)
--
-- Rollback guidance:
--   DROP FUNCTION IF EXISTS public.confirm_booking_if_paid(uuid, bigint, text, text);
--   DROP FUNCTION IF EXISTS public.record_webhook_event(text, jsonb, text);
--   DROP TABLE IF EXISTS public.payment_reconciliation;
--   DROP TABLE IF EXISTS public.payment_webhook_events;
--   DROP TABLE IF EXISTS public.payment_attempts;
--   DROP TABLE IF EXISTS public.payments;
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. payments (the canonical payment record — one per confirmed payment)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.payments (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  booking_id          uuid NOT NULL REFERENCES public.bookings(id) ON DELETE CASCADE,
  organization_id     uuid REFERENCES public.organizations(id) ON DELETE SET NULL,
  guest_user_id       uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  -- Paystack transaction reference (unique)
  provider_reference  text NOT NULL UNIQUE,
  -- Amount in integer minor units (kobo) — from the booking snapshot
  amount              bigint NOT NULL CHECK (amount >= 0),
  currency            public.currency_code NOT NULL DEFAULT 'NGN',
  -- Paystack transaction id (from verification response)
  provider_transaction_id bigint,
  provider_channel    text,
  provider_response   text,
  -- Payment status
  status              text NOT NULL DEFAULT 'pending'
                      CHECK (status IN ('pending','success','failed','reversed')),
  verified_at         timestamptz,
  verified_by         text CHECK (verified_by IN ('webhook','verify_api','manual')),
  metadata            jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at          timestamptz NOT NULL DEFAULT now(),
  updated_at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS payments_booking_idx ON public.payments (booking_id);
CREATE INDEX IF NOT EXISTS payments_status_idx ON public.payments (status);
CREATE INDEX IF NOT EXISTS payments_reference_idx ON public.payments (provider_reference);

DROP TRIGGER IF EXISTS payments_set_updated_at ON public.payments;
CREATE TRIGGER payments_set_updated_at
  BEFORE UPDATE ON public.payments
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 2. payment_attempts (each initialize call creates an attempt)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.payment_attempts (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  booking_id          uuid NOT NULL REFERENCES public.bookings(id) ON DELETE CASCADE,
  payment_id          uuid REFERENCES public.payments(id) ON DELETE SET NULL,
  provider_reference  text NOT NULL UNIQUE,
  amount              bigint NOT NULL CHECK (amount >= 0),
  currency            public.currency_code NOT NULL DEFAULT 'NGN',
  status              text NOT NULL DEFAULT 'initialized'
                      CHECK (status IN ('initialized','success','failed','abandoned','expired')),
  authorization_url   text,
  access_code         text,
  paystack_response   jsonb,
  failure_reason      text,
  created_at          timestamptz NOT NULL DEFAULT now(),
  updated_at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS payment_attempts_booking_idx ON public.payment_attempts (booking_id);
CREATE INDEX IF NOT EXISTS payment_attempts_reference_idx ON public.payment_attempts (provider_reference);
CREATE INDEX IF NOT EXISTS payment_attempts_status_idx ON public.payment_attempts (status);

DROP TRIGGER IF EXISTS payment_attempts_set_updated_at ON public.payment_attempts;
CREATE TRIGGER payment_attempts_set_updated_at
  BEFORE UPDATE ON public.payment_attempts
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 3. payment_webhook_events (idempotent event store)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.payment_webhook_events (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  event_id            text NOT NULL UNIQUE,
  event_type          text NOT NULL,
  provider_reference  text,
  raw_payload         jsonb NOT NULL,
  signature_valid     boolean NOT NULL DEFAULT false,
  processed           boolean NOT NULL DEFAULT false,
  processed_at        timestamptz,
  processing_error    text,
  created_at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS payment_webhook_events_event_type_idx
  ON public.payment_webhook_events (event_type);
CREATE INDEX IF NOT EXISTS payment_webhook_events_reference_idx
  ON public.payment_webhook_events (provider_reference);

-- ----------------------------------------------------------------------------
-- 4. payment_reconciliation (audit trail of verify + webhook outcomes)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.payment_reconciliation (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  payment_attempt_id  uuid REFERENCES public.payment_attempts(id) ON DELETE SET NULL,
  payment_id          uuid REFERENCES public.payments(id) ON DELETE SET NULL,
  booking_id          uuid REFERENCES public.bookings(id) ON DELETE SET NULL,
  provider_reference  text,
  expected_amount     bigint,
  actual_amount       bigint,
  expected_currency   text,
  actual_currency     text,
  amount_matches      boolean,
  currency_matches    boolean,
  outcome             text NOT NULL CHECK (outcome IN (
    'verified_success','verified_failed','amount_mismatch',
    'currency_mismatch','hold_expired','late_payment_confirmed',
    'late_payment_hold_expired','duplicate','unmatched_reference','timeout'
  )),
  details             jsonb,
  created_at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS payment_reconciliation_booking_idx
  ON public.payment_reconciliation (booking_id);
CREATE INDEX IF NOT EXISTS payment_reconciliation_reference_idx
  ON public.payment_reconciliation (provider_reference);

-- ----------------------------------------------------------------------------
-- 5. confirm_booking_if_paid — the atomic confirmation function
-- ----------------------------------------------------------------------------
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
  SELECT * INTO v_booking FROM public.bookings
    WHERE id = p_booking_id FOR UPDATE;

  IF v_booking.id IS NULL THEN
    RETURN QUERY SELECT NULL::uuid, NULL::text, 'unmatched_reference'::text,
      'booking not found'::text;
    RETURN;
  END IF;

  SELECT * INTO v_attempt FROM public.payment_attempts
    WHERE provider_reference = p_provider_reference FOR UPDATE;
  IF v_attempt.id IS NULL OR v_attempt.booking_id IS DISTINCT FROM p_booking_id THEN
    RETURN QUERY SELECT NULL::uuid, v_booking.status, 'reference_mismatch'::text,
      'payment reference is not associated with this booking'::text;
    RETURN;
  END IF;
  IF p_amount IS NULL OR p_amount <= 0 OR p_currency IS NULL THEN
    RETURN QUERY SELECT NULL::uuid, v_booking.status, 'invalid_payment_data'::text,
      'invalid amount or currency'::text;
    RETURN;
  END IF;
  SELECT * INTO v_payment FROM public.payments WHERE provider_reference = p_provider_reference FOR UPDATE;
  IF v_payment.id IS NOT NULL AND v_payment.booking_id IS DISTINCT FROM p_booking_id THEN
    RETURN QUERY SELECT NULL::uuid, v_booking.status, 'reference_conflict'::text,
      'payment reference is already linked to another booking'::text;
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
    RETURN QUERY SELECT NULL::uuid, v_booking.status, v_outcome,
      'amount or currency mismatch'::text;
    RETURN;
  END IF;

  INSERT INTO public.payments (booking_id, organization_id, guest_user_id,
    provider_reference, amount, currency, provider_transaction_id,
    provider_channel, provider_response, status, verified_at, verified_by)
  VALUES (p_booking_id, v_booking.organization_id, v_booking.guest_user_id,
    p_provider_reference, p_amount, p_currency::public.currency_code,
    p_provider_transaction_id, p_provider_channel, p_provider_response,
    'success', now(), p_verified_by)
  ON CONFLICT (provider_reference) DO UPDATE
    SET status = 'success',
        verified_at = now(),
        verified_by = p_verified_by,
        provider_transaction_id = COALESCE(EXCLUDED.provider_transaction_id, payments.provider_transaction_id),
        provider_channel = COALESCE(EXCLUDED.provider_channel, payments.provider_channel),
        provider_response = COALESCE(EXCLUDED.provider_response, payments.provider_response)
  RETURNING id INTO v_payment_id;

  IF v_booking.status = 'awaiting_payment'
     AND (v_booking.hold_expires_at IS NULL OR v_booking.hold_expires_at >= now()) THEN
    PERFORM set_config('request.jwt.claim.sub', v_booking.guest_user_id::text, true);
    PERFORM public.confirm_booking(p_booking_id);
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

  INSERT INTO public.payment_reconciliation
    (payment_id, booking_id, provider_reference,
     expected_amount, actual_amount, expected_currency, actual_currency,
     amount_matches, currency_matches, outcome)
  VALUES (v_payment_id, p_booking_id, p_provider_reference,
    v_booking.grand_total, p_amount, v_booking.currency::text, p_currency,
    v_amount_matches, v_currency_matches, v_outcome);

  RETURN QUERY SELECT v_payment_id, v_booking.status, v_outcome, NULL::text;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.confirm_booking_if_paid(uuid, text, bigint, text, bigint, text, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.confirm_booking_if_paid(uuid, text, bigint, text, bigint, text, text, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.confirm_booking_if_paid(uuid, text, bigint, text, bigint, text, text, text) TO service_role;

-- ----------------------------------------------------------------------------
-- 6. record_webhook_event — idempotent webhook storage
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.record_webhook_event(
  p_event_id text,
  p_event_type text,
  p_provider_reference text,
  p_raw_payload jsonb,
  p_signature_valid boolean
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
BEGIN
  INSERT INTO public.payment_webhook_events
    (event_id, event_type, provider_reference, raw_payload, signature_valid)
  VALUES (p_event_id, p_event_type, p_provider_reference, p_raw_payload, p_signature_valid)
  ON CONFLICT (event_id) DO NOTHING;
  RETURN FOUND;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.record_webhook_event(text, text, text, jsonb, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.record_webhook_event(text, text, text, jsonb, boolean) TO service_role;
GRANT EXECUTE ON FUNCTION public.record_webhook_event(text, text, text, jsonb, boolean) TO service_role;

-- ----------------------------------------------------------------------------
-- 7. RLS — payments (guest sees own; org staff sees their org's)
-- ----------------------------------------------------------------------------
ALTER TABLE public.payments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.payments FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS payments_select_visible ON public.payments;
CREATE POLICY payments_select_visible
  ON public.payments FOR SELECT
  USING (
    guest_user_id = auth.uid()
    OR public.has_org_permission(organization_id, 'view_financials')
    OR public.is_platform_admin()
  );
GRANT SELECT ON public.payments TO authenticated;

ALTER TABLE public.payment_attempts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.payment_attempts FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS payment_attempts_select ON public.payment_attempts;
CREATE POLICY payment_attempts_select
  ON public.payment_attempts FOR SELECT
  USING (
    EXISTS (SELECT 1 FROM public.bookings b WHERE b.id = booking_id
      AND (b.guest_user_id = auth.uid() OR public.has_org_permission(b.organization_id, 'view_financials') OR public.is_platform_admin()))
  );
GRANT SELECT ON public.payment_attempts TO authenticated;

ALTER TABLE public.payment_webhook_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.payment_webhook_events FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS webhook_events_select ON public.payment_webhook_events;
CREATE POLICY webhook_events_select
  ON public.payment_webhook_events FOR SELECT
  USING (public.is_platform_admin());
GRANT SELECT ON public.payment_webhook_events TO authenticated;

ALTER TABLE public.payment_reconciliation ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.payment_reconciliation FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS reconciliation_select ON public.payment_reconciliation;
CREATE POLICY reconciliation_select
  ON public.payment_reconciliation FOR SELECT
  USING (
    EXISTS (SELECT 1 FROM public.bookings b WHERE b.id = booking_id
      AND (public.has_org_permission(b.organization_id, 'view_financials') OR public.is_platform_admin()))
  );
GRANT SELECT ON public.payment_reconciliation TO authenticated;

-- ----------------------------------------------------------------------------
-- 8. Sanity check
-- ----------------------------------------------------------------------------
SELECT '0016 payments + attempts + webhooks + reconciliation + confirm_if_paid installed' AS migration;
