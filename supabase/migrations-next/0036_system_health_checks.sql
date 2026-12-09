-- ============================================================================
-- Netlodge 0036: Database health and reconciliation checks
-- Purpose: persist service-role health results for ledger, inventory, booking,
--          payment reconciliation, and expired booking holds.
-- Dependencies: ledger_transactions, ledger_entries, inventory_days, bookings,
--               payment_attempts, payments, auth.users, is_platform_admin().
-- Assumptions: ledger_entries.entry_type uses 'debit'/'credit'; successful
--              payments should have a ledger transaction. Awaiting-payment
--              bookings without an attempt are diagnostic, not automatically
--              critical. Expired-hold cleanup is intentionally NOT executed
--              here: this health routine is read-only except for its own log.
-- Security: platform-admin-only reads; service_role-only execution; no client
--           writes or client access to health internals.
-- Rollback: drop function/table. Historical health snapshots will be lost.
-- ============================================================================

BEGIN;

CREATE TABLE public.system_health_checks (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  check_type text NOT NULL CHECK (check_type IN (
    'ledger_balance','inventory_negative','booking_orphan','payment_unmatched','expired_holds_cleanup'
  )),
  status text NOT NULL CHECK (status IN ('healthy','warning','critical')),
  details jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(details)='object'),
  checked_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX system_health_checks_type_time_idx ON public.system_health_checks(check_type,checked_at DESC);
CREATE INDEX system_health_checks_status_time_idx ON public.system_health_checks(status,checked_at DESC);

ALTER TABLE public.system_health_checks ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.system_health_checks FORCE ROW LEVEL SECURITY;

CREATE POLICY system_health_checks_admin_read
ON public.system_health_checks FOR SELECT TO authenticated
USING (public.is_active_account((SELECT auth.uid())) AND public.is_platform_admin());

REVOKE ALL ON TABLE public.system_health_checks FROM PUBLIC,anon;
GRANT SELECT ON public.system_health_checks TO authenticated;
REVOKE INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER ON public.system_health_checks FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.run_health_checks()
RETURNS TABLE(check_type text,status text,details jsonb,checked_at timestamptz)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,public,auth,pg_temp
AS $$
DECLARE
  v_count bigint;
  v_samples jsonb;
  v_status text;
  v_details jsonb;
  v_checked timestamptz;
