-- ============================================================================
-- Netlodge Migration 0017
-- Double-entry ledger, commission configs, operator balances, platform fees
-- ============================================================================
-- Purpose:
--   The financial accounting foundation. A double-entry ledger where every
--   posted transaction balances (debits = credits). Ledger entries are
--   immutable after posting — historical records are never silently rewritten.
--   Commission is versioned/snapshotted per booking so historical bookings
--   retain the correct terms.
--
--   Account structure (chart of accounts):
--     1000 - Platform cash (Paystack collections)
--     2000 - Operator earnings liability (owed to operators)
--     3000 - Platform commission revenue
--     4000 - Payment processing fees (expense)
--     5000 - Refund liability (owed to guests)
--     6000 - Payouts clearing
--     7000 - Operator sub-account (per organization)
--
-- Dependencies:
--   * 0016_payments_paystack.sql (payments, payment_reconciliation)
--   * 0014_bookings_tables.sql (bookings)
--
-- Rollback guidance:
--   DROP FUNCTION IF EXISTS public.guard_ledger_immutability();
--   DROP FUNCTION IF EXISTS public.post_ledger_transaction();
--   DROP TABLE IF EXISTS public.operator_balances;
--   DROP TABLE IF EXISTS public.ledger_entries;
--   DROP TABLE IF EXISTS public.ledger_transactions;
--   DROP TABLE IF EXISTS public.ledger_accounts;
--   DROP TABLE IF EXISTS public.commission_configs;
--   DROP TABLE IF EXISTS public.platform_fees;
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. commission_configs (versioned, org-level or platform-level)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.commission_configs (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid REFERENCES public.organizations(id) ON DELETE CASCADE,
  commission_bps  int NOT NULL CHECK (commission_bps >= 0 AND commission_bps <= 10000),
  name            text NOT NULL,
  effective_from  date NOT NULL DEFAULT CURRENT_DATE,
  effective_to    date,
  is_active       boolean NOT NULL DEFAULT true,
  created_at      timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS commission_configs_org_idx
  ON public.commission_configs (organization_id, effective_from);

INSERT INTO public.commission_configs (organization_id, commission_bps, name, effective_from)
VALUES (NULL, 1000, 'Platform default 10%', CURRENT_DATE)
ON CONFLICT DO NOTHING;

-- ----------------------------------------------------------------------------
-- 2. platform_fees (processing fee records per payment)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.platform_fees (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  payment_id      uuid NOT NULL REFERENCES public.payments(id) ON DELETE CASCADE,
  booking_id      uuid NOT NULL REFERENCES public.bookings(id) ON DELETE CASCADE,
  organization_id uuid REFERENCES public.organizations(id) ON DELETE SET NULL,
  processing_fee_amount bigint NOT NULL DEFAULT 0 CHECK (processing_fee_amount >= 0),
  currency        public.currency_code NOT NULL DEFAULT 'NGN',
  commission_bps_snapshot int NOT NULL CHECK (commission_bps_snapshot >= 0 AND commission_bps_snapshot <= 10000),
  commission_amount bigint NOT NULL DEFAULT 0 CHECK (commission_amount >= 0),
  operator_earnings bigint NOT NULL DEFAULT 0,
  created_at      timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS platform_fees_payment_unique ON public.platform_fees (payment_id);
CREATE INDEX IF NOT EXISTS platform_fees_org_idx ON public.platform_fees (organization_id);

-- ----------------------------------------------------------------------------
-- 3. ledger_accounts (chart of accounts)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.ledger_accounts (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code            text NOT NULL UNIQUE,
  name            text NOT NULL,
  account_type    text NOT NULL CHECK (account_type IN ('asset','liability','revenue','expense','equity')),
  organization_id uuid REFERENCES public.organizations(id) ON DELETE CASCADE,
  is_active       boolean NOT NULL DEFAULT true,
  created_at      timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS ledger_accounts_org_idx ON public.ledger_accounts (organization_id);

INSERT INTO public.ledger_accounts (code, name, account_type, organization_id) VALUES
  ('1000', 'Platform Cash (Paystack)', 'asset', NULL),
  ('2000', 'Operator Earnings Liability', 'liability', NULL),
  ('3000', 'Platform Commission Revenue', 'revenue', NULL),
  ('4000', 'Payment Processing Fees', 'expense', NULL),
  ('5000', 'Refund Liability', 'liability', NULL),
  ('6000', 'Payouts Clearing', 'liability', NULL)
ON CONFLICT (code) DO NOTHING;

-- ----------------------------------------------------------------------------
-- 4. ledger_transactions
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.ledger_transactions (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  reference       text NOT NULL UNIQUE,
  booking_id      uuid REFERENCES public.bookings(id) ON DELETE SET NULL,
  payment_id      uuid REFERENCES public.payments(id) ON DELETE SET NULL,
  organization_id uuid REFERENCES public.organizations(id) ON DELETE SET NULL,
  transaction_type text NOT NULL CHECK (transaction_type IN (
    'payment_collection','commission','operator_earnings',
    'processing_fee','refund','payout','adjustment','reversal'
  )),
  description     text,
  commission_bps_snapshot int,
  currency        public.currency_code NOT NULL DEFAULT 'NGN',
  total_amount    bigint NOT NULL,
  status          text NOT NULL DEFAULT 'posted'
                  CHECK (status IN ('posted','reversed')),
  posted_at       timestamptz NOT NULL DEFAULT now(),
  posted_by       uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  reversed_by     uuid REFERENCES public.ledger_transactions(id),
  reversed_at     timestamptz,
  created_at      timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS ledger_transactions_booking_idx ON public.ledger_transactions (booking_id);
CREATE INDEX IF NOT EXISTS ledger_transactions_org_idx ON public.ledger_transactions (organization_id);
CREATE INDEX IF NOT EXISTS ledger_transactions_type_idx ON public.ledger_transactions (transaction_type);

-- ----------------------------------------------------------------------------
-- 5. ledger_entries (individual debit/credit lines — immutable)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.ledger_entries (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  ledger_transaction_id uuid NOT NULL REFERENCES public.ledger_transactions(id) ON DELETE CASCADE,
  ledger_account_id   uuid NOT NULL REFERENCES public.ledger_accounts(id) ON DELETE RESTRICT,
  organization_id     uuid REFERENCES public.organizations(id) ON DELETE SET NULL,
  entry_type          text NOT NULL CHECK (entry_type IN ('debit','credit')),
  amount              bigint NOT NULL CHECK (amount >= 0),
  currency            public.currency_code NOT NULL DEFAULT 'NGN',
  created_at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS ledger_entries_transaction_idx ON public.ledger_entries (ledger_transaction_id);
CREATE INDEX IF NOT EXISTS ledger_entries_account_idx ON public.ledger_entries (ledger_account_id);
CREATE INDEX IF NOT EXISTS ledger_entries_org_idx ON public.ledger_entries (organization_id);

-- ----------------------------------------------------------------------------
-- 6. guard_ledger_immutability — entries are immutable after posting
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.guard_ledger_immutability()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
BEGIN
  RAISE EXCEPTION 'ledger_entries are immutable; use reversal transactions';
END;
$$;

DROP TRIGGER IF EXISTS ledger_entries_no_update ON public.ledger_entries;
CREATE TRIGGER ledger_entries_no_update
  BEFORE UPDATE OR DELETE ON public.ledger_entries
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_ledger_immutability();

CREATE OR REPLACE FUNCTION public.guard_ledger_transaction()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_bypass boolean := COALESCE(current_setting('netlodge.bypass_guard', true)::boolean, false);
BEGIN
  IF NEW.total_amount IS DISTINCT FROM OLD.total_amount
     OR NEW.currency IS DISTINCT FROM OLD.currency
     OR NEW.transaction_type IS DISTINCT FROM OLD.transaction_type
     OR NEW.booking_id IS DISTINCT FROM OLD.booking_id
     OR NEW.payment_id IS DISTINCT FROM OLD.payment_id THEN
    RAISE EXCEPTION 'ledger_transaction financial fields are immutable';
  END IF;
  IF NOT v_bypass AND NEW.status IS DISTINCT FROM OLD.status THEN
    RAISE EXCEPTION 'ledger_transaction.status cannot be changed via direct UPDATE';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS ledger_transactions_guard ON public.ledger_transactions;
CREATE TRIGGER ledger_transactions_guard
  BEFORE UPDATE ON public.ledger_transactions
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_ledger_transaction();

-- ----------------------------------------------------------------------------
-- 7. post_ledger_transaction — the trusted posting function
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.post_ledger_transaction(
  p_reference text,
  p_transaction_type text,
  p_currency public.currency_code,
  p_entries jsonb,
  p_booking_id uuid DEFAULT NULL,
  p_payment_id uuid DEFAULT NULL,
  p_organization_id uuid DEFAULT NULL,
  p_description text DEFAULT NULL,
  p_commission_bps_snapshot int DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE
  v_tx_id uuid;
  v_entry jsonb;
  v_account record;
  v_total_debit bigint := 0;
  v_total_credit bigint := 0;
  v_amount bigint;
  v_entry_type text;
  v_account_code text;
  v_org_id uuid;
  v_total_amount bigint;
BEGIN
  IF p_entries IS NULL OR jsonb_typeof(p_entries) <> 'array' OR jsonb_array_length(p_entries) < 2 THEN
    RAISE EXCEPTION 'at least two ledger entries are required';
  END IF;

  FOR v_entry IN SELECT jsonb_array_elements(p_entries) LOOP
    v_account_code := v_entry->>'account_code';
    v_entry_type := v_entry->>'entry_type';
    v_amount := (v_entry->>'amount')::bigint;
    v_org_id := NULLIF(v_entry->>'organization_id', '')::uuid;

    IF v_amount IS NULL OR v_amount <= 0 THEN RAISE EXCEPTION 'ledger entry amount must be positive'; END IF;
    IF v_entry_type = 'debit' THEN
      v_total_debit := v_total_debit + v_amount;
    ELSIF v_entry_type = 'credit' THEN
      v_total_credit := v_total_credit + v_amount;
    ELSE
      RAISE EXCEPTION 'invalid entry_type: %', v_entry_type;
    END IF;
  END LOOP;

  IF v_total_debit <> v_total_credit THEN
    RAISE EXCEPTION 'ledger does not balance: debits % <> credits %', v_total_debit, v_total_credit;
  END IF;

  v_total_amount := v_total_debit;

  INSERT INTO public.ledger_transactions (
    reference, booking_id, payment_id, organization_id,
    transaction_type, description, commission_bps_snapshot,
    currency, total_amount, status, posted_by
  ) VALUES (
    p_reference, p_booking_id, p_payment_id, p_organization_id,
    p_transaction_type, p_description, p_commission_bps_snapshot,
    p_currency, v_total_amount, 'posted', auth.uid()
  )
  RETURNING id INTO v_tx_id;

  FOR v_entry IN SELECT jsonb_array_elements(p_entries) LOOP
    v_account_code := v_entry->>'account_code';
    v_entry_type := v_entry->>'entry_type';
    v_amount := (v_entry->>'amount')::bigint;
    v_org_id := NULLIF(v_entry->>'organization_id', '')::uuid;

    SELECT * INTO v_account FROM public.ledger_accounts WHERE code = v_account_code;
    IF v_account.id IS NULL THEN
      RAISE EXCEPTION 'ledger account not found: %', v_account_code;
    END IF;

    INSERT INTO public.ledger_entries (
      ledger_transaction_id, ledger_account_id, organization_id,
      entry_type, amount, currency
    ) VALUES (
      v_tx_id, v_account.id, COALESCE(v_org_id, p_organization_id),
      v_entry_type, v_amount, p_currency
    );
  END LOOP;

  RETURN v_tx_id;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.post_ledger_transaction(text, text, public.currency_code, jsonb, uuid, uuid, uuid, text, int) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.post_ledger_transaction(text, text, public.currency_code, jsonb, uuid, uuid, uuid, text, int) TO service_role;
GRANT EXECUTE ON FUNCTION public.post_ledger_transaction(text, text, public.currency_code, jsonb, uuid, uuid, uuid, text, int) TO service_role;

-- ----------------------------------------------------------------------------
-- 8. operator_balances
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.operator_balances (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL UNIQUE REFERENCES public.organizations(id) ON DELETE CASCADE,
  currency        public.currency_code NOT NULL DEFAULT 'NGN',
  total_earnings  bigint NOT NULL DEFAULT 0,
  total_commission bigint NOT NULL DEFAULT 0,
  total_fees      bigint NOT NULL DEFAULT 0,
  total_refunds   bigint NOT NULL DEFAULT 0,
  total_payouts   bigint NOT NULL DEFAULT 0,
  available_balance bigint NOT NULL DEFAULT 0,
  pending_balance bigint NOT NULL DEFAULT 0,
  last_updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS operator_balances_org_currency_key
  ON public.operator_balances (organization_id, currency);

-- ----------------------------------------------------------------------------
-- 9. post_payment_to_ledger
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.post_payment_to_ledger(p_payment_id uuid)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE
  v_payment record;
  v_booking record;
  v_org_id uuid;
  v_commission_bps int;
  v_commission_amount bigint;
  v_processing_fee bigint;
  v_operator_earnings bigint;
  v_fee_id uuid;
  v_tx_id uuid;
  v_entries jsonb;
  v_reference text;
BEGIN
  SELECT * INTO v_payment FROM public.payments WHERE id = p_payment_id AND status = 'success' FOR UPDATE;
  IF v_payment.id IS NULL THEN
    RAISE EXCEPTION 'payment not found or not successful';
  END IF;

  SELECT * INTO v_booking FROM public.bookings WHERE id = v_payment.booking_id;
  v_org_id := v_booking.organization_id;

  -- Idempotency: one platform-fee/ledger posting per successful payment.
  SELECT id INTO v_tx_id FROM public.ledger_transactions
    WHERE payment_id = p_payment_id AND transaction_type = 'payment_collection';
  IF v_tx_id IS NOT NULL THEN RETURN v_tx_id; END IF;

  SELECT commission_bps INTO v_commission_bps
    FROM public.commission_configs
    WHERE (organization_id = v_org_id OR organization_id IS NULL)
      AND is_active
      AND effective_from <= v_booking.created_at::date
      AND (effective_to IS NULL OR effective_to >= v_booking.created_at::date)
    ORDER BY organization_id NULLS LAST, effective_from DESC
    LIMIT 1;

  v_commission_bps := COALESCE(v_commission_bps, 1000);
  v_commission_amount := (v_booking.grand_total * v_commission_bps) / 10000;
  v_processing_fee := 0;
  v_operator_earnings := v_booking.grand_total - v_commission_amount - v_processing_fee;

  INSERT INTO public.platform_fees (
    payment_id, booking_id, organization_id,
    processing_fee_amount, currency,
    commission_bps_snapshot, commission_amount, operator_earnings
  ) VALUES (
    p_payment_id, v_booking.id, v_org_id,
    v_processing_fee, v_payment.currency,
    v_commission_bps, v_commission_amount, v_operator_earnings
  )
  RETURNING id INTO v_fee_id;

  v_reference := 'LED-' || v_payment.provider_reference;
  v_entries := jsonb_build_array(
    jsonb_build_object('account_code', '1000', 'entry_type', 'debit', 'amount', v_booking.grand_total),
    jsonb_build_object('account_code', '3000', 'entry_type', 'credit', 'amount', v_commission_amount),
    jsonb_build_object('account_code', '4000', 'entry_type', 'credit', 'amount', v_processing_fee),
    jsonb_build_object('account_code', '2000', 'entry_type', 'credit', 'amount', v_operator_earnings, 'organization_id', v_org_id::text)
  );

  SELECT * INTO v_tx_id FROM public.post_ledger_transaction(
    v_reference, 'payment_collection', v_payment.currency, v_entries,
    v_booking.id, p_payment_id, v_org_id,
    'Payment collection for booking ' || v_booking.reference, v_commission_bps
  );

  INSERT INTO public.operator_balances (organization_id, currency, total_earnings, total_commission, total_fees, available_balance)
  VALUES (v_org_id, v_payment.currency, v_booking.grand_total, v_commission_amount, v_processing_fee, v_operator_earnings)
  ON CONFLICT (organization_id, currency) DO UPDATE
    SET total_earnings = operator_balances.total_earnings + v_booking.grand_total,
        total_commission = operator_balances.total_commission + v_commission_amount,
        total_fees = operator_balances.total_fees + v_processing_fee,
        available_balance = operator_balances.available_balance + v_operator_earnings,
        last_updated_at = now();

  RETURN v_tx_id;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.post_payment_to_ledger(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.post_payment_to_ledger(uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.post_payment_to_ledger(uuid) TO service_role;

-- ----------------------------------------------------------------------------
-- 10. RLS
-- ----------------------------------------------------------------------------
ALTER TABLE public.commission_configs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.commission_configs FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS commission_configs_select ON public.commission_configs;
CREATE POLICY commission_configs_select
  ON public.commission_configs FOR SELECT
  USING (public.is_platform_admin() OR public.has_org_permission(organization_id, 'view_financials'));
DROP POLICY IF EXISTS commission_configs_manage ON public.commission_configs;
CREATE POLICY commission_configs_manage
  ON public.commission_configs FOR ALL
  USING (public.is_platform_admin())
  WITH CHECK (public.is_platform_admin());
GRANT SELECT, INSERT, UPDATE ON public.commission_configs TO authenticated;

ALTER TABLE public.platform_fees ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.platform_fees FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS platform_fees_select ON public.platform_fees;
CREATE POLICY platform_fees_select
  ON public.platform_fees FOR SELECT
  USING (public.is_platform_admin() OR public.has_org_permission(organization_id, 'view_financials'));
GRANT SELECT ON public.platform_fees TO authenticated;

ALTER TABLE public.ledger_accounts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ledger_accounts FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS ledger_accounts_select ON public.ledger_accounts;
CREATE POLICY ledger_accounts_select
  ON public.ledger_accounts FOR SELECT
  USING (public.is_platform_admin() OR organization_id IS NULL OR public.has_org_permission(organization_id, 'view_financials'));
GRANT SELECT ON public.ledger_accounts TO authenticated;

ALTER TABLE public.ledger_transactions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ledger_transactions FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS ledger_transactions_select ON public.ledger_transactions;
CREATE POLICY ledger_transactions_select
  ON public.ledger_transactions FOR SELECT
  USING (public.is_platform_admin() OR public.has_org_permission(organization_id, 'view_financials'));
GRANT SELECT ON public.ledger_transactions TO authenticated;

ALTER TABLE public.ledger_entries ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ledger_entries FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS ledger_entries_select ON public.ledger_entries;
CREATE POLICY ledger_entries_select
  ON public.ledger_entries FOR SELECT
  USING (public.is_platform_admin() OR public.has_org_permission(organization_id, 'view_financials'));
GRANT SELECT ON public.ledger_entries TO authenticated;

ALTER TABLE public.operator_balances ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.operator_balances FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS operator_balances_select ON public.operator_balances;
CREATE POLICY operator_balances_select
  ON public.operator_balances FOR SELECT
  USING (public.is_platform_admin() OR public.has_org_permission(organization_id, 'view_financials'));
GRANT SELECT ON public.operator_balances TO authenticated;

SELECT '0017 ledger + commission + platform_fees + operator_balances installed' AS migration;
