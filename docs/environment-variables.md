# Environment Variables

All environment variables are declared in `.env.example` (repo root) with
**placeholders only**. Copy it to `apps/web/.env.local` and fill in real
values. `apps/web/.env.local` is gitignored and **never committed**. Next.js
loads `.env.local` from the app directory.

## Public vs server-only

Variables prefixed with `NEXT_PUBLIC_` are embedded into the browser bundle
by Next.js and are safe to expose — Row Level Security protects all data, and
these keys cannot bypass RLS.

Variables **without** the `NEXT_PUBLIC_` prefix are server-only. They are
available in Server Components, Server Actions, Route Handlers, and
middleware, but never reach the browser. The service-role key and Paystack
secret key are the most sensitive — treat them as production secrets.

## Reference

| Variable | Scope | Required | Description |
|---|---|---|---|
| `NEXT_PUBLIC_APP_NAME` | public | yes | App display name |
| `NEXT_PUBLIC_APP_URL` | public | yes | App base URL (e.g. `http://localhost:3000`) |
| `NEXT_PUBLIC_SUPABASE_URL` | public | yes | Supabase project URL |
| `NEXT_PUBLIC_SUPABASE_ANON_KEY` | public | yes | Supabase publishable/anon key. RLS applies; safe for browser. |
| `SUPABASE_SERVICE_ROLE_KEY` | **server-only** | yes | Supabase secret/service-role key. **Bypasses RLS.** Edge Functions and trusted server code only. Never import in client components. |
| `SUPABASE_PROJECT_REF` | server-only | yes | Supabase project reference id |
| `SUPABASE_DB_URL` | server-only | for direct DB access | Direct Postgres connection string |
| `PAYSTACK_SECRET_KEY` | **server-only** | payment phase | Paystack secret key. Never in frontend. |
| `PAYSTACK_PUBLIC_KEY` | public | payment phase | Paystack public key |
| `PAYSTACK_WEBHOOK_SECRET` | server-only | payment phase | HMAC-SHA512 webhook signature secret |
| `PAYSTACK_BASE_URL` | server-only | payment phase | Paystack API base URL (`https://api.paystack.co`) |
| `BOOKING_HOLD_TTL_MINUTES` | server-only | booking phase | Booking hold expiry in minutes |
| `DEFAULT_CURRENCY` | server-only | yes | Default currency code (e.g. `NGN`) |

## Where each is used

| Variable | Web app | Edge Function | Supabase CLI |
|---|---|---|---|
| `NEXT_PUBLIC_SUPABASE_URL` | `lib/supabase/*` | — | — |
| `NEXT_PUBLIC_SUPABASE_ANON_KEY` | `lib/supabase/*` | — | — |
| `SUPABASE_SERVICE_ROLE_KEY` | server-only imports | `Deno.env.get` | — |
| `SUPABASE_PROJECT_REF` | — | — | `supabase link` |
| `SUPABASE_DB_URL` | — | — | direct psql |
| `PAYSTACK_*` | — | Edge Functions | — |

## Secret hygiene rules

1. **Never** commit `.env`, `.env.local`, or any `*.local` env file.
2. **Never** put service-role keys, database passwords, or Paystack secret
   keys in `NEXT_PUBLIC_*` variables.
3. **Never** print secrets in logs, error messages, or migrations.
4. For Edge Functions in production, store secrets in **Supabase Vault**
   (`supabase secrets set …`), not in source.
5. Rotate keys if they are ever exposed (e.g. accidentally pasted in chat,
   committed to a repo, or leaked via logs).

## Example `.env.local` (local dev)

```bash
NEXT_PUBLIC_APP_NAME=Netlodge
NEXT_PUBLIC_APP_URL=http://localhost:3000
NEXT_PUBLIC_SUPABASE_URL=https://<ref>.supabase.co
NEXT_PUBLIC_SUPABASE_ANON_KEY=<publishable-key>
SUPABASE_SERVICE_ROLE_KEY=<secret-key>
SUPABASE_PROJECT_REF=<ref>
SUPABASE_DB_URL=postgresql://postgres:<password>@db.<ref>.supabase.co:5432/postgres
PAYSTACK_SECRET_KEY=sk_test_<...>
PAYSTACK_PUBLIC_KEY=pk_test_<...>
PAYSTACK_WEBHOOK_SECRET=<...>
PAYSTACK_BASE_URL=https://api.paystack.co
BOOKING_HOLD_TTL_MINUTES=15
DEFAULT_CURRENCY=NGN
```
