
-- Core security and integrity hardening for migrations 0002-0009.

-- 1) Invitation expiry and email-verification enforcement.
ALTER TABLE public.organization_invitations
  ADD COLUMN IF NOT EXISTS expires_at timestamptz NOT NULL DEFAULT (now() + interval '7 days');
ALTER TABLE public.organization_invitations
  ALTER COLUMN expires_at SET DEFAULT (now() + interval '7 days');
CREATE INDEX IF NOT EXISTS organization_invitations_pending_expiry_idx
  ON public.organization_invitations (expires_at)
  WHERE status = 'pending';

CREATE OR REPLACE FUNCTION public.invite_user(
  p_org_id uuid, p_email text, p_role public.organization_role
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE
  v_id uuid;
  v_email citext;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  IF NOT public.has_org_permission(p_org_id, 'manage_staff') THEN
    RAISE EXCEPTION 'forbidden: manage_staff permission required to invite';
  END IF;
  v_email := lower(trim(p_email));
  IF v_email IS NULL OR v_email = '' OR v_email !~ '^.+@.+\..+$' THEN
    RAISE EXCEPTION 'invalid_email';
  END IF;
  IF v_email = public.current_user_email() THEN
    RAISE EXCEPTION 'You cannot invite yourself.';
  END IF;
  IF p_role = 'owner' AND NOT public.current_user_is_org_owner(p_org_id) THEN
    RAISE EXCEPTION 'forbidden: only an owner may invite a new owner';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.organization_invitations
    WHERE organization_id = p_org_id AND invited_email = v_email
      AND status = 'pending' AND expires_at > now()
  ) THEN
    RAISE EXCEPTION 'a pending invitation already exists for this email';
  END IF;

  INSERT INTO public.organization_invitations
    (organization_id, invited_email, role, invited_by, expires_at)
  VALUES (p_org_id, v_email, p_role, auth.uid(), now() + interval '7 days')
  RETURNING id INTO v_id;

  INSERT INTO public.organization_membership_events
    (organization_id, actor_id, target_user_id, event_type, new_role, metadata)
  VALUES (p_org_id, auth.uid(), NULL, 'invitation_created', p_role,
          jsonb_build_object('invitation_id', v_id, 'invited_email', v_email));

  RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.accept_invitation(p_invitation_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE
  v_row record;
  v_email text;
  v_email_confirmed_at timestamptz;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  SELECT email, email_confirmed_at INTO v_email, v_email_confirmed_at
    FROM auth.users WHERE id = auth.uid();
  IF v_email_confirmed_at IS NULL THEN
    RAISE EXCEPTION 'verified email is required to accept an invitation';
  END IF;
  v_email := lower(COALESCE(v_email, public.current_user_email()));

  SELECT id, organization_id, invited_email, role, status, expires_at
    INTO v_row
    FROM public.organization_invitations
    WHERE id = p_invitation_id
    FOR UPDATE;
  IF v_row.id IS NULL THEN RAISE EXCEPTION 'invitation not found'; END IF;
  IF lower(v_row.invited_email::text) <> v_email THEN
    RAISE EXCEPTION 'forbidden: this invitation is not addressed to you';
  END IF;
  IF v_row.status <> 'pending' THEN
    RAISE EXCEPTION 'invitation is no longer pending (status: %)', v_row.status;
  END IF;
  IF v_row.expires_at <= now() THEN
    UPDATE public.organization_invitations SET status = 'expired', resolved_at = now()
      WHERE id = p_invitation_id;
    RAISE EXCEPTION 'invitation has expired';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.organization_members
    WHERE organization_id = v_row.organization_id AND user_id = auth.uid()
  ) THEN
    RAISE EXCEPTION 'you are already a member of this organization; use the authorised role-change workflow';
  END IF;

  INSERT INTO public.organization_members (organization_id, user_id, role)
  VALUES (v_row.organization_id, auth.uid(), v_row.role);

  UPDATE public.organization_invitations
    SET status = 'accepted', accepted_by = auth.uid(), resolved_at = now()
    WHERE id = p_invitation_id;

  INSERT INTO public.organization_membership_events
    (organization_id, actor_id, target_user_id, event_type, new_role, metadata)
  VALUES (v_row.organization_id, auth.uid(), auth.uid(), 'invitation_accepted',
          v_row.role, jsonb_build_object('invitation_id', p_invitation_id));
END;
$$;

