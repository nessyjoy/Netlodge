-- Netlodge database-module security contract tests.
-- Run after a clean migration replay with psql -v ON_ERROR_STOP=1.
-- This file is read-only: every assertion inspects catalogs, no fixtures or
-- application rows are inserted or changed.

DO $$
DECLARE
  v_table text;
  v_rel regclass;
  v_missing text[];
  v_bad text[];
  v_count integer;
BEGIN
  FOREACH v_table IN ARRAY ARRAY[
    'housekeeping_tasks','maintenance_tasks','reviews','property_rating_summaries',
    'notifications','admin_audit_logs','admin_actions','system_health_checks'
  ] LOOP
    v_rel:=to_regclass('public.'||v_table);
    IF v_rel IS NULL THEN RAISE EXCEPTION 'missing required table public.%',v_table; END IF;
    IF NOT (SELECT relrowsecurity AND relforcerowsecurity FROM pg_class WHERE oid=v_rel) THEN
      RAISE EXCEPTION 'RLS is not enabled and forced for public.%',v_table;
    END IF;
    IF has_table_privilege('anon',v_rel,'INSERT') OR has_table_privilege('anon',v_rel,'UPDATE')
       OR has_table_privilege('anon',v_rel,'DELETE') THEN
      RAISE EXCEPTION 'anon has direct write privileges on public.%',v_table;
    END IF;
    IF v_table NOT IN ('reviews','property_rating_summaries')
       AND has_table_privilege('anon',v_rel,'SELECT') THEN
      RAISE EXCEPTION 'anon can SELECT private table public.%',v_table;
    END IF;
    IF has_table_privilege('authenticated',v_rel,'INSERT') OR has_table_privilege('authenticated',v_rel,'UPDATE')
       OR has_table_privilege('authenticated',v_rel,'DELETE') THEN
      RAISE EXCEPTION 'authenticated has direct write privileges on public.%',v_table;
    END IF;
    IF EXISTS(SELECT 1 FROM pg_policy WHERE polrelid=v_rel AND polcmd IN ('a','w','d','*')) THEN
      RAISE EXCEPTION 'public.% has a client write policy; writes must go through approved RPCs',v_table;
    END IF;
  END LOOP;

  SELECT array_agg(p.oid::regprocedure::text ORDER BY p.oid::regprocedure::text)
  INTO v_bad
  FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
  WHERE n.nspname='public'
    AND p.prosecdef
    AND p.proname = ANY(ARRAY[
      'create_housekeeping_task','assign_housekeeping_task','start_housekeeping_task','complete_housekeeping_task',
      'create_checkout_cleaning_task','report_maintenance_issue','assign_maintenance_task','resolve_maintenance_task',
      'create_review','edit_own_review','publish_review','unpublish_review','reply_to_review',
      'refresh_property_rating_summary','sync_property_rating_summary_trigger',
      'create_notification','mark_notification_read','mark_all_notifications_read',
      'notify_booking_change','notify_payment_or_refund','notify_invitation_received',
      'notify_housekeeping_assignee','notify_maintenance_reported','notify_published_review','log_admin_action',
      'publish_property','suspend_property','reactivate_property','start_admin_action',
      'finish_admin_action','refresh_reporting_views','get_daily_revenue_report',
      'get_occupancy_report','run_health_checks'
    ])
    AND NOT EXISTS (
      SELECT 1 FROM unnest(COALESCE(p.proconfig,'{}'::text[])) cfg
      WHERE regexp_replace(cfg,'[[:space:]]+','','g')='search_path=pg_catalog,public,auth,pg_temp'
    );
  IF v_bad IS NOT NULL THEN RAISE EXCEPTION 'SECURITY DEFINER function(s) missing pinned search_path: %',v_bad; END IF;

  SELECT array_agg(p.oid::regprocedure::text ORDER BY p.oid::regprocedure::text)
  INTO v_bad
  FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
  WHERE n.nspname='public'
    AND p.proname = ANY(ARRAY[
      'create_housekeeping_task','assign_housekeeping_task','start_housekeeping_task','complete_housekeeping_task',
      'report_maintenance_issue','assign_maintenance_task','resolve_maintenance_task',
      'create_review','edit_own_review','publish_review','unpublish_review','reply_to_review',
      'create_notification','mark_notification_read','mark_all_notifications_read',
      'log_admin_action',
      'start_admin_action','finish_admin_action','refresh_reporting_views',
      'get_daily_revenue_report','get_occupancy_report','run_health_checks'
    ])
    AND (has_function_privilege('anon',p.oid,'EXECUTE') );
  IF v_bad IS NOT NULL THEN RAISE EXCEPTION 'untrusted role can execute privileged RPC(s): %',v_bad; END IF;

  IF has_column_privilege('anon','public.reviews','guest_user_id','SELECT')
     OR has_column_privilege('anon','public.reviews','booking_id','SELECT')
     OR has_column_privilege('anon','public.reviews','organization_id','SELECT')
     OR has_column_privilege('authenticated','public.reviews','guest_user_id','SELECT')
     OR has_column_privilege('authenticated','public.reviews','booking_id','SELECT')
     OR has_column_privilege('authenticated','public.reviews','organization_id','SELECT') THEN
    RAISE EXCEPTION 'review API exposes private guest, booking, or tenant identifiers';
  END IF;

  SELECT array_agg(p.oid::regprocedure::text ORDER BY p.oid::regprocedure::text)
  INTO v_bad
  FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
  WHERE n.nspname='public'
    AND p.proname = ANY(ARRAY[
      'create_checkout_cleaning_task','refresh_property_rating_summary',
      'sync_property_rating_summary_trigger','create_notification',
      'notify_booking_change','notify_payment_or_refund','notify_invitation_received',
      'notify_housekeeping_assignee','notify_maintenance_reported','notify_published_review',
      'prevent_admin_audit_mutation','log_admin_action','refresh_reporting_views','run_health_checks'
    ])
    AND has_function_privilege('authenticated',p.oid,'EXECUTE');
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION 'authenticated role can execute internal-only function(s): %',v_bad;
  END IF;

  IF NOT has_function_privilege('service_role','public.create_notification(uuid,text,text,text,text,uuid,uuid)','EXECUTE')
     OR NOT has_function_privilege('service_role','public.refresh_reporting_views()','EXECUTE')
     OR NOT has_function_privilege('service_role','public.run_health_checks()','EXECUTE') THEN
    RAISE EXCEPTION 'required service_role function grants are missing';
  END IF;

  IF has_schema_privilege('anon','netlodge_private','USAGE') OR has_schema_privilege('authenticated','netlodge_private','USAGE') THEN
    RAISE EXCEPTION 'private reporting schema is exposed to anon/authenticated';
  END IF;

  SELECT count(*) INTO v_count
  FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
  WHERE n.nspname='public' AND c.relkind='v'
    AND c.relname IN ('v_booking_funnel','v_operator_financials','v_refund_summary')
    AND COALESCE(c.reloptions,'{}') @> ARRAY['security_invoker=true'];
  IF v_count<>3 THEN RAISE EXCEPTION 'expected 3 security_invoker reporting views, found %',v_count; END IF;

  IF to_regclass('netlodge_private.mv_daily_revenue') IS NULL OR to_regclass('netlodge_private.mv_occupancy') IS NULL THEN
    RAISE EXCEPTION 'private reporting materialized views are missing';
  END IF;
  IF NOT EXISTS(SELECT 1 FROM pg_indexes WHERE schemaname='netlodge_private' AND indexname='mv_daily_revenue_key') THEN
    RAISE EXCEPTION 'daily revenue materialized view lacks required unique index';
  END IF;
  IF NOT EXISTS(SELECT 1 FROM pg_indexes WHERE schemaname='netlodge_private' AND indexname='mv_occupancy_key') THEN
    RAISE EXCEPTION 'occupancy materialized view lacks required unique index';
  END IF;

  IF NOT EXISTS(SELECT 1 FROM pg_indexes WHERE schemaname='public' AND indexname='reviews_booking_id_key')
     AND NOT EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid='public.reviews'::regclass AND contype='u' AND pg_get_constraintdef(oid)='UNIQUE (booking_id)') THEN
    RAISE EXCEPTION 'reviews must enforce one review per booking';
  END IF;
  IF NOT EXISTS(SELECT 1 FROM pg_trigger WHERE tgrelid='public.admin_audit_logs'::regclass AND tgname='admin_audit_logs_immutable_update_delete' AND NOT tgisinternal)
     OR NOT EXISTS(SELECT 1 FROM pg_trigger WHERE tgrelid='public.admin_audit_logs'::regclass AND tgname='admin_audit_logs_immutable_truncate' AND NOT tgisinternal) THEN
    RAISE EXCEPTION 'admin audit log append-only triggers are missing';
  END IF;
  IF NOT EXISTS(SELECT 1 FROM pg_indexes WHERE schemaname='public' AND indexname='housekeeping_checkout_booking_uidx') THEN
    RAISE EXCEPTION 'checkout-cleaning idempotency index is missing';
  END IF;
END;
$$;

-- Exercise the actual column-level grants under the client roles. The query
-- projections intentionally exclude booking, guest and tenant identifiers.
SET ROLE anon;
SELECT id,property_id,rating_overall,rating_cleanliness,rating_location,
       rating_service,rating_value,title,body,is_published,published_at,
       operator_reply,operator_replied_at,created_at,updated_at
FROM public.reviews LIMIT 0;
RESET ROLE;

SET ROLE authenticated;
SELECT id,property_id,rating_overall,rating_cleanliness,rating_location,
       rating_service,rating_value,title,body,is_published,published_at,
       operator_reply,operator_replied_at,created_at,updated_at
FROM public.reviews LIMIT 0;
RESET ROLE;
