# Netlodge

An accommodation marketplace and property-management SaaS for the Nigerian market. Guests discover and book hotels, lodges, guest houses, resorts, hostels, and apartments; accommodation operators manage properties, room inventory, reservations, payments, and operations in one secure, multi-tenant platform.

**Current phase: Phase 1 — Project Foundation.** This phase establishes the architecture, Supabase integration, environment configuration, local development tooling, migration directory, tests scaffold, deployment scripts, and documentation. No business tables are created yet.

---

## Tech stack

| Layer | Choice |
|---|---|
| Frontend | Next.js 15 (App Router) + TypeScript + Tailwind CSS + shadcn/ui-style components |
| Auth | Supabase Auth via `@supabase/ssr` |
| Database | Supabase PostgreSQL 17 |
| Authorization | Postgres Row Level Security + SECURITY DEFINER functions (later phases) |
| Migrations | Supabase CLI — versioned SQL files in `supabase/migrations/` |
| Trusted server logic | Supabase Edge Functions (Deno) — added in payment phase |
| Storage | Supabase Storage (public + private buckets) |
| Payments | Paystack (NGN-first, integer kobo) — added in payment phase |
| DB tests | pgTAP in `supabase/tests/` |
| App tests | Vitest in `apps/web/__tests__/` |

This is a **Supabase-native** architecture (no Prisma, no NextAuth, no Stripe). Every data access will go through RLS; privileged mutations will go through reviewed SECURITY DEFINER functions.

---

## Project structure

```
Netlodge/
├── apps/
│   └── web/                       # Next.js application
│       ├── app/                   # App Router routes
│       │   ├── page.tsx           # Marketing landing page
│       │   ├── sign-in/           # Sign-in page + server action
│       │   ├── sign-up/           # Sign-up page + server action
│       │   ├── sign-out/          # Sign-out server action
│       │   ├── auth/callback/     # Supabase auth callback route
│       │   └── dashboard/         # Authenticated dashboard
│       ├── components/
│       │   ├── ui/                # Reusable primitives (Button, Input, Card, Label)
│       │   └── dashboard/         # Dashboard feature components (Header)
│       ├── lib/
│       │   ├── supabase/          # client.ts, server.ts, middleware.ts
│       │   └── utils.ts           # cn(), formatMoney(), slugify()
│       ├── __tests__/             # Vitest application tests
│       ├── middleware.ts          # Session refresh
│       ├── package.json
│       ├── tsconfig.json
│       ├── next.config.ts
│       ├── tailwind.config.ts
│       ├── postcss.config.mjs
│       ├── vitest.config.ts
│       └── .eslintrc.json
├── packages/
│   └── shared/                    # Shared TypeScript types (workspace package)
│       ├── src/index.ts
│       ├── package.json
│       └── tsconfig.json
├── supabase/
│   ├── config.toml                # Supabase CLI config (no secrets)
│   ├── migrations/                # Versioned SQL migrations
│   │   └── 20261208000001_extensions_enums_helpers.sql
│   ├── functions/                 # Edge Functions (added in later phases)
│   └── tests/                     # pgTAP database tests
│       └── 0001_extensions_enums.test.sql
├── scripts/
│   ├── dev.sh                     # Start web dev server
│   ├── supabase-start.sh          # Start local Supabase stack
│   └── deploy.sh                  # Deployment helper (documented, non-destructive)
├── docs/
│   ├── architecture.md
│   ├── development-setup.md
│   ├── deployment.md
│   └── environment-variables.md
├── .env.example                   # Placeholders only — copy to apps/web/.env.local
├── .gitignore
└── README.md
```

---

## Quick start

### Prerequisites

| Requirement | Why | Install |
|---|---|---|
| Node.js 20+ | Next.js runtime | https://nodejs.org |
| Supabase CLI 3.x | Migrations, local stack | `npm install -g supabase` |
| Docker | Local Supabase stack (Postgres + Auth + Storage) | https://docker.com |
| Git | Version control | https://git-scm.com |

> The sandbox used to build this foundation does **not** have Docker installed, so `supabase start` could not be verified here. It is documented and ready to run on any machine with Docker. See **Missing dependencies** below.

### 1. Install dependencies

```bash
cd apps/web
npm install
```

### 2. Configure environment

```bash
cp .env.example apps/web/.env.local
# Edit apps/web/.env.local with your Supabase project's publishable + secret keys.
```

Next.js loads `.env.local` from the app directory (`apps/web/`). The repo-root
`.env.example` is the source-of-truth template. See
[docs/environment-variables.md](docs/environment-variables.md) for which
variables are public and which are server-only.

### 3. Run the web app

```bash
npm run dev
```

Open http://localhost:3000.

