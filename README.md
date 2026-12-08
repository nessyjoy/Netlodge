# Netlodge

An accommodation marketplace and property-management SaaS for the Nigerian market. Guests discover and book hotels, lodges, guest houses, resorts, hostels, and apartments; accommodation operators manage properties, room inventory, reservations, payments, and operations in one secure, multi-tenant platform.

**Current phase: Phase 3 — Organizations & Multi-Tenant Authorization complete.** Phase 1 established the architecture, Supabase integration, environment, migration directory, tests scaffold, deployment scripts, and docs. Phase 2 added profiles, account status, platform administrators, and the full authentication flow. Phase 3 adds organizations, organization members, property-specific memberships, organization invitations, a granular permission taxonomy, server-enforced RBAC with RLS, a membership audit log, and an organization-management interface (create, invite, accept/reject, change roles, remove members, org switcher). Properties are stubbed here and extended in Phase 4.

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
│       │   ├── sign-in/           # Sign-in (shows errors/verif notices)
│       │   ├── sign-up/           # Sign-up (email verification)
│       │   ├── sign-out/          # Sign-out server action
│       │   ├── forgot-password/   # Request password reset email
│       │   ├── auth/callback/     # Supabase auth callback (verif + reset)
│       │   ├── account-deactivated/  # Post-deactivation page
│       │   └── dashboard/
│       │       ├── page.tsx       # Dashboard home (org list, invites, create)
│       │       ├── actions.ts     # create org, accept/reject invitation
│       │       ├── organizations/[orgId]/  # Org detail (members, invite)
│       │       └── settings/{profile,password,deactivate}
│       ├── components/
│       │   ├── ui/                # Reusable primitives (Button, Input, Card, Label, Badge)
│       │   └── dashboard/         # Header, SettingsNav, OrganizationSwitcher
│       ├── lib/
│       │   ├── supabase/          # client.ts, server.ts, middleware.ts, admin.ts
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
│   │   ├── 20261208000001_extensions_enums_helpers.sql
│   │   ├── 20261208000002_profiles_auth.sql
│   │   ├── 20261208000003_platform_admins.sql
│   │   ├── 20261208000004_organizations_members_rbac.sql
│   │   ├── 20261208000005_properties_property_memberships.sql
│   │   └── 20261208000006_organization_invitations.sql
│   ├── functions/                 # Edge Functions (added in later phases)
│   └── tests/                     # pgTAP database tests
│       ├── 0001_extensions_enums.test.sql
│       ├── 0002_profiles_platform_admins.test.sql
│       └── 0003_organizations_multi_tenant.test.sql
├── scripts/
│   ├── dev.sh                     # Start web dev server
│   ├── supabase-start.sh          # Start local Supabase stack
│   └── deploy.sh                  # Deployment helper (documented, non-destructive)
├── docs/
│   ├── architecture.md
│   ├── development-setup.md
│   ├── deployment.md
│   ├── environment-variables.md
│   ├── identity-and-auth.md       # Phase 2 identity model + bootstrap
│   └── roles-and-permissions.md   # Phase 3 RBAC + permission taxonomy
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
- Phase 1 ships `0001_extensions_enums_helpers.sql` — extensions, enum types, and helper functions.
- Phase 2 ships `0002_profiles_auth.sql` (profiles, account status, RLS, signup trigger, phone-verification columns) and `0003_platform_admins.sql` (platform admins, admin helpers, grant/revoke/bootstrap functions, admin profile-access policy).
- Phase 3 ships `0004_organizations_members_rbac.sql` (organizations, members, RBAC helpers, permission taxonomy, create_organization, change/remove member, audit events), `0005_properties_property_memberships.sql` (properties stub, property memberships, property-scoped RBAC, has_property_permission), and `0006_organization_invitations.sql` (invitations, invite/accept/reject/revoke).
- Business tables for the marketplace (property details, inventory, bookings, payments, ledger) arrive in subsequent phases.

---

## Phase roadmap

