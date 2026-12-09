-- ============================================================================
-- Netlodge migration candidate 0027
-- Reconcile remaining catalog differences observed between production and the
-- clean replay of the immutable migration archive plus candidate 0026.
--
-- This file remains in migrations-next and is NOT applied to production.
-- Production was inspected read-only on 2026-12-09.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Match room type column defaults
-- ----------------------------------------------------------------------------
ALTER TABLE public.room_types
  ALTER COLUMN max_occupancy SET DEFAULT 1,
  ALTER COLUMN max_adults SET DEFAULT 1;

-- ----------------------------------------------------------------------------
-- 2. Match the production partial-index predicate exactly
-- ----------------------------------------------------------------------------
DROP INDEX IF EXISTS public.units_active_idx;

CREATE INDEX units_active_idx
  ON public.units USING btree (room_type_id)
  WHERE (is_active = true);

-- ----------------------------------------------------------------------------
-- 3. Match the current production management-policy definitions exactly
--
-- Note: production currently targets PUBLIC and checks organization-level
-- permission through current_user_property_org_id(). The archived replay
-- instead targets authenticated and calls has_property_permission(), which
-- additionally permits property-scoped memberships. This candidate preserves
-- the observed production authorization semantics for schema parity; it is
-- not a recommendation to broaden or redesign these permissions.
-- ----------------------------------------------------------------------------
DROP POLICY IF EXISTS property_amenities_manage ON public.property_amenities;
CREATE POLICY property_amenities_manage
  ON public.property_amenities
  FOR ALL
  TO PUBLIC
  USING (
    has_org_permission(
      current_user_property_org_id(property_id),
      'manage_property_settings'
    )
  )
  WITH CHECK (
    has_org_permission(
      current_user_property_org_id(property_id),
      'manage_property_settings'
    )
  );

DROP POLICY IF EXISTS property_contacts_manage ON public.property_contacts;
CREATE POLICY property_contacts_manage
  ON public.property_contacts
  FOR ALL
  TO PUBLIC
  USING (
    has_org_permission(
      current_user_property_org_id(property_id),
      'manage_property_settings'
    )
  )
  WITH CHECK (
    has_org_permission(
      current_user_property_org_id(property_id),
      'manage_property_settings'
    )
  );

DROP POLICY IF EXISTS property_policies_manage ON public.property_policies;
CREATE POLICY property_policies_manage
  ON public.property_policies
  FOR ALL
  TO PUBLIC
  USING (
    has_org_permission(
      current_user_property_org_id(property_id),
      'manage_property_settings'
    )
  )
  WITH CHECK (
    has_org_permission(
      current_user_property_org_id(property_id),
      'manage_property_settings'
    )
  );

-- ----------------------------------------------------------------------------
-- 4. Assertions: fail replay if the expected production definitions are absent
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_policy_count integer;
  v_index_definition text;
BEGIN
  IF (
    SELECT column_default
    FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name = 'room_types'
      AND column_name = 'max_occupancy'
  ) IS DISTINCT FROM '1' THEN
    RAISE EXCEPTION 'room_types.max_occupancy default does not match production';
  END IF;

  IF (
    SELECT column_default
    FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name = 'room_types'
      AND column_name = 'max_adults'
  ) IS DISTINCT FROM '1' THEN
    RAISE EXCEPTION 'room_types.max_adults default does not match production';
  END IF;

  SELECT indexdef INTO v_index_definition
  FROM pg_indexes
  WHERE schemaname = 'public'
    AND tablename = 'units'
    AND indexname = 'units_active_idx';

  IF v_index_definition IS DISTINCT FROM
    'CREATE INDEX units_active_idx ON public.units USING btree (room_type_id) WHERE (is_active = true)' THEN
    RAISE EXCEPTION 'units_active_idx definition does not match production: %', v_index_definition;
  END IF;

  SELECT count(*) INTO v_policy_count
  FROM pg_policy p
  JOIN pg_class c ON c.oid = p.polrelid
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public'
    AND p.polname IN (
      'property_amenities_manage',
      'property_contacts_manage',
      'property_policies_manage'
    )
    AND p.polcmd = '*'
    AND p.polroles = ARRAY[0::oid]
    AND pg_get_expr(p.polqual, p.polrelid) =
      'has_org_permission(current_user_property_org_id(property_id), ''manage_property_settings''::text)'
    AND pg_get_expr(p.polwithcheck, p.polrelid) =
      'has_org_permission(current_user_property_org_id(property_id), ''manage_property_settings''::text)';

  IF v_policy_count <> 3 THEN
    RAISE EXCEPTION 'Expected all three production management policies; found %', v_policy_count;
  END IF;
END;
$$;
-- The live database explicitly grants PUBLIC EXECUTE on these trigger functions.
-- PostgreSQL trigger functions cannot be invoked as ordinary functions; preserve
-- the observed ACLs for exact catalog parity.
GRANT EXECUTE ON FUNCTION public.guard_booking_status() TO PUBLIC;
GRANT EXECUTE ON FUNCTION public.guard_ledger_immutability() TO PUBLIC;
GRANT EXECUTE ON FUNCTION public.guard_ledger_transaction() TO PUBLIC;
GRANT EXECUTE ON FUNCTION public.guard_membership_self_role() TO PUBLIC;
GRANT EXECUTE ON FUNCTION public.guard_profile_update() TO PUBLIC;
GRANT EXECUTE ON FUNCTION public.guard_property_status() TO PUBLIC;


-- ----------------------------------------------------------------------------
-- 5. Assertions: preserve the six production PUBLIC EXECUTE grants and the
--    effective public-schema default function ACL.
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_public_grant_count integer;
  v_postgres_public_default text;
BEGIN
  SELECT count(*) INTO v_public_grant_count
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  CROSS JOIN LATERAL aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
  WHERE n.nspname = 'public'
    AND p.prokind = 'f'
    AND p.oid::regprocedure::text IN (
      'guard_booking_status()',
      'guard_ledger_immutability()',
      'guard_ledger_transaction()',
      'guard_membership_self_role()',
      'guard_profile_update()',
      'guard_property_status()'
    )
    AND a.grantee = 0
    AND a.privilege_type = 'EXECUTE';

  IF v_public_grant_count <> 6 THEN
    RAISE EXCEPTION 'Expected PUBLIC EXECUTE on six production trigger functions; found %', v_public_grant_count;
  END IF;

  SELECT d.defaclacl::text INTO v_postgres_public_default
  FROM pg_default_acl d
  JOIN pg_roles r ON r.oid = d.defaclrole
  JOIN pg_namespace n ON n.oid = d.defaclnamespace
  WHERE d.defaclobjtype = 'f'
    AND r.rolname = 'postgres'
    AND n.nspname = 'public';

  IF v_postgres_public_default IS DISTINCT FROM '{postgres=X/postgres}' THEN
    RAISE EXCEPTION 'postgres public-schema default function ACL differs from production: %', v_postgres_public_default;
  END IF;
END;
$$;