CREATE OR REPLACE FUNCTION public.reject_invitation(p_invitation_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_row record;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  SELECT id, organization_id, invited_email, status, expires_at
    INTO v_row FROM public.organization_invitations
    WHERE id = p_invitation_id FOR UPDATE;
  IF v_row.id IS NULL THEN RAISE EXCEPTION 'invitation not found'; END IF;
  IF lower(v_row.invited_email::text) <> lower(public.current_user_email()) THEN
    RAISE EXCEPTION 'forbidden: this invitation is not addressed to you';
  END IF;
  IF v_row.status <> 'pending' THEN RAISE EXCEPTION 'invitation is no longer pending'; END IF;
  IF v_row.expires_at <= now() THEN
    UPDATE public.organization_invitations SET status = 'expired', resolved_at = now()
      WHERE id = p_invitation_id;
    RAISE EXCEPTION 'invitation has expired';
  END IF;
  UPDATE public.organization_invitations
    SET status = 'rejected', resolved_at = now() WHERE id = p_invitation_id;
  INSERT INTO public.organization_membership_events
    (organization_id, actor_id, target_user_id, event_type, metadata)
  VALUES (v_row.organization_id, auth.uid(), auth.uid(), 'invitation_rejected',
          jsonb_build_object('invitation_id', p_invitation_id));
END;
$$;

CREATE OR REPLACE FUNCTION public.revoke_invitation(p_invitation_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_row record;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  SELECT id, organization_id, invited_email, status, expires_at
    INTO v_row FROM public.organization_invitations
    WHERE id = p_invitation_id FOR UPDATE;
  IF v_row.id IS NULL THEN RAISE EXCEPTION 'invitation not found'; END IF;
  IF NOT public.has_org_permission(v_row.organization_id, 'manage_staff') THEN
    RAISE EXCEPTION 'forbidden: manage_staff permission required to revoke';
  END IF;
  IF v_row.status <> 'pending' THEN RAISE EXCEPTION 'invitation is no longer pending'; END IF;
  UPDATE public.organization_invitations
    SET status = CASE WHEN expires_at <= now() THEN 'expired' ELSE 'revoked' END,
        resolved_at = now()
    WHERE id = p_invitation_id;
  INSERT INTO public.organization_membership_events
    (organization_id, actor_id, event_type, metadata)
  VALUES (v_row.organization_id, auth.uid(),
          CASE WHEN v_row.expires_at <= now() THEN 'invitation_expired' ELSE 'invitation_revoked' END,
          jsonb_build_object('invitation_id', p_invitation_id, 'invited_email', v_row.invited_email));
END;
$$;

CREATE OR REPLACE FUNCTION public.expire_pending_invitations()
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_count integer;
BEGIN
  UPDATE public.organization_invitations
    SET status = 'expired', resolved_at = now()
    WHERE status = 'pending' AND expires_at <= now();
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.expire_pending_invitations() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.expire_pending_invitations() TO service_role;

-- 2) Membership audit writes run with narrowly-scoped definer privileges.
CREATE OR REPLACE FUNCTION public.record_membership_event()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_actor uuid := auth.uid();
BEGIN
  IF TG_OP = 'INSERT' THEN
    INSERT INTO public.organization_membership_events
      (organization_id, actor_id, target_user_id, event_type, new_role)
    VALUES (NEW.organization_id, v_actor, NEW.user_id, 'member_added', NEW.role);
    RETURN NEW;
  ELSIF TG_OP = 'UPDATE' THEN
    IF NEW.role IS DISTINCT FROM OLD.role THEN
      INSERT INTO public.organization_membership_events
        (organization_id, actor_id, target_user_id, event_type, old_role, new_role)
      VALUES (NEW.organization_id, v_actor, NEW.user_id, 'role_changed', OLD.role, NEW.role);
    END IF;
    RETURN NEW;
  ELSIF TG_OP = 'DELETE' THEN
    INSERT INTO public.organization_membership_events
      (organization_id, actor_id, target_user_id, event_type, old_role)
    VALUES (OLD.organization_id, v_actor, OLD.user_id, 'member_removed', OLD.role);
    RETURN OLD;
  END IF;
  RETURN NULL;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.record_membership_event() FROM PUBLIC, anon, authenticated;
REVOKE INSERT, UPDATE, DELETE ON public.organization_members FROM authenticated;
REVOKE INSERT, UPDATE, DELETE ON public.organization_membership_events FROM authenticated;

-- 3) Serialize last-owner changes at the organization row.
CREATE OR REPLACE FUNCTION public.guard_last_owner()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE
  v_owner_count integer;
  v_org_id uuid;
