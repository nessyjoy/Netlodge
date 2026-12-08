-- ============================================================================
-- Netlodge Migration 0006
-- Organization invitations + invite / accept / reject / revoke functions
-- ============================================================================
-- Purpose:
--   The sanctioned way to add members to an organization (other than the
--   initial owner created by create_organization). An owner/admin invites a
--   user by email; the invitee accepts or rejects from their dashboard.
--
--   Email-based invitations handle both existing users and users who sign up
--   after being invited: the invitation stores invited_email; when a user
--   whose auth email matches calls accept_invitation(), the membership is
--   created.
--
-- Security:
--   * Only org owners/admins (manage_staff permission) may invite.
--   * Only an owner may create an invitation with role = 'owner'.
--   * A user cannot invite themselves.
--   * Only the invitee (matching email) may accept or reject.
--   * Only org owners/admins may revoke a pending invitation.
--   * All mutations go through SECURITY DEFINER functions; RLS denies direct
--     INSERT/UPDATE/DELETE on organization_invitations.
--   * Each invitation transition writes a membership audit event.
--
-- Dependencies:
--   * 0004_organizations_members_rbac.sql (organizations, organization_members,
--     has_org_permission, current_user_is_org_admin/owner,
--     organization_membership_events, record_membership_event trigger)
--
-- Rollback guidance:
--   DROP FUNCTION IF EXISTS public.revoke_invitation(uuid);
--   DROP FUNCTION IF EXISTS public.reject_invitation(uuid);
--   DROP FUNCTION IF EXISTS public.accept_invitation(uuid);
--   DROP FUNCTION IF EXISTS public.invite_user(uuid, text, organization_role);
--   DROP FUNCTION IF EXISTS public.current_user_email();
--   DROP TABLE IF EXISTS public.organization_invitations;
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. organization_invitations
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.organization_invitations (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  invited_email   citext NOT NULL,
  role            public.organization_role NOT NULL,
  status          text NOT NULL DEFAULT 'pending'
                  CHECK (status IN ('pending','accepted','rejected','revoked')),
  invited_by      uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  accepted_by     uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  created_at      timestamptz NOT NULL DEFAULT now(),
  updated_at      timestamptz NOT NULL DEFAULT now(),
  resolved_at     timestamptz
);

-- One PENDING invitation per (organization, email) at a time.
CREATE UNIQUE INDEX IF NOT EXISTS invitations_pending_org_email_key
  ON public.organization_invitations (organization_id, invited_email)
  WHERE status = 'pending';

CREATE INDEX IF NOT EXISTS invitations_email_status_idx
  ON public.organization_invitations (invited_email, status);
CREATE INDEX IF NOT EXISTS invitations_org_idx
  ON public.organization_invitations (organization_id, created_at DESC);

DROP TRIGGER IF EXISTS invitations_set_updated_at ON public.organization_invitations;
CREATE TRIGGER invitations_set_updated_at
  BEFORE UPDATE ON public.organization_invitations
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 2. current_user_email() — SECURITY DEFINER helper
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.current_user_email()
RETURNS text
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
  SELECT email FROM auth.users WHERE id = auth.uid()
$$;
REVOKE EXECUTE ON FUNCTION public.current_user_email() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.current_user_email() TO authenticated;

