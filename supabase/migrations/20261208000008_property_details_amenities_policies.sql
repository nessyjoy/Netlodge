-- ============================================================================
-- Netlodge Migration 0008
-- Property details, amenities, policies, contacts, status guard
-- ============================================================================
-- Purpose:
--   Extend the properties stub (0005) with full listing details, an amenity
--   catalog, per-property amenities, structured policies, and contacts. Adds a
--   publication-status guard so status transitions go only through trusted
--   functions (submit_property_for_review, archive_property) — direct client
--   UPDATE of status is blocked.
--
-- Property lifecycle (status):
--   draft -> pending_review -> published -> suspended / archived
--   Only 'published' properties may appear in public marketplace search
--   (Phase 6). Transitions:
--     draft -> pending_review : org owner/admin/property_manager (submit fn)
--     pending_review -> published : platform admin (Phase 14 review)
--     published -> suspended : platform admin
--     suspended -> published : platform admin (reinstate)
--     * -> archived : org owner/admin (archive fn)
--     archived -> draft : org owner/admin (revive fn)
--
-- Dependencies:
--   * 0005_properties_property_memberships.sql (properties stub, status enum)
--   * 0007_guard_bypass_mechanism.sql (netlodge.bypass_guard pattern)
--
-- Rollback guidance:
--   DROP FUNCTION IF EXISTS public.revive_property(uuid);
--   DROP FUNCTION IF EXISTS public.archive_property(uuid);
--   DROP FUNCTION IF EXISTS public.submit_property_for_review(uuid);
--   DROP FUNCTION IF EXISTS public.guard_property_status();
--   DROP TRIGGER IF EXISTS properties_guard_status ON public.properties;
--   DROP TABLE IF EXISTS public.property_contacts;
--   DROP TABLE IF EXISTS public.property_policies;
--   DROP TABLE IF EXISTS public.property_amenities;
--   DROP TABLE IF EXISTS public.amenities;
--   (Added columns on properties are left in place; dropping columns from a
--    live table is destructive and not recommended.)
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Extend properties with full listing details
-- ----------------------------------------------------------------------------
ALTER TABLE public.properties
  ADD COLUMN IF NOT EXISTS description text,
  ADD COLUMN IF NOT EXISTS address_line1 text,
  ADD COLUMN IF NOT EXISTS address_line2 text,
  ADD COLUMN IF NOT EXISTS city text,
  ADD COLUMN IF NOT EXISTS state_region text,
  ADD COLUMN IF NOT EXISTS country text NOT NULL DEFAULT 'Nigeria',
  ADD COLUMN IF NOT EXISTS latitude numeric(9,6),
  ADD COLUMN IF NOT EXISTS longitude numeric(9,6),
  ADD COLUMN IF NOT EXISTS check_in_time time,
  ADD COLUMN IF NOT EXISTS check_out_time time,
  ADD COLUMN IF NOT EXISTS house_rules text,
  ADD COLUMN IF NOT EXISTS star_rating smallint
    CHECK (star_rating IS NULL OR star_rating BETWEEN 1 AND 5);

ALTER TABLE public.properties
  ADD CONSTRAINT properties_lat_range CHECK (latitude IS NULL OR latitude BETWEEN -90 AND 90),
  ADD CONSTRAINT properties_lng_range CHECK (longitude IS NULL OR longitude BETWEEN -180 AND 180);

ALTER TABLE public.properties DROP CONSTRAINT IF EXISTS properties_status_check;
ALTER TABLE public.properties
  ADD CONSTRAINT properties_status_check
  CHECK (status IN ('draft','pending_review','published','suspended','archived'));

CREATE INDEX IF NOT EXISTS properties_status_published_idx
  ON public.properties (status) WHERE status = 'published';
CREATE INDEX IF NOT EXISTS properties_city_country_idx
  ON public.properties (city, country) WHERE status = 'published';

-- ----------------------------------------------------------------------------
-- 2. guard_property_status() — block direct client status changes
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.guard_property_status()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public
AS $$
DECLARE
  v_bypass boolean := COALESCE(current_setting('netlodge.bypass_guard', true)::boolean, false);
BEGIN
  IF NEW.organization_id IS DISTINCT FROM OLD.organization_id THEN
    RAISE EXCEPTION 'properties.organization_id cannot be changed';
  END IF;
  IF NEW.slug IS DISTINCT FROM OLD.slug THEN
    RAISE EXCEPTION 'properties.slug cannot be changed after creation';
  END IF;
  IF NOT v_bypass AND NEW.status IS DISTINCT FROM OLD.status THEN
    RAISE EXCEPTION 'properties.status cannot be changed via direct UPDATE; use submit_property_for_review / archive_property / revive_property';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS properties_guard_status ON public.properties;