BEGIN
  IF TG_OP = 'DELETE' THEN
    v_org_id := OLD.organization_id;
  ELSE
    IF NEW.organization_id IS DISTINCT FROM OLD.organization_id THEN
      RAISE EXCEPTION 'organization membership cannot be moved between organizations';
    END IF;
    v_org_id := OLD.organization_id;
  END IF;

  PERFORM 1 FROM public.organizations WHERE id = v_org_id FOR UPDATE;

  IF TG_OP = 'DELETE' AND OLD.role = 'owner' THEN
    SELECT count(*) INTO v_owner_count
      FROM public.organization_members
      WHERE organization_id = v_org_id AND role = 'owner' AND id <> OLD.id;
    IF v_owner_count = 0 THEN RAISE EXCEPTION 'Cannot remove the last owner of an organization.'; END IF;
    RETURN OLD;
  ELSIF TG_OP = 'UPDATE' AND OLD.role = 'owner' AND NEW.role IS DISTINCT FROM OLD.role AND NEW.role <> 'owner' THEN
    SELECT count(*) INTO v_owner_count
      FROM public.organization_members
      WHERE organization_id = v_org_id AND role = 'owner' AND id <> OLD.id;
    IF v_owner_count = 0 THEN RAISE EXCEPTION 'Cannot downgrade the last owner of an organization.'; END IF;
    RETURN NEW;
  END IF;
  RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.guard_last_owner() FROM PUBLIC, anon, authenticated;

