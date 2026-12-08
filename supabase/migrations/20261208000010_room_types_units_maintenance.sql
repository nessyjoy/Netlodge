-- ============================================================================
-- Netlodge Migration 0010
-- Room types (categories) + physical units + maintenance blocks
-- ============================================================================
-- Purpose:
--   The accommodation model. A room_type is a CATEGORY (e.g. "Standard Room",
--   "Deluxe Room", "Suite"); a unit is a PHYSICAL room (e.g. Room 101). A hotel
--   has many units per category; a whole-apartment rental has one category
--   with one exclusive unit (is_exclusive_unit = true).
--
--   room_types and units are distinct entities — never conflated. A hotel
--   booking reserves a room_type (category) and assigns a physical unit later
--   (at check-in). A whole-property booking reserves the exclusive unit for the
--   entire stay.
--
-- Dependencies:
--   * 0005_properties_property_memberships.sql (properties, has_org_permission,
--     current_user_is_org_member, current_user_is_property_member,
--     current_user_property_org_id)
--
-- Rollback guidance:
--   DROP FUNCTION IF EXISTS public.current_user_room_type_property_id(uuid);
--   DROP TABLE IF EXISTS public.maintenance_blocks;
--   DROP TABLE IF EXISTS public.units;
--   DROP TABLE IF EXISTS public.room_types;
--   DROP EXTENSION IF EXISTS btree_gist;
-- ============================================================================

-- btree_gist enables EXCLUDE constraints on (uuid, daterange) for no-overlap.
CREATE EXTENSION IF NOT EXISTS btree_gist;

