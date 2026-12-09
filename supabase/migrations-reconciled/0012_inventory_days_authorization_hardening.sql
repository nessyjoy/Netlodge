-- ============================================================================
-- Netlodge Migration 0011
-- Per-day inventory + hold/release/confirm/block functions (row-locked)
-- ============================================================================
-- Purpose:
--   The capacity model. inventory_days holds per-(room_type, date) counters:
--     total    — sellable capacity (active unit count)
--     held     — held by booking holds (not yet confirmed)
--     booked   — confirmed bookings
--     blocked  — maintenance + manual blocks
--     available = total - held - booked - blocked  (generated, stored)
--
--   A CHECK constraint enforces available >= 0 — inventory can NEVER go
--   negative. The hold/confirm/block functions use SELECT ... FOR UPDATE on
--   the inventory_days rows within a SECURITY DEFINER transaction, so
--   concurrent reservation attempts serialize correctly: the second waits on
--   the row lock, then sees the updated counters and fails if insufficient.
--
--   Available = Total - Held - Booked - Blocked. Never negative.
--
-- Dependencies:
--   * 0010_room_types_units_maintenance.sql (room_types, units,
--     maintenance_blocks, current_user_room_type_property_id)
--
-- Rollback guidance:
--   DROP FUNCTION IF EXISTS public.remove_maintenance_block(uuid);
--   DROP FUNCTION IF EXISTS public.create_maintenance_block(uuid, date, date, text);
--   DROP FUNCTION IF EXISTS public.unblock_inventory(uuid, date, date, int);
--   DROP FUNCTION IF EXISTS public.block_inventory(uuid, date, date, int);
--   DROP FUNCTION IF EXISTS public.release_booking(uuid, date, date, int);
--   DROP FUNCTION IF EXISTS public.confirm_hold(uuid, date, date, int);
--   DROP FUNCTION IF EXISTS public.release_hold(uuid, date, date, int);
--   DROP FUNCTION IF EXISTS public.hold_inventory(uuid, date, date, int);
--   DROP FUNCTION IF EXISTS public.sync_room_type_total(uuid);
--   DROP FUNCTION IF EXISTS public.active_unit_count(uuid);
--   DROP TRIGGER IF EXISTS units_sync_total ON public.units;
--   DROP FUNCTION IF EXISTS public.sync_total_on_unit_change();
--   DROP TABLE IF EXISTS public.inventory_days;
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. inventory_days table
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.inventory_days (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  room_type_id uuid NOT NULL REFERENCES public.room_types(id) ON DELETE CASCADE,
  date         date NOT NULL,
  total        int NOT NULL DEFAULT 0 CHECK (total >= 0),
  held         int NOT NULL DEFAULT 0 CHECK (held >= 0),
  booked       int NOT NULL DEFAULT 0 CHECK (booked >= 0),
  blocked      int NOT NULL DEFAULT 0 CHECK (blocked >= 0),
  available    int GENERATED ALWAYS AS (total - held - booked - blocked) STORED,
  created_at   timestamptz NOT NULL DEFAULT now(),
  updated_at   timestamptz NOT NULL DEFAULT now(),
  -- The core invariant: availability can NEVER be negative.
  CONSTRAINT inventory_days_nonnegative_available
    CHECK (total - held - booked - blocked >= 0)
);

CREATE UNIQUE INDEX IF NOT EXISTS inventory_days_room_type_date_key
  ON public.inventory_days (room_type_id, date);
CREATE INDEX IF NOT EXISTS inventory_days_date_idx
  ON public.inventory_days (date);

DROP TRIGGER IF EXISTS inventory_days_set_updated_at ON public.inventory_days;
CREATE TRIGGER inventory_days_set_updated_at
  BEFORE UPDATE ON public.inventory_days
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 2. active_unit_count(room_type_id) — sellable capacity
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.active_unit_count(p_room_type_id uuid)
RETURNS int
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
  SELECT count(*)::int FROM public.units
  WHERE room_type_id = p_room_type_id AND is_active
