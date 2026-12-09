-- ============================================================================
-- Netlodge 0032: In-app notifications
-- Purpose: private per-user inbox with server/trigger-only creation and
--          owner-only read-state changes.
-- Dependencies: bookings, payments, refunds, organization_invitations,
--               housekeeping_tasks (0028), reviews (0030), profiles,
--               organizations, auth.users.
-- Assumptions: invitations notify an already-registered profile matching the
--              invited email. Unregistered invitees receive the email workflow.
-- Security: no client INSERT/DELETE; UPDATE only through owner-checked RPC.
-- Rollback: drop notification triggers/functions/table. User notification
--           history will be removed; no source business records are changed.
-- ============================================================================

BEGIN;

CREATE TABLE public.notifications (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  organization_id uuid REFERENCES public.organizations(id) ON DELETE CASCADE,
  notification_type text NOT NULL CHECK (notification_type IN (
    'booking_created','new_booking','booking_confirmed','booking_cancelled','booking_expired',
    'payment_success','payment_failed','refund_processed',
    'invitation_received','invitation_accepted','invitation_expired',
    'check_in_reminder','check_out_reminder','housekeeping_assigned','maintenance_reported',
    'review_received','payout_approved','payout_completed','property_published','property_suspended'
  )),
  title text NOT NULL CHECK (char_length(trim(title)) BETWEEN 1 AND 180),
  body text CHECK (body IS NULL OR char_length(body)<=4000),
  related_entity_type text CHECK (related_entity_type IS NULL OR related_entity_type IN (
    'booking','payment','refund','property','invitation','housekeeping_task','maintenance_task','review','payout','admin_action'
  )),
  related_entity_id uuid,
  is_read boolean NOT NULL DEFAULT false,
  read_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT notifications_read_consistency CHECK (
    (is_read AND read_at IS NOT NULL) OR (NOT is_read AND read_at IS NULL)
  )
);

CREATE INDEX notifications_user_unread_idx ON public.notifications(user_id,created_at DESC) WHERE NOT is_read;
CREATE INDEX notifications_user_created_idx ON public.notifications(user_id,created_at DESC);
CREATE INDEX notifications_org_idx ON public.notifications(organization_id,created_at DESC) WHERE organization_id IS NOT NULL;
CREATE UNIQUE INDEX notifications_dedupe_uidx
ON public.notifications(user_id,notification_type,related_entity_type,related_entity_id)
WHERE related_entity_id IS NOT NULL;

ALTER TABLE public.notifications ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.notifications FORCE ROW LEVEL SECURITY;

CREATE POLICY notifications_select_own
ON public.notifications FOR SELECT TO authenticated
USING (user_id=(SELECT auth.uid()) AND public.is_active_account((SELECT auth.uid())));

