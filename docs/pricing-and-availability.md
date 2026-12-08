# Pricing & Availability Engine (Phase 6)

## Principle

The client **never** determines the final booking price. `calculate_price()` is
the single source of truth. `search_availability()` wraps it for the marketplace.
Both are SECURITY DEFINER so guests can browse published properties across
organizations without org membership.

## Money

All monetary values are **integer minor units** (kobo for NGN). Tax rates are
**basis points** (750 = 7.5%). All money math is integer — never floating point.

```
tax_amount = (taxable_subtotal * rate_bps) / 10000
discount_percent = (accommodation * value_bps) / 10000
```

## Tables

| Table | Purpose |
|---|---|
| `rate_plans` | Plan-level config: base_rate, currency, base_occupancy, extra_adult/child charges, weekend_rate, weekend_dow, min/max stay, plan_type |
| `nightly_rates` | Per-date rate overrides (highest precedence) |
| `seasonal_rates` | Date-range rate overrides |
| `rate_plan_restrictions` | Date-scoped min/max stay, closed-to-arrival/departure |
| `discounts` | Code-based discounts (percent in bps, or fixed kobo); org-scoped |
| `taxes` | Org-level taxes (rate_bps, applies_to, inclusive flag) |

## Rate plan types

`standard`, `refundable`, `non_refundable`, `breakfast_inclusive`, `room_only`,
`custom` (operator-defined).

## Nightly rate precedence (highest wins)

1. `nightly_rates` (specific date)
2. `seasonal_rates` (date range containing the date)
3. `weekend_rate_amount` (if the date's day-of-week is in `weekend_dow`)
4. `rate_plans.base_rate` (fallback)

`weekend_dow` is an int array; Postgres `extract(dow)` returns 0=Sunday,
6=Saturday. Default `{6,0}` = Saturday + Sunday.

## Occupancy pricing

- `base_occupancy` (default 2): the rate covers this many adults.
- `extra_adult_charge`: per extra adult per night.
- `extra_child_charge`: per child per night.
- `extra_guests = max(adults - base_occupancy, 0)`.
- `nightly_total = rate + extra_adults * extra_adult_charge + children * extra_child_charge`.

## Restrictions

- `min_stay_nights` / `max_stay_nights` on the rate plan (defaults).
- `rate_plan_restrictions` can override per date range.
- `closed_to_arrival` / `closed_to_departure` block check-in / check-out on
  specific dates.
- Violations are returned in the `errors` array (non-empty means the booking
  must not proceed; totals are still computed for display).

## Discounts

- `percent`: value is basis points (1000 = 10%). `discount = (accom * value) / 10000`.
- `fixed`: value is kobo. Capped at the accommodation subtotal.
- Date-scoped, max-uses tracked. Invalid/expired codes produce an error.

## Taxes

- Org-level, `rate_bps` (750 = 7.5%), `applies_to` ('accommodation' / 'fees' /
  'total'), `is_inclusive` flag.
- Exclusive taxes: `tax = (taxable * rate_bps) / 10000`, added to the total.
- Inclusive taxes: already included in the rate (not added).

## calculate_price(rate_plan_id, check_in, check_out, adults, children, discount_code)

Returns:
| Column | Meaning |
|---|---|
| `nights` | check_out − check_in |
| `currency` | The rate plan's currency |
| `accommodation_subtotal` | Σ nightly rates + extra-guest charges |
| `extra_guest_total` | Σ extra adult + child charges |
| `discount_amount` | Discount in kobo (0 if none) |
| `tax_amount` | Σ exclusive taxes in kobo |
| `grand_total` | accommodation − discount + tax |
| `breakdown` | jsonb array of per-night {date, rate, extra_adults, extra_charge, nightly_total, is_weekend} |
| `errors` | text[] of restriction violations (empty = OK) |

## search_availability(property_id, check_in, check_out, adults, children)

Returns one row per (room_type, rate_plan) with available inventory for **every**
night of the stay, with the computed price. Only **published** properties
appear. Missing `inventory_days` rows are treated as fully available (available =
active unit count). A room_type is included only if `min(available across nights)
>= 1`.

Returns: room_type_id, room_type_name, rate_plan_id, rate_plan_name,
available_units, grand_total, currency, breakdown, errors.

## Consistency

`calculate_price` is `STABLE` and deterministic: the same inputs always produce
the same total. The booking engine (Phase 7) calls the same function to compute
the hold amount, so the price the guest sees and the price charged cannot diverge.

## RLS

- `rate_plans`, `nightly_rates`, `seasonal_rates`, `rate_plan_restrictions`,
  `discounts`, `taxes`: SELECT for org/property members; writes require
  `manage_property_settings`.
- `calculate_price` / `search_availability` are SECURITY DEFINER (bypass RLS) so
  guests can read pricing for published properties without org membership.