$$;
REVOKE EXECUTE ON FUNCTION public.active_unit_count(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.active_unit_count(uuid) TO authenticated;

-- ----------------------------------------------------------------------------
-- 3. sync_room_type_total(room_type_id) — recompute total from active units
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.sync_room_type_total(p_room_type_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_active int;
BEGIN
  v_active := public.active_unit_count(p_room_type_id);
  UPDATE public.inventory_days
    SET total = v_active
    WHERE room_type_id = p_room_type_id
      -- Never set total below what's already committed (held+booked+blocked),
      -- or the non-negative-available CHECK would fire. This guards against a
      -- capacity reduction that would oversell.
      AND v_active >= (held + booked + blocked);
END;
$$;
REVOKE EXECUTE ON FUNCTION public.sync_room_type_total(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.sync_room_type_total(uuid) TO service_role;

-- Trigger on units: when a unit is added/activated/deactivated/deleted, sync
-- the room_type's total. (For NEW.room_type_id and OLD.room_type_id as needed.)
CREATE OR REPLACE FUNCTION public.sync_total_on_unit_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    PERFORM public.sync_room_type_total(NEW.room_type_id);
  ELSIF TG_OP = 'UPDATE' THEN
    IF NEW.room_type_id IS DISTINCT FROM OLD.room_type_id
       OR NEW.is_active IS DISTINCT FROM OLD.is_active THEN
      PERFORM public.sync_room_type_total(NEW.room_type_id);
      IF NEW.room_type_id IS DISTINCT FROM OLD.room_type_id THEN
        PERFORM public.sync_room_type_total(OLD.room_type_id);
      END IF;
    END IF;
  ELSIF TG_OP = 'DELETE' THEN
    PERFORM public.sync_room_type_total(OLD.room_type_id);
  END IF;
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS units_sync_total ON public.units;
CREATE TRIGGER units_sync_total
  AFTER INSERT OR UPDATE OR DELETE ON public.units
  FOR EACH ROW
  EXECUTE FUNCTION public.sync_total_on_unit_change();

-- ----------------------------------------------------------------------------
-- 4. hold_inventory(room_type_id, start, end, count) — row-locked, no-negative
-- ----------------------------------------------------------------------------
-- Auto-creates missing inventory_days rows (total = active unit count), then
-- FOR EACH date: SELECT FOR UPDATE (locks the row), check available >= count,
-- increment held. If ANY date is insufficient, the exception aborts the whole
-- transaction (no partial hold). Dates are processed in ascending order to
-- avoid deadlocks between concurrent holds.
CREATE OR REPLACE FUNCTION public.hold_inventory(
  p_room_type_id uuid,
  p_start_date date,
  p_end_date date,
  p_count int
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE
  v_date date := p_start_date;
  v_active int;
  v_total int; v_held int; v_booked int; v_blocked int;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'unauthenticated';
  END IF;
  IF p_count IS NULL OR p_count <= 0 THEN
    RAISE EXCEPTION 'count must be positive';
  END IF;
  IF p_end_date < p_start_date THEN
    RAISE EXCEPTION 'invalid date range';
  END IF;
  v_active := public.active_unit_count(p_room_type_id);

  WHILE v_date <= p_end_date LOOP
    -- Ensure the row exists (total = active unit count).
    INSERT INTO public.inventory_days (room_type_id, date, total)
    VALUES (p_room_type_id, v_date, v_active)
    ON CONFLICT (room_type_id, date) DO NOTHING;

    -- Lock the row for the duration of this transaction.
    SELECT total, held, booked, blocked
      INTO v_total, v_held, v_booked, v_blocked
      FROM public.inventory_days
      WHERE room_type_id = p_room_type_id AND date = v_date
      FOR UPDATE;

    IF (v_total - v_held - v_booked - v_blocked) < p_count THEN
      RAISE EXCEPTION 'insufficient availability for room_type % on % (available %, requested %)',
        p_room_type_id, v_date, (v_total - v_held - v_booked - v_blocked), p_count;
    END IF;

    UPDATE public.inventory_days
      SET held = held + p_count
      WHERE room_type_id = p_room_type_id AND date = v_date;

    v_date := v_date + 1;
  END LOOP;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.hold_inventory(uuid, date, date, int) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.hold_inventory(uuid, date, date, int) TO service_role;

-- ----------------------------------------------------------------------------
-- 5. release_hold — decrement held (hold expired or cancelled)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.release_hold(
  p_room_type_id uuid, p_start_date date, p_end_date date, p_count int
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_date date := p_start_date;
BEGIN
  IF p_count IS NULL OR p_count <= 0 THEN RAISE EXCEPTION 'count must be positive'; END IF;
  WHILE v_date <= p_end_date LOOP
    UPDATE public.inventory_days
      SET held = GREATEST(held - p_count, 0)
      WHERE room_type_id = p_room_type_id AND date = v_date;
    v_date := v_date + 1;
  END LOOP;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.release_hold(uuid, date, date, int) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.release_hold(uuid, date, date, int) TO service_role;

-- ----------------------------------------------------------------------------
-- 6. confirm_hold — held -> booked (payment confirmed)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.confirm_hold(
  p_room_type_id uuid, p_start_date date, p_end_date date, p_count int
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE
  v_date date := p_start_date;
  v_held int; v_booked int; v_total int; v_blocked int;
BEGIN
  IF p_count IS NULL OR p_count <= 0 THEN RAISE EXCEPTION 'count must be positive'; END IF;
  WHILE v_date <= p_end_date LOOP
    SELECT total, held, booked, blocked
      INTO v_total, v_held, v_booked, v_blocked
      FROM public.inventory_days
      WHERE room_type_id = p_room_type_id AND date = v_date
      FOR UPDATE;
    IF v_held IS NULL THEN
      RAISE EXCEPTION 'no inventory row for room_type % on %', p_room_type_id, v_date;
    END IF;
    IF v_held < p_count THEN
      RAISE EXCEPTION 'held count (%) < requested (%) on %', v_held, p_count, v_date;
    END IF;
    UPDATE public.inventory_days
      SET held = held - p_count,
          booked = booked + p_count
      WHERE room_type_id = p_room_type_id AND date = v_date;
    v_date := v_date + 1;
  END LOOP;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.confirm_hold(uuid, date, date, int) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.confirm_hold(uuid, date, date, int) TO service_role;

-- ----------------------------------------------------------------------------
-- 7. release_booking — decrement booked (cancellation)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.release_booking(
  p_room_type_id uuid, p_start_date date, p_end_date date, p_count int
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_date date := p_start_date;
BEGIN
  IF p_count IS NULL OR p_count <= 0 THEN RAISE EXCEPTION 'count must be positive'; END IF;
  WHILE v_date <= p_end_date LOOP
    UPDATE public.inventory_days
      SET booked = GREATEST(booked - p_count, 0)
      WHERE room_type_id = p_room_type_id AND date = v_date;
    v_date := v_date + 1;
  END LOOP;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.release_booking(uuid, date, date, int) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.release_booking(uuid, date, date, int) TO service_role;

-- ----------------------------------------------------------------------------
-- 8. block_inventory / unblock_inventory — manual blocks
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.block_inventory(
  p_room_type_id uuid, p_start_date date, p_end_date date, p_count int
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE
  v_date date := p_start_date;
  v_active int;
  v_total int; v_held int; v_booked int; v_blocked int;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  IF p_count IS NULL OR p_count <= 0 THEN RAISE EXCEPTION 'count must be positive'; END IF;
  v_active := public.active_unit_count(p_room_type_id);
  WHILE v_date <= p_end_date LOOP
    INSERT INTO public.inventory_days (room_type_id, date, total)
    VALUES (p_room_type_id, v_date, v_active)
    ON CONFLICT (room_type_id, date) DO NOTHING;
    SELECT total, held, booked, blocked
      INTO v_total, v_held, v_booked, v_blocked
      FROM public.inventory_days
      WHERE room_type_id = p_room_type_id AND date = v_date
      FOR UPDATE;
    IF (v_total - v_held - v_booked - v_blocked) < p_count THEN
      RAISE EXCEPTION 'insufficient availability to block on %', v_date;
    END IF;
    UPDATE public.inventory_days
      SET blocked = blocked + p_count
      WHERE room_type_id = p_room_type_id AND date = v_date;
    v_date := v_date + 1;
  END LOOP;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.block_inventory(uuid, date, date, int) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.block_inventory(uuid, date, date, int) TO service_role;

CREATE OR REPLACE FUNCTION public.unblock_inventory(
  p_room_type_id uuid, p_start_date date, p_end_date date, p_count int
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE v_date date := p_start_date;
BEGIN
  IF p_count IS NULL OR p_count <= 0 THEN RAISE EXCEPTION 'count must be positive'; END IF;
  WHILE v_date <= p_end_date LOOP
    UPDATE public.inventory_days
      SET blocked = GREATEST(blocked - p_count, 0)
      WHERE room_type_id = p_room_type_id AND date = v_date;
    v_date := v_date + 1;
  END LOOP;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.unblock_inventory(uuid, date, date, int) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.unblock_inventory(uuid, date, date, int) TO service_role;

-- ----------------------------------------------------------------------------
-- 9. create_maintenance_block — block a unit + sync inventory
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.create_maintenance_block(
  p_unit_id uuid,
  p_start_date date,
  p_end_date date,
  p_reason text
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE
  v_block_id uuid;
  v_room_type_id uuid;
  v_property_id uuid;
  v_org_id uuid;
  v_date date := p_start_date;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  IF p_start_date IS NULL OR p_end_date IS NULL OR p_end_date < p_start_date THEN RAISE EXCEPTION 'invalid maintenance date range'; END IF;
  SELECT room_type_id, property_id INTO v_room_type_id, v_property_id
    FROM public.units WHERE id = p_unit_id;
  IF v_room_type_id IS NULL THEN RAISE EXCEPTION 'unit not found'; END IF;
  v_org_id := public.current_user_property_org_id(v_property_id);
  IF NOT public.has_property_permission(v_property_id, 'manage_maintenance')
     AND NOT public.has_property_permission(v_property_id, 'manage_property_settings') THEN
    RAISE EXCEPTION 'forbidden: manage_maintenance or manage_property_settings required';
  END IF;

  INSERT INTO public.maintenance_blocks (unit_id, property_id, room_type_id, start_date, end_date, reason, created_by)
  VALUES (p_unit_id, v_property_id, v_room_type_id, p_start_date, p_end_date, p_reason, auth.uid())
  RETURNING id INTO v_block_id;

  -- Increment blocked inventory for the date range.
  PERFORM public.block_inventory(v_room_type_id, p_start_date, p_end_date, 1);

  RETURN v_block_id;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.create_maintenance_block(uuid, date, date, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.create_maintenance_block(uuid, date, date, text) TO authenticated;

-- ----------------------------------------------------------------------------
-- 10. remove_maintenance_block — unblock + delete
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.remove_maintenance_block(p_block_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE
  v_row record;
  v_org_id uuid;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'unauthenticated'; END IF;
  SELECT unit_id, property_id, room_type_id, start_date, end_date
    INTO v_row FROM public.maintenance_blocks WHERE id = p_block_id FOR UPDATE;
  IF v_row.unit_id IS NULL THEN RAISE EXCEPTION 'block not found'; END IF;
  v_org_id := public.current_user_property_org_id(v_row.property_id);
  IF NOT public.has_property_permission(v_property_id, 'manage_maintenance')
     AND NOT public.has_property_permission(v_property_id, 'manage_property_settings') THEN
    RAISE EXCEPTION 'forbidden: manage_maintenance or manage_property_settings required';
  END IF;
  PERFORM public.unblock_inventory(v_row.room_type_id, v_row.start_date, v_row.end_date, 1);
  DELETE FROM public.maintenance_blocks WHERE id = p_block_id;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.remove_maintenance_block(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.remove_maintenance_block(uuid) TO authenticated;

-- ----------------------------------------------------------------------------
-- 11. RLS — inventory_days
-- ----------------------------------------------------------------------------
ALTER TABLE public.inventory_days ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.inventory_days FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS inventory_days_select_visible ON public.inventory_days;
CREATE POLICY inventory_days_select_visible
  ON public.inventory_days
  FOR SELECT
  USING (
    public.current_user_is_org_member(
      public.current_user_property_org_id(
        public.current_user_room_type_property_id(room_type_id)
      )
    )
    OR public.current_user_is_property_member(
      public.current_user_room_type_property_id(room_type_id)
    )
  );

DROP POLICY IF EXISTS inventory_days_update_manager ON public.inventory_days;
CREATE POLICY inventory_days_update_manager
  ON public.inventory_days
  FOR UPDATE
  USING (public.has_org_permission(
    public.current_user_property_org_id(
      public.current_user_room_type_property_id(room_type_id)
    ), 'manage_property_settings'))
  WITH CHECK (public.has_org_permission(
    public.current_user_property_org_id(
      public.current_user_room_type_property_id(room_type_id)
    ), 'manage_property_settings'));

-- No INSERT/DELETE policies via RLS: rows are created by the hold/block
-- functions (SECURITY DEFINER) and managed lifecycle.

GRANT SELECT ON public.inventory_days TO authenticated;

-- ----------------------------------------------------------------------------
-- 12. Sanity check
-- ----------------------------------------------------------------------------
SELECT '0011 inventory_days + hold/release/confirm/block functions installed' AS migration;
