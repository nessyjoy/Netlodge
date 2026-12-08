# Booking Engine (Phase 7)

## Overview

The booking engine creates immutable, transactionally-safe reservations. Two
simultaneous guests cannot both reserve the last room — the `create_booking`
function calls `hold_inventory` (which uses `SELECT ... FOR UPDATE` row locking),
so the second transaction serializes behind the first and fails if insufficient.

## Booking workflow

1. Guest searches (`search_availability`).
2. Guest selects a property, room type, rate plan, dates, guest count.
3. `create_booking` is called with an idempotency key:
   - Validates the property is published and dates are valid.
   - **Recalculates the price** via `calculate_price` (server-authoritative — the
     client never sets the price).
   - **Holds inventory** via `hold_inventory` (row-locked).
   - Creates the booking + items + nights (snapshot) + guests + idempotency key.
   - Sets status = `awaiting_payment`, `hold_expires_at = now + TTL`.
4. Payment is initialized (Phase 8 Paystack).
5. `confirm_booking` moves held → booked inventory; status → `confirmed`.
6. If the hold expires before payment, `release_expired_holds` sets status →
   `expired` and releases the held inventory.

## Booking statuses & transitions

```
                 ┌── confirmed ──┐
awaiting_payment ┤              ├── checked_in ──┬── checked_out
   │             │              │                └── no_show
   ├── expired   └── cancelled
   └── cancelled
```

| Transition | Function | Who |
|---|---|---|
| → awaiting_payment | `create_booking` | guest |
| awaiting_payment → confirmed | `confirm_booking` | system (after payment) |
| awaiting_payment → expired | `release_expired_holds` | cron / system |
| awaiting_payment → cancelled | `cancel_booking` | guest or staff |
| confirmed → cancelled | `cancel_booking` | guest or staff (refundable) |
| confirmed → checked_in | `check_in_booking` | staff (manage_reservations) |
| checked_in → checked_out | `check_out_booking` | staff |
| checked_in → no_show | `mark_no_show` | staff |

Direct UPDATE of `status` is blocked by the `guard_booking_status` trigger.
Transitions happen only through the functions above (via the `netlodge.bypass_guard`
flag). Expired/cancelled/no_show/checked_out are terminal.

## Idempotency

`create_booking(p_idempotency_key, ...)` checks the `booking_idempotency_keys`
table for an existing `(user_id, key)` pair. If found, it returns the original
booking — no duplicate creation, no double hold. The client generates a unique
key per booking attempt (e.g. UUID) and retries with the same key on network
failure.

## Booking snapshots

A booking stores an immutable snapshot:
- `room_type_name`, `rate_plan_name`, `plan_type`, `is_refundable`
- `check_in`, `check_out`, `nights`, `adults`, `children`
- `currency`, `accommodation_total`, `extra_guest_total`, `discount_amount`,
  `tax_amount`, `grand_total`, `price_breakdown` (jsonb)
- `booking_nights` rows: per-night `rate`, `extra_charge`, `nightly_total`

The `guard_booking_status` trigger blocks any UPDATE to these snapshot fields.
A later rate-plan price change, room-type rename, or tax change does **not**
alter an existing booking.

## Inventory concurrency

`create_booking` calls `hold_inventory(room_type_id, check_in, check_out-1, 1)`
inside a SECURITY DEFINER transaction. `hold_inventory` does `SELECT ... FOR UPDATE`
on each `inventory_days` row, so two concurrent `create_booking` calls for the
same dates serialize: the second waits on the row lock, then sees the updated
`held` counter and fails if `available < 1`. The `inventory_days_nonnegative_available`
CHECK constraint is the final backstop.

`confirm_booking` calls `confirm_hold` (held → booked). `cancel_booking` calls
`release_hold` (if awaiting_payment) or `release_booking` (if confirmed).
`release_expired_holds` uses `FOR UPDATE SKIP LOCKED` to process expired holds
concurrently without blocking.

## Tables

| Table | Purpose |
|---|---|
| `bookings` | The reservation (status, dates, price snapshot, hold expiry) |
| `booking_items` | Room type + rate plan snapshot per booking |
| `booking_nights` | Immutable per-night price breakdown |
| `booking_guests` | Guest details (lead + additional) |
| `booking_status_events` | Audit trail of every status transition |
| `booking_idempotency_keys` | Dedup by (user_id, key) |
| `cancellation_requests` | Formal cancellation requests |

## RLS

- `bookings`: SELECT — the guest (`guest_user_id = auth.uid()`), org staff with
  `view_reservations`, or platform admin. No direct INSERT/UPDATE/DELETE — all
  mutations via functions.
- `booking_items`, `booking_nights`, `booking_guests`, `booking_status_events`:
  visible iff the parent booking is visible.
- `booking_idempotency_keys`: visible to the owning user only.
- `cancellation_requests`: visible iff the parent booking is visible.

## Money

All booking amounts are integer kobo. The price is computed by `calculate_price`
(server-side) and snapshotted — never recomputed from current rates after
creation. Currency is stored explicitly on the booking.