BEGIN
  -- This function is executable only by service_role; no user JWT is accepted.

  -- 1. Double-entry ledger balance: each posted transaction must net to zero.
  SELECT count(*) INTO v_count
  FROM (
    SELECT lt.id
    FROM public.ledger_transactions lt
    LEFT JOIN public.ledger_entries le ON le.ledger_transaction_id=lt.id
    WHERE lt.status='posted'
    GROUP BY lt.id
    HAVING COALESCE(sum(CASE WHEN le.entry_type='debit' THEN le.amount ELSE 0 END),0)
        <> COALESCE(sum(CASE WHEN le.entry_type='credit' THEN le.amount ELSE 0 END),0)
  ) q;
  SELECT COALESCE(jsonb_agg(id),'[]'::jsonb) INTO v_samples
  FROM (SELECT lt.id FROM public.ledger_transactions lt
    LEFT JOIN public.ledger_entries le ON le.ledger_transaction_id=lt.id
    WHERE lt.status='posted' GROUP BY lt.id
    HAVING COALESCE(sum(CASE WHEN le.entry_type='debit' THEN le.amount ELSE 0 END),0)
        <> COALESCE(sum(CASE WHEN le.entry_type='credit' THEN le.amount ELSE 0 END),0)
    ORDER BY lt.id LIMIT 20) s;
  v_status:=CASE WHEN v_count=0 THEN 'healthy' ELSE 'critical' END;
  v_details:=jsonb_build_object('unbalanced_transactions',v_count,'sample_ids',v_samples);
  INSERT INTO public.system_health_checks(check_type,status,details) VALUES('ledger_balance',v_status,v_details)
  RETURNING system_health_checks.checked_at INTO v_checked;
  check_type:='ledger_balance'; status:=v_status; details:=v_details; checked_at:=v_checked; RETURN NEXT;

  -- 2. Inventory arithmetic / negative availability.
  SELECT count(*) INTO v_count FROM public.inventory_days
  WHERE available<0 OR available IS DISTINCT FROM (total-held-booked-blocked);
  SELECT COALESCE(jsonb_agg(id),'[]'::jsonb) INTO v_samples
  FROM (SELECT id FROM public.inventory_days
    WHERE available<0 OR available IS DISTINCT FROM (total-held-booked-blocked)
    ORDER BY id LIMIT 20) s;
  v_status:=CASE WHEN v_count=0 THEN 'healthy' ELSE 'critical' END;
  v_details:=jsonb_build_object('invalid_inventory_rows',v_count,'sample_ids',v_samples);
  INSERT INTO public.system_health_checks(check_type,status,details) VALUES('inventory_negative',v_status,v_details)
  RETURNING system_health_checks.checked_at INTO v_checked;
  check_type:='inventory_negative'; status:=v_status; details:=v_details; checked_at:=v_checked; RETURN NEXT;

  -- 3. Settled bookings without any payment attempt (cash/manual exceptions
  --    require operator review; this is a warning, not an automatic failure).
  SELECT count(*) INTO v_count
  FROM public.bookings b
  WHERE b.status IN ('confirmed','checked_in','checked_out')
    AND NOT EXISTS(SELECT 1 FROM public.payment_attempts pa WHERE pa.booking_id=b.id);
  SELECT COALESCE(jsonb_agg(id),'[]'::jsonb) INTO v_samples
  FROM (SELECT b.id FROM public.bookings b
    WHERE b.status IN ('confirmed','checked_in','checked_out')
      AND NOT EXISTS(SELECT 1 FROM public.payment_attempts pa WHERE pa.booking_id=b.id)
    ORDER BY b.created_at DESC LIMIT 20) s;
  v_status:=CASE WHEN v_count=0 THEN 'healthy' ELSE 'warning' END;
  v_details:=jsonb_build_object('settled_bookings_without_payment_attempt',v_count,'sample_ids',v_samples);
  INSERT INTO public.system_health_checks(check_type,status,details) VALUES('booking_orphan',v_status,v_details)
  RETURNING system_health_checks.checked_at INTO v_checked;
  check_type:='booking_orphan'; status:=v_status; details:=v_details; checked_at:=v_checked; RETURN NEXT;

  -- 4. Successful payments not represented in the canonical ledger.
  SELECT count(*) INTO v_count
  FROM public.payments p
  WHERE p.status='success'
    AND NOT EXISTS(SELECT 1 FROM public.ledger_transactions lt WHERE lt.payment_id=p.id);
  SELECT COALESCE(jsonb_agg(id),'[]'::jsonb) INTO v_samples
  FROM (SELECT p.id FROM public.payments p
    WHERE p.status='success'
      AND NOT EXISTS(SELECT 1 FROM public.ledger_transactions lt WHERE lt.payment_id=p.id)
    ORDER BY p.created_at DESC LIMIT 20) s;
  v_status:=CASE WHEN v_count=0 THEN 'healthy' ELSE 'critical' END;
  v_details:=jsonb_build_object('successful_payments_without_ledger',v_count,'sample_ids',v_samples);
  INSERT INTO public.system_health_checks(check_type,status,details) VALUES('payment_unmatched',v_status,v_details)
  RETURNING system_health_checks.checked_at INTO v_checked;
  check_type:='payment_unmatched'; status:=v_status; details:=v_details; checked_at:=v_checked; RETURN NEXT;

  -- 5. Count expired payment holds. Cleanup is a separate, explicitly scheduled
  --    operation through release_expired_holds(), never a hidden health side effect.
  SELECT count(*) INTO v_count FROM public.bookings
  WHERE status='awaiting_payment' AND hold_expires_at IS NOT NULL AND hold_expires_at<now();
  SELECT COALESCE(jsonb_agg(id),'[]'::jsonb) INTO v_samples
  FROM (SELECT id FROM public.bookings
    WHERE status='awaiting_payment' AND hold_expires_at IS NOT NULL AND hold_expires_at<now()
    ORDER BY hold_expires_at LIMIT 20) s;
  v_status:=CASE WHEN v_count=0 THEN 'healthy' ELSE 'warning' END;
  v_details:=jsonb_build_object('expired_holds_pending_cleanup',v_count,'sample_ids',v_samples,
    'remediation','Invoke release_expired_holds() through the separately authorized reconciliation job.');
  INSERT INTO public.system_health_checks(check_type,status,details) VALUES('expired_holds_cleanup',v_status,v_details)
  RETURNING system_health_checks.checked_at INTO v_checked;
  check_type:='expired_holds_cleanup'; status:=v_status; details:=v_details; checked_at:=v_checked; RETURN NEXT;
END;
$$;

REVOKE ALL ON FUNCTION public.run_health_checks() FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.run_health_checks() TO service_role;

COMMIT;
