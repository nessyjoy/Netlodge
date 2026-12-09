-- ============================================================================
-- Netlodge Migration 0018
-- Refunds, payout requests, payouts, financial reconciliation
-- ============================================================================
-- Purpose:
--   Refund tracking (linked to Paystack refund API), payout requests +
--   processing records, and financial reconciliation. All money is integer
--   minor units (kobo). Refunds post balanced reversal entries to the ledger.
--
-- Paystack Refund API: POST https://api.paystack.co/refund
--   Body: { transaction (ref or id), amount (subunit, optional for full),
--           currency, merchant_note, customer_note, reference }
--   Response: { status, data: { id, reference, status, amount, ... } }
--
-- Dependencies:
--   * 0017_ledger_commission_balances.sql (ledger, commission, operator_balances)
--   * 0016_payments_paystack.sql (payments, confirm_booking_if_paid)
--   * 0014_bookings_tables.sql (bookings, cancel_booking)
--
-- Rollback guidance:
--   DROP FUNCTION IF EXISTS public.process_refund(uuid, bigint, text, text);
--   DROP FUNCTION IF EXISTS public.authorize_payout(uuid);
--   DROP TABLE IF EXISTS public.financial_reconciliation;
--   DROP TABLE IF EXISTS public.payouts;
--   DROP TABLE IF EXISTS public.payout_requests;
--   DROP TABLE IF EXISTS public.refunds;
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. refunds
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.refunds (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  payment_id          uuid NOT NULL REFERENCES public.payments(id) ON DELETE CASCADE,
  booking_id          uuid NOT NULL REFERENCES public.bookings(id) ON DELETE CASCADE,
  organization_id     uuid REFERENCES public.organizations(id) ON DELETE SET NULL,
  provider_refund_reference text NOT NULL UNIQUE,
  provider_refund_id  bigint,
  amount              bigint NOT NULL CHECK (amount > 0),
  currency            public.currency_code NOT NULL DEFAULT 'NGN',
  is_full_refund      boolean NOT NULL DEFAULT false,
  status              text NOT NULL DEFAULT 'pending'
                      CHECK (status IN ('pending','processed','failed','reversed')),
  customer_note       text,
  merchant_note       text,
  authorized_by       uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  authorized_at       timestamptz,
  processed_at        timestamptz,
  failure_reason      text,
  ledger_transaction_id uuid REFERENCES public.ledger_transactions(id) ON DELETE SET NULL,
  created_at          timestamptz NOT NULL DEFAULT now(),
  updated_at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS refunds_payment_idx ON public.refunds (payment_id);
CREATE INDEX IF NOT EXISTS refunds_booking_idx ON public.refunds (booking_id);
CREATE INDEX IF NOT EXISTS refunds_status_idx ON public.refunds (status);
CREATE INDEX IF NOT EXISTS refunds_reference_idx ON public.refunds (provider_refund_reference);

DROP TRIGGER IF EXISTS refunds_set_updated_at ON public.refunds;
CREATE TRIGGER refunds_set_updated_at
  BEFORE UPDATE ON public.refunds
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 2. payout_requests
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.payout_requests (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  requested_by    uuid NOT NULL REFERENCES auth.users(id) ON DELETE SET NULL,
  amount          bigint NOT NULL CHECK (amount > 0),
  currency        public.currency_code NOT NULL DEFAULT 'NGN',
  beneficiary_name    text NOT NULL,
  beneficiary_bank    text,
  beneficiary_account text,
  status          text NOT NULL DEFAULT 'pending'
                  CHECK (status IN ('pending','approved','rejected','processing','completed','failed')),
  payout_id       uuid,
  reviewed_by     uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  reviewed_at     timestamptz,
  rejection_reason text,
  created_at      timestamptz NOT NULL DEFAULT now(),
  updated_at      timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS payout_requests_org_idx ON public.payout_requests (organization_id);
CREATE INDEX IF NOT EXISTS payout_requests_status_idx ON public.payout_requests (status);

DROP TRIGGER IF EXISTS payout_requests_set_updated_at ON public.payout_requests;
CREATE TRIGGER payout_requests_set_updated_at
  BEFORE UPDATE ON public.payout_requests
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 3. payouts
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.payouts (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  payout_request_id uuid NOT NULL REFERENCES public.payout_requests(id) ON DELETE CASCADE,
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  reference       text NOT NULL UNIQUE,
  amount          bigint NOT NULL CHECK (amount > 0),
  currency        public.currency_code NOT NULL DEFAULT 'NGN',
  status          text NOT NULL DEFAULT 'processing'
                  CHECK (status IN ('processing','completed','failed','reversed')),
  provider        text DEFAULT 'manual',
  provider_reference text,
  provider_response jsonb,
  processed_by    uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  processed_at    timestamptz,
  completed_at    timestamptz,
  failure_reason  text,
  ledger_transaction_id uuid REFERENCES public.ledger_transactions(id) ON DELETE SET NULL,
  created_at      timestamptz NOT NULL DEFAULT now(),
  updated_at      timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS payouts_request_unique ON public.payouts (payout_request_id);
CREATE INDEX IF NOT EXISTS payouts_org_idx ON public.payouts (organization_id);
CREATE INDEX IF NOT EXISTS payouts_status_idx ON public.payouts (status);

DROP TRIGGER IF EXISTS payouts_set_updated_at ON public.payouts;
CREATE TRIGGER payouts_set_updated_at
  BEFORE UPDATE ON public.payouts
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 4. financial_reconciliation
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.financial_reconciliation (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  reconciliation_type text NOT NULL CHECK (reconciliation_type IN (
    'payment_to_ledger','refund_to_ledger','payout_to_ledger',
    'operator_balance','paystack_settlement','period_close'
  )),
  organization_id     uuid REFERENCES public.organizations(id) ON DELETE SET NULL,
  payment_id          uuid REFERENCES public.payments(id) ON DELETE SET NULL,
  refund_id           uuid REFERENCES public.refunds(id) ON DELETE SET NULL,
  payout_id           uuid REFERENCES public.payouts(id) ON DELETE SET NULL,
  ledger_transaction_id uuid REFERENCES public.ledger_transactions(id) ON DELETE SET NULL,
  expected_amount     bigint,
  actual_amount       bigint,
  outcome             text NOT NULL CHECK (outcome IN (
    'balanced','imbalance','missing_ledger_entry','duplicate','unmatched'
  )),
  details             jsonb,
  created_at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS financial_reconciliation_org_idx
  ON public.financial_reconciliation (organization_id);
CREATE INDEX IF NOT EXISTS financial_reconciliation_type_idx
  ON public.financial_reconciliation (reconciliation_type);

-- ----------------------------------------------------------------------------
-- 5. process_refund
-- ----------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.process_refund(
  p_payment_id uuid,
  p_amount bigint,
  p_customer_note text DEFAULT NULL,
  p_merchant_note text DEFAULT NULL,
  p_requested_by uuid DEFAULT NULL
)
RETURNS TABLE(refund_id uuid, status text, ledger_transaction_id uuid, error text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE
  v_payment record;
  v_booking record;
  v_actor uuid := COALESCE(auth.uid(), p_requested_by);
  v_org_id uuid;
  v_refund_id uuid;
  v_refund_reference text;
  v_total_refunded bigint;
  v_is_full boolean;
BEGIN
  IF v_actor IS NULL THEN RAISE EXCEPTION 'requesting user is required'; END IF;
  PERFORM set_config('request.jwt.claim.sub', v_actor::text, true);

  SELECT * INTO v_payment FROM public.payments
    WHERE id = p_payment_id AND status = 'success' FOR UPDATE;
  IF v_payment.id IS NULL THEN
    RETURN QUERY SELECT NULL::uuid, 'failed'::text, NULL::uuid, 'payment not found or not successful'::text;
    RETURN;
  END IF;

  v_org_id := v_payment.organization_id;
  IF NOT public.is_platform_admin()
     AND NOT public.has_org_permission(v_org_id, 'process_refunds') THEN
    RETURN QUERY SELECT NULL::uuid, 'failed'::text, NULL::uuid, 'forbidden: process_refunds permission required'::text;
    RETURN;
  END IF;

  SELECT * INTO v_booking FROM public.bookings WHERE id = v_payment.booking_id FOR UPDATE;
  SELECT COALESCE(SUM(amount), 0) INTO v_total_refunded
    FROM public.refunds WHERE payment_id = p_payment_id AND status IN ('pending','processed');

  IF p_amount IS NULL OR p_amount <= 0 OR p_amount > (v_payment.amount - v_total_refunded) THEN
    RETURN QUERY SELECT NULL::uuid, 'failed'::text, NULL::uuid, 'refund amount is invalid or exceeds the refundable balance'::text;
    RETURN;
  END IF;

  v_is_full := (p_amount = v_payment.amount - v_total_refunded AND v_total_refunded = 0);
  v_refund_reference := 'RFD-' || v_payment.provider_reference || '-' || replace(gen_random_uuid()::text, '-', '');

  INSERT INTO public.refunds (
    payment_id, booking_id, organization_id,
    provider_refund_reference, amount, currency, is_full_refund,
    status, customer_note, merchant_note, authorized_by, authorized_at
  ) VALUES (
    p_payment_id, v_booking.id, v_org_id,
    v_refund_reference, p_amount, v_payment.currency, v_is_full,
    'pending', p_customer_note, p_merchant_note, v_actor, now()
  )
  RETURNING id INTO v_refund_id;

  -- A refund remains pending until the trusted Paystack integration confirms it.
  RETURN QUERY SELECT v_refund_id, 'pending'::text, NULL::uuid, NULL::text;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.process_refund(uuid, bigint, text, text, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.process_refund(uuid, bigint, text, text, uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.complete_refund_after_provider_success(
  p_refund_id uuid,
  p_provider_refund_id bigint,
  p_provider_status text
)
RETURNS TABLE(refund_id uuid, status text, ledger_transaction_id uuid)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE
  v_refund record;
  v_payment record;
  v_booking record;
  v_fee record;
  v_commission_refund bigint := 0;
  v_processing_fee_refund bigint := 0;
  v_operator_refund bigint := 0;
  v_entries jsonb := '[]'::jsonb;
  v_ledger_tx_id uuid;
BEGIN
  IF p_provider_refund_id IS NULL OR lower(COALESCE(p_provider_status,'')) NOT IN ('processed','success') THEN
    RAISE EXCEPTION 'provider has not confirmed a completed refund';
  END IF;

  SELECT * INTO v_refund FROM public.refunds WHERE id = p_refund_id FOR UPDATE;
  IF v_refund.id IS NULL THEN RAISE EXCEPTION 'refund not found'; END IF;
  IF v_refund.status = 'processed' THEN
    RETURN QUERY SELECT v_refund.id, v_refund.status, v_refund.ledger_transaction_id;
    RETURN;
  END IF;
  IF v_refund.status <> 'pending' THEN RAISE EXCEPTION 'refund is not pending'; END IF;

  SELECT * INTO v_payment FROM public.payments WHERE id = v_refund.payment_id FOR UPDATE;
  SELECT * INTO v_booking FROM public.bookings WHERE id = v_refund.booking_id FOR UPDATE;
  SELECT * INTO v_fee FROM public.platform_fees WHERE payment_id = v_payment.id;

  IF v_fee.id IS NOT NULL AND v_payment.amount > 0 THEN
    v_commission_refund := (v_fee.commission_amount * v_refund.amount) / v_payment.amount;
    v_processing_fee_refund := (v_fee.processing_fee_amount * v_refund.amount) / v_payment.amount;
  END IF;
  v_operator_refund := v_refund.amount - v_commission_refund - v_processing_fee_refund;

  IF v_commission_refund > 0 THEN
    v_entries := v_entries || jsonb_build_array(jsonb_build_object('account_code','3000','entry_type','debit','amount',v_commission_refund));
  END IF;
  IF v_processing_fee_refund > 0 THEN
    v_entries := v_entries || jsonb_build_array(jsonb_build_object('account_code','4000','entry_type','debit','amount',v_processing_fee_refund));
  END IF;
  IF v_operator_refund > 0 THEN
    v_entries := v_entries || jsonb_build_array(jsonb_build_object('account_code','2000','entry_type','debit','amount',v_operator_refund,'organization_id',v_refund.organization_id::text));
  END IF;
  v_entries := v_entries || jsonb_build_array(jsonb_build_object('account_code','1000','entry_type','credit','amount',v_refund.amount));

  SELECT public.post_ledger_transaction(
    'LED-' || v_refund.provider_refund_reference,
    'refund',
    v_payment.currency,
    v_entries,
    v_booking.id,
    v_payment.id,
    v_refund.organization_id,
    'Refund for booking ' || v_booking.reference,
    v_fee.commission_bps_snapshot
  ) INTO v_ledger_tx_id;

  UPDATE public.operator_balances
    SET total_refunds = total_refunds + v_refund.amount,
        available_balance = available_balance - v_operator_refund,
        last_updated_at = now()
    WHERE organization_id = v_refund.organization_id
      AND currency = v_payment.currency::public.currency_code;

  UPDATE public.refunds
    SET provider_refund_id = p_provider_refund_id,
        ledger_transaction_id = v_ledger_tx_id,
        status = 'processed',
        processed_at = now()
    WHERE id = p_refund_id;

  IF v_refund.amount = v_payment.amount THEN
    UPDATE public.payments SET status = 'reversed' WHERE id = v_payment.id;
  END IF;

  IF v_booking.status IN ('confirmed','awaiting_payment') THEN
    PERFORM set_config('request.jwt.claim.sub', v_booking.guest_user_id::text, true);
    PERFORM public.cancel_booking(v_booking.id, 'Refund processed');
  END IF;

  RETURN QUERY SELECT p_refund_id, 'processed'::text, v_ledger_tx_id;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.complete_refund_after_provider_success(uuid, bigint, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.complete_refund_after_provider_success(uuid, bigint, text) TO service_role;


-- ----------------------------------------------------------------------------
-- 6. authorize_payout
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.authorize_payout(
  p_payout_request_id uuid,
  p_approve boolean,
  p_rejection_reason text DEFAULT NULL
)
RETURNS TABLE(payout_id uuid, status text, error text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE
  v_request record;
  v_payout_id uuid;
  v_reference text;
  v_balance bigint;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'unauthenticated';
  END IF;
  IF NOT public.is_platform_admin() THEN
    RETURN QUERY SELECT NULL::uuid, 'failed'::text, 'forbidden: platform admin required'::text;
    RETURN;
  END IF;

  SELECT * INTO v_request FROM public.payout_requests
    WHERE id = p_payout_request_id AND status = 'pending' FOR UPDATE;

  IF v_request.id IS NULL THEN
    RETURN QUERY SELECT NULL::uuid, 'failed'::text, 'payout request not found or not pending'::text;
    RETURN;
  END IF;

  IF NOT p_approve THEN
    UPDATE public.payout_requests
      SET status = 'rejected', reviewed_by = auth.uid(), reviewed_at = now(), rejection_reason = p_rejection_reason
      WHERE id = p_payout_request_id;
    RETURN QUERY SELECT NULL::uuid, 'rejected'::text, NULL::text;
    RETURN;
  END IF;

  SELECT available_balance INTO v_balance
    FROM public.operator_balances
    WHERE organization_id = v_request.organization_id AND currency = v_request.currency::public.currency_code
    FOR UPDATE;

  IF v_balance IS NULL OR v_balance < v_request.amount THEN
    UPDATE public.payout_requests
      SET status = 'rejected', reviewed_by = auth.uid(), reviewed_at = now(), rejection_reason = 'insufficient balance'
      WHERE id = p_payout_request_id;
    RETURN QUERY SELECT NULL::uuid, 'failed'::text, 'insufficient operator balance'::text;
    RETURN;
  END IF;

  v_reference := 'PYO-' || v_request.organization_id::text || '-' || extract(epoch from now())::bigint::text;

  INSERT INTO public.payouts (
    payout_request_id, organization_id, reference, amount, currency,
    status, provider, processed_by, processed_at
  ) VALUES (
    p_payout_request_id, v_request.organization_id, v_reference,
    v_request.amount, v_request.currency,
    'processing', 'manual', auth.uid(), now()
  )
  RETURNING id INTO v_payout_id;

  UPDATE public.operator_balances
    SET available_balance = available_balance - v_request.amount, last_updated_at = now()
    WHERE organization_id = v_request.organization_id
      AND currency = v_request.currency::public.currency_code
      AND available_balance >= v_request.amount;
  IF NOT FOUND THEN RAISE EXCEPTION 'operator balance changed; payout cannot be reserved'; END IF;

  UPDATE public.payout_requests
    SET status = 'approved', reviewed_by = auth.uid(), reviewed_at = now(), payout_id = v_payout_id
    WHERE id = p_payout_request_id;

  RETURN QUERY SELECT v_payout_id, 'processing'::text, NULL::text;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.authorize_payout(uuid, boolean, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.authorize_payout(uuid, boolean, text) TO authenticated;

-- ----------------------------------------------------------------------------
-- 7. RLS
-- ----------------------------------------------------------------------------
ALTER TABLE public.refunds ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.refunds FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS refunds_select ON public.refunds;
CREATE POLICY refunds_select
  ON public.refunds FOR SELECT
  USING (
    EXISTS (SELECT 1 FROM public.bookings b WHERE b.id = booking_id
      AND (b.guest_user_id = auth.uid() OR public.has_org_permission(b.organization_id, 'view_financials') OR public.is_platform_admin()))
  );
GRANT SELECT ON public.refunds TO authenticated;

ALTER TABLE public.payout_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.payout_requests FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS payout_requests_select ON public.payout_requests;
CREATE POLICY payout_requests_select
  ON public.payout_requests FOR SELECT
  USING (public.is_platform_admin() OR public.has_org_permission(organization_id, 'view_financials'));
GRANT SELECT ON public.payout_requests TO authenticated;

ALTER TABLE public.payouts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.payouts FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS payouts_select ON public.payouts;
CREATE POLICY payouts_select
  ON public.payouts FOR SELECT
  USING (public.is_platform_admin() OR public.has_org_permission(organization_id, 'view_financials'));
GRANT SELECT ON public.payouts TO authenticated;

ALTER TABLE public.financial_reconciliation ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.financial_reconciliation FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS financial_reconciliation_select ON public.financial_reconciliation;
CREATE POLICY financial_reconciliation_select
  ON public.financial_reconciliation FOR SELECT
  USING (public.is_platform_admin() OR public.has_org_permission(organization_id, 'view_financials'));
GRANT SELECT ON public.financial_reconciliation TO authenticated;

SELECT '0018 refunds + payouts + financial reconciliation installed' AS migration;