-- 4) Fix platform-admin partial-index conflict and serialize bootstrap/revocation.
CREATE OR REPLACE FUNCTION public.grant_platform_admin(p_user_id uuid, p_role text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_actor uuid := auth.uid();
BEGIN
  IF v_actor IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  IF NOT public.is_platform_super_admin() THEN RAISE EXCEPTION 'forbidden: only super_admin may grant platform admin'; END IF;
  IF p_user_id IS NULL OR NOT EXISTS (SELECT 1 FROM auth.users WHERE id = p_user_id) THEN RAISE EXCEPTION 'invalid_user_id'; END IF;
  IF p_role NOT IN ('super_admin','admin','support') THEN RAISE EXCEPTION 'invalid_role'; END IF;
  IF p_user_id = v_actor THEN RAISE EXCEPTION 'cannot grant platform admin to yourself'; END IF;
  PERFORM pg_advisory_xact_lock(771001);
  INSERT INTO public.platform_admins (user_id, role, granted_by)
  VALUES (p_user_id, p_role, v_actor)
  ON CONFLICT (user_id) WHERE revoked_at IS NULL DO UPDATE
    SET role = EXCLUDED.role, granted_by = EXCLUDED.granted_by,
        granted_at = now(), revoked_at = NULL, revoked_by = NULL;
END;
$$;

CREATE OR REPLACE FUNCTION public.bootstrap_first_platform_admin(p_user_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
BEGIN
  IF p_user_id IS NULL OR NOT EXISTS (SELECT 1 FROM auth.users WHERE id = p_user_id) THEN
    RAISE EXCEPTION 'invalid_user_id';
  END IF;
  PERFORM pg_advisory_xact_lock(771001);
  IF EXISTS (SELECT 1 FROM public.platform_admins WHERE revoked_at IS NULL) THEN
    RAISE EXCEPTION 'already bootstrapped: platform admins already exist';
  END IF;
  INSERT INTO public.platform_admins (user_id, role, granted_by)
  VALUES (p_user_id, 'super_admin', p_user_id);
END;
$$;

CREATE OR REPLACE FUNCTION public.revoke_platform_admin(p_user_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE
  v_actor uuid := auth.uid();
  v_target_role text;
  v_super_count integer;
BEGIN
  IF v_actor IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  IF NOT public.is_platform_super_admin() THEN RAISE EXCEPTION 'forbidden: only super_admin may revoke platform admin'; END IF;
  IF p_user_id IS NULL THEN RAISE EXCEPTION 'invalid_user_id'; END IF;
  PERFORM pg_advisory_xact_lock(771001);
  SELECT role INTO v_target_role FROM public.platform_admins
    WHERE user_id = p_user_id AND revoked_at IS NULL FOR UPDATE;
  IF v_target_role IS NULL THEN RAISE EXCEPTION 'no active admin record for that user'; END IF;
  IF v_target_role = 'super_admin' THEN
    SELECT count(*) INTO v_super_count FROM public.platform_admins
      WHERE role = 'super_admin' AND revoked_at IS NULL;
    IF v_super_count <= 1 THEN RAISE EXCEPTION 'cannot revoke the last super_admin'; END IF;
  END IF;
  UPDATE public.platform_admins SET revoked_at = now(), revoked_by = v_actor
    WHERE user_id = p_user_id AND revoked_at IS NULL;
END;
$$;

-- 5) Property-scoped staff assignment and restricted property roles.
CREATE OR REPLACE FUNCTION public.add_property_member(
  p_property_id uuid, p_user_id uuid, p_role public.organization_role
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  IF p_user_id IS NULL OR p_user_id = auth.uid() THEN RAISE EXCEPTION 'invalid target user'; END IF;
  IF p_role NOT IN ('property_manager','receptionist','reservation_staff','housekeeping_staff','maintenance_staff') THEN
    RAISE EXCEPTION 'role is not assignable at property scope';
  END IF;
  IF NOT public.has_property_permission(p_property_id, 'manage_properties') THEN
    RAISE EXCEPTION 'forbidden: property manage_properties permission required';
  END IF;
  INSERT INTO public.property_memberships (property_id, user_id, role)
  VALUES (p_property_id, p_user_id, p_role)
  ON CONFLICT (property_id, user_id) DO UPDATE SET role = EXCLUDED.role;
END;
$$;

CREATE OR REPLACE FUNCTION public.change_property_member_role(
  p_membership_id uuid, p_new_role public.organization_role
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_property_id uuid; v_target uuid;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  IF p_new_role NOT IN ('property_manager','receptionist','reservation_staff','housekeeping_staff','maintenance_staff') THEN
    RAISE EXCEPTION 'role is not assignable at property scope';
  END IF;
  SELECT property_id, user_id INTO v_property_id, v_target
    FROM public.property_memberships WHERE id = p_membership_id FOR UPDATE;
  IF v_property_id IS NULL THEN RAISE EXCEPTION 'membership not found'; END IF;
  IF v_target = auth.uid() THEN RAISE EXCEPTION 'You cannot change your own property role.'; END IF;
  IF NOT public.has_property_permission(v_property_id, 'manage_properties') THEN
    RAISE EXCEPTION 'forbidden: property manage_properties permission required';
  END IF;
  UPDATE public.property_memberships SET role = p_new_role WHERE id = p_membership_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.remove_property_member(p_membership_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_property_id uuid; v_target uuid;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  SELECT property_id, user_id INTO v_property_id, v_target
    FROM public.property_memberships WHERE id = p_membership_id FOR UPDATE;
  IF v_property_id IS NULL THEN RAISE EXCEPTION 'membership not found'; END IF;
  IF v_target <> auth.uid()
     AND NOT public.has_property_permission(v_property_id, 'manage_properties') THEN
    RAISE EXCEPTION 'forbidden: property manage_properties permission required';
  END IF;
  DELETE FROM public.property_memberships WHERE id = p_membership_id;
END;
$$;

-- 6) Property lifecycle transitions use the property's own permission scope and row locks.
CREATE OR REPLACE FUNCTION public.submit_property_for_review(p_property_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_status text;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  SELECT status INTO v_status FROM public.properties WHERE id = p_property_id FOR UPDATE;
  IF v_status IS NULL THEN RAISE EXCEPTION 'property not found'; END IF;
  IF NOT public.has_property_permission(p_property_id, 'manage_property_settings') THEN
    RAISE EXCEPTION 'forbidden: manage_property_settings permission required';
  END IF;
  IF v_status NOT IN ('draft','pending_review') THEN
    RAISE EXCEPTION 'only draft or pending_review properties can be submitted';
  END IF;
  PERFORM set_config('netlodge.bypass_guard', 'true', true);
  UPDATE public.properties SET status = 'pending_review' WHERE id = p_property_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.archive_property(p_property_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_status text;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  SELECT status INTO v_status FROM public.properties WHERE id = p_property_id FOR UPDATE;
  IF v_status IS NULL THEN RAISE EXCEPTION 'property not found'; END IF;
  IF NOT public.has_property_permission(p_property_id, 'manage_property_settings') THEN
    RAISE EXCEPTION 'forbidden: manage_property_settings permission required';
  END IF;
  IF v_status = 'archived' THEN RAISE EXCEPTION 'property is already archived'; END IF;
  PERFORM set_config('netlodge.bypass_guard', 'true', true);
  UPDATE public.properties SET status = 'archived' WHERE id = p_property_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.revive_property(p_property_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_status text;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  SELECT status INTO v_status FROM public.properties WHERE id = p_property_id FOR UPDATE;
  IF v_status IS NULL THEN RAISE EXCEPTION 'property not found'; END IF;
  IF NOT public.has_property_permission(p_property_id, 'manage_property_settings') THEN
    RAISE EXCEPTION 'forbidden: manage_property_settings permission required';
  END IF;
  IF v_status <> 'archived' THEN RAISE EXCEPTION 'only archived properties can be revived'; END IF;
  PERFORM set_config('netlodge.bypass_guard', 'true', true);
  UPDATE public.properties SET status = 'draft' WHERE id = p_property_id;
END;
$$;

-- 7) Storage authorisation is property-scoped. The bucket split is preserved:
-- property-images is public listing media; property-documents remains private.
CREATE OR REPLACE FUNCTION public.can_manage_property_storage_path(p_path text)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_property_id uuid; v_seg text[];
BEGIN
  IF auth.uid() IS NULL OR p_path IS NULL THEN RETURN FALSE; END IF;
  v_seg := string_to_array(p_path, '/');
  IF array_length(v_seg, 1) < 3 OR v_seg[1] <> 'properties' THEN RETURN FALSE; END IF;
  BEGIN v_property_id := v_seg[2]::uuid;
  EXCEPTION WHEN invalid_text_representation THEN RETURN FALSE;
  END;
  IF public.current_user_property_org_id(v_property_id) IS NULL THEN RETURN FALSE; END IF;
  RETURN public.has_property_permission(v_property_id, 'manage_property_settings');
END;
$$;

DROP POLICY IF EXISTS properties_update_manager ON public.properties;
CREATE POLICY properties_update_manager ON public.properties
  FOR UPDATE
  USING (public.has_property_permission(id, 'manage_property_settings'))
  WITH CHECK (public.has_property_permission(id, 'manage_property_settings'));

DROP POLICY IF EXISTS property_images_manage ON public.property_images;
CREATE POLICY property_images_manage ON public.property_images
  FOR ALL
  USING (public.has_property_permission(property_id, 'manage_property_settings'))
  WITH CHECK (public.has_property_permission(property_id, 'manage_property_settings'));

-- 8) Fix search paths on all existing SECURITY DEFINER functions, plus shared helpers.
DO $$
DECLARE r record;
BEGIN
  FOR r IN
    SELECT p.oid::regprocedure AS signature
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.prosecdef
  LOOP
    EXECUTE format('ALTER FUNCTION %s SET search_path = pg_catalog, public, auth, pg_temp', r.signature);
  END LOOP;
END;
$$;
ALTER FUNCTION public.set_updated_at() SET search_path = pg_catalog, public, auth, pg_temp;
ALTER FUNCTION public.slugify(text) SET search_path = pg_catalog, public, auth, pg_temp;
ALTER FUNCTION public.role_has_permission(public.organization_role, text) SET search_path = pg_catalog, public, auth, pg_temp;

-- 9) Restrict sensitive RPC execution to intended roles.
REVOKE EXECUTE ON FUNCTION public.bootstrap_first_platform_admin(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.bootstrap_first_platform_admin(uuid) TO service_role;

REVOKE EXECUTE ON FUNCTION public.grant_platform_admin(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.grant_platform_admin(uuid, text) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.revoke_platform_admin(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.revoke_platform_admin(uuid) TO authenticated;

REVOKE EXECUTE ON FUNCTION public.invite_user(uuid, text, public.organization_role) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.invite_user(uuid, text, public.organization_role) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.accept_invitation(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.accept_invitation(uuid) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.reject_invitation(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reject_invitation(uuid) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.revoke_invitation(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.revoke_invitation(uuid) TO authenticated;

REVOKE EXECUTE ON FUNCTION public.add_property_member(uuid, uuid, public.organization_role) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.add_property_member(uuid, uuid, public.organization_role) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.change_property_member_role(uuid, public.organization_role) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.change_property_member_role(uuid, public.organization_role) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.remove_property_member(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.remove_property_member(uuid) TO authenticated;

REVOKE EXECUTE ON FUNCTION public.submit_property_for_review(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.submit_property_for_review(uuid) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.archive_property(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.archive_property(uuid) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.revive_property(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.revive_property(uuid) TO authenticated;

REVOKE EXECUTE ON FUNCTION public.can_manage_property_storage_path(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_manage_property_storage_path(text) TO authenticated;

REVOKE EXECUTE ON FUNCTION public.record_membership_event() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.guard_last_owner() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.set_updated_at() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.slugify(text) FROM PUBLIC, anon;

SELECT '0020 core authorization, invitations, admin concurrency, property lifecycle, storage, and search-path hardening applied' AS migration;
