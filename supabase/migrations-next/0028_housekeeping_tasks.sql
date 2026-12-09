-- ============================================================================
-- Netlodge 0028: Housekeeping task management
-- Purpose: property-scoped operational tasks and idempotent checkout-cleaning
--          task creation. This follows reconciliation candidates 0026/0027.
-- Dependencies: properties, organizations, units, bookings, profiles,
--               is_active_account(), has_property_permission(),
--               is_platform_admin(), set_updated_at().
-- Assumptions: booking inventory is room-type based and bookings do not yet
--              store an allocated unit_id. Automated checkout tasks are
--              therefore created at property scope and left unassigned.
-- Security: FORCE RLS; no direct client writes; SECURITY DEFINER RPCs validate
--           active accounts, tenant/property scope, and task assignment.
-- Rollback: drop trigger/functions, then table. This deletes task history;
--           export operational records before rollback. No existing rows altered.
-- ============================================================================

BEGIN;

CREATE TABLE public.housekeeping_tasks (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  property_id uuid NOT NULL REFERENCES public.properties(id) ON DELETE CASCADE,
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  unit_id uuid REFERENCES public.units(id) ON DELETE SET NULL,
  booking_id uuid REFERENCES public.bookings(id) ON DELETE SET NULL,
  task_type text NOT NULL CHECK (task_type IN ('checkout_cleaning','deep_clean','maintenance_clean','inspection','other')),
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','in_progress','completed','skipped','overdue')),
  priority text NOT NULL DEFAULT 'normal' CHECK (priority IN ('low','normal','high','urgent')),
  assigned_to uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  assigned_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  notes text CHECK (notes IS NULL OR char_length(notes) <= 5000),
  due_at timestamptz,
  started_at timestamptz,
  completed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT housekeeping_completion_consistency CHECK (
    (status = 'completed' AND completed_at IS NOT NULL)
    OR (status <> 'completed' AND completed_at IS NULL)
  )
);

CREATE INDEX housekeeping_property_status_idx ON public.housekeeping_tasks(property_id,status,created_at DESC);
CREATE INDEX housekeeping_assignee_status_idx ON public.housekeeping_tasks(assigned_to,status) WHERE assigned_to IS NOT NULL;
CREATE INDEX housekeeping_due_idx ON public.housekeeping_tasks(due_at) WHERE status IN ('pending','in_progress');
CREATE UNIQUE INDEX housekeeping_checkout_booking_uidx
  ON public.housekeeping_tasks(booking_id)
  WHERE booking_id IS NOT NULL AND task_type='checkout_cleaning';

CREATE TRIGGER housekeeping_tasks_updated_at
BEFORE UPDATE ON public.housekeeping_tasks
FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

ALTER TABLE public.housekeeping_tasks ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.housekeeping_tasks FORCE ROW LEVEL SECURITY;

CREATE POLICY housekeeping_tasks_select_scoped
ON public.housekeeping_tasks FOR SELECT TO authenticated
USING (
  (SELECT auth.uid()) IS NOT NULL
  AND public.is_active_account((SELECT auth.uid()))
  AND (
    public.has_property_permission(property_id,'manage_housekeeping')
    OR public.has_property_permission(property_id,'view_reservations')
    OR assigned_to = (SELECT auth.uid())
    OR public.is_platform_admin()
  )
);

