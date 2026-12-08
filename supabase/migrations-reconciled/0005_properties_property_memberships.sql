-- ============================================================================
-- Netlodge Migration 0005
-- Properties (stub) + property_memberships + property-scoped RBAC
-- ============================================================================
-- Purpose:
--   Property-specific staff memberships. A property-specific staff member
--   (e.g. a receptionist at Property A) gets access ONLY to that property —
--   not to other properties in the same organization, and not to org-wide
--   data beyond what their property role grants.
--
--   `properties` is a MINIMAL stub here (id, organization, name, slug, type,
--   status). Phase 4 extends it with description, address, amenities, etc.
--   via ALTER TABLE ADD COLUMN (a new migration) — this stub is never
--   modified in place.
--
--   property_memberships is the property-scoped analog of organization_members.
--   A user may be in organization_members (org-wide role), property_memberships
--   (property-specific role), or both. Permission checks consider BOTH:
--     has_property_permission(property, perm) =
--       org-wide role grants perm  (applies to ALL properties in the org)
--       OR property-specific role grants perm (applies to THIS property only)
--
-- Dependencies:
--   * 0004_organizations_members_rbac.sql (organizations, organization_members,
--     role_has_permission, current_user_is_org_member/admin, slugify)
--
-- Rollback guidance:
--   DROP FUNCTION IF EXISTS public.remove_property_member(uuid);
--   DROP FUNCTION IF EXISTS public.change_property_member_role(uuid, organization_role);
--   DROP FUNCTION IF EXISTS public.add_property_member(uuid, uuid, organization_role);
--   DROP FUNCTION IF EXISTS public.create_property(uuid, text, text, accommodation_type);
--   DROP FUNCTION IF EXISTS public.has_property_permission(uuid, text);
--   DROP FUNCTION IF EXISTS public.current_user_is_property_member(uuid);
--   DROP FUNCTION IF EXISTS public.current_user_property_role(uuid);
--   DROP FUNCTION IF EXISTS public.current_user_property_org_id(uuid);
--   DROP TABLE IF EXISTS public.property_memberships;
--   DROP TABLE IF EXISTS public.properties;
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. properties (stub — extended in Phase 4)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.properties (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id    uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  name               text NOT NULL CHECK (char_length(name) BETWEEN 2 AND 120),
  slug               text NOT NULL,
  accommodation_type public.accommodation_type NOT NULL DEFAULT 'other',
  status             text NOT NULL DEFAULT 'draft'
                     CHECK (status IN ('draft','pending_review','published','archived')),
  created_by         uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  created_at         timestamptz NOT NULL DEFAULT now(),
  updated_at         timestamptz NOT NULL DEFAULT now()
);

-- Slug is unique WITHIN an organization (two orgs may both have "main-lodge").
CREATE UNIQUE INDEX IF NOT EXISTS properties_org_slug_key
  ON public.properties (organization_id, slug);
CREATE INDEX IF NOT EXISTS properties_organization_idx
  ON public.properties (organization_id);

