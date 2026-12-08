# Netlodge — Architecture

## Overview

Netlodge is a **Supabase-native** multi-tenant SaaS: an accommodation
marketplace (guest-facing) and a property-management platform
(operator-facing) that share one database, one auth system, and one
authorization layer.

## Layers

```
┌──────────────────────────────────────────────────────────┐
│  Next.js 15 App Router (apps/web)                         │
│  - Server Components + Server Actions (TypeScript)        │
│  - @supabase/ssr for session cookies + RLS-aware client   │
│  - Tailwind CSS + shadcn/ui-style components              │
└───────────────┬──────────────────────────────────────────┘
                │  anon/publishable key only (RLS applies)
                ▼
┌──────────────────────────────────────────────────────────┐
│  Supabase                                                 │
│  ┌────────────┐  ┌──────────────┐  ┌──────────────────┐  │
│  │  Auth      │  │  Postgres 17 │  │  Edge Functions  │  │
│  │  (JWT)     │  │  + RLS       │  │  (Deno, trusted) │  │
│  └────────────┘  └──────────────┘  └──────────────────┘  │
│  ┌────────────┐  ┌──────────────┐                        │
│  │  Storage   │  │  Realtime    │                        │
│  └────────────┘  └──────────────┘                        │
└───────────────┬──────────────────────────────────────────┘
                │  HTTPS (server-side, service-role key)
                ▼
┌──────────────────────────────────────────────────────────┐
│  Paystack API (payments, refunds, transfers)             │
└──────────────────────────────────────────────────────────┘
```

## Why Supabase-native (not Prisma/NextAuth/Stripe)

The master spec mandates Supabase Postgres, Supabase Auth, Supabase RLS,
Supabase Storage, Supabase Edge Functions, Paystack, and versioned SQL
migrations. Prisma would introduce a parallel schema/migration system that
conflicts with Supabase migrations and hides RLS. NextAuth would duplicate
Supabase Auth. Stripe is replaced by Paystack (NGN-first). So the stack is
intentionally Supabase-native end to end.

## Authorization model (enforced in later phases)

1. **RLS is the source of truth.** Every application table has RLS enabled
   and forced. The web app uses the anon key with `@supabase/ssr`, so every
   query runs as the authenticated user under RLS. The browser can never
   bypass RLS.

2. **SECURITY DEFINER functions for privileged mutations.** Operations that
   must insert into multiple tables atomically (e.g. `create_organization`)
   or that must not trust client input (e.g. payment verification) are
   Postgres functions or Edge Functions with `SECURITY DEFINER`, fixed
   `search_path`, EXECUTE revoked from PUBLIC.

3. **Tenant isolation.** `organization_memberships` is the join between users
   and organizations. RLS policies on every org-scoped table check
   membership via SECURITY DEFINER helper functions that avoid RLS recursion.

4. **Property-specific access.** A `property_memberships` table (later phase)
   scopes staff to individual properties, so a receptionist at Property A
   cannot see Property B even within the same organization.

## Money

All money is stored as **integer minor units** (kobo for NGN: 100 kobo = 1
naira). Currency is recorded explicitly on every financial row. Floating-point
is never used for money.

## Payments security (later phases)

- A browser redirect is never proof of payment.
- Paystack transactions are verified server-side.
- Webhook signatures are verified against the exact raw request body using
  HMAC-SHA512.
- Webhooks are idempotent (deduplicated by Paystack event id).
- Payment confirmation, inventory conversion, booking status, and ledger
  entries are handled transactionally.

## Phasing

Each phase is independently testable: migrations + RLS tests + UI/code.
See the README roadmap.
