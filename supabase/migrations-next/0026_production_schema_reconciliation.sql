-- ============================================================================
-- Netlodge migration candidate 0026
-- Reconcile room inventory constraints and indexes with the observed production
-- schema. This is a forward-only migration candidate; it is not applied to prod.
--
-- Baseline: clean replay of the 25 archived migration snapshots.
-- Production comparison: 2026-12-09, read-only catalog inspection.
-- Preconditions: production data checks for all new CHECK/FK/UNIQUE rules
-- returned zero violations.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. room_types: convert the existing unique index into a real unique constraint
-- ----------------------------------------------------------------------------
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.room_types'::regclass
      AND conname = 'room_types_id_property_key'
  ) THEN
    ALTER TABLE public.room_types
      ADD CONSTRAINT room_types_id_property_key
      UNIQUE USING INDEX room_types_id_property_key;
  END IF;
END;
$$;

-- Match the stricter production validation rules.
ALTER TABLE public.room_types
  DROP CONSTRAINT IF EXISTS room_types_name_check,
  DROP CONSTRAINT IF EXISTS room_types_default_price_amount_check,
  DROP CONSTRAINT IF EXISTS room_types_max_adults_check,
  DROP CONSTRAINT IF EXISTS room_types_max_children_check;

ALTER TABLE public.room_types
  ADD CONSTRAINT room_types_name_length_check
    CHECK (char_length(trim(name)) >= 2 AND char_length(trim(name)) <= 120),
  ADD CONSTRAINT room_types_price_check
    CHECK (default_price_amount IS NULL OR default_price_amount >= 0),
  ADD CONSTRAINT room_types_max_adults_check
    CHECK (max_adults > 0 AND max_adults <= max_occupancy),
  ADD CONSTRAINT room_types_max_children_check
    CHECK (max_children >= 0 AND max_children <= max_occupancy);

ALTER TABLE public.room_types
  ADD CONSTRAINT room_types_slug_check
    CHECK (slug = trim(slug) AND char_length(slug) >= 1 AND char_length(slug) <= 150),
  ADD CONSTRAINT room_types_sort_order_check
    CHECK (sort_order >= 0);

CREATE INDEX IF NOT EXISTS room_types_property_sort_idx
  ON public.room_types (property_id, sort_order);

-- ----------------------------------------------------------------------------
-- 2. units: enforce normalized room numbers and composite relationship keys
-- ----------------------------------------------------------------------------
ALTER TABLE public.units
  DROP CONSTRAINT IF EXISTS units_property_id_fkey,
  DROP CONSTRAINT IF EXISTS units_room_type_same_property_fk;

ALTER TABLE public.units
  ADD CONSTRAINT units_room_type_property_fk
    FOREIGN KEY (room_type_id, property_id)
    REFERENCES public.room_types (id, property_id) ON DELETE CASCADE,
  ADD CONSTRAINT units_number_check
    CHECK (char_length(trim(unit_number)) >= 1 AND char_length(trim(unit_number)) <= 80);

ALTER TABLE public.units
  ADD CONSTRAINT units_id_property_room_type_key
  UNIQUE (id, property_id, room_type_id);

CREATE INDEX IF NOT EXISTS units_property_idx
  ON public.units (property_id);

-- ----------------------------------------------------------------------------
-- 3. maintenance_blocks: replace weaker independent FKs with one composite FK
-- ----------------------------------------------------------------------------
ALTER TABLE public.maintenance_blocks
  DROP CONSTRAINT IF EXISTS maintenance_blocks_check,
  DROP CONSTRAINT IF EXISTS maintenance_blocks_property_id_fkey,
  DROP CONSTRAINT IF EXISTS maintenance_blocks_room_type_same_property_fk,
  DROP CONSTRAINT IF EXISTS maintenance_blocks_unit_room_type_fk,
  DROP CONSTRAINT IF EXISTS maintenance_blocks_unit_same_property_fk;

ALTER TABLE public.maintenance_blocks
  ADD CONSTRAINT maintenance_blocks_valid_dates
    CHECK (end_date >= start_date),
  ADD CONSTRAINT maintenance_blocks_reason_length
    CHECK (reason IS NULL OR char_length(reason) <= 2000),
  ADD CONSTRAINT maintenance_blocks_unit_property_type_fk
    FOREIGN KEY (unit_id, property_id, room_type_id)
    REFERENCES public.units (id, property_id, room_type_id) ON DELETE CASCADE;

CREATE INDEX IF NOT EXISTS maintenance_blocks_dates_idx
  ON public.maintenance_blocks (start_date, end_date);

CREATE INDEX IF NOT EXISTS maintenance_blocks_room_type_idx
  ON public.maintenance_blocks (room_type_id);

-- ----------------------------------------------------------------------------
-- 4. Post-migration assertions: fail the replay if the expected constraints
--    were not created. This does not inspect or modify application row data.
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_missing text[];
BEGIN
  SELECT array_agg(expected.name ORDER BY expected.name)
  INTO v_missing
  FROM (VALUES
    ('room_types_id_property_key'),
    ('room_types_name_length_check'),
    ('room_types_price_check'),
    ('room_types_max_adults_check'),
    ('room_types_max_children_check'),
    ('room_types_slug_check'),
    ('room_types_sort_order_check'),
    ('units_room_type_property_fk'),
    ('units_number_check'),
    ('units_id_property_room_type_key'),
    ('maintenance_blocks_valid_dates'),
    ('maintenance_blocks_reason_length'),
    ('maintenance_blocks_unit_property_type_fk')
  ) AS expected(name)
  WHERE NOT EXISTS (
    SELECT 1
    FROM pg_constraint c
    WHERE c.conname = expected.name
      AND c.connamespace = 'public'::regnamespace
  );

  IF v_missing IS NOT NULL THEN
    RAISE EXCEPTION 'Schema reconciliation incomplete; missing constraints: %', v_missing;
  END IF;
END;
$$;
