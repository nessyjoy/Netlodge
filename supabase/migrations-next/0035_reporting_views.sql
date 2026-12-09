-- ============================================================================
-- Netlodge 0035: Tenant-safe reporting and analytics
-- Purpose: create security-invoker operational views plus non-exposed materialized
--          aggregates for revenue and occupancy.
-- Dependencies: bookings, payments, platform_fees, refunds, operator_balances,
--               inventory_days, room_types, organizations, permission helpers.
-- Assumptions: Postgres 17 supports security_invoker views. Materialized views
--              are stored in a non-exposed schema and never granted to clients.
--              UTC is the reporting-day boundary. Daily revenue is based on
--              successful payments and one platform_fees row per payment.
-- Security: dedicated non-exposed schema inaccessible to anon/authenticated; tenant-scoped
--           report RPCs; refresh RPC is service_role-only.
-- Rollback: drop RPCs, views, materialized views, indexes, and dedicated non-exposed schema
--           only if empty. Reporting snapshots are derived and can be rebuilt.
-- ============================================================================

BEGIN;

CREATE SCHEMA IF NOT EXISTS private;
REVOKE ALL ON SCHEMA netlodge_private FROM PUBLIC,anon,authenticated;
GRANT USAGE ON SCHEMA netlodge_private TO service_role;

CREATE MATERIALIZED VIEW netlodge_netlodge_private.mv_daily_revenue AS
SELECT
  (p.created_at AT TIME ZONE 'UTC')::date AS revenue_date,
  p.organization_id,
  p.currency,
  count(DISTINCT p.id)::bigint AS payment_count,
  sum(p.amount)::bigint AS gross_revenue,
  sum(pf.commission_amount)::bigint AS commission,
  sum(pf.processing_fee_amount)::bigint AS fees,
  sum(pf.operator_earnings)::bigint AS net_earnings
FROM public.payments p
JOIN public.platform_fees pf ON pf.payment_id=p.id
WHERE p.status='success' AND p.organization_id IS NOT NULL
GROUP BY 1,2,3;

CREATE UNIQUE INDEX mv_daily_revenue_key
ON netlodge_netlodge_private.mv_daily_revenue(revenue_date,organization_id,currency);

CREATE MATERIALIZED VIEW netlodge_netlodge_private.mv_occupancy AS
SELECT
  id.date AS occupancy_date,
  rt.property_id,
  rt.id AS room_type_id,
  rt.name AS room_type_name,
  id.total,id.held,id.booked,id.blocked,id.available,
  CASE WHEN id.total>0 THEN round((id.booked::numeric/id.total)*100,2) ELSE 0::numeric END AS occupancy_pct
FROM public.inventory_days id
JOIN public.room_types rt ON rt.id=id.room_type_id;

CREATE UNIQUE INDEX mv_occupancy_key
ON netlodge_netlodge_private.mv_occupancy(occupancy_date,room_type_id);

REVOKE ALL ON netlodge_netlodge_private.mv_daily_revenue,netlodge_netlodge_private.mv_occupancy FROM PUBLIC,anon,authenticated;
GRANT SELECT ON netlodge_netlodge_private.mv_daily_revenue,netlodge_netlodge_private.mv_occupancy TO service_role;

CREATE OR REPLACE VIEW public.v_booking_funnel
WITH (security_invoker=true)
AS
SELECT
  (b.created_at AT TIME ZONE 'UTC')::date AS booking_date,
  b.organization_id,
  count(*) FILTER(WHERE b.status='awaiting_payment')::bigint AS awaiting,
  count(*) FILTER(WHERE b.status='confirmed')::bigint AS confirmed,
  count(*) FILTER(WHERE b.status='cancelled')::bigint AS cancelled,
  count(*) FILTER(WHERE b.status='expired')::bigint AS expired,
  count(*) FILTER(WHERE b.status='checked_in')::bigint AS checked_in,
  count(*) FILTER(WHERE b.status='checked_out')::bigint AS checked_out,
  count(*) FILTER(WHERE b.status='no_show')::bigint AS no_show,
  count(*)::bigint AS total
FROM public.bookings b
GROUP BY 1,2;

CREATE OR REPLACE VIEW public.v_operator_financials
WITH (security_invoker=true)
AS
SELECT
  ob.organization_id,ob.currency,ob.total_earnings,ob.total_commission,
  ob.total_fees,ob.total_refunds,ob.total_payouts,ob.available_balance,ob.pending_balance,
  COALESCE(ps.payment_count,0)::bigint AS payment_count,
  COALESCE(ps.gross_collected,0)::bigint AS gross_collected
