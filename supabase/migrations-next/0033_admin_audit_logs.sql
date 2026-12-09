-- ============================================================================
-- Netlodge 0033: Append-only platform administration audit log
-- Purpose: durable audit records for privileged platform actions and property
--          lifecycle moderation.
-- Dependencies: properties, organizations, auth.users, is_active_account(),
--               is_platform_admin(), existing property status guard/bypass.
-- Assumptions: 'published' is a marketplace lifecycle state, not a verification
--              badge. This migration does not set or infer property verification.
-- Security: platform-admin-only reads; no direct writes; immutable trigger;
--           RPCs require an active platform administrator.
-- Rollback: drop functions/triggers/table. Audit evidence is permanently lost.
-- ============================================================================

BEGIN;

CREATE TABLE public.admin_audit_logs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  actor_id uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  action text NOT NULL CHECK (action IN (
    'property_published','property_suspended','property_reactivated','property_archived','review_published','review_unpublished',
    'commission_config_changed','payout_approved','payout_rejected','refund_processed',
    'user_banned','user_reactivated','config_changed',
    'admin_action_started','admin_action_completed','admin_action_failed','admin_action_reverted'
  )),
  target_type text CHECK (target_type IS NULL OR target_type IN (
    'property','organization','user','payout','refund','commission_config','admin_action','system'
  )),
  target_id uuid,
  organization_id uuid REFERENCES public.organizations(id) ON DELETE SET NULL,
  details jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(details)='object'),
  ip_address inet,
  user_agent text CHECK (user_agent IS NULL OR char_length(user_agent)<=1000),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX admin_audit_logs_created_idx ON public.admin_audit_logs(created_at DESC);
CREATE INDEX admin_audit_logs_actor_created_idx ON public.admin_audit_logs(actor_id,created_at DESC) WHERE actor_id IS NOT NULL;
CREATE INDEX admin_audit_logs_target_idx ON public.admin_audit_logs(target_type,target_id,created_at DESC) WHERE target_id IS NOT NULL;
CREATE INDEX admin_audit_logs_org_created_idx ON public.admin_audit_logs(organization_id,created_at DESC) WHERE organization_id IS NOT NULL;

ALTER TABLE public.admin_audit_logs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.admin_audit_logs FORCE ROW LEVEL SECURITY;

CREATE POLICY admin_audit_logs_platform_admin_read
ON public.admin_audit_logs FOR SELECT TO authenticated
USING (public.is_active_account((SELECT auth.uid())) AND public.is_platform_admin());

REVOKE ALL ON TABLE public.admin_audit_logs FROM PUBLIC,anon;
GRANT SELECT ON public.admin_audit_logs TO authenticated;
REVOKE INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER ON public.admin_audit_logs FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.prevent_admin_audit_mutation()
RETURNS trigger LANGUAGE plpgsql
SET search_path=pg_catalog,public,auth,pg_temp
AS $$
BEGIN
  RAISE EXCEPTION 'admin audit logs are append-only' USING ERRCODE='55000';
END;
$$;

CREATE TRIGGER admin_audit_logs_immutable_update_delete
BEFORE UPDATE OR DELETE ON public.admin_audit_logs
FOR EACH ROW EXECUTE FUNCTION public.prevent_admin_audit_mutation();

CREATE TRIGGER admin_audit_logs_immutable_truncate
BEFORE TRUNCATE ON public.admin_audit_logs
FOR EACH STATEMENT EXECUTE FUNCTION public.prevent_admin_audit_mutation();

