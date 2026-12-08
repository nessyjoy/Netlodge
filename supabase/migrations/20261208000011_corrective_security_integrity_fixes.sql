-- ============================================================================
-- Netlodge corrective migration 0011
-- Repairs cross-migration correctness and authorization defects.
--
-- This migration intentionally follows 0010. Do not rewrite migrations that
-- have already been applied to a shared Supabase database.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Platform-admin upsert must infer the partial unique index.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.grant_platform_admin(p_user_id uuid, p_role text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $$
DECLARE
  v_actor uuid := auth.uid();
BEGIN
  IF v_actor IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  IF NOT public.is_platform_super_admin() THEN
    RAISE EXCEPTION 'forbidden: only super_admin may grant platform admin';
  END IF;
  IF p_user_id IS NULL THEN RAISE EXCEPTION 'invalid_user_id'; END IF;
  IF p_role NOT IN ('super_admin','admin','support') THEN RAISE EXCEPTION 'invalid_role'; END IF;
  IF p_user_id = v_actor THEN RAISE EXCEPTION 'cannot grant platform admin to yourself'; END IF;

  INSERT INTO public.platform_admins (user_id, role, granted_by)
  VALUES (p_user_id, p_role, v_actor)
  ON CONFLICT (user_id) WHERE revoked_at IS NULL
  DO UPDATE SET role = EXCLUDED.role,
                granted_by = EXCLUDED.granted_by,
                granted_at = now(),
                revoked_at = NULL,
                revoked_by = NULL;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.grant_platform_admin(uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.grant_platform_admin(uuid, text) TO authenticated;

-- Serialize bootstrap and last-super-admin revocation/grant operations.
CREATE OR REPLACE FUNCTION public.bootstrap_first_platform_admin(p_user_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_count integer;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtextextended('netlodge:platform-admin-bootstrap', 0));
  IF p_user_id IS NULL THEN RAISE EXCEPTION 'invalid_user_id'; END IF;
  SELECT count(*) INTO v_count FROM public.platform_admins WHERE revoked_at IS NULL;
  IF v_count > 0 THEN RAISE EXCEPTION 'already bootstrapped: platform admins already exist'; END IF;
  IF NOT EXISTS (SELECT 1 FROM auth.users WHERE id = p_user_id) THEN
    RAISE EXCEPTION 'user not found';
  END IF;
  INSERT INTO public.platform_admins (user_id, role, granted_by)
  VALUES (p_user_id, 'super_admin', p_user_id);
END;
$$;
REVOKE EXECUTE ON FUNCTION public.bootstrap_first_platform_admin(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.bootstrap_first_platform_admin(uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.revoke_platform_admin(p_user_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $$
DECLARE
  v_actor uuid := auth.uid();
  v_target_role text;
  v_super_count integer;
BEGIN
  IF v_actor IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  IF NOT public.is_platform_super_admin() THEN
    RAISE EXCEPTION 'forbidden: only super_admin may revoke platform admin';
  END IF;
  IF p_user_id IS NULL THEN RAISE EXCEPTION 'invalid_user_id'; END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('netlodge:platform-admin-bootstrap', 0));
  SELECT role INTO v_target_role
  FROM public.platform_admins
  WHERE user_id = p_user_id AND revoked_at IS NULL
  FOR UPDATE;
  IF v_target_role IS NULL THEN RAISE EXCEPTION 'no active admin record for that user'; END IF;

  IF v_target_role = 'super_admin' THEN
    SELECT count(*) INTO v_super_count
    FROM public.platform_admins
    WHERE role = 'super_admin' AND revoked_at IS NULL;
    IF v_super_count <= 1 THEN RAISE EXCEPTION 'cannot revoke the last super_admin'; END IF;
  END IF;

  UPDATE public.platform_admins
  SET revoked_at = now(), revoked_by = v_actor
  WHERE user_id = p_user_id AND revoked_at IS NULL;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.revoke_platform_admin(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.revoke_platform_admin(uuid) TO authenticated;

-- ----------------------------------------------------------------------------
-- 2. Profile email follows Auth; email is nullable for phone-only accounts.
-- ----------------------------------------------------------------------------
ALTER TABLE public.profiles ALTER COLUMN email DROP NOT NULL;

CREATE OR REPLACE FUNCTION public.sync_auth_user_profile()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $$
BEGIN
  -- This is an Auth-originated trusted synchronization, not a client profile edit.
  PERFORM set_config('netlodge.bypass_guard', 'true', true);
  UPDATE public.profiles
  SET email = NEW.email,
      updated_at = now()
  WHERE id = NEW.id
    AND email IS DISTINCT FROM NEW.email;
  RETURN NEW;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.sync_auth_user_profile() FROM PUBLIC;

DROP TRIGGER IF EXISTS on_auth_user_email_updated ON auth.users;
CREATE TRIGGER on_auth_user_email_updated
AFTER UPDATE OF email ON auth.users
FOR EACH ROW
WHEN (OLD.email IS DISTINCT FROM NEW.email)
EXECUTE FUNCTION public.sync_auth_user_profile();

-- ----------------------------------------------------------------------------
-- 3. Serialize last-owner protection and prohibit moving membership identities.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.guard_last_owner()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, public, auth
AS $$
DECLARE
  v_org_id uuid;
  v_owner_count integer;
BEGIN
  v_org_id := OLD.organization_id;
  IF TG_OP = 'UPDATE' AND
     (NEW.organization_id IS DISTINCT FROM OLD.organization_id
      OR NEW.user_id IS DISTINCT FROM OLD.user_id) THEN
    RAISE EXCEPTION 'membership organization and user cannot be changed';
  END IF;

  IF TG_OP = 'UPDATE' AND NEW.role IS NOT DISTINCT FROM OLD.role THEN
    RETURN NEW;
  END IF;

  IF OLD.role = 'owner' AND
     (TG_OP = 'DELETE' OR (TG_OP = 'UPDATE' AND NEW.role <> 'owner')) THEN
    PERFORM pg_advisory_xact_lock(hashtextextended(v_org_id::text, 0));
    SELECT count(*) INTO v_owner_count
    FROM public.organization_members
    WHERE organization_id = v_org_id
      AND role = 'owner'
      AND id <> OLD.id;
    IF v_owner_count = 0 THEN
      RAISE EXCEPTION 'Cannot remove or downgrade the last owner of an organization.';
    END IF;
  END IF;

  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END;
$$;

-- ----------------------------------------------------------------------------
-- 4. Property-level permission checks for property configuration and staff.
-- ----------------------------------------------------------------------------
DROP POLICY IF EXISTS properties_update_manager ON public.properties;
CREATE POLICY properties_update_manager
ON public.properties FOR UPDATE
USING (public.has_property_permission(id, 'manage_property_settings'))
WITH CHECK (public.has_property_permission(id, 'manage_property_settings'));

CREATE OR REPLACE FUNCTION public.add_property_member(
  p_property_id uuid, p_user_id uuid, p_role public.organization_role
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $$
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  IF NOT public.has_property_permission(p_property_id, 'manage_properties') THEN
    RAISE EXCEPTION 'forbidden: manage_properties permission required';
  END IF;
  IF p_user_id IS NULL OR NOT EXISTS (SELECT 1 FROM auth.users WHERE id = p_user_id) THEN
    RAISE EXCEPTION 'user not found';
  END IF;
  IF p_user_id = auth.uid() THEN RAISE EXCEPTION 'cannot assign yourself to a property'; END IF;
  IF p_role NOT IN ('property_manager','receptionist','reservation_staff','finance_staff',
                    'housekeeping_staff','maintenance_staff') THEN
    RAISE EXCEPTION 'role is not assignable as property staff';
  END IF;

  INSERT INTO public.property_memberships (property_id, user_id, role)
  VALUES (p_property_id, p_user_id, p_role)
  ON CONFLICT (property_id, user_id) DO UPDATE SET role = EXCLUDED.role;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.add_property_member(uuid, uuid, public.organization_role) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.add_property_member(uuid, uuid, public.organization_role) TO authenticated;

CREATE OR REPLACE FUNCTION public.change_property_member_role(
  p_membership_id uuid, p_new_role public.organization_role
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_property_id uuid; v_target uuid;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  SELECT property_id, user_id INTO v_property_id, v_target
  FROM public.property_memberships WHERE id = p_membership_id FOR UPDATE;
  IF v_property_id IS NULL THEN RAISE EXCEPTION 'membership not found'; END IF;
  IF NOT public.has_property_permission(v_property_id, 'manage_properties') THEN
    RAISE EXCEPTION 'forbidden: manage_properties permission required';
  END IF;
  IF v_target = auth.uid() THEN RAISE EXCEPTION 'cannot change your own property role'; END IF;
  IF p_new_role NOT IN ('property_manager','receptionist','reservation_staff','finance_staff',
                        'housekeeping_staff','maintenance_staff') THEN
    RAISE EXCEPTION 'role is not assignable as property staff';
  END IF;
  UPDATE public.property_memberships SET role = p_new_role WHERE id = p_membership_id;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.change_property_member_role(uuid, public.organization_role) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.change_property_member_role(uuid, public.organization_role) TO authenticated;

-- ----------------------------------------------------------------------------
-- 5. Invitations expire after seven days; accept/reject/revoke are serialized.
-- Existing pending invitations receive a seven-day window from migration time.
-- ----------------------------------------------------------------------------
ALTER TABLE public.organization_invitations
ADD COLUMN IF NOT EXISTS expires_at timestamptz;
UPDATE public.organization_invitations
SET expires_at = created_at + interval '7 days'
WHERE expires_at IS NULL;
ALTER TABLE public.organization_invitations
ALTER COLUMN expires_at SET DEFAULT (now() + interval '7 days');
ALTER TABLE public.organization_invitations
ALTER COLUMN expires_at SET NOT NULL;

-- Add an explicit expired state so expired pending rows do not block re-invites.
ALTER TABLE public.organization_invitations
DROP CONSTRAINT IF EXISTS organization_invitations_status_check;
ALTER TABLE public.organization_invitations
ADD CONSTRAINT organization_invitations_status_check
CHECK (status IN ('pending','accepted','rejected','revoked','expired'));

CREATE OR REPLACE FUNCTION public.invite_user(
  p_org_id uuid, p_email text, p_role public.organization_role
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $
DECLARE v_id uuid; v_email citext;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  IF NOT public.has_org_permission(p_org_id, 'manage_staff') THEN
    RAISE EXCEPTION 'forbidden: manage_staff permission required';
  END IF;
  v_email := lower(trim(p_email));
  IF v_email IS NULL OR v_email = '' OR v_email !~ '^.+@.+\\..+
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $$
DECLARE
  v_row public.organization_invitations%ROWTYPE;
  v_email text;
  v_confirmed_at timestamptz;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  SELECT email, email_confirmed_at INTO v_email, v_confirmed_at
  FROM auth.users WHERE id = auth.uid();
  IF v_email IS NULL OR v_confirmed_at IS NULL THEN
    RAISE EXCEPTION 'a verified email address is required to accept an invitation';
  END IF;

  SELECT * INTO v_row
  FROM public.organization_invitations
  WHERE id = p_invitation_id
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'invitation not found'; END IF;
  IF v_row.invited_email <> v_email THEN RAISE EXCEPTION 'forbidden: invitation email does not match'; END IF;
  IF v_row.status <> 'pending' THEN RAISE EXCEPTION 'invitation is no longer pending'; END IF;
  IF v_row.expires_at <= now() THEN RAISE EXCEPTION 'invitation has expired'; END IF;

  IF EXISTS (
    SELECT 1 FROM public.organization_members
    WHERE organization_id = v_row.organization_id AND user_id = auth.uid()
  ) THEN
    RAISE EXCEPTION 'you are already a member of this organization; ask an administrator to change your role';
  END IF;

  INSERT INTO public.organization_members (organization_id, user_id, role)
  VALUES (v_row.organization_id, auth.uid(), v_row.role);

  UPDATE public.organization_invitations
  SET status = 'accepted', accepted_by = auth.uid(), resolved_at = now()
  WHERE id = p_invitation_id AND status = 'pending';

  INSERT INTO public.organization_membership_events
    (organization_id, actor_id, target_user_id, event_type, new_role, metadata)
  VALUES (v_row.organization_id, auth.uid(), auth.uid(), 'invitation_accepted',
          v_row.role, jsonb_build_object('invitation_id', p_invitation_id));
END;
$$;
REVOKE EXECUTE ON FUNCTION public.accept_invitation(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.accept_invitation(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.reject_invitation(p_invitation_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_row public.organization_invitations%ROWTYPE; v_email text;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  SELECT email INTO v_email FROM auth.users WHERE id = auth.uid();
  SELECT * INTO v_row FROM public.organization_invitations
  WHERE id = p_invitation_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'invitation not found'; END IF;
  IF v_row.invited_email <> v_email THEN RAISE EXCEPTION 'forbidden: invitation email does not match'; END IF;
  IF v_row.status <> 'pending' THEN RAISE EXCEPTION 'invitation is no longer pending'; END IF;
  UPDATE public.organization_invitations
  SET status = 'rejected', resolved_at = now()
  WHERE id = p_invitation_id AND status = 'pending';
  INSERT INTO public.organization_membership_events
    (organization_id, actor_id, target_user_id, event_type, metadata)
  VALUES (v_row.organization_id, auth.uid(), auth.uid(), 'invitation_rejected',
          jsonb_build_object('invitation_id', p_invitation_id));
END;
$$;
REVOKE EXECUTE ON FUNCTION public.reject_invitation(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.reject_invitation(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.revoke_invitation(p_invitation_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_row public.organization_invitations%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  SELECT * INTO v_row FROM public.organization_invitations
  WHERE id = p_invitation_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'invitation not found'; END IF;
  IF NOT public.has_org_permission(v_row.organization_id, 'manage_staff') THEN
    RAISE EXCEPTION 'forbidden: manage_staff permission required';
  END IF;
  IF v_row.status <> 'pending' THEN RAISE EXCEPTION 'invitation is no longer pending'; END IF;
  UPDATE public.organization_invitations
  SET status = 'revoked', resolved_at = now()
  WHERE id = p_invitation_id AND status = 'pending';
  INSERT INTO public.organization_membership_events
    (organization_id, actor_id, event_type, metadata)
  VALUES (v_row.organization_id, auth.uid(), 'invitation_revoked',
          jsonb_build_object('invitation_id', p_invitation_id, 'invited_email', v_row.invited_email));
END;
$$;
REVOKE EXECUTE ON FUNCTION public.revoke_invitation(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.revoke_invitation(uuid) TO authenticated;

-- ----------------------------------------------------------------------------
-- 6. Property lifecycle transitions lock the row and use property-scoped RBAC.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.submit_property_for_review(p_property_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_status text;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  SELECT status INTO v_status FROM public.properties WHERE id = p_property_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'property not found'; END IF;
  IF NOT public.has_property_permission(p_property_id, 'manage_property_settings') THEN
    RAISE EXCEPTION 'forbidden: manage_property_settings permission required';
  END IF;
  IF v_status NOT IN ('draft','pending_review') THEN
    RAISE EXCEPTION 'only draft or pending-review properties can be submitted';
  END IF;
  PERFORM set_config('netlodge.bypass_guard', 'true', true);
  UPDATE public.properties SET status = 'pending_review' WHERE id = p_property_id;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.submit_property_for_review(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.submit_property_for_review(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.archive_property(p_property_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_status text;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  SELECT status INTO v_status FROM public.properties WHERE id = p_property_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'property not found'; END IF;
  IF NOT public.has_property_permission(p_property_id, 'manage_property_settings') THEN
    RAISE EXCEPTION 'forbidden: manage_property_settings permission required';
  END IF;
  IF v_status = 'archived' THEN RAISE EXCEPTION 'property is already archived'; END IF;
  PERFORM set_config('netlodge.bypass_guard', 'true', true);
  UPDATE public.properties SET status = 'archived' WHERE id = p_property_id;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.archive_property(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.archive_property(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.revive_property(p_property_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_status text;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  SELECT status INTO v_status FROM public.properties WHERE id = p_property_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'property not found'; END IF;
  IF NOT public.has_property_permission(p_property_id, 'manage_property_settings') THEN
    RAISE EXCEPTION 'forbidden: manage_property_settings permission required';
  END IF;
  IF v_status <> 'archived' THEN RAISE EXCEPTION 'only archived properties can be revived'; END IF;
  PERFORM set_config('netlodge.bypass_guard', 'true', true);
  UPDATE public.properties SET status = 'draft' WHERE id = p_property_id;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.revive_property(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.revive_property(uuid) TO authenticated;

-- ----------------------------------------------------------------------------
-- 7. Storage permissions are property-scoped; public image metadata is only
-- exposed for published listings. Verification documents remain private.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.can_manage_property_storage_path(p_path text)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
STABLE
SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_parts text[]; v_property_id uuid;
BEGIN
  IF auth.uid() IS NULL OR p_path IS NULL THEN RETURN FALSE; END IF;
  v_parts := string_to_array(p_path, '/');
  IF cardinality(v_parts) <> 3 OR v_parts[1] <> 'properties'
     OR v_parts[2] = '' OR v_parts[3] = '' THEN
    RETURN FALSE;
  END IF;
  BEGIN v_property_id := v_parts[2]::uuid;
  EXCEPTION WHEN invalid_text_representation THEN RETURN FALSE;
  END;
  RETURN public.has_property_permission(v_property_id, 'manage_property_settings');
END;
$$;
REVOKE EXECUTE ON FUNCTION public.can_manage_property_storage_path(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.can_manage_property_storage_path(text) TO authenticated;

DROP POLICY IF EXISTS property_images_manage ON public.property_images;
CREATE POLICY property_images_manage ON public.property_images
FOR ALL TO authenticated
USING (public.has_property_permission(property_id, 'manage_property_settings'))
WITH CHECK (public.has_property_permission(property_id, 'manage_property_settings'));

DROP POLICY IF EXISTS property_images_public_published_read ON public.property_images;
CREATE POLICY property_images_public_published_read ON public.property_images
FOR SELECT TO anon, authenticated
USING (
  EXISTS (SELECT 1 FROM public.properties p
          WHERE p.id = property_images.property_id AND p.status = 'published')
);

DROP POLICY IF EXISTS property_amenities_manage ON public.property_amenities;
CREATE POLICY property_amenities_manage ON public.property_amenities
FOR ALL TO authenticated
USING (public.has_property_permission(property_id, 'manage_property_settings'))
WITH CHECK (public.has_property_permission(property_id, 'manage_property_settings'));

DROP POLICY IF EXISTS property_policies_manage ON public.property_policies;
CREATE POLICY property_policies_manage ON public.property_policies
FOR ALL TO authenticated
USING (public.has_property_permission(property_id, 'manage_property_settings'))
WITH CHECK (public.has_property_permission(property_id, 'manage_property_settings'));

DROP POLICY IF EXISTS property_contacts_manage ON public.property_contacts;
CREATE POLICY property_contacts_manage ON public.property_contacts
FOR ALL TO authenticated
USING (public.has_property_permission(property_id, 'manage_property_settings'))
WITH CHECK (public.has_property_permission(property_id, 'manage_property_settings'));

-- Make geographic constraints safe to apply when recovering a partial run.
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'properties_lat_range'
                 AND conrelid = 'public.properties'::regclass) THEN
    ALTER TABLE public.properties ADD CONSTRAINT properties_lat_range
      CHECK (latitude IS NULL OR latitude BETWEEN -90 AND 90);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'properties_lng_range'
                 AND conrelid = 'public.properties'::regclass) THEN
    ALTER TABLE public.properties ADD CONSTRAINT properties_lng_range
      CHECK (longitude IS NULL OR longitude BETWEEN -180 AND 180);
  END IF;
END $$;

SELECT '0011 corrective security, integrity, and authorization fixes installed' AS migration;
 THEN
    RAISE EXCEPTION 'invalid_email';
  END IF;
  IF v_email = public.current_user_email() THEN RAISE EXCEPTION 'You cannot invite yourself.'; END IF;
  IF p_role = 'owner' AND NOT public.current_user_is_org_owner(p_org_id) THEN
    RAISE EXCEPTION 'forbidden: only an owner may invite a new owner';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(p_org_id::text || ':' || lower(v_email::text), 0));
  UPDATE public.organization_invitations
  SET status = 'expired', resolved_at = now()
  WHERE organization_id = p_org_id
    AND invited_email = v_email
    AND status = 'pending'
    AND expires_at <= now();

  INSERT INTO public.organization_invitations
    (organization_id, invited_email, role, invited_by)
  VALUES (p_org_id, v_email, p_role, auth.uid())
  RETURNING id INTO v_id;

  INSERT INTO public.organization_membership_events
    (organization_id, actor_id, event_type, new_role, metadata)
  VALUES (p_org_id, auth.uid(), 'invitation_created', p_role,
          jsonb_build_object('invitation_id', v_id, 'invited_email', v_email));
  RETURN v_id;
END;
$;
REVOKE EXECUTE ON FUNCTION public.invite_user(uuid, text, public.organization_role) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.invite_user(uuid, text, public.organization_role) TO authenticated;

CREATE OR REPLACE FUNCTION public.accept_invitation(p_invitation_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $$
DECLARE
  v_row public.organization_invitations%ROWTYPE;
  v_email text;
  v_confirmed_at timestamptz;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  SELECT email, email_confirmed_at INTO v_email, v_confirmed_at
  FROM auth.users WHERE id = auth.uid();
  IF v_email IS NULL OR v_confirmed_at IS NULL THEN
    RAISE EXCEPTION 'a verified email address is required to accept an invitation';
  END IF;

  SELECT * INTO v_row
  FROM public.organization_invitations
  WHERE id = p_invitation_id
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'invitation not found'; END IF;
  IF v_row.invited_email <> v_email THEN RAISE EXCEPTION 'forbidden: invitation email does not match'; END IF;
  IF v_row.status <> 'pending' THEN RAISE EXCEPTION 'invitation is no longer pending'; END IF;
  IF v_row.expires_at <= now() THEN RAISE EXCEPTION 'invitation has expired'; END IF;

  IF EXISTS (
    SELECT 1 FROM public.organization_members
    WHERE organization_id = v_row.organization_id AND user_id = auth.uid()
  ) THEN
    RAISE EXCEPTION 'you are already a member of this organization; ask an administrator to change your role';
  END IF;

  INSERT INTO public.organization_members (organization_id, user_id, role)
  VALUES (v_row.organization_id, auth.uid(), v_row.role);

  UPDATE public.organization_invitations
  SET status = 'accepted', accepted_by = auth.uid(), resolved_at = now()
  WHERE id = p_invitation_id AND status = 'pending';

  INSERT INTO public.organization_membership_events
    (organization_id, actor_id, target_user_id, event_type, new_role, metadata)
  VALUES (v_row.organization_id, auth.uid(), auth.uid(), 'invitation_accepted',
          v_row.role, jsonb_build_object('invitation_id', p_invitation_id));
END;
$$;
REVOKE EXECUTE ON FUNCTION public.accept_invitation(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.accept_invitation(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.reject_invitation(p_invitation_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_row public.organization_invitations%ROWTYPE; v_email text;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  SELECT email INTO v_email FROM auth.users WHERE id = auth.uid();
  SELECT * INTO v_row FROM public.organization_invitations
  WHERE id = p_invitation_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'invitation not found'; END IF;
  IF v_row.invited_email <> v_email THEN RAISE EXCEPTION 'forbidden: invitation email does not match'; END IF;
  IF v_row.status <> 'pending' THEN RAISE EXCEPTION 'invitation is no longer pending'; END IF;
  UPDATE public.organization_invitations
  SET status = 'rejected', resolved_at = now()
  WHERE id = p_invitation_id AND status = 'pending';
  INSERT INTO public.organization_membership_events
    (organization_id, actor_id, target_user_id, event_type, metadata)
  VALUES (v_row.organization_id, auth.uid(), auth.uid(), 'invitation_rejected',
          jsonb_build_object('invitation_id', p_invitation_id));
END;
$$;
REVOKE EXECUTE ON FUNCTION public.reject_invitation(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.reject_invitation(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.revoke_invitation(p_invitation_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_row public.organization_invitations%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  SELECT * INTO v_row FROM public.organization_invitations
  WHERE id = p_invitation_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'invitation not found'; END IF;
  IF NOT public.has_org_permission(v_row.organization_id, 'manage_staff') THEN
    RAISE EXCEPTION 'forbidden: manage_staff permission required';
  END IF;
  IF v_row.status <> 'pending' THEN RAISE EXCEPTION 'invitation is no longer pending'; END IF;
  UPDATE public.organization_invitations
  SET status = 'revoked', resolved_at = now()
  WHERE id = p_invitation_id AND status = 'pending';
  INSERT INTO public.organization_membership_events
    (organization_id, actor_id, event_type, metadata)
  VALUES (v_row.organization_id, auth.uid(), 'invitation_revoked',
          jsonb_build_object('invitation_id', p_invitation_id, 'invited_email', v_row.invited_email));
END;
$$;
REVOKE EXECUTE ON FUNCTION public.revoke_invitation(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.revoke_invitation(uuid) TO authenticated;

-- ----------------------------------------------------------------------------
-- 6. Property lifecycle transitions lock the row and use property-scoped RBAC.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.submit_property_for_review(p_property_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_status text;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  SELECT status INTO v_status FROM public.properties WHERE id = p_property_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'property not found'; END IF;
  IF NOT public.has_property_permission(p_property_id, 'manage_property_settings') THEN
    RAISE EXCEPTION 'forbidden: manage_property_settings permission required';
  END IF;
  IF v_status NOT IN ('draft','pending_review') THEN
    RAISE EXCEPTION 'only draft or pending-review properties can be submitted';
  END IF;
  PERFORM set_config('netlodge.bypass_guard', 'true', true);
  UPDATE public.properties SET status = 'pending_review' WHERE id = p_property_id;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.submit_property_for_review(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.submit_property_for_review(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.archive_property(p_property_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_status text;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  SELECT status INTO v_status FROM public.properties WHERE id = p_property_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'property not found'; END IF;
  IF NOT public.has_property_permission(p_property_id, 'manage_property_settings') THEN
    RAISE EXCEPTION 'forbidden: manage_property_settings permission required';
  END IF;
  IF v_status = 'archived' THEN RAISE EXCEPTION 'property is already archived'; END IF;
  PERFORM set_config('netlodge.bypass_guard', 'true', true);
  UPDATE public.properties SET status = 'archived' WHERE id = p_property_id;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.archive_property(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.archive_property(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.revive_property(p_property_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_status text;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  SELECT status INTO v_status FROM public.properties WHERE id = p_property_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'property not found'; END IF;
  IF NOT public.has_property_permission(p_property_id, 'manage_property_settings') THEN
    RAISE EXCEPTION 'forbidden: manage_property_settings permission required';
  END IF;
  IF v_status <> 'archived' THEN RAISE EXCEPTION 'only archived properties can be revived'; END IF;
  PERFORM set_config('netlodge.bypass_guard', 'true', true);
  UPDATE public.properties SET status = 'draft' WHERE id = p_property_id;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.revive_property(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.revive_property(uuid) TO authenticated;

-- ----------------------------------------------------------------------------
-- 7. Storage permissions are property-scoped; public image metadata is only
-- exposed for published listings. Verification documents remain private.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.can_manage_property_storage_path(p_path text)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
STABLE
SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_parts text[]; v_property_id uuid;
BEGIN
  IF auth.uid() IS NULL OR p_path IS NULL THEN RETURN FALSE; END IF;
  v_parts := string_to_array(p_path, '/');
  IF cardinality(v_parts) <> 3 OR v_parts[1] <> 'properties'
     OR v_parts[2] = '' OR v_parts[3] = '' THEN
    RETURN FALSE;
  END IF;
  BEGIN v_property_id := v_parts[2]::uuid;
  EXCEPTION WHEN invalid_text_representation THEN RETURN FALSE;
  END;
  RETURN public.has_property_permission(v_property_id, 'manage_property_settings');
END;
$$;
REVOKE EXECUTE ON FUNCTION public.can_manage_property_storage_path(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.can_manage_property_storage_path(text) TO authenticated;

DROP POLICY IF EXISTS property_images_manage ON public.property_images;
CREATE POLICY property_images_manage ON public.property_images
FOR ALL TO authenticated
USING (public.has_property_permission(property_id, 'manage_property_settings'))
WITH CHECK (public.has_property_permission(property_id, 'manage_property_settings'));

DROP POLICY IF EXISTS property_images_public_published_read ON public.property_images;
CREATE POLICY property_images_public_published_read ON public.property_images
FOR SELECT TO anon, authenticated
USING (
  EXISTS (SELECT 1 FROM public.properties p
          WHERE p.id = property_images.property_id AND p.status = 'published')
);

DROP POLICY IF EXISTS property_amenities_manage ON public.property_amenities;
CREATE POLICY property_amenities_manage ON public.property_amenities
FOR ALL TO authenticated
USING (public.has_property_permission(property_id, 'manage_property_settings'))
WITH CHECK (public.has_property_permission(property_id, 'manage_property_settings'));

DROP POLICY IF EXISTS property_policies_manage ON public.property_policies;
CREATE POLICY property_policies_manage ON public.property_policies
FOR ALL TO authenticated
USING (public.has_property_permission(property_id, 'manage_property_settings'))
WITH CHECK (public.has_property_permission(property_id, 'manage_property_settings'));

DROP POLICY IF EXISTS property_contacts_manage ON public.property_contacts;
CREATE POLICY property_contacts_manage ON public.property_contacts
FOR ALL TO authenticated
USING (public.has_property_permission(property_id, 'manage_property_settings'))
WITH CHECK (public.has_property_permission(property_id, 'manage_property_settings'));

-- Make geographic constraints safe to apply when recovering a partial run.
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'properties_lat_range'
                 AND conrelid = 'public.properties'::regclass) THEN
    ALTER TABLE public.properties ADD CONSTRAINT properties_lat_range
      CHECK (latitude IS NULL OR latitude BETWEEN -90 AND 90);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'properties_lng_range'
                 AND conrelid = 'public.properties'::regclass) THEN
    ALTER TABLE public.properties ADD CONSTRAINT properties_lng_range
      CHECK (longitude IS NULL OR longitude BETWEEN -180 AND 180);
  END IF;
END $$;

SELECT '0011 corrective security, integrity, and authorization fixes installed' AS migration;
