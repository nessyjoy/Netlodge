-- ============================================================================
-- Netlodge Migration 0004
-- Organizations, members, RBAC helpers, permission taxonomy, audit events
-- ============================================================================
-- Purpose:
--   Multi-tenant organization layer with granular, server-enforced RBAC.
--   - An organization owns/manages multiple properties (properties arrive in
--     migration 0005 as a stub extended in Phase 4).
--   - A user can belong to many organizations.
--   - A guest can book across unrelated organizations (the guest identity is
--     just auth.users + profiles; no org membership is required to book).
--
-- Authorization model (RLS + SECURITY DEFINER helpers):
--   organizations:
--     SELECT : member of the org
--     UPDATE : owner or administrator of the org
--     INSERT : DENIED via RLS — only create_organization() may insert
--     DELETE : DENIED via RLS — reserved for a platform-admin function
--   organization_members:
--     SELECT : your own row, OR you are a member of the same org
--     UPDATE : owner/admin of the org (never your own row)
--     INSERT : DENIED via RLS — only create_organization / accept_invitation
--     DELETE : your own row (leave), OR owner/admin of the org
--
-- Permission taxonomy (role_has_permission):
--   manage_organization  — owner, administrator
--   manage_staff         — owner, administrator
--   view_org_reports     — owner, administrator, finance_staff
--   manage_properties    — owner, administrator, property_manager
--   manage_property_settings — owner, administrator, property_manager
--   manage_reservations  — owner, administrator, property_manager,
--                          reservation_staff, receptionist
--   view_reservations    — owner, administrator, property_manager,
--                          reservation_staff, receptionist, finance_staff
--   view_guest_info      — owner, administrator, property_manager,
--                          reservation_staff, receptionist
--   view_financials      — owner, administrator, finance_staff
--   process_refunds      — owner, administrator, finance_staff
--   manage_housekeeping  — owner, administrator, property_manager,
--                          housekeeping_staff
--   manage_maintenance   — owner, administrator, property_manager,
--                          maintenance_staff
--
--   Org-wide roles grant these across ALL properties in the org.
--   Property-specific roles (migration 0005) grant them for ONE property.
--   An org-wide role does NOT silently grant property operations — the
--   property-scoped permission check (has_property_permission, migration 0005)
--   is explicit.
--
-- Anti-escalation guards (triggers, in addition to RLS):
--   * A user cannot change their own membership role.
--   * The last owner of an organization cannot be removed or downgraded.
--
-- Dependencies:
--   * 0001_extensions_enums_helpers.sql (organization_role enum, slugify)
--   * 0002_profiles_auth.sql (auth.users)
--
-- Rollback guidance:
--   DROP TRIGGER IF EXISTS memberships_guard_self_role ON organization_members;
--   DROP TRIGGER IF EXISTS memberships_guard_last_owner ON organization_members;
--   DROP TRIGGER IF EXISTS memberships_audit ON organization_members;
--   DROP FUNCTION IF EXISTS public.record_membership_event();
--   DROP FUNCTION IF EXISTS public.guard_last_owner();
--   DROP FUNCTION IF EXISTS public.guard_membership_self_role();
--   DROP FUNCTION IF EXISTS public.change_member_role(uuid, organization_role);
--   DROP FUNCTION IF EXISTS public.remove_member(uuid);
--   DROP FUNCTION IF EXISTS public.create_organization(text, text);
--   DROP FUNCTION IF EXISTS public.has_org_permission(uuid, text);
--   DROP FUNCTION IF EXISTS public.role_has_permission(organization_role, text);
--   DROP FUNCTION IF EXISTS public.current_user_is_org_owner(uuid);
--   DROP FUNCTION IF EXISTS public.current_user_is_org_admin(uuid);
--   DROP FUNCTION IF EXISTS public.current_user_is_org_member(uuid);
--   DROP FUNCTION IF EXISTS public.current_user_org_role(uuid);
--   DROP TABLE IF EXISTS public.organization_membership_events;
--   DROP TABLE IF EXISTS public.organization_members;
--   DROP TABLE IF EXISTS public.organizations;
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. organizations
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.organizations (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name             text NOT NULL CHECK (char_length(name) BETWEEN 2 AND 120),
  slug             text NOT NULL,
  description      text,
  default_currency public.currency_code NOT NULL DEFAULT 'NGN',
  status           text NOT NULL DEFAULT 'active'
                   CHECK (status IN ('active','suspended','archived')),
  created_by       uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  created_at       timestamptz NOT NULL DEFAULT now(),
  updated_at       timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS organizations_slug_key
  ON public.organizations (slug);
CREATE INDEX IF NOT EXISTS organizations_created_by_idx
  ON public.organizations (created_by);

DROP TRIGGER IF EXISTS organizations_set_updated_at ON public.organizations;
CREATE TRIGGER organizations_set_updated_at
  BEFORE UPDATE ON public.organizations
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 2. organization_members
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.organization_members (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  user_id         uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  role            public.organization_role NOT NULL,
  created_at      timestamptz NOT NULL DEFAULT now(),
  updated_at      timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS organization_members_org_user_key
  ON public.organization_members (organization_id, user_id);
CREATE INDEX IF NOT EXISTS organization_members_user_org_idx
  ON public.organization_members (user_id, organization_id);
CREATE INDEX IF NOT EXISTS organization_members_org_role_idx
  ON public.organization_members (organization_id, role);

DROP TRIGGER IF EXISTS members_set_updated_at ON public.organization_members;
CREATE TRIGGER members_set_updated_at
  BEFORE UPDATE ON public.organization_members
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 3. RBAC helper functions (SECURITY DEFINER, bypass RLS, no recursion)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.current_user_org_role(p_org_id uuid)
RETURNS public.organization_role
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
  SELECT m.role FROM public.organization_members m
  WHERE m.organization_id = p_org_id
    AND m.user_id = auth.uid()
  LIMIT 1
$$;
REVOKE EXECUTE ON FUNCTION public.current_user_org_role(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.current_user_org_role(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.current_user_is_org_member(p_org_id uuid)
RETURNS boolean
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.organization_members m
    WHERE m.organization_id = p_org_id AND m.user_id = auth.uid()
  )
$$;
REVOKE EXECUTE ON FUNCTION public.current_user_is_org_member(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.current_user_is_org_member(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.current_user_is_org_admin(p_org_id uuid)
RETURNS boolean
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.organization_members m
    WHERE m.organization_id = p_org_id AND m.user_id = auth.uid()
      AND m.role IN ('owner','administrator')
  )
$$;
REVOKE EXECUTE ON FUNCTION public.current_user_is_org_admin(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.current_user_is_org_admin(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.current_user_is_org_owner(p_org_id uuid)
RETURNS boolean
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.organization_members m
    WHERE m.organization_id = p_org_id AND m.user_id = auth.uid()
      AND m.role = 'owner'
  )
$$;
REVOKE EXECUTE ON FUNCTION public.current_user_is_org_owner(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.current_user_is_org_owner(uuid) TO authenticated;

-- ----------------------------------------------------------------------------
-- 4. Permission taxonomy: role_has_permission(role, permission)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.role_has_permission(
  p_role public.organization_role,
  p_permission text
)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path = public
AS $$
  SELECT (
    -- owner and administrator can do everything listed here
    p_role IN ('owner','administrator')
    OR (
      p_permission = 'view_org_reports'      AND p_role = 'finance_staff'
    ) OR (
      p_permission = 'manage_properties'      AND p_role = 'property_manager'
    ) OR (
      p_permission = 'manage_property_settings' AND p_role = 'property_manager'
    ) OR (
      p_permission = 'manage_reservations'   AND p_role IN ('property_manager','reservation_staff','receptionist')
    ) OR (
      p_permission = 'view_reservations'     AND p_role IN ('property_manager','reservation_staff','receptionist','finance_staff')
    ) OR (
      p_permission = 'view_guest_info'       AND p_role IN ('property_manager','reservation_staff','receptionist')
    ) OR (
      p_permission = 'view_financials'       AND p_role = 'finance_staff'
    ) OR (
      p_permission = 'process_refunds'       AND p_role = 'finance_staff'
    ) OR (
      p_permission = 'manage_housekeeping'   AND p_role IN ('property_manager','housekeeping_staff')
    ) OR (
      p_permission = 'manage_maintenance'    AND p_role IN ('property_manager','maintenance_staff')
    )
  )
$$;
REVOKE EXECUTE ON FUNCTION public.role_has_permission(public.organization_role, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.role_has_permission(public.organization_role, text) TO authenticated;

-- has_org_permission: does the CALLER's org-wide role grant this permission?
CREATE OR REPLACE FUNCTION public.has_org_permission(
  p_org_id uuid,
  p_permission text
)
RETURNS boolean
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.organization_members m
    WHERE m.organization_id = p_org_id
      AND m.user_id = auth.uid()
      AND public.role_has_permission(m.role, p_permission)
  )
$$;
REVOKE EXECUTE ON FUNCTION public.has_org_permission(uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.has_org_permission(uuid, text) TO authenticated;

-- ----------------------------------------------------------------------------
-- 5. Anti-escalation triggers on organization_members
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.guard_membership_self_role()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public
AS $$
BEGIN
  IF NEW.user_id = auth.uid() AND NEW.role IS DISTINCT FROM OLD.role THEN
    RAISE EXCEPTION 'You cannot change your own organization role.';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS memberships_guard_self_role ON public.organization_members;
CREATE TRIGGER memberships_guard_self_role
  BEFORE UPDATE ON public.organization_members
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_membership_self_role();

-- The last owner cannot be removed or downgraded (prevents orphaned orgs).
CREATE OR REPLACE FUNCTION public.guard_last_owner()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public
AS $$
DECLARE v_owner_count int;
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF OLD.role = 'owner' THEN
      SELECT count(*) INTO v_owner_count
        FROM public.organization_members
        WHERE organization_id = OLD.organization_id AND role = 'owner'
          AND id <> OLD.id;
      IF v_owner_count = 0 THEN
        RAISE EXCEPTION 'Cannot remove the last owner of an organization.';
      END IF;
    END IF;
    RETURN OLD;
  ELSIF TG_OP = 'UPDATE' THEN
    IF OLD.role = 'owner' AND NEW.role IS DISTINCT FROM OLD.role
       AND NEW.role <> 'owner' THEN
      SELECT count(*) INTO v_owner_count
        FROM public.organization_members
        WHERE organization_id = NEW.organization_id AND role = 'owner'
          AND id <> OLD.id;
      IF v_owner_count = 0 THEN
        RAISE EXCEPTION 'Cannot downgrade the last owner of an organization.';
      END IF;
    END IF;
    RETURN NEW;
  END IF;
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS memberships_guard_last_owner ON public.organization_members;
CREATE TRIGGER memberships_guard_last_owner
  BEFORE DELETE OR UPDATE ON public.organization_members
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_last_owner();

-- ----------------------------------------------------------------------------
-- 6. Membership audit events
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.organization_membership_events (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  actor_id        uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  target_user_id  uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  event_type      text NOT NULL CHECK (event_type IN (
                    'member_added','member_removed','role_changed',
                    'invitation_created','invitation_accepted',
                    'invitation_revoked','invitation_rejected'
                  )),
  old_role        public.organization_role,
  new_role        public.organization_role,
  metadata        jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at      timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS membership_events_org_idx
  ON public.organization_membership_events (organization_id, created_at DESC);
CREATE INDEX IF NOT EXISTS membership_events_target_idx
  ON public.organization_membership_events (target_user_id, created_at DESC);

-- Audit trigger on organization_members: member_added / role_changed / removed
CREATE OR REPLACE FUNCTION public.record_membership_event()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public
AS $$
DECLARE
  v_actor uuid := auth.uid();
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

DROP TRIGGER IF EXISTS memberships_audit ON public.organization_members;
CREATE TRIGGER memberships_audit
  AFTER INSERT OR UPDATE OR DELETE ON public.organization_members
  FOR EACH ROW
  EXECUTE FUNCTION public.record_membership_event();

-- ----------------------------------------------------------------------------
-- 7. create_organization() — the only sanctioned way to create an org
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.create_organization(p_name text, p_slug text)
RETURNS TABLE(id uuid, name text, slug text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_id   uuid;
  v_slug text;
  v_user uuid := auth.uid();
BEGIN
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'unauthenticated';
  END IF;
  IF p_name IS NULL OR char_length(p_name) < 2 OR char_length(p_name) > 120 THEN
    RAISE EXCEPTION 'invalid_name';
  END IF;
  v_slug := public.slugify(coalesce(p_slug, p_name));
  IF v_slug = '' THEN
    RAISE EXCEPTION 'invalid_slug';
  END IF;

  INSERT INTO public.organizations (name, slug, created_by)
  VALUES (p_name, v_slug, v_user)
  RETURNING id, name, slug INTO v_id, name, slug;

  INSERT INTO public.organization_members (organization_id, user_id, role)
  VALUES (v_id, v_user, 'owner');

  RETURN QUERY SELECT v_id, name, slug;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.create_organization(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.create_organization(text, text) TO authenticated;

-- ----------------------------------------------------------------------------
-- 8. change_member_role() — owner/admin only, not own role, last-owner guard
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.change_member_role(
  p_member_id uuid,
  p_new_role public.organization_role
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_org_id uuid;
  v_target_user uuid;
  v_current_role public.organization_role;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'unauthenticated';
  END IF;

  SELECT organization_id, user_id, role
    INTO v_org_id, v_target_user, v_current_role
    FROM public.organization_members
    WHERE id = p_member_id;

  IF v_org_id IS NULL THEN
    RAISE EXCEPTION 'membership not found';
  END IF;

  IF NOT public.current_user_is_org_admin(v_org_id) THEN
    RAISE EXCEPTION 'forbidden: only organization owners or administrators may change roles';
  END IF;

  -- Cannot change your own role.
  IF v_target_user = auth.uid() THEN
    RAISE EXCEPTION 'You cannot change your own organization role.';
  END IF;

  -- Only an owner may grant the owner role (admins cannot create co-owners).
  IF p_new_role = 'owner' AND NOT public.current_user_is_org_owner(v_org_id) THEN
    RAISE EXCEPTION 'forbidden: only an owner may grant the owner role';
  END IF;

  UPDATE public.organization_members
    SET role = p_new_role
    WHERE id = p_member_id;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.change_member_role(uuid, public.organization_role) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.change_member_role(uuid, public.organization_role) TO authenticated;

-- ----------------------------------------------------------------------------
-- 9. remove_member() — owner/admin, or self (leave); last-owner guard
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.remove_member(p_member_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_org_id uuid;
  v_target_user uuid;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'unauthenticated';
  END IF;

  SELECT organization_id, user_id
    INTO v_org_id, v_target_user
    FROM public.organization_members
    WHERE id = p_member_id;

  IF v_org_id IS NULL THEN
    RAISE EXCEPTION 'membership not found';
  END IF;

  -- Self can leave; otherwise must be org admin.
  IF v_target_user <> auth.uid()
     AND NOT public.current_user_is_org_admin(v_org_id) THEN
    RAISE EXCEPTION 'forbidden: only organization owners/administrators may remove members';
  END IF;

  DELETE FROM public.organization_members WHERE id = p_member_id;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.remove_member(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.remove_member(uuid) TO authenticated;

-- ----------------------------------------------------------------------------
-- 10. Row Level Security — organizations
-- ----------------------------------------------------------------------------
ALTER TABLE public.organizations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.organizations FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS organizations_select_member ON public.organizations;
CREATE POLICY organizations_select_member
  ON public.organizations
  FOR SELECT
  USING (public.current_user_is_org_member(id));

DROP POLICY IF EXISTS organizations_update_admin ON public.organizations;
CREATE POLICY organizations_update_admin
  ON public.organizations
  FOR UPDATE
  USING (public.current_user_is_org_admin(id))
  WITH CHECK (public.current_user_is_org_admin(id));

-- No INSERT or DELETE policies: denied by RLS.

-- ----------------------------------------------------------------------------
-- 11. Row Level Security — organization_members
-- ----------------------------------------------------------------------------
ALTER TABLE public.organization_members ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.organization_members FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS members_select_visible ON public.organization_members;
CREATE POLICY members_select_visible
  ON public.organization_members
  FOR SELECT
  USING (
    user_id = auth.uid()
    OR public.current_user_is_org_member(organization_id)
  );

DROP POLICY IF EXISTS members_update_admin ON public.organization_members;
CREATE POLICY members_update_admin
  ON public.organization_members
  FOR UPDATE
  USING (public.current_user_is_org_admin(organization_id))
  WITH CHECK (public.current_user_is_org_admin(organization_id));

DROP POLICY IF EXISTS members_delete_self_or_admin ON public.organization_members;
CREATE POLICY members_delete_self_or_admin
  ON public.organization_members
  FOR DELETE
  USING (
    user_id = auth.uid()
    OR public.current_user_is_org_admin(organization_id)
  );

-- No INSERT policy: denied by RLS.

-- ----------------------------------------------------------------------------
-- 12. Row Level Security — organization_membership_events
-- ----------------------------------------------------------------------------
ALTER TABLE public.organization_membership_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.organization_membership_events FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS membership_events_select_member ON public.organization_membership_events;
CREATE POLICY membership_events_select_member
  ON public.organization_membership_events
  FOR SELECT
  USING (
    target_user_id = auth.uid()
    OR public.current_user_is_org_member(organization_id)
  );

-- No INSERT/UPDATE/DELETE policies: trigger-only.

-- ----------------------------------------------------------------------------
-- 13. Grants (separate from RLS)
-- ----------------------------------------------------------------------------
GRANT SELECT, UPDATE ON public.organizations TO authenticated;
GRANT SELECT, UPDATE, DELETE ON public.organization_members TO authenticated;
GRANT SELECT ON public.organization_membership_events TO authenticated;

-- ----------------------------------------------------------------------------
-- 14. Sanity check
-- ----------------------------------------------------------------------------
SELECT '0004 organizations + members + RBAC + audit installed' AS migration;