CREATE OR REPLACE FUNCTION public.log_admin_action(
  p_action text,p_target_type text,p_target_id uuid,p_details jsonb DEFAULT '{}'::jsonb
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,public,auth,pg_temp
AS $$
DECLARE v_id uuid; v_org uuid; v_headers jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_active_account(auth.uid()) OR NOT public.is_platform_admin() THEN
    RAISE EXCEPTION 'active platform administrator required' USING ERRCODE='42501';
  END IF;
  IF p_details IS NOT NULL AND jsonb_typeof(p_details)<>'object' THEN RAISE EXCEPTION 'details must be a JSON object' USING ERRCODE='22023'; END IF;
  IF p_target_type='property' AND p_target_id IS NOT NULL THEN
    SELECT organization_id INTO v_org FROM public.properties WHERE id=p_target_id;
  END IF;
  -- Forwarded IP headers can be client-controlled; do not treat them as
  -- authoritative audit identity. Capture only the descriptive user-agent.
  BEGIN
    v_headers:=NULLIF(current_setting('request.headers',true),'')::jsonb;
  EXCEPTION WHEN OTHERS THEN
    v_headers:=NULL;
  END;
  INSERT INTO public.admin_audit_logs(actor_id,action,target_type,target_id,organization_id,details,ip_address,user_agent)
  VALUES(auth.uid(),p_action,p_target_type,p_target_id,v_org,COALESCE(p_details,'{}'::jsonb),
    NULL,left(v_headers->>'user-agent',1000))
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.publish_review(p_review_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,public,auth,pg_temp
AS $$
DECLARE v_review public.reviews%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_active_account(auth.uid()) OR NOT public.is_platform_admin() THEN
    RAISE EXCEPTION 'active platform administrator required' USING ERRCODE='42501';
  END IF;
  SELECT * INTO v_review FROM public.reviews WHERE id=p_review_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'review not found'; END IF;
  IF v_review.is_published THEN RETURN; END IF;
  UPDATE public.reviews SET is_published=true,published_at=now() WHERE id=p_review_id;
  PERFORM public.log_admin_action('review_published','property',v_review.property_id,
    jsonb_build_object('review_id',p_review_id,'booking_id',v_review.booking_id));
END;
$$;

CREATE OR REPLACE FUNCTION public.unpublish_review(p_review_id uuid,p_reason text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,public,auth,pg_temp
AS $$
DECLARE v_review public.reviews%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_active_account(auth.uid()) OR NOT public.is_platform_admin() THEN
    RAISE EXCEPTION 'active platform administrator required' USING ERRCODE='42501';
  END IF;
  IF p_reason IS NULL OR char_length(trim(p_reason))<5 OR char_length(p_reason)>2000 THEN
    RAISE EXCEPTION 'a 5-2000 character moderation reason is required' USING ERRCODE='22023';
  END IF;
  SELECT * INTO v_review FROM public.reviews WHERE id=p_review_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'review not found'; END IF;
  IF NOT v_review.is_published THEN RETURN; END IF;
  UPDATE public.reviews SET is_published=false,published_at=NULL WHERE id=p_review_id;
  PERFORM public.log_admin_action('review_unpublished','property',v_review.property_id,
    jsonb_build_object('review_id',p_review_id,'reason',p_reason));
END;
$$;

CREATE OR REPLACE FUNCTION public.publish_property(p_property_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,public,auth,pg_temp
AS $$
DECLARE v_property public.properties%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_active_account(auth.uid()) OR NOT public.is_platform_admin() THEN
    RAISE EXCEPTION 'active platform administrator required' USING ERRCODE='42501';
  END IF;
  SELECT * INTO v_property FROM public.properties WHERE id=p_property_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'property not found'; END IF;
  IF v_property.status='published' THEN RETURN; END IF;
  IF v_property.status<>'pending_review' THEN RAISE EXCEPTION 'only properties pending review can be published'; END IF;
  PERFORM set_config('netlodge.bypass_guard','true',true);
  UPDATE public.properties SET status='published' WHERE id=p_property_id;
  PERFORM public.log_admin_action('property_published','property',p_property_id,jsonb_build_object('previous_status',v_property.status));
END;
$$;

CREATE OR REPLACE FUNCTION public.suspend_property(p_property_id uuid,p_reason text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,public,auth,pg_temp
AS $$
DECLARE v_property public.properties%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_active_account(auth.uid()) OR NOT public.is_platform_admin() THEN
    RAISE EXCEPTION 'active platform administrator required' USING ERRCODE='42501';
  END IF;
  IF p_reason IS NULL OR char_length(trim(p_reason))<5 OR char_length(p_reason)>2000 THEN RAISE EXCEPTION 'a 5-2000 character suspension reason is required' USING ERRCODE='22023'; END IF;
  SELECT * INTO v_property FROM public.properties WHERE id=p_property_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'property not found'; END IF;
  IF v_property.status='suspended' THEN RETURN; END IF;
  IF v_property.status<>'published' THEN RAISE EXCEPTION 'only published properties can be suspended'; END IF;
  PERFORM set_config('netlodge.bypass_guard','true',true);
  UPDATE public.properties SET status='suspended' WHERE id=p_property_id;
  PERFORM public.log_admin_action('property_suspended','property',p_property_id,jsonb_build_object('reason',p_reason,'previous_status',v_property.status));
END;
$$;

CREATE OR REPLACE FUNCTION public.reactivate_property(p_property_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,public,auth,pg_temp
AS $$
DECLARE v_property public.properties%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_active_account(auth.uid()) OR NOT public.is_platform_admin() THEN
    RAISE EXCEPTION 'active platform administrator required' USING ERRCODE='42501';
  END IF;
  SELECT * INTO v_property FROM public.properties WHERE id=p_property_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'property not found'; END IF;
  IF v_property.status='published' THEN RETURN; END IF;
  IF v_property.status<>'suspended' THEN RAISE EXCEPTION 'only suspended properties can be reactivated'; END IF;
  PERFORM set_config('netlodge.bypass_guard','true',true);
  UPDATE public.properties SET status='published' WHERE id=p_property_id;
  PERFORM public.log_admin_action('property_reactivated','property',p_property_id,jsonb_build_object('previous_status',v_property.status));
END;
$$;

REVOKE ALL ON FUNCTION public.prevent_admin_audit_mutation() FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.log_admin_action(text,text,uuid,jsonb) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.publish_property(uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.suspend_property(uuid,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.reactivate_property(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.publish_property(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.suspend_property(uuid,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.reactivate_property(uuid) TO authenticated;

COMMIT;