### 4. (Optional) Start local Supabase

```bash
cd ..
supabase start           # starts local Postgres + Auth + Storage (needs Docker)
supabase db reset        # applies all migrations to the local DB
supabase test            # runs pgTAP tests
```

### 5. Verify

```bash
cd apps/web
npm run typecheck        # tsc --noEmit
npm run lint             # next lint
npm run build            # production build
npm run test             # vitest
```

---

## Environment variables

| Variable | Scope | Purpose |
|---|---|---|
| `NEXT_PUBLIC_APP_NAME` | public | App display name |
| `NEXT_PUBLIC_APP_URL` | public | App base URL |
| `NEXT_PUBLIC_SUPABASE_URL` | public | Supabase project URL |
| `NEXT_PUBLIC_SUPABASE_ANON_KEY` | public | Supabase publishable/anon key (RLS applies) |
| `SUPABASE_SERVICE_ROLE_KEY` | **server-only** | Bypasses RLS — Edge Functions/trusted server code only |
| `SUPABASE_PROJECT_REF` | server-only | Project reference id |
| `SUPABASE_DB_URL` | server-only | Direct Postgres connection string |
| `PAYSTACK_SECRET_KEY` | **server-only** | Paystack secret (never in frontend) |
| `PAYSTACK_PUBLIC_KEY` | public | Paystack public key |
| `PAYSTACK_WEBHOOK_SECRET` | server-only | HMAC-SHA512 webhook verification |
| `PAYSTACK_BASE_URL` | server-only | Paystack API base |
| `BOOKING_HOLD_TTL_MINUTES` | server-only | Booking hold expiry |
| `DEFAULT_CURRENCY` | server-only | Default currency code |

Full details in [docs/environment-variables.md](docs/environment-variables.md).

---

## Migration policy

- Migrations are chronologically versioned (`YYYYMMDDHHMMSS_name.sql`) and applied in order.
- **Never modify an already-applied migration.** Create a new migration to change existing schema.
- Every migration documents: purpose, dependencies, assumptions, rollback guidance.
- Phase 1 ships only `0001_extensions_enums_helpers.sql` — extensions, enum types, and helper functions. **No business tables are created in this phase.**
- Business tables (profiles, organizations, properties, bookings, payments, ledger) arrive in subsequent phases.

---

## Phase roadmap

| Phase | Scope | Status |
|---|---|---|
| **1 — Foundation** | Architecture, Supabase integration, env, migration dir, tests scaffold, docs, deploy scripts | **This phase** |
| 2 — Identity & tenancy | profiles, organizations, memberships, RBAC, auth UI, org switcher | Next |
| 3 — Property catalog | properties, room categories, units, amenities, publications | Next |
| 4 — Inventory & pricing | availability calendar, rate plans, booking holds | Next |
| 5 — Search & discovery | public search function, published listings | Next |
| 6 — Booking engine | bookings, holds expiry, status history, server-side price recalc | Next |
| 7 — Paystack payments | initiate/verify/webhook edge functions, payments, idempotency | Next |
| 8 — Refunds & cancellations | refunds, cancellation policies | Next |
| 9 — Ledger & commissions | double-entry ledger, commissions, operator balances | Next |
| 10 — Payouts | payout requests + processing | Next |
| 11 — Operations | check-in/out, housekeeping, maintenance | Next |
| 12 — Reviews & notifications | reviews, ratings, notifications | Next |
| 13 — Platform admin & audit | platform_admins, audit_logs, admin console | Next |
| 14 — Storage & private docs | storage buckets, signed URL policies | Next |
| 15 — Hardening, e2e, deploy | Playwright e2e, CI, Vercel deploy config | Next |

---

## Missing external dependencies

The following are required to fully run the local Supabase stack and were **not available** in the build sandbox:

| Dependency | Status | Impact |
|---|---|---|
| **Docker** | Not installed in build sandbox | `supabase start` / `supabase db reset` / `supabase test` cannot run here. The web app itself (`npm run dev/build/test`) runs without Docker. |

No Supabase credentials are missing — they are provided in `.env.local` (gitignored). **Do not apply migrations to the remote/production project without explicit authorization.** Use `supabase db push` only when you intend to deploy schema changes.

---

## Security notes (Phase 1)

- `.env.local` is gitignored; `.env.example` carries only placeholders.
- The browser only ever receives `NEXT_PUBLIC_*` values. Service-role keys never reach client code.
- `supabase/config.toml` contains no secrets (the project reference id is safe to commit).
- Edge Functions will use Supabase Vault for secrets in production, never source.
- No business tables exist yet, so no RLS policies are defined in this phase.

---

## License

Proprietary. All rights reserved.