CREATE TRIGGER properties_guard_status
  BEFORE UPDATE ON public.properties
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_property_status();

-- ----------------------------------------------------------------------------
-- 3. Amenities catalog (reference data)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.amenities (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name       text NOT NULL UNIQUE,
  slug       text NOT NULL UNIQUE,
  category   text NOT NULL DEFAULT 'general'
             CHECK (category IN ('general','room','service','facility','safety')),
  icon       text,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS amenities_category_idx ON public.amenities (category);

INSERT INTO public.amenities (name, slug, category) VALUES
  ('Free Wi-Fi', 'free-wifi', 'facility'),
  ('Free parking', 'free-parking', 'facility'),
  ('Swimming pool', 'swimming-pool', 'facility'),
  ('Restaurant', 'restaurant', 'facility'),
  ('Bar', 'bar', 'facility'),
  ('Gym', 'gym', 'facility'),
  ('Air conditioning', 'air-conditioning', 'room'),
  ('Room service', 'room-service', 'service'),
  ('24-hour front desk', '24-hour-front-desk', 'service'),
  ('Laundry service', 'laundry-service', 'service'),
  ('Airport shuttle', 'airport-shuttle', 'service'),
  ('Breakfast included', 'breakfast-included', 'service'),
  ('Elevator', 'elevator', 'facility'),
  ('Wheelchair accessible', 'wheelchair-accessible', 'safety'),
  ('CCTV security', 'cctv-security', 'safety'),
  ('Power backup', 'power-backup', 'safety')
ON CONFLICT (slug) DO NOTHING;

-- ----------------------------------------------------------------------------
-- 4. property_amenities
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.property_amenities (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  property_id uuid NOT NULL REFERENCES public.properties(id) ON DELETE CASCADE,
  amenity_id  uuid NOT NULL REFERENCES public.amenities(id) ON DELETE CASCADE,
  created_at  timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS property_amenities_prop_amenity_key
  ON public.property_amenities (property_id, amenity_id);
CREATE INDEX IF NOT EXISTS property_amenities_amenity_idx
  ON public.property_amenities (amenity_id);

-- ----------------------------------------------------------------------------
-- 5. property_policies
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.property_policies (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  property_id uuid NOT NULL REFERENCES public.properties(id) ON DELETE CASCADE,
  policy_type text NOT NULL CHECK (policy_type IN ('cancellation','damage','payment','checkin','checkout','house_rules','other')),
  title       text NOT NULL,
  body        text NOT NULL,
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS property_policies_prop_type_key
  ON public.property_policies (property_id, policy_type);
CREATE INDEX IF NOT EXISTS property_policies_property_idx
  ON public.property_policies (property_id);

DROP TRIGGER IF EXISTS property_policies_set_updated_at ON public.property_policies;
CREATE TRIGGER property_policies_set_updated_at
  BEFORE UPDATE ON public.property_policies
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 6. property_contacts
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.property_contacts (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  property_id uuid NOT NULL REFERENCES public.properties(id) ON DELETE CASCADE,
  name        text NOT NULL,
  role        text NOT NULL DEFAULT 'manager'
              CHECK (role IN ('manager','front_desk','reservations','emergency','other')),
  phone       text,
  email       citext,
  is_primary  boolean NOT NULL DEFAULT false,
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS property_contacts_property_idx
  ON public.property_contacts (property_id);
CREATE UNIQUE INDEX IF NOT EXISTS property_contacts_primary_key
  ON public.property_contacts (property_id) WHERE is_primary;

DROP TRIGGER IF EXISTS property_contacts_set_updated_at ON public.property_contacts;
CREATE TRIGGER property_contacts_set_updated_at
  BEFORE UPDATE ON public.property_contacts
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 7. Status-transition functions (trusted, use the bypass flag)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.submit_property_for_review(p_property_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_org_id uuid;
  v_status text;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'unauthenticated';
  END IF;
  SELECT organization_id, status INTO v_org_id, v_status
    FROM public.properties WHERE id = p_property_id;
  IF v_org_id IS NULL THEN
    RAISE EXCEPTION 'property not found';
  END IF;
  IF NOT public.has_org_permission(v_org_id, 'manage_property_settings') THEN
    RAISE EXCEPTION 'forbidden: manage_property_settings permission required';
  END IF;
  IF v_status <> 'draft' AND v_status <> 'pending_review' THEN
    RAISE EXCEPTION 'only draft (or already pending) properties can be submitted for review';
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
SET search_path = public
AS $$
DECLARE v_org_id uuid; v_status text;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'unauthenticated';
  END IF;
  SELECT organization_id, status INTO v_org_id, v_status
    FROM public.properties WHERE id = p_property_id;
  IF v_org_id IS NULL THEN
    RAISE EXCEPTION 'property not found';
  END IF;
  IF NOT public.has_org_permission(v_org_id, 'manage_property_settings') THEN
    RAISE EXCEPTION 'forbidden: manage_property_settings permission required';
  END IF;
  IF v_status = 'archived' THEN
    RAISE EXCEPTION 'property is already archived';
  END IF;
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
SET search_path = public
AS $$
DECLARE v_org_id uuid; v_status text;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'unauthenticated';
  END IF;
  SELECT organization_id, status INTO v_org_id, v_status
    FROM public.properties WHERE id = p_property_id;
  IF v_org_id IS NULL THEN
    RAISE EXCEPTION 'property not found';
  END IF;
  IF NOT public.has_org_permission(v_org_id, 'manage_property_settings') THEN
    RAISE EXCEPTION 'forbidden: manage_property_settings permission required';
  END IF;
  IF v_status <> 'archived' THEN
    RAISE EXCEPTION 'only archived properties can be revived';
  END IF;
  PERFORM set_config('netlodge.bypass_guard', 'true', true);
  UPDATE public.properties SET status = 'draft' WHERE id = p_property_id;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.revive_property(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.revive_property(uuid) TO authenticated;

-- ----------------------------------------------------------------------------
-- 8. RLS — amenities catalog (read-only to authenticated)
-- ----------------------------------------------------------------------------
ALTER TABLE public.amenities ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.amenities FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS amenities_select_all ON public.amenities;
CREATE POLICY amenities_select_all
  ON public.amenities
  FOR SELECT
  USING (true);

GRANT SELECT ON public.amenities TO authenticated;

-- ----------------------------------------------------------------------------
-- 9. RLS — property_amenities, property_policies, property_contacts
-- ----------------------------------------------------------------------------
ALTER TABLE public.property_amenities ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.property_amenities FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS property_amenities_select_visible ON public.property_amenities;
CREATE POLICY property_amenities_select_visible
  ON public.property_amenities
  FOR SELECT
  USING (
    public.current_user_is_org_member(public.current_user_property_org_id(property_id))
    OR public.current_user_is_property_member(property_id)
  );

DROP POLICY IF EXISTS property_amenities_manage ON public.property_amenities;
CREATE POLICY property_amenities_manage
  ON public.property_amenities
  FOR ALL
  USING (public.has_org_permission(public.current_user_property_org_id(property_id), 'manage_property_settings'))
  WITH CHECK (public.has_org_permission(public.current_user_property_org_id(property_id), 'manage_property_settings'));

GRANT SELECT, INSERT, UPDATE, DELETE ON public.property_amenities TO authenticated;

ALTER TABLE public.property_policies ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.property_policies FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS property_policies_select_visible ON public.property_policies;
CREATE POLICY property_policies_select_visible
  ON public.property_policies
  FOR SELECT
  USING (
    public.current_user_is_org_member(public.current_user_property_org_id(property_id))
    OR public.current_user_is_property_member(property_id)
  );

DROP POLICY IF EXISTS property_policies_manage ON public.property_policies;
CREATE POLICY property_policies_manage
  ON public.property_policies
  FOR ALL
  USING (public.has_org_permission(public.current_user_property_org_id(property_id), 'manage_property_settings'))
  WITH CHECK (public.has_org_permission(public.current_user_property_org_id(property_id), 'manage_property_settings'));

GRANT SELECT, INSERT, UPDATE, DELETE ON public.property_policies TO authenticated;

ALTER TABLE public.property_contacts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.property_contacts FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS property_contacts_select_visible ON public.property_contacts;
CREATE POLICY property_contacts_select_visible
  ON public.property_contacts
  FOR SELECT
  USING (
    public.current_user_is_org_member(public.current_user_property_org_id(property_id))
    OR public.current_user_is_property_member(property_id)
  );

DROP POLICY IF EXISTS property_contacts_manage ON public.property_contacts;
CREATE POLICY property_contacts_manage
  ON public.property_contacts
  FOR ALL
  USING (public.has_org_permission(public.current_user_property_org_id(property_id), 'manage_property_settings'))
  WITH CHECK (public.has_org_permission(public.current_user_property_org_id(property_id), 'manage_property_settings'));

GRANT SELECT, INSERT, UPDATE, DELETE ON public.property_contacts TO authenticated;

-- ----------------------------------------------------------------------------
-- 10. Sanity check
-- ----------------------------------------------------------------------------
SELECT '0008 property details + amenities + policies + contacts + status guard installed' AS migration;
