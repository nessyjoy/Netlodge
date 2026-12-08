-- ============================================================================
-- Netlodge Migration 0014
-- Bookings, booking items/nights/guests, status events, idempotency, guard
-- ============================================================================
-- Purpose:
--   The booking engine. Bookings are immutable historical records — a later
--   price or rate-plan change must NOT alter an existing booking. Per-night
--   prices are snapshotted in booking_nights.
--
--   Status transitions are guarded: direct UPDATE of status is blocked; only
--   the transition functions (confirm/cancel/expire/check_in/check_out/no_show)
--   may change status, via the netlodge.bypass_guard flag.
--
--   Allowed transitions:
--     awaiting_payment -> confirmed | expired | cancelled
--     confirmed        -> cancelled | checked_in
--     checked_in       -> checked_out | no_show
--     expired/cancelled/no_show/checked_out -> terminal
--
-- Dependencies:
--   * 0013_pricing_availability_functions.sql (calculate_price)
--   * 0011_inventory_days_functions.sql (hold/release/confirm_inventory)
--   * 0007_guard_bypass_mechanism.sql (bypass flag pattern)
--
-- Rollback guidance:
--   DROP FUNCTION IF EXISTS public.guard_booking_status();
--   DROP TABLE IF EXISTS public.booking_idempotency_keys;
--   DROP TABLE IF EXISTS public.cancellation_requests;
--   DROP TABLE IF EXISTS public.booking_status_events;
--   DROP TABLE IF EXISTS public.booking_guests;
--   DROP TABLE IF EXISTS public.booking_nights;
--   DROP TABLE IF EXISTS public.booking_items;
--   DROP TABLE IF EXISTS public.bookings;
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. bookings
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.bookings (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  reference           text NOT NULL UNIQUE,
  property_id         uuid REFERENCES public.properties(id) ON DELETE SET NULL,
  organization_id     uuid REFERENCES public.organizations(id) ON DELETE SET NULL,
  guest_user_id       uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  -- Snapshot of the booked accommodation/rate (immutable)
  room_type_id        uuid REFERENCES public.room_types(id) ON DELETE SET NULL,
  room_type_name      text NOT NULL,
  rate_plan_id        uuid REFERENCES public.rate_plans(id) ON DELETE SET NULL,
  rate_plan_name      text NOT NULL,
  plan_type           text NOT NULL,
  is_refundable       boolean NOT NULL DEFAULT true,
  -- Stay
  check_in            date NOT NULL,
  check_out           date NOT NULL,
  nights              int NOT NULL CHECK (nights >= 1),
  adults              int NOT NULL CHECK (adults >= 1),
  children            int NOT NULL DEFAULT 0 CHECK (children >= 0),
  -- Price snapshot (immutable once set; integer kobo)
  currency            public.currency_code NOT NULL DEFAULT 'NGN',
  accommodation_total bigint NOT NULL DEFAULT 0,
  extra_guest_total   bigint NOT NULL DEFAULT 0,
  discount_amount     bigint NOT NULL DEFAULT 0,
  tax_amount          bigint NOT NULL DEFAULT 0,
  grand_total         bigint NOT NULL DEFAULT 0,
  price_breakdown     jsonb NOT NULL DEFAULT '[]'::jsonb,
  cancellation_terms  jsonb,
  -- Lifecycle
  status              text NOT NULL DEFAULT 'awaiting_payment'
                      CHECK (status IN ('awaiting_payment','confirmed','expired','cancelled','checked_in','checked_out','no_show')),
  hold_expires_at     timestamptz,
  confirmed_at        timestamptz,
  cancelled_at        timestamptz,
  checked_in_at       timestamptz,
  checked_out_at      timestamptz,
  created_at          timestamptz NOT NULL DEFAULT now(),
  updated_at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS bookings_guest_idx ON public.bookings (guest_user_id);
CREATE INDEX IF NOT EXISTS bookings_property_idx ON public.bookings (property_id);
CREATE INDEX IF NOT EXISTS bookings_org_idx ON public.bookings (organization_id);
CREATE INDEX IF NOT EXISTS bookings_status_idx ON public.bookings (status);
CREATE INDEX IF NOT EXISTS bookings_hold_expires_idx ON public.bookings (hold_expires_at)
  WHERE status = 'awaiting_payment';

DROP TRIGGER IF EXISTS bookings_set_updated_at ON public.bookings;
CREATE TRIGGER bookings_set_updated_at
  BEFORE UPDATE ON public.bookings
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 2. guard_booking_status() — block direct status + snapshot changes
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.guard_booking_status()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
DECLARE
  v_bypass boolean := COALESCE(current_setting('netlodge.bypass_guard', true)::boolean, false);
BEGIN
  -- The snapshot financial columns are IMMUTABLE — never changeable, even via
  -- the bypass path. A later rate change must not alter a booking.
  IF NEW.currency IS DISTINCT FROM OLD.currency
     OR NEW.accommodation_total IS DISTINCT FROM OLD.accommodation_total
     OR NEW.extra_guest_total IS DISTINCT FROM OLD.extra_guest_total
     OR NEW.discount_amount IS DISTINCT FROM OLD.discount_amount
     OR NEW.tax_amount IS DISTINCT FROM OLD.tax_amount
     OR NEW.grand_total IS DISTINCT FROM OLD.grand_total
     OR NEW.price_breakdown IS DISTINCT FROM OLD.price_breakdown
     OR NEW.room_type_name IS DISTINCT FROM OLD.room_type_name
     OR NEW.rate_plan_name IS DISTINCT FROM OLD.rate_plan_name
     OR NEW.nights IS DISTINCT FROM OLD.nights
     OR NEW.check_in IS DISTINCT FROM OLD.check_in
     OR NEW.check_out IS DISTINCT FROM OLD.check_out THEN
    RAISE EXCEPTION 'booking snapshot fields are immutable';
  END IF;
  -- Status changes only via the bypass flag (transition functions).
  IF NOT v_bypass AND NEW.status IS DISTINCT FROM OLD.status THEN
    RAISE EXCEPTION 'booking.status cannot be changed via direct UPDATE; use confirm/cancel/expire/check_in/check_out functions';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS bookings_guard ON public.bookings;
CREATE TRIGGER bookings_guard
  BEFORE UPDATE ON public.bookings
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_booking_status();

-- ----------------------------------------------------------------------------
-- 3. booking_items (one per room_type/rate_plan in the booking)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.booking_items (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  booking_id      uuid NOT NULL REFERENCES public.bookings(id) ON DELETE CASCADE,
  room_type_id    uuid REFERENCES public.room_types(id) ON DELETE SET NULL,
  room_type_name  text NOT NULL,
  rate_plan_id    uuid REFERENCES public.rate_plans(id) ON DELETE SET NULL,
  rate_plan_name  text NOT NULL,
  plan_type       text NOT NULL,
  is_refundable   boolean NOT NULL DEFAULT true,
  quantity        int NOT NULL DEFAULT 1 CHECK (quantity >= 1),
  created_at      timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS booking_items_booking_idx ON public.booking_items (booking_id);

-- ----------------------------------------------------------------------------
-- 4. booking_nights (immutable per-night price snapshot)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.booking_nights (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  booking_id      uuid NOT NULL REFERENCES public.bookings(id) ON DELETE CASCADE,
  booking_item_id uuid REFERENCES public.booking_items(id) ON DELETE CASCADE,
  night_date      date NOT NULL,
  rate            bigint NOT NULL CHECK (rate >= 0),
  extra_charge    bigint NOT NULL DEFAULT 0 CHECK (extra_charge >= 0),
  nightly_total   bigint NOT NULL CHECK (nightly_total >= 0),
  is_weekend      boolean NOT NULL DEFAULT false,
  created_at      timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS booking_nights_booking_idx ON public.booking_nights (booking_id);

-- ----------------------------------------------------------------------------
-- 5. booking_guests
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.booking_guests (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  booking_id  uuid NOT NULL REFERENCES public.bookings(id) ON DELETE CASCADE,
  name        text NOT NULL,
  email       citext,
  phone       text,
  is_primary  boolean NOT NULL DEFAULT false,
  created_at  timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS booking_guests_booking_idx ON public.booking_guests (booking_id);

-- ----------------------------------------------------------------------------
-- 6. booking_status_events (audit trail)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.booking_status_events (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  booking_id  uuid NOT NULL REFERENCES public.bookings(id) ON DELETE CASCADE,
  from_status text,
  to_status   text NOT NULL,
  actor_id    uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  reason      text,
  created_at  timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS booking_status_events_booking_idx
  ON public.booking_status_events (booking_id, created_at);

-- Status event trigger on bookings (records every status transition)
CREATE OR REPLACE FUNCTION public.record_booking_status_event()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
BEGIN
  IF NEW.status IS DISTINCT FROM OLD.status THEN
    INSERT INTO public.booking_status_events (booking_id, from_status, to_status, actor_id, reason)
    VALUES (NEW.id, OLD.status, NEW.status, auth.uid(), NULL);
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS bookings_status_audit ON public.bookings;
CREATE TRIGGER bookings_status_audit
  AFTER UPDATE OF status ON public.bookings
  FOR EACH ROW
  EXECUTE FUNCTION public.record_booking_status_event();

-- ----------------------------------------------------------------------------
-- 7. booking_idempotency_keys
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.booking_idempotency_keys (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  key         text NOT NULL,
  user_id     uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  booking_id  uuid NOT NULL REFERENCES public.bookings(id) ON DELETE CASCADE,
  created_at  timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS booking_idempotency_user_key
  ON public.booking_idempotency_keys (user_id, key);

-- ----------------------------------------------------------------------------
-- 8. cancellation_requests
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.cancellation_requests (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  booking_id   uuid NOT NULL REFERENCES public.bookings(id) ON DELETE CASCADE,
  requested_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  reason       text,
  status       text NOT NULL DEFAULT 'pending'
               CHECK (status IN ('pending','approved','rejected')),
  processed_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  processed_at timestamptz,
  created_at   timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS cancellation_requests_booking_idx
  ON public.cancellation_requests (booking_id);

-- ----------------------------------------------------------------------------
-- 9. RLS — bookings (guest sees own; org staff sees their org's)
-- ----------------------------------------------------------------------------
ALTER TABLE public.bookings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.bookings FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS bookings_select_visible ON public.bookings;
CREATE POLICY bookings_select_visible
  ON public.bookings
  FOR SELECT
  USING (
    guest_user_id = auth.uid()
    OR public.has_org_permission(organization_id, 'view_reservations')
    OR public.is_platform_admin()
  );

-- No INSERT/UPDATE/DELETE policies: all mutations via SECURITY DEFINER functions.
GRANT SELECT ON public.bookings TO authenticated;

-- booking_items, booking_nights, booking_guests, booking_status_events:
-- visible iff the parent booking is visible.
ALTER TABLE public.booking_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.booking_items FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS booking_items_select ON public.booking_items;
CREATE POLICY booking_items_select
  ON public.booking_items FOR SELECT
  USING (EXISTS (SELECT 1 FROM public.bookings b WHERE b.id = booking_id
    AND (b.guest_user_id = auth.uid() OR public.has_org_permission(b.organization_id, 'view_reservations') OR public.is_platform_admin())));
GRANT SELECT ON public.booking_items TO authenticated;

ALTER TABLE public.booking_nights ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.booking_nights FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS booking_nights_select ON public.booking_nights;
CREATE POLICY booking_nights_select
  ON public.booking_nights FOR SELECT
  USING (EXISTS (SELECT 1 FROM public.bookings b WHERE b.id = booking_id
    AND (b.guest_user_id = auth.uid() OR public.has_org_permission(b.organization_id, 'view_reservations') OR public.is_platform_admin())));
GRANT SELECT ON public.booking_nights TO authenticated;

ALTER TABLE public.booking_guests ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.booking_guests FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS booking_guests_select ON public.booking_guests;
CREATE POLICY booking_guests_select
  ON public.booking_guests FOR SELECT
  USING (EXISTS (SELECT 1 FROM public.bookings b WHERE b.id = booking_id
    AND (b.guest_user_id = auth.uid() OR public.has_org_permission(b.organization_id, 'view_reservations') OR public.is_platform_admin())));
GRANT SELECT ON public.booking_guests TO authenticated;

ALTER TABLE public.booking_status_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.booking_status_events FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS booking_status_events_select ON public.booking_status_events;
CREATE POLICY booking_status_events_select
  ON public.booking_status_events FOR SELECT
  USING (EXISTS (SELECT 1 FROM public.bookings b WHERE b.id = booking_id
    AND (b.guest_user_id = auth.uid() OR public.has_org_permission(b.organization_id, 'view_reservations') OR public.is_platform_admin())));
GRANT SELECT ON public.booking_status_events TO authenticated;

ALTER TABLE public.booking_idempotency_keys ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.booking_idempotency_keys FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS idempotency_select_own ON public.booking_idempotency_keys;
CREATE POLICY idempotency_select_own
  ON public.booking_idempotency_keys FOR SELECT
  USING (user_id = auth.uid());
GRANT SELECT ON public.booking_idempotency_keys TO authenticated;

ALTER TABLE public.cancellation_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cancellation_requests FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS cancellation_requests_select ON public.cancellation_requests;
CREATE POLICY cancellation_requests_select
  ON public.cancellation_requests FOR SELECT
  USING (EXISTS (SELECT 1 FROM public.bookings b WHERE b.id = booking_id
    AND (b.guest_user_id = auth.uid() OR public.has_org_permission(b.organization_id, 'view_reservations') OR public.is_platform_admin())));
GRANT SELECT ON public.cancellation_requests TO authenticated;

-- ----------------------------------------------------------------------------
-- 10. Sanity check
-- ----------------------------------------------------------------------------
SELECT '0014 bookings + items + nights + guests + status events + idempotency + guard installed' AS migration;