-- ----------------------------------------------------------------------------
-- 2. room_types (categories)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.room_types (
  id                       uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  property_id              uuid NOT NULL REFERENCES public.properties(id) ON DELETE CASCADE,
  name                     text NOT NULL CHECK (char_length(name) BETWEEN 2 AND 120),
  slug                     text NOT NULL,
  description              text,
  max_occupancy            int NOT NULL CHECK (max_occupancy > 0),
  max_adults               int NOT NULL CHECK (max_adults > 0),
  max_children             int NOT NULL DEFAULT 0 CHECK (max_children >= 0),
  bed_configuration        text,
  -- Base price in integer minor units (rate plans arrive in Phase 5b/6; this
  -- is a fallback default). Money is ALWAYS integer minor units.
  default_price_amount     bigint CHECK (default_price_amount IS NULL OR default_price_amount >= 0),
  default_price_currency   public.currency_code NOT NULL DEFAULT 'NGN',
  -- True for whole-property / whole-apartment rentals: one exclusive unit.
  is_exclusive_unit        boolean NOT NULL DEFAULT false,
  sort_order               int NOT NULL DEFAULT 0,
  created_at               timestamptz NOT NULL DEFAULT now(),
  updated_at               timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS room_types_property_slug_key
  ON public.room_types (property_id, slug);
CREATE INDEX IF NOT EXISTS room_types_property_idx
  ON public.room_types (property_id);

DROP TRIGGER IF EXISTS room_types_set_updated_at ON public.room_types;
CREATE TRIGGER room_types_set_updated_at
  BEFORE UPDATE ON public.room_types
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- Helper: resolve a room_type to its property_id (for RLS)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.current_user_room_type_property_id(p_room_type_id uuid)
RETURNS uuid
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = pg_catalog, public, auth
AS $
  SELECT rt.property_id
  FROM public.room_types AS rt
  WHERE rt.id = p_room_type_id
$;
REVOKE EXECUTE ON FUNCTION public.current_user_room_type_property_id(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.current_user_room_type_property_id(uuid) TO authenticated;

CREATE UNIQUE INDEX IF NOT EXISTS room_types_id_property_key
  ON public.room_types (id, property_id);

-- ----------------------------------------------------------------------------
-- 3. units (physical rooms)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.units (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  room_type_id      uuid NOT NULL,
  property_id       uuid NOT NULL REFERENCES public.properties(id) ON DELETE CASCADE,
  unit_number       text NOT NULL,
  floor             text,
  building          text,
  is_active         boolean NOT NULL DEFAULT true,
  operational_notes text,
  created_at        timestamptz NOT NULL DEFAULT now(),
  updated_at        timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT units_room_type_same_property_fk
    FOREIGN KEY (room_type_id, property_id)
    REFERENCES public.room_types (id, property_id) ON DELETE CASCADE
);

CREATE UNIQUE INDEX IF NOT EXISTS units_id_property_key
  ON public.units (id, property_id);
CREATE UNIQUE INDEX IF NOT EXISTS units_id_room_type_key
  ON public.units (id, room_type_id);
CREATE UNIQUE INDEX IF NOT EXISTS units_property_number_key
  ON public.units (property_id, unit_number);
CREATE INDEX IF NOT EXISTS units_room_type_idx
  ON public.units (room_type_id);
CREATE INDEX IF NOT EXISTS units_active_idx
  ON public.units (room_type_id) WHERE is_active;

DROP TRIGGER IF EXISTS units_set_updated_at ON public.units;
CREATE TRIGGER units_set_updated_at
  BEFORE UPDATE ON public.units
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 4. maintenance_blocks
-- ----------------------------------------------------------------------------
-- Blocks a physical unit for maintenance for a date range. Removes the unit
-- from sellable inventory for those dates (synced to inventory_days.blocked by
-- migration 0011). The EXCLUDE constraint prevents overlapping maintenance
-- blocks on the same unit.
CREATE TABLE IF NOT EXISTS public.maintenance_blocks (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  unit_id      uuid NOT NULL,
  property_id  uuid NOT NULL REFERENCES public.properties(id) ON DELETE CASCADE,
  room_type_id uuid NOT NULL,
  start_date   date NOT NULL,
  end_date     date NOT NULL CHECK (end_date >= start_date),
  reason       text,
  created_by   uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  created_at   timestamptz NOT NULL DEFAULT now(),
  updated_at   timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT maintenance_blocks_unit_same_property_fk
    FOREIGN KEY (unit_id, property_id)
    REFERENCES public.units (id, property_id) ON DELETE CASCADE,
  CONSTRAINT maintenance_blocks_room_type_same_property_fk
    FOREIGN KEY (room_type_id, property_id)
    REFERENCES public.room_types (id, property_id) ON DELETE CASCADE,
  CONSTRAINT maintenance_blocks_unit_room_type_fk
    FOREIGN KEY (unit_id, room_type_id)
    REFERENCES public.units (id, room_type_id) ON DELETE CASCADE,
  -- No two overlapping maintenance blocks on the same unit.
  CONSTRAINT maintenance_blocks_no_overlap
    EXCLUDE USING gist (unit_id WITH =, daterange(start_date, end_date, '[]') WITH &&)
);

CREATE INDEX IF NOT EXISTS maintenance_blocks_unit_idx
  ON public.maintenance_blocks (unit_id);
CREATE INDEX IF NOT EXISTS maintenance_blocks_property_idx
  ON public.maintenance_blocks (property_id);

DROP TRIGGER IF EXISTS maintenance_blocks_set_updated_at ON public.maintenance_blocks;
CREATE TRIGGER maintenance_blocks_set_updated_at
  BEFORE UPDATE ON public.maintenance_blocks
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 5. RLS — room_types
-- ----------------------------------------------------------------------------
ALTER TABLE public.room_types ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.room_types FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS room_types_select_visible ON public.room_types;
CREATE POLICY room_types_select_visible
  ON public.room_types
  FOR SELECT
  USING (
    public.current_user_is_org_member(public.current_user_property_org_id(property_id))
    OR public.current_user_is_property_member(property_id)
  );

DROP POLICY IF EXISTS room_types_manage ON public.room_types;
CREATE POLICY room_types_manage
  ON public.room_types
  FOR ALL
  USING (public.has_property_permission(property_id, 'manage_property_settings'))
  WITH CHECK (public.has_org_permission(public.current_user_property_org_id(property_id), 'manage_property_settings'));

GRANT SELECT, INSERT, UPDATE, DELETE ON public.room_types TO authenticated;

-- ----------------------------------------------------------------------------
-- 6. RLS — units
-- ----------------------------------------------------------------------------
ALTER TABLE public.units ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.units FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS units_select_visible ON public.units;
CREATE POLICY units_select_visible
  ON public.units
  FOR SELECT
  USING (
    public.current_user_is_org_member(public.current_user_property_org_id(property_id))
    OR public.current_user_is_property_member(property_id)
  );

DROP POLICY IF EXISTS units_manage ON public.units;
CREATE POLICY units_manage
  ON public.units
  FOR ALL
  USING (public.has_org_permission(public.current_user_property_org_id(property_id), 'manage_property_settings'))
  WITH CHECK (public.has_org_permission(public.current_user_property_org_id(property_id), 'manage_property_settings'));

GRANT SELECT, INSERT, UPDATE, DELETE ON public.units TO authenticated;

-- ----------------------------------------------------------------------------
-- 7. RLS — maintenance_blocks
-- ----------------------------------------------------------------------------
ALTER TABLE public.maintenance_blocks ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.maintenance_blocks FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS maintenance_blocks_select_visible ON public.maintenance_blocks;
CREATE POLICY maintenance_blocks_select_visible
  ON public.maintenance_blocks
  FOR SELECT
  USING (
    public.current_user_is_org_member(public.current_user_property_org_id(property_id))
    OR public.current_user_is_property_member(property_id)
  );

-- Writes: manage_property_settings (org admin/manager) OR manage_maintenance
-- (property_manager, maintenance_staff) via org-wide role.
DROP POLICY IF EXISTS maintenance_blocks_manage ON public.maintenance_blocks;
CREATE POLICY maintenance_blocks_manage
  ON public.maintenance_blocks
  FOR ALL
  USING (
    public.has_org_permission(public.current_user_property_org_id(property_id), 'manage_property_settings')
    OR public.has_property_permission(property_id, 'manage_maintenance')
  )
  WITH CHECK (
    public.has_org_permission(public.current_user_property_org_id(property_id), 'manage_property_settings')
    OR public.has_org_permission(public.current_user_property_org_id(property_id), 'manage_maintenance')
  );

GRANT SELECT, INSERT, UPDATE, DELETE ON public.maintenance_blocks TO authenticated;

-- ----------------------------------------------------------------------------
-- 8. Sanity check
-- ----------------------------------------------------------------------------
SELECT '0010 room_types + units + maintenance_blocks installed' AS migration;