REVOKE ALL ON TABLE public.notifications FROM PUBLIC,anon;
GRANT SELECT ON public.notifications TO authenticated;
REVOKE INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER ON public.notifications FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.create_notification(
  p_user_id uuid,p_type text,p_title text,p_body text DEFAULT NULL,
  p_related_entity_type text DEFAULT NULL,p_related_entity_id uuid DEFAULT NULL,
  p_organization_id uuid DEFAULT NULL
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,public,auth,pg_temp
AS $$
DECLARE v_id uuid;
BEGIN
  IF p_user_id IS NULL OR p_type IS NULL OR p_title IS NULL OR char_length(trim(p_title))=0 THEN
    RAISE EXCEPTION 'notification recipient, type and title are required' USING ERRCODE='22023';
  END IF;
  INSERT INTO public.notifications(user_id,organization_id,notification_type,title,body,related_entity_type,related_entity_id)
  VALUES(p_user_id,p_organization_id,p_type,p_title,p_body,p_related_entity_type,p_related_entity_id)
  ON CONFLICT (user_id,notification_type,related_entity_type,related_entity_id)
    WHERE related_entity_id IS NOT NULL DO NOTHING
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.mark_notification_read(p_notification_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,public,auth,pg_temp
AS $$
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_active_account(auth.uid()) THEN RAISE EXCEPTION 'active authenticated account required' USING ERRCODE='42501'; END IF;
  UPDATE public.notifications SET is_read=true,read_at=COALESCE(read_at,now())
  WHERE id=p_notification_id AND user_id=auth.uid();
  IF NOT FOUND THEN RAISE EXCEPTION 'notification not found or not owned by caller' USING ERRCODE='42501'; END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.mark_all_notifications_read()
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,public,auth,pg_temp
AS $$
DECLARE v_count integer;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_active_account(auth.uid()) THEN RAISE EXCEPTION 'active authenticated account required' USING ERRCODE='42501'; END IF;
  UPDATE public.notifications SET is_read=true,read_at=now()
  WHERE user_id=auth.uid() AND NOT is_read;
  GET DIAGNOSTICS v_count=ROW_COUNT;
  RETURN v_count;
END;
$$;

CREATE OR REPLACE FUNCTION public.notify_booking_change()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,public,auth,pg_temp
AS $$
DECLARE v_type text; v_title text;
BEGIN
  IF TG_OP='INSERT' THEN
    IF NEW.guest_user_id IS NOT NULL THEN
      PERFORM public.create_notification(NEW.guest_user_id,'booking_created','Booking request received',
        'Your booking request has been created.','booking',NEW.id,NEW.organization_id);
    END IF;
    IF NEW.organization_id IS NOT NULL THEN
      PERFORM public.create_notification(m.user_id,'new_booking','New booking request',
        'A new booking request requires attention.','booking',NEW.id,NEW.organization_id)
      FROM (
        SELECT user_id FROM public.organization_members WHERE organization_id=NEW.organization_id
        UNION
        SELECT pm.user_id FROM public.property_memberships pm WHERE pm.property_id=NEW.property_id
      ) m;
    END IF;
  ELSIF NEW.status IS DISTINCT FROM OLD.status AND NEW.guest_user_id IS NOT NULL THEN
    v_type:=CASE NEW.status WHEN 'confirmed' THEN 'booking_confirmed' WHEN 'cancelled' THEN 'booking_cancelled' WHEN 'expired' THEN 'booking_expired' ELSE NULL END;
    v_title:=CASE NEW.status WHEN 'confirmed' THEN 'Booking confirmed' WHEN 'cancelled' THEN 'Booking cancelled' WHEN 'expired' THEN 'Booking expired' ELSE NULL END;
    IF v_type IS NOT NULL THEN
      PERFORM public.create_notification(NEW.guest_user_id,v_type,v_title,
        'Your booking status has been updated.','booking',NEW.id,NEW.organization_id);
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER bookings_notify_insert
AFTER INSERT ON public.bookings FOR EACH ROW EXECUTE FUNCTION public.notify_booking_change();
CREATE TRIGGER bookings_notify_status
AFTER UPDATE OF status ON public.bookings FOR EACH ROW EXECUTE FUNCTION public.notify_booking_change();

CREATE OR REPLACE FUNCTION public.notify_payment_or_refund()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,public,auth,pg_temp
AS $$
DECLARE v_guest uuid; v_org uuid; v_booking uuid;
BEGIN
  IF TG_TABLE_NAME='payments' THEN
    IF NEW.status='success' AND (TG_OP='INSERT' OR OLD.status IS DISTINCT FROM NEW.status) AND NEW.guest_user_id IS NOT NULL THEN
      PERFORM public.create_notification(NEW.guest_user_id,'payment_success','Payment received',
        'Your payment has been successfully verified.','payment',NEW.id,NEW.organization_id);
    END IF;
  ELSE
    IF NEW.status='processed' AND (TG_OP='INSERT' OR OLD.status IS DISTINCT FROM NEW.status) THEN
      SELECT guest_user_id INTO v_guest FROM public.bookings WHERE id=NEW.booking_id;
      IF v_guest IS NOT NULL THEN
        PERFORM public.create_notification(v_guest,'refund_processed','Refund processed',
          'Your refund has been marked as processed.','refund',NEW.id,NEW.organization_id);
      END IF;
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER payments_notify_success
AFTER INSERT OR UPDATE OF status ON public.payments FOR EACH ROW EXECUTE FUNCTION public.notify_payment_or_refund();
CREATE TRIGGER refunds_notify_processed
AFTER INSERT OR UPDATE OF status ON public.refunds FOR EACH ROW EXECUTE FUNCTION public.notify_payment_or_refund();

CREATE OR REPLACE FUNCTION public.notify_invitation_received()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,public,auth,pg_temp
AS $$
DECLARE v_user uuid;
BEGIN
  SELECT id INTO v_user FROM public.profiles WHERE email=NEW.invited_email LIMIT 1;
  IF v_user IS NOT NULL THEN
    PERFORM public.create_notification(v_user,'invitation_received','Organization invitation received',
      'You have been invited to join an organization.','invitation',NEW.id,NEW.organization_id);
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER organization_invitation_notify
AFTER INSERT ON public.organization_invitations FOR EACH ROW EXECUTE FUNCTION public.notify_invitation_received();

CREATE OR REPLACE FUNCTION public.notify_housekeeping_assignee()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,public,auth,pg_temp
AS $$
BEGIN
  IF NEW.assigned_to IS NOT NULL AND (TG_OP='INSERT' OR OLD.assigned_to IS DISTINCT FROM NEW.assigned_to) THEN
    PERFORM public.create_notification(NEW.assigned_to,'housekeeping_assigned','Housekeeping task assigned',
      'A housekeeping task has been assigned to you.','housekeeping_task',NEW.id,NEW.organization_id);
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER housekeeping_assignee_notify
AFTER INSERT OR UPDATE OF assigned_to ON public.housekeeping_tasks
FOR EACH ROW EXECUTE FUNCTION public.notify_housekeeping_assignee();

CREATE OR REPLACE FUNCTION public.notify_published_review()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,public,auth,pg_temp
AS $$
BEGIN
  IF NEW.is_published AND (TG_OP='INSERT' OR OLD.is_published IS DISTINCT FROM NEW.is_published) THEN
    PERFORM public.create_notification(m.user_id,'review_received','New property review published',
      'A guest review has been published for your property.','review',NEW.id,NEW.organization_id)
    FROM (
      SELECT user_id FROM public.organization_members WHERE organization_id=NEW.organization_id
      UNION
      SELECT user_id FROM public.property_memberships WHERE property_id=NEW.property_id
    ) m;
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER reviews_notify_published
AFTER INSERT OR UPDATE OF is_published ON public.reviews
FOR EACH ROW EXECUTE FUNCTION public.notify_published_review();

CREATE OR REPLACE FUNCTION public.notify_maintenance_reported()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,public,auth,pg_temp
AS $$
BEGIN
  PERFORM public.create_notification(m.user_id,'maintenance_reported','Maintenance issue reported',
    'A maintenance issue requires attention.','maintenance_task',NEW.id,NEW.organization_id)
  FROM (
    SELECT om.user_id
    FROM public.organization_members om
    WHERE om.organization_id=NEW.organization_id
      AND public.role_has_permission(om.role,'manage_maintenance')
    UNION
    SELECT pm.user_id
    FROM public.property_memberships pm
    WHERE pm.property_id=NEW.property_id
      AND public.role_has_permission(pm.role,'manage_maintenance')
  ) m
  WHERE m.user_id IS DISTINCT FROM NEW.reported_by;
  RETURN NEW;
END;
$$;

CREATE TRIGGER maintenance_tasks_notify_reported
AFTER INSERT ON public.maintenance_tasks
FOR EACH ROW EXECUTE FUNCTION public.notify_maintenance_reported();

REVOKE ALL ON FUNCTION public.create_notification(uuid,text,text,text,text,uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.mark_notification_read(uuid) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.mark_all_notifications_read() FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.notify_booking_change() FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.notify_payment_or_refund() FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.notify_invitation_received() FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.notify_housekeeping_assignee() FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.notify_maintenance_reported() FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.notify_published_review() FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.create_notification(uuid,text,text,text,text,uuid,uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.mark_notification_read(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.mark_all_notifications_read() TO authenticated;

COMMIT;