-- ----------------------------------------------------------------------------
-- 3. invite_user() — owner/admin only; owner role requires owner
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.invite_user(
  p_org_id uuid,
  p_email text,
  p_role public.organization_role
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_id uuid;
  v_email citext;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'unauthenticated';
  END IF;
  IF NOT public.has_org_permission(p_org_id, 'manage_staff') THEN
    RAISE EXCEPTION 'forbidden: manage_staff permission required to invite';
  END IF;
  v_email := lower(trim(p_email));
  IF v_email = '' OR v_email !~ '^.+@.+\..+$' THEN
    RAISE EXCEPTION 'invalid_email';
  END IF;
  -- A user cannot invite themselves.
  IF v_email = public.current_user_email() THEN
    RAISE EXCEPTION 'You cannot invite yourself.';
  END IF;
  -- Only an owner may invite with the owner role.
  IF p_role = 'owner' AND NOT public.current_user_is_org_owner(p_org_id) THEN
    RAISE EXCEPTION 'forbidden: only an owner may invite a new owner';
  END IF;

  INSERT INTO public.organization_invitations
    (organization_id, invited_email, role, invited_by)
  VALUES (p_org_id, v_email, p_role, auth.uid())
  RETURNING id INTO v_id;

  INSERT INTO public.organization_membership_events
    (organization_id, actor_id, target_user_id, event_type, new_role, metadata)
  VALUES (p_org_id, auth.uid(), NULL, 'invitation_created', p_role,
          jsonb_build_object('invitation_id', v_id, 'invited_email', v_email));

  RETURN v_id;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.invite_user(uuid, text, public.organization_role) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.invite_user(uuid, text, public.organization_role) TO authenticated;

-- ----------------------------------------------------------------------------
-- 4. accept_invitation() — only the invitee (matching email)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.accept_invitation(p_invitation_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_row record;
  v_email text;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'unauthenticated';
  END IF;
  v_email := public.current_user_email();

  SELECT id, organization_id, invited_email, role, status
    INTO v_row
    FROM public.organization_invitations
    WHERE id = p_invitation_id
    FOR UPDATE;

  IF v_row.id IS NULL THEN
    RAISE EXCEPTION 'invitation not found';
  END IF;
  IF v_row.invited_email <> v_email THEN
    RAISE EXCEPTION 'forbidden: this invitation is not addressed to you';
  END IF;
  IF v_row.status <> 'pending' THEN
    RAISE EXCEPTION 'invitation is no longer pending (status: %)', v_row.status;
  END IF;

  -- Create the membership (bypasses RLS via SECURITY DEFINER). The
  -- memberships_audit trigger records 'member_added'.
  INSERT INTO public.organization_members (organization_id, user_id, role)
  VALUES (v_row.organization_id, auth.uid(), v_row.role)
  ON CONFLICT (organization_id, user_id) DO UPDATE
    SET role = EXCLUDED.role;

  UPDATE public.organization_invitations
    SET status = 'accepted',
        accepted_by = auth.uid(),
        resolved_at = now()
    WHERE id = p_invitation_id;

  INSERT INTO public.organization_membership_events
    (organization_id, actor_id, target_user_id, event_type, new_role, metadata)
  VALUES (v_row.organization_id, auth.uid(), auth.uid(), 'invitation_accepted',
          v_row.role, jsonb_build_object('invitation_id', p_invitation_id));
END;
$$;
REVOKE EXECUTE ON FUNCTION public.accept_invitation(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.accept_invitation(uuid) TO authenticated;

-- ----------------------------------------------------------------------------
-- 5. reject_invitation() — only the invitee
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.reject_invitation(p_invitation_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE v_row record;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'unauthenticated';
  END IF;
  SELECT id, organization_id, invited_email, status
    INTO v_row
    FROM public.organization_invitations
    WHERE id = p_invitation_id;
  IF v_row.id IS NULL THEN
    RAISE EXCEPTION 'invitation not found';
  END IF;
  IF v_row.invited_email <> public.current_user_email() THEN
    RAISE EXCEPTION 'forbidden: this invitation is not addressed to you';
  END IF;
  IF v_row.status <> 'pending' THEN
    RAISE EXCEPTION 'invitation is no longer pending';
  END IF;
  UPDATE public.organization_invitations
    SET status = 'rejected', resolved_at = now()
    WHERE id = p_invitation_id;
  INSERT INTO public.organization_membership_events
    (organization_id, actor_id, target_user_id, event_type, metadata)
  VALUES (v_row.organization_id, auth.uid(), auth.uid(), 'invitation_rejected',
          jsonb_build_object('invitation_id', p_invitation_id));
END;
$$;
REVOKE EXECUTE ON FUNCTION public.reject_invitation(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.reject_invitation(uuid) TO authenticated;

-- ----------------------------------------------------------------------------
-- 6. revoke_invitation() — owner/admin of the org
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.revoke_invitation(p_invitation_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE v_row record;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'unauthenticated';
  END IF;
  SELECT id, organization_id, invited_email, status
    INTO v_row
    FROM public.organization_invitations
    WHERE id = p_invitation_id;
  IF v_row.id IS NULL THEN
    RAISE EXCEPTION 'invitation not found';
  END IF;
  IF NOT public.has_org_permission(v_row.organization_id, 'manage_staff') THEN
    RAISE EXCEPTION 'forbidden: manage_staff permission required to revoke';
  END IF;
  IF v_row.status <> 'pending' THEN
    RAISE EXCEPTION 'invitation is no longer pending';
  END IF;
  UPDATE public.organization_invitations
    SET status = 'revoked', resolved_at = now()
    WHERE id = p_invitation_id;
  INSERT INTO public.organization_membership_events
    (organization_id, actor_id, event_type, metadata)
  VALUES (v_row.organization_id, auth.uid(), 'invitation_revoked',
          jsonb_build_object('invitation_id', p_invitation_id,
                             'invited_email', v_row.invited_email));
END;
$$;
REVOKE EXECUTE ON FUNCTION public.revoke_invitation(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.revoke_invitation(uuid) TO authenticated;

-- ----------------------------------------------------------------------------
-- 7. Row Level Security — organization_invitations
-- ----------------------------------------------------------------------------
ALTER TABLE public.organization_invitations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.organization_invitations FORCE ROW LEVEL SECURITY;

-- SELECT: invitations addressed to you, OR you can manage_staff in the org
-- (so owners/admins see the org's pending invitations).
DROP POLICY IF EXISTS invitations_select_visible ON public.organization_invitations;
CREATE POLICY invitations_select_visible
  ON public.organization_invitations
  FOR SELECT
  USING (
    invited_email = public.current_user_email()
    OR public.has_org_permission(organization_id, 'manage_staff')
  );

-- No INSERT/UPDATE/DELETE policies: denied by RLS.

-- ----------------------------------------------------------------------------
-- 8. Grants
-- ----------------------------------------------------------------------------
GRANT SELECT ON public.organization_invitations TO authenticated;

-- ----------------------------------------------------------------------------
-- 9. Sanity check
-- ----------------------------------------------------------------------------
SELECT '0006 organization invitations + invite/accept/reject/revoke installed' AS migration;
