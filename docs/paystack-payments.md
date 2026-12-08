# Paystack Payments (Phase 8)

## Overview

Payments are processed via Paystack using Supabase Edge Functions. The client
**never** supplies a payment amount — it's loaded from the booking's immutable
snapshot (`grand_total`). A browser redirect is **never** treated as proof of
payment; transactions are verified server-side via the Paystack verify API and
webhooks.

## Architecture

```
Guest → paystack-initiate (Edge Fn) → Paystack checkout
                                          ↓
                                    redirect back to app
Guest → paystack-verify (Edge Fn) → Paystack verify API → confirm_booking_if_paid()
                                          ↑
Paystack → paystack-webhook (Edge Fn) → signature verify → confirm_booking_if_paid()
```

Both `paystack-verify` and `paystack-webhook` call the same
`confirm_booking_if_paid()` database function — ensuring consistency regardless
of which path fires first.

## Paystack API endpoints used

| Operation | Method | URL |
|---|---|---|
| Initialize | POST | `https://api.paystack.co/transaction/initialize` |
| Verify | GET | `https://api.paystack.co/transaction/verify/:reference` |
| Webhook | POST | Your configured webhook URL |

## Tables

| Table | Purpose |
|---|---|
| `payments` | Canonical payment record (one per confirmed payment) |
| `payment_attempts` | Each initialize call (authorization_url, status) |
| `payment_webhook_events` | Idempotent webhook store (unique event_id) |
| `payment_reconciliation` | Audit trail of every verify/webhook outcome |

## confirm_booking_if_paid()

The **atomic** confirmation function. Called by both verify and webhook edge
functions after server-side Paystack verification:

1. **Locks** the booking row (`FOR UPDATE`).
2. **Verifies** amount + currency match the booking's authoritative `grand_total`.
3. **Creates/updates** the payment record (idempotent by `provider_reference`).
4. **Calls** `confirm_booking()` (held → booked, awaiting_payment → confirmed).
5. **Records** the reconciliation outcome.

If the hold has expired, the payment is recorded but the booking is **NOT**
confirmed — a late payment must never silently create a confirmed booking
without valid inventory. The outcome is `late_payment_hold_expired` so the
operator can refund.

## Webhook signature verification

Paystack sends an `x-paystack-signature` (legacy) or `Paystack-Signature` (v2)
header containing an HMAC-SHA512 signature of the **raw request body**.

**Legacy (`x-paystack-signature`):**
1. Read the raw body as bytes (before JSON parsing).
2. Compute HMAC-SHA512 of the raw body using `PAYSTACK_SECRET_KEY`.
3. Compare with the header using **constant-time** comparison.

**v2 (`Paystack-Signature`):**
1. Split on `,` to get timestamp `t` and signature `v1`.
2. Reject if `|t - now| > 300s`.
3. Compute HMAC-SHA512 of `t + '.' + rawBody`.
4. Constant-time compare with `v1`.

Unverified events are stored but **never processed**.

## Idempotency

- **Webhook events:** `payment_webhook_events.event_id` is unique. Duplicate
  events (same `event_id`) return `false` from `record_webhook_event()` and are
  not re-processed.
- **Payment records:** `payments.provider_reference` is unique. Duplicate
  verification calls use `ON CONFLICT DO UPDATE` — the payment is updated, not
  duplicated.
- **Booking confirmation:** if the booking is already `confirmed`, the outcome
  is `duplicate` — no double confirmation or double inventory conversion.

## Late and failed payments

| Scenario | Handling |
|---|---|
| Failed payment | `payment_attempts.status = 'failed'`; reconciliation `verified_failed` |
| Duplicate notification | `outcome = 'duplicate'`; no re-processing |
| Late successful payment (hold expired) | Payment recorded; booking NOT confirmed; `outcome = 'late_payment_hold_expired'`; operator must refund |
| Amount mismatch | `outcome = 'amount_mismatch'`; booking NOT confirmed; reconciliation records expected vs actual |
| Currency mismatch | `outcome = 'currency_mismatch'`; booking NOT confirmed |
| Unmatched provider transaction | `outcome = 'unmatched_reference'`; no booking affected |
| Provider timeout | Reconciliation `timeout`; edge function returns 502 |
| Expired hold | `release_expired_holds()` sets booking to `expired`; held inventory released |

## Atomicity

Payment confirmation, booking state transition, inventory conversion, and
reconciliation recording all happen inside the `confirm_booking_if_paid()`
SECURITY DEFINER transaction. If any step fails, the entire transaction
rolls back — no partial state.

## Secrets

- `PAYSTACK_SECRET_KEY`: stored in Supabase Vault / Edge Function env. Read
  via `Deno.env.get("PAYSTACK_SECRET_KEY")`. **Never** exposed to the browser
  or application bundle.
- `PAYSTACK_WEBHOOK_SECRET`: the signing secret for webhook verification (may
  be the same as the secret key or a separate webhook-specific secret).
- Use **test keys** (`sk_test_...`) during development. Never use live keys
  without explicit approval.

## Edge Functions

| Function | JWT verify | Purpose |
|---|---|---|
| `paystack-initiate` | true | Initialize a transaction (authenticated guest) |
| `paystack-verify` | true | Verify a transaction server-side (authenticated) |
| `paystack-webhook` | **false** | Receive webhooks (authenticated by Paystack signature) |
| `reconcile-payments` | true | Cron: release expired holds + mark abandoned attempts |

## Webhook setup

1. Go to the Paystack Dashboard → Settings → Webhooks.
2. Add your endpoint URL: `https://<your-project>.supabase.co/functions/v1/paystack-webhook`
3. Copy the webhook signing secret.
4. Store it: `supabase secrets set PAYSTACK_SECRET_KEY=sk_test_...`
5. Test by making a test payment — check `payment_webhook_events` for the event.

## Test-mode payment procedure

1. Ensure `PAYSTACK_SECRET_KEY` is set to a **test key** (`sk_test_...`).
2. Create a booking via the app (`/search` → Book now).
3. On the payment page, click "Pay" — you're redirected to Paystack checkout.
4. Use Paystack's **test card**: `4084 0840 8408 4081`, any future expiry, any CVV.
5. After payment, the app calls `paystack-verify` which verifies with Paystack
   and calls `confirm_booking_if_paid()`.
6. Paystack also sends a webhook → `paystack-webhook` verifies the signature
   and calls `confirm_booking_if_paid()` (idempotent — no double confirmation).
7. Check: booking status = `confirmed`, payment record exists, inventory booked,
   reconciliation record exists.
