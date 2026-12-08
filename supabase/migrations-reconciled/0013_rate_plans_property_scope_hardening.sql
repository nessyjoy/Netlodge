-- ============================================================================
-- Netlodge Migration 0012
-- Rate plans, nightly rates, seasonal rates, restrictions, discounts, taxes
-- ============================================================================
-- Purpose:
--   The pricing model. All money is integer minor units (kobo for NGN). Tax
--   rates are stored as basis points (750 = 7.5%) so all money math is integer
--   — never floating point.
--
--   Precedence for a night's rate (highest wins):
--     1. nightly_rates (specific date)
--     2. seasonal_rates (date range containing the date)
--     3. weekend_rate_amount (if the date's DOW is in weekend_dow)
--     4. rate_plans.base_rate (fallback)
--
-- Dependencies:
--   * 0010_room_types_units_maintenance.sql (room_types)
--   * 0004_organizations_members_rbac.sql (organizations, has_org_permission)
--
-- Rollback guidance:
--   DROP TABLE IF EXISTS public.taxes;
--   DROP TABLE IF EXISTS public.discounts;
--   DROP TABLE IF EXISTS public.rate_plan_restrictions;
--   DROP TABLE IF EXISTS public.seasonal_rates;
--   DROP TABLE IF EXISTS public.nightly_rates;
--   DROP TABLE IF EXISTS public.rate_plans;
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. rate_plans
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.rate_plans (
  id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  room_type_id         uuid NOT NULL REFERENCES public.room_types(id) ON DELETE CASCADE,
  name                 text NOT NULL CHECK (char_length(name) BETWEEN 2 AND 120),
  slug                 text NOT NULL,
  plan_type            text NOT NULL DEFAULT 'standard'
                       CHECK (plan_type IN ('standard','refundable','non_refundable','breakfast_inclusive','room_only','custom')),
  description          text,
  is_refundable        boolean NOT NULL DEFAULT true,
  -- Base rate: integer minor units (kobo). Fallback when no nightly/seasonal.
  base_rate            bigint NOT NULL CHECK (base_rate >= 0),
  currency             public.currency_code NOT NULL DEFAULT 'NGN',
  -- Occupancy pricing
  base_occupancy       int NOT NULL DEFAULT 2 CHECK (base_occupancy >= 1),
  extra_adult_charge   bigint NOT NULL DEFAULT 0 CHECK (extra_adult_charge >= 0),
  extra_child_charge   bigint NOT NULL DEFAULT 0 CHECK (extra_child_charge >= 0),
  -- Weekend pricing (nullable; applies when DOW is in weekend_dow)
  weekend_rate_amount  bigint CHECK (weekend_rate_amount IS NULL OR weekend_rate_amount >= 0),
  weekend_dow          int[] NOT NULL DEFAULT '{6,0}' CHECK (array_length(weekend_dow, 1) > 0),
  -- Stay restrictions (defaults; date-scoped overrides in rate_plan_restrictions)
  min_stay_nights      int NOT NULL DEFAULT 1 CHECK (min_stay_nights >= 1),
  max_stay_nights      int CHECK (max_stay_nights IS NULL OR max_stay_nights >= 1),
  is_active            boolean NOT NULL DEFAULT true,
  sort_order           int NOT NULL DEFAULT 0,
  created_at           timestamptz NOT NULL DEFAULT now(),
  updated_at           timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS rate_plans_room_type_slug_key
  ON public.rate_plans (room_type_id, slug);
CREATE INDEX IF NOT EXISTS rate_plans_room_type_idx
  ON public.rate_plans (room_type_id) WHERE is_active;

DROP TRIGGER IF EXISTS rate_plans_set_updated_at ON public.rate_plans;
CREATE TRIGGER rate_plans_set_updated_at
  BEFORE UPDATE ON public.rate_plans
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 2. nightly_rates (per-date overrides)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.nightly_rates (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  rate_plan_id uuid NOT NULL REFERENCES public.rate_plans(id) ON DELETE CASCADE,
  date         date NOT NULL,
  rate         bigint NOT NULL CHECK (rate >= 0),
  currency     public.currency_code NOT NULL DEFAULT 'NGN',
  created_at   timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS nightly_rates_plan_date_key
  ON public.nightly_rates (rate_plan_id, date);

-- ----------------------------------------------------------------------------
-- 3. seasonal_rates (date-range overrides)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.seasonal_rates (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  rate_plan_id uuid NOT NULL REFERENCES public.rate_plans(id) ON DELETE CASCADE,
  name         text NOT NULL,
  start_date   date NOT NULL,
  end_date     date NOT NULL CHECK (end_date >= start_date),
  rate         bigint NOT NULL CHECK (rate >= 0),
  currency     public.currency_code NOT NULL DEFAULT 'NGN',
  created_at   timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS seasonal_rates_plan_dates_idx
  ON public.seasonal_rates (rate_plan_id, start_date, end_date);

-- ----------------------------------------------------------------------------
-- 4. rate_plan_restrictions (date-scoped: min/max stay, closed-to-arrival/departure)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.rate_plan_restrictions (
  id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  rate_plan_id         uuid NOT NULL REFERENCES public.rate_plans(id) ON DELETE CASCADE,
  start_date           date NOT NULL,
  end_date             date NOT NULL CHECK (end_date >= start_date),
  min_stay_nights      int CHECK (min_stay_nights IS NULL OR min_stay_nights >= 1),
  max_stay_nights      int CHECK (max_stay_nights IS NULL OR max_stay_nights >= 1),
  closed_to_arrival    boolean NOT NULL DEFAULT false,
  closed_to_departure  boolean NOT NULL DEFAULT false,
  created_at           timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS rate_plan_restrictions_plan_dates_idx
  ON public.rate_plan_restrictions (rate_plan_id, start_date, end_date);

-- ----------------------------------------------------------------------------
-- 5. discounts (code-based; scoped to organization)
-- ----------------------------------------------------------------------------
-- discount_type 'percent' -> value is basis points (1000 = 10%)
-- discount_type 'fixed'   -> value is integer minor units (kobo)
CREATE TABLE IF NOT EXISTS public.discounts (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  code           text NOT NULL,
  description    text,
  discount_type  text NOT NULL CHECK (discount_type IN ('percent','fixed')),
  value          bigint NOT NULL CHECK (value >= 0),
  start_date     date,
  end_date       date,
  max_uses       int CHECK (max_uses IS NULL OR max_uses >= 0),
  uses_count     int NOT NULL DEFAULT 0,
  is_active      boolean NOT NULL DEFAULT true,
  created_at     timestamptz NOT NULL DEFAULT now(),
  updated_at     timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS discounts_org_code_key
  ON public.discounts (organization_id, code);
CREATE INDEX IF NOT EXISTS discounts_org_active_idx
  ON public.discounts (organization_id) WHERE is_active;

DROP TRIGGER IF EXISTS discounts_set_updated_at ON public.discounts;
CREATE TRIGGER discounts_set_updated_at
  BEFORE UPDATE ON public.discounts
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 6. taxes (organization-level; rate_bps = basis points, 750 = 7.5%)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.taxes (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  name           text NOT NULL,
  rate_bps       int NOT NULL CHECK (rate_bps >= 0 AND rate_bps <= 100000),
  applies_to     text NOT NULL DEFAULT 'accommodation'
                 CHECK (applies_to IN ('accommodation','fees','total')),
  is_inclusive   boolean NOT NULL DEFAULT false,
  sort_order     int NOT NULL DEFAULT 0,
  is_active      boolean NOT NULL DEFAULT true,
  created_at     timestamptz NOT NULL DEFAULT now(),
  updated_at     timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS taxes_org_active_idx
  ON public.taxes (organization_id) WHERE is_active;

DROP TRIGGER IF EXISTS taxes_set_updated_at ON public.taxes;
CREATE TRIGGER taxes_set_updated_at
  BEFORE UPDATE ON public.taxes
  FOR EACH ROW
  EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 7. Helpers for RLS (resolve rate_plan / room_type to org)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.rate_plan_org_id(p_rate_plan_id uuid)
RETURNS uuid
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
  SELECT p.organization_id
  FROM public.rate_plans rp
  JOIN public.room_types rt ON rt.id = rp.room_type_id
  JOIN public.properties p ON p.id = rt.property_id
  WHERE rp.id = p_rate_plan_id
$$;
REVOKE EXECUTE ON FUNCTION public.rate_plan_org_id(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.rate_plan_org_id(uuid) TO authenticated;


CREATE OR REPLACE FUNCTION public.rate_plan_property_id(p_rate_plan_id uuid)
RETURNS uuid
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
  SELECT rt.property_id
  FROM public.rate_plans rp
  JOIN public.room_types rt ON rt.id = rp.room_type_id
  WHERE rp.id = p_rate_plan_id
$$;
REVOKE EXECUTE ON FUNCTION public.rate_plan_property_id(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.rate_plan_property_id(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.current_user_rate_plan_visible(p_rate_plan_id uuid)
RETURNS boolean
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = pg_catalog, public, auth, pg_temp
AS $$
  SELECT public.current_user_is_org_member(public.rate_plan_org_id(p_rate_plan_id))
  OR public.current_user_is_property_member(
       public.current_user_room_type_property_id(
         (SELECT room_type_id FROM public.rate_plans WHERE id = p_rate_plan_id)
       ))
$$;
REVOKE EXECUTE ON FUNCTION public.current_user_rate_plan_visible(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.current_user_rate_plan_visible(uuid) TO authenticated;

-- ----------------------------------------------------------------------------
-- 8. RLS — rate_plans (and child tables share the same visibility)
-- ----------------------------------------------------------------------------
ALTER TABLE public.rate_plans ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.rate_plans FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS rate_plans_select_visible ON public.rate_plans;
CREATE POLICY rate_plans_select_visible
  ON public.rate_plans
  FOR SELECT
  USING (public.current_user_rate_plan_visible(id));

DROP POLICY IF EXISTS rate_plans_manage ON public.rate_plans;
CREATE POLICY rate_plans_manage
  ON public.rate_plans
  FOR ALL
  USING (public.has_property_permission(public.rate_plan_property_id(id), 'manage_property_settings'))
  WITH CHECK (public.has_property_permission(public.rate_plan_property_id(id), 'manage_property_settings'));

GRANT SELECT, INSERT, UPDATE, DELETE ON public.rate_plans TO authenticated;

ALTER TABLE public.nightly_rates ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.nightly_rates FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS nightly_rates_visible ON public.nightly_rates;
CREATE POLICY nightly_rates_visible
  ON public.nightly_rates FOR SELECT
  USING (public.current_user_rate_plan_visible(rate_plan_id));
DROP POLICY IF EXISTS nightly_rates_manage ON public.nightly_rates;
CREATE POLICY nightly_rates_manage
  ON public.nightly_rates FOR ALL
  USING (public.has_property_permission(public.rate_plan_property_id(rate_plan_id), 'manage_property_settings'))
  WITH CHECK (public.has_property_permission(public.rate_plan_property_id(rate_plan_id), 'manage_property_settings'));
GRANT SELECT, INSERT, UPDATE, DELETE ON public.nightly_rates TO authenticated;

ALTER TABLE public.seasonal_rates ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.seasonal_rates FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS seasonal_rates_visible ON public.seasonal_rates;
CREATE POLICY seasonal_rates_visible
  ON public.seasonal_rates FOR SELECT
  USING (public.current_user_rate_plan_visible(rate_plan_id));
DROP POLICY IF EXISTS seasonal_rates_manage ON public.seasonal_rates;
CREATE POLICY seasonal_rates_manage
  ON public.seasonal_rates FOR ALL
  USING (public.has_property_permission(public.rate_plan_property_id(rate_plan_id), 'manage_property_settings'))
  WITH CHECK (public.has_property_permission(public.rate_plan_property_id(rate_plan_id), 'manage_property_settings'));
GRANT SELECT, INSERT, UPDATE, DELETE ON public.seasonal_rates TO authenticated;

ALTER TABLE public.rate_plan_restrictions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.rate_plan_restrictions FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS restrictions_visible ON public.rate_plan_restrictions;
CREATE POLICY restrictions_visible
  ON public.rate_plan_restrictions FOR SELECT
  USING (public.current_user_rate_plan_visible(rate_plan_id));
DROP POLICY IF EXISTS restrictions_manage ON public.rate_plan_restrictions;
CREATE POLICY restrictions_manage
  ON public.rate_plan_restrictions FOR ALL
  USING (public.has_property_permission(public.rate_plan_property_id(rate_plan_id), 'manage_property_settings'))
  WITH CHECK (public.has_property_permission(public.rate_plan_property_id(rate_plan_id), 'manage_property_settings'));
GRANT SELECT, INSERT, UPDATE, DELETE ON public.rate_plan_restrictions TO authenticated;

-- ----------------------------------------------------------------------------
-- 9. RLS — discounts, taxes (org-scoped)
-- ----------------------------------------------------------------------------
ALTER TABLE public.discounts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.discounts FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS discounts_visible ON public.discounts;
CREATE POLICY discounts_visible
  ON public.discounts FOR SELECT
  USING (public.current_user_is_org_member(organization_id));
DROP POLICY IF EXISTS discounts_manage ON public.discounts;
CREATE POLICY discounts_manage
  ON public.discounts FOR ALL
  USING (public.has_org_permission(organization_id, 'manage_property_settings'))
  WITH CHECK (public.has_org_permission(organization_id, 'manage_property_settings'));
GRANT SELECT, INSERT, UPDATE, DELETE ON public.discounts TO authenticated;

ALTER TABLE public.taxes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.taxes FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS taxes_visible ON public.taxes;
CREATE POLICY taxes_visible
  ON public.taxes FOR SELECT
  USING (public.current_user_is_org_member(organization_id));
DROP POLICY IF EXISTS taxes_manage ON public.taxes;
CREATE POLICY taxes_manage
  ON public.taxes FOR ALL
  USING (public.has_org_permission(organization_id, 'manage_property_settings'))
  WITH CHECK (public.has_org_permission(organization_id, 'manage_property_settings'));
GRANT SELECT, INSERT, UPDATE, DELETE ON public.taxes TO authenticated;

-- ----------------------------------------------------------------------------
-- 10. Sanity check
-- ----------------------------------------------------------------------------
SELECT '0012 rate_plans + nightly/seasonal rates + restrictions + discounts + taxes installed' AS migration;