| Phase | Scope | Status |
|---|---|---|
| 1 — Foundation | Architecture, Supabase integration, env, migration dir, tests scaffold, docs, deploy scripts | Done |
| 2 — Identity & Authentication | profiles, account status, platform admins, RLS, auth flows, pgTAP tests | Done |
| **3 — Organizations & tenancy** | organizations, members, property memberships, invitations, RBAC + permission taxonomy, audit, org-management UI, pgTAP tests | **This phase** |
| 4 — Property catalog | property details, room categories, units, amenities, publications | Next |
| 5 — Inventory & pricing | availability calendar, rate plans, booking holds | Next |
| 6 — Search & discovery | public search function, published listings | Next |
| 7 — Booking engine | bookings, holds expiry, status history, server-side price recalc | Next |
| 8 — Paystack payments | initiate/verify/webhook edge functions, payments, idempotency | Next |
| 9 — Refunds & cancellations | refunds, cancellation policies | Next |
| 10 — Ledger & commissions | double-entry ledger, commissions, operator balances | Next |
| 11 — Payouts | payout requests + processing | Next |
| 12 — Operations | check-in/out, housekeeping, maintenance | Next |
| 13 — Reviews & notifications | reviews, ratings, notifications | Next |
| 14 — Platform admin console | admin console, audit_logs | Next |
| 15 — Storage & private docs | storage buckets, signed URL policies | Next |
| 16 — Hardening, e2e, deploy | Playwright e2e, CI, Vercel deploy config | Next |

---

## Missing external dependencies

The following are required to fully run the local Supabase stack and were **not available** in the build sandbox:

| Dependency | Status | Impact |
|---|---|---|
| **Docker** | Not installed in build sandbox | `supabase start` / `supabase db reset` / `supabase test` cannot run here. The web app itself (`npm run dev/build/test`) runs without Docker. |

No Supabase credentials are missing — they are provided in `.env.local` (gitignored). **Do not apply migrations to the remote/production project without explicit authorization.** Use `supabase db push` only when you intend to deploy schema changes.

---

## Security notes

**Phase 1 (still applies):**
- `.env.local` is gitignored; `.env.example` carries only placeholders.
- The browser only ever receives `NEXT_PUBLIC_*` values. Service-role keys never reach client code.
- `supabase/config.toml` contains no secrets (the project reference id is safe to commit).
- Edge Functions will use Supabase Vault for secrets in production, never source.

**Phase 2 (identity & authentication):**
- `auth.users` is the authoritative authentication identity; `profiles` is the application profile, created automatically by a SECURITY DEFINER trigger — never by the client.
- RLS on `profiles`: a user can SELECT/UPDATE only their own row; platform admins can SELECT any profile.
- A trigger (`guard_profile_update`) blocks changes to protected columns (`id`, `email`, `account_status`, `deactivated_at`, `phone_verified_at`). Users can edit only `full_name`, `avatar_url`, `phone`, `default_currency`. Changing `phone` resets `phone_verified_at` to NULL.
- Account status is changed ONLY by `deactivate_own_account()` (SECURITY DEFINER, uses `auth.uid()` — never a client user id).
- Platform admins are separate from organization memberships. The `platform_admins` table has no INSERT/UPDATE/DELETE RLS policies — admin records are managed only by `grant_platform_admin()` / `revoke_platform_admin()` (super_admin only) and `bootstrap_first_platform_admin()` (service-role only, one-time).
- A user cannot assign themselves an admin role (RLS blocks INSERT; grant function blocks self-grant).
- The last super_admin cannot be revoked (lockout guard).
- Account deactivation also bans the user in Supabase Auth (admin API, service-role) so new sessions are blocked.
- See [docs/identity-and-auth.md](docs/identity-and-auth.md) for the full identity model and the first-admin bootstrap procedure.

**Phase 3 (organizations & multi-tenant authorization):**
- Direct INSERT is denied on `organizations`, `organization_members`, `property_memberships`, and `organization_invitations` via RLS. All mutations go through SECURITY DEFINER functions (`create_organization`, `invite_user`, `accept_invitation`, `change_member_role`, `remove_member`, `add_property_member`, etc.) that use `auth.uid()` as the actor — client user IDs are never trusted.
- Cross-organization access is blocked by RLS (membership-scoped policies). Guessed UUIDs return no rows.
- A user cannot change their own org/property role (trigger + function checks). Cannot invite themselves. Cannot self-promote.
- Only an owner may invite or grant the owner role. The last owner cannot be removed or downgraded (lockout guard).
- Only the invitee (email match) may accept/reject an invitation. Only org owners/admins may revoke.
- Property-specific staff (e.g. a receptionist at Property A1) have NO access to other properties — `has_property_permission` is explicit and checks both org-wide and property-specific roles.
- An org-wide role does NOT silently grant property operations; permission checks are explicit via `has_org_permission` / `has_property_permission`.
- Every membership/invitation change is recorded in `organization_membership_events` (audit log).
- See [docs/roles-and-permissions.md](docs/roles-and-permissions.md) for the full permission taxonomy and role-to-permission mapping.

---

## License

Proprietary. All rights reserved.
