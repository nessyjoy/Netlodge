-- ============================================================================
-- Netlodge 0029: Maintenance issue tracking
-- Purpose: track reported maintenance work separately from inventory-blocking
--          maintenance_blocks. Costs are stored as bigint minor currency units.
-- Dependencies: properties, organizations, units, maintenance_blocks,
--               currency_code, is_active_account(), has_property_permission().
-- Assumptions: property-level issues may have NULL unit_id; organization_id is
--              derived from the selected property, never trusted from client.
-- Rollback: drop RPCs and table. Export maintenance history before rollback.
-- ============================================================================

BEGIN;

CREATE TABLE public.maintenance_tasks (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  property_id uuid NOT NULL REFERENCES public.properties(id) ON DELETE CASCADE,
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  unit_id uuid REFERENCES public.units(id) ON DELETE SET NULL,
  reported_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  assigned_to uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  issue_type text NOT NULL CHECK (issue_type IN ('plumbing','electrical','hvac','structural','appliance','other')),
  status text NOT NULL DEFAULT 'reported' CHECK (status IN ('reported','acknowledged','in_progress','resolved','wont_fix')),
  priority text NOT NULL DEFAULT 'normal' CHECK (priority IN ('low','normal','high','urgent')),
  description text NOT NULL CHECK (char_length(trim(description)) BETWEEN 5 AND 10000),
  resolution_notes text CHECK (resolution_notes IS NULL OR char_length(resolution_notes)<=10000),
  cost_amount bigint CHECK (cost_amount IS NULL OR cost_amount>=0),
  cost_currency public.currency_code NOT NULL DEFAULT 'NGN',
  linked_maintenance_block_id uuid REFERENCES public.maintenance_blocks(id) ON DELETE SET NULL,
  resolved_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT maintenance_task_resolution_consistency CHECK (
    (status='resolved' AND resolved_at IS NOT NULL)
    OR (status<>'resolved' AND resolved_at IS NULL)
  )
);

CREATE INDEX maintenance_tasks_property_status_idx ON public.maintenance_tasks(property_id,status,created_at DESC);
CREATE INDEX maintenance_tasks_assignee_status_idx ON public.maintenance_tasks(assigned_to,status) WHERE assigned_to IS NOT NULL;
CREATE INDEX maintenance_tasks_open_priority_idx ON public.maintenance_tasks(priority,created_at) WHERE status IN ('reported','acknowledged','in_progress');

CREATE TRIGGER maintenance_tasks_updated_at
BEFORE UPDATE ON public.maintenance_tasks
FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

ALTER TABLE public.maintenance_tasks ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.maintenance_tasks FORCE ROW LEVEL SECURITY;

CREATE POLICY maintenance_tasks_select_scoped
ON public.maintenance_tasks FOR SELECT TO authenticated
USING (
  (SELECT auth.uid()) IS NOT NULL
  AND public.is_active_account((SELECT auth.uid()))
  AND (
    public.has_property_permission(property_id,'manage_maintenance')
    OR public.has_property_permission(property_id,'view_reservations')
    OR reported_by=(SELECT auth.uid())
    OR assigned_to=(SELECT auth.uid())
    OR public.is_platform_admin()
  )
);

REVOKE ALL ON TABLE public.maintenance_tasks FROM PUBLIC,anon;
GRANT SELECT ON public.maintenance_tasks TO authenticated;
REVOKE INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER ON public.maintenance_tasks FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.report_maintenance_issue(
  p_property_id uuid,p_unit_id uuid,p_issue_type text,p_priority text,p_description text
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_uid uuid:=auth.uid(); v_org uuid; v_id uuid;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_account(v_uid) THEN RAISE EXCEPTION 'active authenticated account required' USING ERRCODE='42501'; END IF;
  IF NOT (public.has_property_permission(p_property_id,'manage_maintenance')
       OR public.has_property_permission(p_property_id,'manage_property_settings')) THEN
    RAISE EXCEPTION 'maintenance reporting permission required' USING ERRCODE='42501';
  END IF;
  IF p_issue_type IS NULL OR p_priority IS NULL
     OR p_issue_type NOT IN ('plumbing','electrical','hvac','structural','appliance','other')
     OR p_priority NOT IN ('low','normal','high','urgent') THEN RAISE EXCEPTION 'invalid issue type or priority' USING ERRCODE='22023'; END IF;
  SELECT organization_id INTO v_org FROM public.properties WHERE id=p_property_id;
  IF v_org IS NULL THEN RAISE EXCEPTION 'property not found'; END IF;
  IF p_unit_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.units WHERE id=p_unit_id AND property_id=p_property_id) THEN
    RAISE EXCEPTION 'unit does not belong to property' USING ERRCODE='23514';
  END IF;
  INSERT INTO public.maintenance_tasks(property_id,organization_id,unit_id,reported_by,issue_type,priority,description)
  VALUES(p_property_id,v_org,p_unit_id,v_uid,p_issue_type,p_priority,p_description)
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.assign_maintenance_task(p_task_id uuid,p_assigned_to uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_task public.maintenance_tasks%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_active_account(auth.uid()) THEN RAISE EXCEPTION 'active authenticated account required' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_task FROM public.maintenance_tasks WHERE id=p_task_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'maintenance task not found'; END IF;
  IF NOT public.has_property_permission(v_task.property_id,'manage_maintenance') THEN RAISE EXCEPTION 'manage_maintenance permission required' USING ERRCODE='42501'; END IF;
  IF p_assigned_to IS NOT NULL AND (
    NOT public.is_active_account(p_assigned_to)
    OR (NOT EXISTS(SELECT 1 FROM public.property_memberships pm WHERE pm.property_id=v_task.property_id AND pm.user_id=p_assigned_to)
        AND NOT EXISTS(SELECT 1 FROM public.organization_members om WHERE om.organization_id=v_task.organization_id AND om.user_id=p_assigned_to))
  ) THEN RAISE EXCEPTION 'assignee must be an active member of this property or organization' USING ERRCODE='42501'; END IF;
  UPDATE public.maintenance_tasks SET assigned_to=p_assigned_to,status=CASE WHEN status='reported' THEN 'acknowledged' ELSE status END WHERE id=p_task_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.resolve_maintenance_task(p_task_id uuid,p_resolution_notes text,p_cost_amount bigint DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_task public.maintenance_tasks%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_active_account(auth.uid()) THEN RAISE EXCEPTION 'active authenticated account required' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_task FROM public.maintenance_tasks WHERE id=p_task_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'maintenance task not found'; END IF;
  IF NOT public.has_property_permission(v_task.property_id,'manage_maintenance') THEN RAISE EXCEPTION 'manage_maintenance permission required' USING ERRCODE='42501'; END IF;
  IF v_task.status IN ('resolved','wont_fix') THEN RAISE EXCEPTION 'task is already closed'; END IF;
  IF p_cost_amount IS NOT NULL AND p_cost_amount<0 THEN RAISE EXCEPTION 'cost cannot be negative' USING ERRCODE='22023'; END IF;
  UPDATE public.maintenance_tasks SET status='resolved',resolution_notes=p_resolution_notes,cost_amount=p_cost_amount,resolved_at=now() WHERE id=p_task_id;
END;
$$;

REVOKE ALL ON FUNCTION public.report_maintenance_issue(uuid,uuid,text,text,text) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.assign_maintenance_task(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.resolve_maintenance_task(uuid,text,bigint) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.report_maintenance_issue(uuid,uuid,text,text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.assign_maintenance_task(uuid,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.resolve_maintenance_task(uuid,text,bigint) TO authenticated;

COMMIT;
