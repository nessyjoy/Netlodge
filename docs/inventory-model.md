# Accommodation & Inventory Model (Phase 5)

## Category vs physical unit

Netlodge never conflates a room category with a physical room.

| Concept | Table | Example |
|---|---|---|
| Room type (category) | `room_types` | "Standard Room", "Deluxe Room", "Suite" |
| Physical unit | `units` | Room 101, Room 102, Room 103 |

A hotel has **many units per category** (e.g. 20 Standard, 10 Deluxe, 5 Suites).
A whole-apartment rental has **one category with one exclusive unit**
(`room_types.is_exclusive_unit = true`).

## Room type information

`room_types` stores: name, slug, description, max_occupancy, max_adults,
max_children, bed_configuration, default_price_amount (integer minor units),
default_price_currency, is_exclusive_unit, sort_order.

## Physical units

`units` stores: unit_number, floor, building, is_active, operational_notes.
Each unit belongs to a room_type and a property. `is_active` controls whether
the unit counts toward sellable capacity.

## Inventory model (per-day capacity)

`inventory_days` holds per-(room_type, date) counters:

| Column | Meaning |
|---|---|
| `total` | Sellable capacity = count of active units for the room_type |
| `held` | Held by booking holds (not yet confirmed) |
| `booked` | Confirmed bookings |
| `blocked` | Maintenance + manual blocks |
| `available` | `total - held - booked - blocked` (generated, stored) |

**Available = Total − Held − Booked − Blocked. Never negative.**

A CHECK constraint (`inventory_days_nonnegative_available`) enforces
`total − held − booked − blocked >= 0` at the database level. No application
bug or concurrent race can produce negative availability.

## Inventory functions (row-locked, transactional)

All functions are SECURITY DEFINER and use `SELECT ... FOR UPDATE` on the
`inventory_days` rows, so concurrent reservation attempts serialize correctly:
the second transaction waits on the row lock, then sees the updated counters
and fails if insufficient. Dates are processed in ascending order to avoid
deadlocks.

| Function | Effect |
|---|---|
| `hold_inventory(room_type, start, end, count)` | Increment `held`; throws if any date has insufficient availability |
| `release_hold(...)` | Decrement `held` (hold expired/cancelled) |
| `confirm_hold(...)` | `held` → `booked` (payment confirmed) |
| `release_booking(...)` | Decrement `booked` (cancellation) |
| `block_inventory(...)` | Increment `blocked` (manual block) |
| `unblock_inventory(...)` | Decrement `blocked` |
| `create_maintenance_block(unit, start, end, reason)` | Insert `maintenance_blocks` + increment `blocked` |
| `remove_maintenance_block(block_id)` | Decrement `blocked` + delete the block |

`hold_inventory` and `block_inventory` auto-create missing `inventory_days`
rows (with `total = active_unit_count`) before locking, so inventory is
generated on demand.

## Maintenance blocks

`maintenance_blocks` records (unit_id, start_date, end_date, reason). An
EXCLUDE constraint (`maintenance_blocks_no_overlap`, using `btree_gist`)
prevents two overlapping maintenance blocks on the same unit. Creating a block
increments `blocked` for the unit's room_type across the date range; removing
it decrements `blocked`.

## Capacity sync

A trigger on `units` (`sync_total_on_unit_change`) calls
`sync_room_type_total(room_type_id)` whenever a unit is added, activated,
deactivated, or deleted — keeping `inventory_days.total` equal to the active
unit count. The sync never reduces `total` below committed
(`held + booked + blocked`) to avoid oversell on capacity reduction.

## Booking models supported

- **Category-based (hotel):** a booking reserves a room_type (count-based).
  Physical unit assignment happens at check-in (Phase 12). Inventory is
  tracked at the room_type level.
- **Exclusive unit (whole-apartment):** the room_type has `is_exclusive_unit =
  true` and one unit; booking it sets `booked = 1`, `available = 0` for the
  stay dates. The exclusive unit is reserved for the entire stay.

## Permissions

| Action | Required permission |
|---|---|
| Manage room_types / units | `manage_property_settings` (org owner/admin/property_manager) |
| Manual inventory blocks | `manage_property_settings` |
| Maintenance blocks | `manage_maintenance` (property_manager, maintenance_staff) or `manage_property_settings` |
| Read inventory | org member OR property-specific member |
| Hold inventory (booking flow) | open primitive — the booking engine (Phase 7) enforces who may hold |

## RLS summary

- `room_types`, `units`, `maintenance_blocks`: SELECT (org/property member);
  writes gated by `manage_property_settings` (and `manage_maintenance` for
  maintenance blocks).
- `inventory_days`: SELECT (org/property member); UPDATE
  (`manage_property_settings` for manual overrides); no direct INSERT/DELETE
  (rows created by the hold/block functions).

## Concurrency safety

The `FOR UPDATE` row locking inside `hold_inventory` / `confirm_hold` /
`block_inventory` guarantees that two concurrent transactions cannot both
reserve the last unit. The CHECK constraint is the final backstop: even if a
bug bypassed the function's availability check, the database would reject any
UPDATE that produces negative availability.