REVOKE ALL ON TABLE public.housekeeping_tasks FROM PUBLIC,anon;
GRANT SELECT ON public.housekeeping_tasks TO authenticated;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER ON public.housekeeping_tasks FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.create_housekeeping_task(
  p_property_id uuid,
  p_unit_id uuid DEFAULT NULL,
  p_task_type text DEFAULT 'other',
  p_priority text DEFAULT 'normal',
  p_assigned_to uuid DEFAULT NULL,
  p_due_at timestamptz DEFAULT NULL,
  p_notes text DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_org_id uuid;
  v_task_id uuid;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_account(v_uid) THEN
    RAISE EXCEPTION 'active authenticated account required' USING ERRCODE='42501';
  END IF;
  IF NOT public.has_property_permission(p_property_id,'manage_housekeeping') THEN
    RAISE EXCEPTION 'manage_housekeeping permission required' USING ERRCODE='42501';
  END IF;
  IF p_task_type IS NULL OR p_priority IS NULL
     OR p_task_type NOT IN ('checkout_cleaning','deep_clean','maintenance_clean','inspection','other')
     OR p_priority NOT IN ('low','normal','high','urgent') THEN
    RAISE EXCEPTION 'invalid task type or priority' USING ERRCODE='22023';
  END IF;
  SELECT organization_id INTO v_org_id FROM public.properties WHERE id=p_property_id;
  IF v_org_id IS NULL THEN RAISE EXCEPTION 'property not found'; END IF;
  IF p_unit_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.units u WHERE u.id=p_unit_id AND u.property_id=p_property_id
  ) THEN RAISE EXCEPTION 'unit does not belong to property' USING ERRCODE='23514'; END IF;
  IF p_assigned_to IS NOT NULL AND (
    NOT public.is_active_account(p_assigned_to)
    OR NOT EXISTS (
      SELECT 1 FROM public.property_memberships pm
      WHERE pm.property_id=p_property_id AND pm.user_id=p_assigned_to
    )
    AND NOT EXISTS (
      SELECT 1 FROM public.organization_members om
      WHERE om.organization_id=v_org_id AND om.user_id=p_assigned_to
    )
  ) THEN RAISE EXCEPTION 'assignee must be an active member of this property or organization' USING ERRCODE='42501'; END IF;

  INSERT INTO public.housekeeping_tasks(property_id,organization_id,unit_id,task_type,priority,assigned_to,assigned_by,due_at,notes)
  VALUES(p_property_id,v_org_id,p_unit_id,p_task_type,p_priority,p_assigned_to,v_uid,p_due_at,p_notes)
  RETURNING id INTO v_task_id;
  RETURN v_task_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.assign_housekeeping_task(p_task_id uuid,p_assigned_to uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_uid uuid:=auth.uid(); v_task public.housekeeping_tasks%ROWTYPE;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_account(v_uid) THEN RAISE EXCEPTION 'active authenticated account required' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_task FROM public.housekeeping_tasks WHERE id=p_task_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'task not found'; END IF;
  IF NOT public.has_property_permission(v_task.property_id,'manage_housekeeping') THEN RAISE EXCEPTION 'manage_housekeeping permission required' USING ERRCODE='42501'; END IF;
  IF p_assigned_to IS NOT NULL AND (
    NOT public.is_active_account(p_assigned_to)
    OR (NOT EXISTS (SELECT 1 FROM public.property_memberships pm WHERE pm.property_id=v_task.property_id AND pm.user_id=p_assigned_to)
        AND NOT EXISTS (SELECT 1 FROM public.organization_members om WHERE om.organization_id=v_task.organization_id AND om.user_id=p_assigned_to))
  ) THEN RAISE EXCEPTION 'assignee must be an active member of this property or organization' USING ERRCODE='42501'; END IF;
  UPDATE public.housekeeping_tasks SET assigned_to=p_assigned_to,assigned_by=v_uid WHERE id=p_task_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.start_housekeeping_task(p_task_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_uid uuid:=auth.uid(); v_task public.housekeeping_tasks%ROWTYPE;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_account(v_uid) THEN RAISE EXCEPTION 'active authenticated account required' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_task FROM public.housekeeping_tasks WHERE id=p_task_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'task not found'; END IF;
  IF v_task.assigned_to IS DISTINCT FROM v_uid AND NOT public.has_property_permission(v_task.property_id,'manage_housekeeping') THEN
    RAISE EXCEPTION 'assigned staff member or housekeeping manager required' USING ERRCODE='42501';
  END IF;
  IF v_task.status NOT IN ('pending','overdue') THEN RAISE EXCEPTION 'task cannot be started from status %',v_task.status; END IF;
  UPDATE public.housekeeping_tasks SET status='in_progress',started_at=COALESCE(started_at,now()),completed_at=NULL WHERE id=p_task_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.complete_housekeeping_task(p_task_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_uid uuid:=auth.uid(); v_task public.housekeeping_tasks%ROWTYPE;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_account(v_uid) THEN RAISE EXCEPTION 'active authenticated account required' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_task FROM public.housekeeping_tasks WHERE id=p_task_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'task not found'; END IF;
  IF v_task.assigned_to IS DISTINCT FROM v_uid AND NOT public.has_property_permission(v_task.property_id,'manage_housekeeping') THEN
    RAISE EXCEPTION 'assigned staff member or housekeeping manager required' USING ERRCODE='42501';
  END IF;
  IF v_task.status NOT IN ('pending','in_progress','overdue') THEN RAISE EXCEPTION 'task cannot be completed from status %',v_task.status; END IF;
  UPDATE public.housekeeping_tasks SET status='completed',completed_at=now() WHERE id=p_task_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.create_checkout_cleaning_task()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_org_id uuid;
BEGIN
  IF NEW.status='checked_out' AND OLD.status IS DISTINCT FROM NEW.status AND NEW.property_id IS NOT NULL THEN
    SELECT organization_id INTO v_org_id FROM public.properties WHERE id=NEW.property_id;
    IF v_org_id IS NULL THEN RETURN NEW; END IF;
    INSERT INTO public.housekeeping_tasks(property_id,organization_id,booking_id,task_type,status,priority,due_at,notes)
    VALUES(NEW.property_id,v_org_id,NEW.id,'checkout_cleaning','pending','high',now(),
           'Automatically generated after guest checkout. Assign the physical unit after room allocation is confirmed.')
    ON CONFLICT (booking_id) WHERE booking_id IS NOT NULL AND task_type='checkout_cleaning' DO NOTHING;
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER bookings_checkout_housekeeping
AFTER UPDATE OF status ON public.bookings
FOR EACH ROW EXECUTE FUNCTION public.create_checkout_cleaning_task();

REVOKE ALL ON FUNCTION public.create_housekeeping_task(uuid,uuid,text,text,uuid,timestamptz,text) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.assign_housekeeping_task(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.start_housekeeping_task(uuid) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.complete_housekeeping_task(uuid) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.create_checkout_cleaning_task() FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.create_housekeeping_task(uuid,uuid,text,text,uuid,timestamptz,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.assign_housekeeping_task(uuid,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.start_housekeeping_task(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.complete_housekeeping_task(uuid) TO authenticated;

COMMIT;