FROM public.operator_balances ob
LEFT JOIN (
  SELECT organization_id,currency,count(*)::bigint AS payment_count,sum(amount)::bigint AS gross_collected
  FROM public.payments WHERE status='success'
  GROUP BY organization_id,currency
) ps ON ps.organization_id=ob.organization_id AND ps.currency=ob.currency;

CREATE OR REPLACE VIEW public.v_refund_summary
WITH (security_invoker=true)
AS
SELECT
  r.organization_id,r.currency,count(*)::bigint AS refund_count,
  sum(r.amount)::bigint AS total_refunded,
  count(*) FILTER(WHERE r.status='processed')::bigint AS processed,
  count(*) FILTER(WHERE r.status='pending')::bigint AS pending,
  count(*) FILTER(WHERE r.status='failed')::bigint AS failed
FROM public.refunds r
GROUP BY r.organization_id,r.currency;

REVOKE ALL ON public.v_booking_funnel,public.v_operator_financials,public.v_refund_summary FROM PUBLIC,anon;
GRANT SELECT ON public.v_booking_funnel,public.v_operator_financials,public.v_refund_summary TO authenticated;

CREATE OR REPLACE FUNCTION public.refresh_reporting_views()
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,public,auth,pg_temp
AS $$
BEGIN
  REFRESH MATERIALIZED VIEW CONCURRENTLY netlodge_netlodge_private.mv_daily_revenue;
  REFRESH MATERIALIZED VIEW CONCURRENTLY netlodge_netlodge_private.mv_occupancy;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_daily_revenue_report(
  p_organization_id uuid,p_from date,p_to date
) RETURNS TABLE(
  revenue_date date,currency public.currency_code,payment_count bigint,
  gross_revenue bigint,commission bigint,fees bigint,net_earnings bigint
) LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,public,auth,netlodge_private,pg_temp
AS $$
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_active_account(auth.uid()) THEN RAISE EXCEPTION 'active authenticated account required' USING ERRCODE='42501'; END IF;
  IF p_from IS NULL OR p_to IS NULL OR p_from>p_to OR p_to-p_from>366 THEN RAISE EXCEPTION 'date range must be 1 to 367 days' USING ERRCODE='22023'; END IF;
  IF NOT (public.has_org_permission(p_organization_id,'view_org_reports')
       OR public.has_org_permission(p_organization_id,'view_financials')) THEN
    RAISE EXCEPTION 'organization reporting permission required' USING ERRCODE='42501';
  END IF;
  RETURN QUERY
  SELECT m.revenue_date,m.currency,m.payment_count,m.gross_revenue,m.commission,m.fees,m.net_earnings
  FROM netlodge_netlodge_private.mv_daily_revenue m
  WHERE m.organization_id=p_organization_id AND m.revenue_date BETWEEN p_from AND p_to
  ORDER BY m.revenue_date,m.currency;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_occupancy_report(
  p_property_id uuid,p_from date,p_to date
) RETURNS TABLE(
  occupancy_date date,room_type_id uuid,room_type_name text,
  total integer,held integer,booked integer,blocked integer,available integer,occupancy_pct numeric
) LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,public,auth,netlodge_private,pg_temp
AS $$
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_active_account(auth.uid()) THEN RAISE EXCEPTION 'active authenticated account required' USING ERRCODE='42501'; END IF;
  IF p_from IS NULL OR p_to IS NULL OR p_from>p_to OR p_to-p_from>366 THEN RAISE EXCEPTION 'date range must be 1 to 367 days' USING ERRCODE='22023'; END IF;
  IF NOT (public.has_property_permission(p_property_id,'view_reservations')
       OR public.has_property_permission(p_property_id,'manage_properties')) THEN
    RAISE EXCEPTION 'property reporting permission required' USING ERRCODE='42501';
  END IF;
  RETURN QUERY
  SELECT m.occupancy_date,m.room_type_id,m.room_type_name,m.total,m.held,m.booked,m.blocked,m.available,m.occupancy_pct
  FROM netlodge_netlodge_private.mv_occupancy m
  WHERE m.property_id=p_property_id AND m.occupancy_date BETWEEN p_from AND p_to
  ORDER BY m.occupancy_date,m.room_type_name;
END;
$$;

REVOKE ALL ON FUNCTION public.refresh_reporting_views() FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.get_daily_revenue_report(uuid,date,date) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.get_occupancy_report(uuid,date,date) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.refresh_reporting_views() TO service_role;
GRANT EXECUTE ON FUNCTION public.get_daily_revenue_report(uuid,date,date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_occupancy_report(uuid,date,date) TO authenticated;

COMMIT;
