-- ============================================================================
-- Netlodge 0034: Structured platform admin action lifecycle
-- Purpose: track initiated/completed/failed/reverted admin operations separately
--          from immutable audit events.
-- Dependencies: admin_audit_logs (0033), auth.users, is_active_account(),
--               is_platform_admin(), is_platform_super_admin().
-- Assumptions: an action is created in 'initiated' state and may be finalized
--              exactly once; the initiating admin or a platform super-admin
--              may finalize it.
-- Rollback: drop functions/table. This removes operational action history.
-- ============================================================================

BEGIN;

CREATE TABLE public.admin_actions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  admin_id uuid NOT NULL, -- Historical actor identifier; retained independently of auth account lifecycle.
  action_type text NOT NULL CHECK (char_length(trim(action_type)) BETWEEN 3 AND 100),
  target_entity text CHECK (target_entity IS NULL OR char_length(target_entity)<=80),
  target_id uuid,
  status text NOT NULL DEFAULT 'initiated' CHECK (status IN ('initiated','completed','failed','reverted')),
  details jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(details)='object'),
  created_at timestamptz NOT NULL DEFAULT now(),
  completed_at timestamptz,
  CONSTRAINT admin_actions_completion_consistency CHECK (
    (status='initiated' AND completed_at IS NULL)
    OR (status<>'initiated' AND completed_at IS NOT NULL)
  )
);

CREATE INDEX admin_actions_admin_created_idx ON public.admin_actions(admin_id,created_at DESC);
CREATE INDEX admin_actions_status_created_idx ON public.admin_actions(status,created_at DESC);
CREATE INDEX admin_actions_target_idx ON public.admin_actions(target_entity,target_id,created_at DESC) WHERE target_id IS NOT NULL;

ALTER TABLE public.admin_actions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.admin_actions FORCE ROW LEVEL SECURITY;

CREATE POLICY admin_actions_platform_admin_read
ON public.admin_actions FOR SELECT TO authenticated
USING (public.is_active_account((SELECT auth.uid())) AND public.is_platform_admin());

REVOKE ALL ON TABLE public.admin_actions FROM PUBLIC,anon;
GRANT SELECT ON public.admin_actions TO authenticated;
REVOKE INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER ON public.admin_actions FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.start_admin_action(
  p_action_type text,p_target_entity text DEFAULT NULL,p_target_id uuid DEFAULT NULL,p_details jsonb DEFAULT '{}'::jsonb
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,public,auth,pg_temp
AS $$
DECLARE v_id uuid;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_active_account(auth.uid()) OR NOT public.is_platform_admin() THEN
    RAISE EXCEPTION 'active platform administrator required' USING ERRCODE='42501';
  END IF;
  IF p_details IS NOT NULL AND jsonb_typeof(p_details)<>'object' THEN RAISE EXCEPTION 'details must be a JSON object' USING ERRCODE='22023'; END IF;
  INSERT INTO public.admin_actions(admin_id,action_type,target_entity,target_id,details)
  VALUES(auth.uid(),p_action_type,p_target_entity,p_target_id,COALESCE(p_details,'{}'::jsonb))
  RETURNING id INTO v_id;
  PERFORM public.log_admin_action('admin_action_started','admin_action',v_id,
    jsonb_build_object('action_type',p_action_type,'target_entity',p_target_entity,'target_id',p_target_id));
  RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.finish_admin_action(
  p_action_id uuid,p_status text,p_details jsonb DEFAULT '{}'::jsonb
) RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,public,auth,pg_temp
AS $$
DECLARE v_action public.admin_actions%ROWTYPE; v_audit_action text;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_active_account(auth.uid()) OR NOT public.is_platform_admin() THEN
    RAISE EXCEPTION 'active platform administrator required' USING ERRCODE='42501';
  END IF;
  IF p_status NOT IN ('completed','failed','reverted') THEN RAISE EXCEPTION 'invalid final action status' USING ERRCODE='22023'; END IF;
  IF p_details IS NOT NULL AND jsonb_typeof(p_details)<>'object' THEN RAISE EXCEPTION 'details must be a JSON object' USING ERRCODE='22023'; END IF;
  SELECT * INTO v_action FROM public.admin_actions WHERE id=p_action_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'admin action not found'; END IF;
  IF v_action.admin_id<>auth.uid() AND NOT public.is_platform_super_admin() THEN
    RAISE EXCEPTION 'only the initiating admin or super-admin may finalize this action' USING ERRCODE='42501';
  END IF;
  IF v_action.status<>'initiated' THEN RAISE EXCEPTION 'admin action is already finalized'; END IF;
  UPDATE public.admin_actions SET status=p_status,completed_at=now(),
    details=details || COALESCE(p_details,'{}'::jsonb)
  WHERE id=p_action_id;
  v_audit_action:=CASE p_status WHEN 'completed' THEN 'admin_action_completed' WHEN 'failed' THEN 'admin_action_failed' ELSE 'admin_action_reverted' END;
  PERFORM public.log_admin_action(v_audit_action,'admin_action',p_action_id,
    jsonb_build_object('action_type',v_action.action_type,'final_status',p_status));
END;
$$;

REVOKE ALL ON FUNCTION public.start_admin_action(text,text,uuid,jsonb) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.finish_admin_action(uuid,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.start_admin_action(text,text,uuid,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.finish_admin_action(uuid,text,jsonb) TO authenticated;

COMMIT;