DROP TRIGGER IF EXISTS properties_set_updated_at ON public.properties;
CREATE TRIGGER properties_set_updated_at
  BEFORE UPDATE ON public.properties
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 2. property_memberships
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.property_memberships (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  property_id uuid NOT NULL REFERENCES public.properties(id) ON DELETE CASCADE,
  user_id     uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  role        public.organization_role NOT NULL,
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS property_memberships_prop_user_key
  ON public.property_memberships (property_id, user_id);
CREATE INDEX IF NOT EXISTS property_memberships_user_idx
  ON public.property_memberships (user_id);

DROP TRIGGER IF EXISTS property_memberships_set_updated_at ON public.property_memberships;
CREATE TRIGGER property_memberships_set_updated_at
  BEFORE UPDATE ON public.property_memberships
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 3. Property RBAC helper functions (SECURITY DEFINER, no recursion)
-- ----------------------------------------------------------------------------
-- Resolve a property to its organization id (used by permission checks).
CREATE OR REPLACE FUNCTION public.current_user_property_org_id(p_property_id uuid)
RETURNS uuid
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
  SELECT organization_id FROM public.properties WHERE id = p_property_id
$$;
REVOKE EXECUTE ON FUNCTION public.current_user_property_org_id(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.current_user_property_org_id(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.current_user_property_role(p_property_id uuid)
RETURNS public.organization_role
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
  SELECT pm.role FROM public.property_memberships pm
  WHERE pm.property_id = p_property_id AND pm.user_id = auth.uid()
  LIMIT 1
$$;
REVOKE EXECUTE ON FUNCTION public.current_user_property_role(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.current_user_property_role(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.current_user_is_property_member(p_property_id uuid)
RETURNS boolean
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.property_memberships pm
    WHERE pm.property_id = p_property_id AND pm.user_id = auth.uid()
  )
$$;
REVOKE EXECUTE ON FUNCTION public.current_user_is_property_member(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.current_user_is_property_member(uuid) TO authenticated;

-- has_property_permission: org-wide role grants it (all properties in the org)
-- OR a property-specific role grants it (this property only).
CREATE OR REPLACE FUNCTION public.has_property_permission(
  p_property_id uuid,
  p_permission text
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
DECLARE
  v_org_id uuid;
BEGIN
  SELECT organization_id INTO v_org_id FROM public.properties WHERE id = p_property_id;
  IF v_org_id IS NULL THEN
    RETURN FALSE;
  END IF;
  -- Org-wide role grants the permission across ALL properties in the org:
  IF public.has_org_permission(v_org_id, p_permission) THEN
    RETURN TRUE;
  END IF;
  -- Otherwise, a property-specific role must grant it for THIS property:
  RETURN EXISTS (
    SELECT 1 FROM public.property_memberships pm
    WHERE pm.property_id = p_property_id
      AND pm.user_id = auth.uid()
      AND public.role_has_permission(pm.role, p_permission)
  );
END;
$$;
REVOKE EXECUTE ON FUNCTION public.has_property_permission(uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.has_property_permission(uuid, text) TO authenticated;

-- ----------------------------------------------------------------------------
-- 4. create_property() — sanctioned creation (manage_properties permission)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.create_property(
  p_org_id uuid,
  p_name text,
  p_slug text,
  p_type public.accommodation_type
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_id   uuid;
  v_slug text;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'unauthenticated';
  END IF;
  IF NOT public.has_org_permission(p_org_id, 'manage_properties') THEN
    RAISE EXCEPTION 'forbidden: manage_properties permission required';
  END IF;
  IF p_name IS NULL OR char_length(p_name) < 2 OR char_length(p_name) > 120 THEN
    RAISE EXCEPTION 'invalid_name';
  END IF;
  v_slug := public.slugify(coalesce(p_slug, p_name));
  IF v_slug = '' THEN
    RAISE EXCEPTION 'invalid_slug';
  END IF;

  INSERT INTO public.properties (organization_id, name, slug, accommodation_type, created_by)
  VALUES (p_org_id, p_name, v_slug, p_type, auth.uid())
  RETURNING id INTO v_id;

  RETURN v_id;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.create_property(uuid, text, text, public.accommodation_type) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.create_property(uuid, text, text, public.accommodation_type) TO authenticated;

-- ----------------------------------------------------------------------------
-- 5. add/change/remove property member (manage_properties permission)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.add_property_member(
  p_property_id uuid,
  p_user_id uuid,
  p_role public.organization_role
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE v_org_id uuid;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'unauthenticated';
  END IF;
  SELECT organization_id INTO v_org_id FROM public.properties WHERE id = p_property_id;
  IF v_org_id IS NULL THEN
    RAISE EXCEPTION 'property not found';
  END IF;
  IF NOT public.has_org_permission(v_org_id, 'manage_properties') THEN
    RAISE EXCEPTION 'forbidden: manage_properties permission required to assign property staff';
  END IF;
  IF p_user_id = auth.uid() THEN
    RAISE EXCEPTION 'cannot assign yourself to a property via this function';
  END IF;

  INSERT INTO public.property_memberships (property_id, user_id, role)
  VALUES (p_property_id, p_user_id, p_role)
  ON CONFLICT (property_id, user_id) DO UPDATE
    SET role = EXCLUDED.role;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.add_property_member(uuid, uuid, public.organization_role) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.add_property_member(uuid, uuid, public.organization_role) TO authenticated;

CREATE OR REPLACE FUNCTION public.change_property_member_role(
  p_membership_id uuid,
  p_new_role public.organization_role
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_property_id uuid;
  v_org_id uuid;
  v_target uuid;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'unauthenticated';
  END IF;
  SELECT property_id, user_id INTO v_property_id, v_target
    FROM public.property_memberships WHERE id = p_membership_id;
  IF v_property_id IS NULL THEN
    RAISE EXCEPTION 'membership not found';
  END IF;
  v_org_id := public.current_user_property_org_id(v_property_id);
  IF NOT public.has_org_permission(v_org_id, 'manage_properties') THEN
    RAISE EXCEPTION 'forbidden: manage_properties permission required';
  END IF;
  IF v_target = auth.uid() THEN
    RAISE EXCEPTION 'You cannot change your own property role.';
  END IF;
  UPDATE public.property_memberships SET role = p_new_role WHERE id = p_membership_id;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.change_property_member_role(uuid, public.organization_role) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.change_property_member_role(uuid, public.organization_role) TO authenticated;

CREATE OR REPLACE FUNCTION public.remove_property_member(p_membership_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_property_id uuid;
  v_org_id uuid;
  v_target uuid;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'unauthenticated';
  END IF;
  SELECT property_id, user_id INTO v_property_id, v_target
    FROM public.property_memberships WHERE id = p_membership_id;
  IF v_property_id IS NULL THEN
    RAISE EXCEPTION 'membership not found';
  END IF;
  v_org_id := public.current_user_property_org_id(v_property_id);
  IF v_target <> auth.uid()
     AND NOT public.has_org_permission(v_org_id, 'manage_properties') THEN
    RAISE EXCEPTION 'forbidden: manage_properties permission required to remove staff';
  END IF;
  DELETE FROM public.property_memberships WHERE id = p_membership_id;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.remove_property_member(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.remove_property_member(uuid) TO authenticated;

-- ----------------------------------------------------------------------------
-- 6. Row Level Security — properties
-- ----------------------------------------------------------------------------
ALTER TABLE public.properties ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.properties FORCE ROW LEVEL SECURITY;

-- A property is visible to any member of its organization (staff need to see
-- the property list). Property-specific staff (property_memberships only, no
-- org membership) also see the property they're assigned to.
DROP POLICY IF EXISTS properties_select_visible ON public.properties;
CREATE POLICY properties_select_visible
  ON public.properties
  FOR SELECT
  USING (
    public.current_user_is_org_member(organization_id)
    OR public.current_user_is_property_member(id)
  );

-- UPDATE: org admin (manage_organization) OR property_manager with
-- manage_property_settings via org-wide role.
DROP POLICY IF EXISTS properties_update_manager ON public.properties;
CREATE POLICY properties_update_manager
  ON public.properties
  FOR UPDATE
  USING (public.has_org_permission(organization_id, 'manage_property_settings'))
  WITH CHECK (public.has_org_permission(organization_id, 'manage_property_settings'));

-- No INSERT or DELETE policies: denied by RLS. Creation is via create_property();
-- deletion is a platform/admin concern (Phase 14).

-- ----------------------------------------------------------------------------
-- 7. Row Level Security — property_memberships
-- ----------------------------------------------------------------------------
ALTER TABLE public.property_memberships ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.property_memberships FORCE ROW LEVEL SECURITY;

-- SELECT: your own memberships, OR any org member (so the team page can list
-- property staff), OR a property member of the same property.
DROP POLICY IF EXISTS property_memberships_select_visible ON public.property_memberships;
CREATE POLICY property_memberships_select_visible
  ON public.property_memberships
  FOR SELECT
  USING (
    user_id = auth.uid()
    OR public.current_user_is_org_member(
          public.current_user_property_org_id(property_id)
        )
    OR public.current_user_is_property_member(property_id)
  );

-- UPDATE/DELETE: only via the change/remove functions (SECURITY DEFINER); no
-- direct RLS UPDATE/DELETE policy. This prevents a property-specific staff
-- member from editing other staff's memberships even within "their" property.

-- No INSERT/UPDATE/DELETE policies: denied by RLS. Staff management is via
-- add/change/remove_property_member() functions.

-- ----------------------------------------------------------------------------
-- 8. Grants (separate from RLS)
-- ----------------------------------------------------------------------------
GRANT SELECT, UPDATE ON public.properties TO authenticated;
GRANT SELECT ON public.property_memberships TO authenticated;

-- ----------------------------------------------------------------------------
-- 9. Sanity check
-- ----------------------------------------------------------------------------
SELECT '0005 properties stub + property_memberships + property RBAC installed' AS migration;
