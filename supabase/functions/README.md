# Supabase Edge Functions

Edge Functions (Deno TypeScript) are added in later phases for trusted
server-side operations that must not trust the client:

| Function | Phase | Purpose |
|---|---|---|
| `paystack-initiate` | Payments | Initialize a Paystack transaction |
| `paystack-verify` | Payments | Server-side transaction verification |
| `paystack-webhook` | Payments | HMAC-SHA512 signature verification + idempotent event handling |
| `process-payout` | Payouts | Operator payout processing |

## Secret management

Edge Function secrets are stored in **Supabase Vault**, never in source:

```bash
supabase secrets set PAYSTACK_SECRET_KEY=sk_live_...
supabase secrets list
```

Never commit `.env` files inside `supabase/functions/`.
