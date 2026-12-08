# Netlodge

An accommodation marketplace and property-management SaaS for the Nigerian market. Guests discover and book hotels, lodges, guest houses, resorts, hostels, and apartments; accommodation operators manage properties, room inventory, reservations, payments, and operations in one secure, multi-tenant platform.

**Current phase: Phase 6 — Pricing & Availability Engine complete.** Phases 1–5 established the architecture, identity, multi-tenant organizations, property management, and the accommodation/inventory model. Phase 6 adds the pricing engine — rate plans (standard/refundable/non-refundable/breakfast/room-only/custom), nightly/seasonal/weekend rates with precedence, occupancy & child charges, minimum-stay and closed-to-arrival/departure restrictions, code-based discounts, basis-points taxes, and two server-authoritative functions: `calculate_price()` (the single source of truth for pricing — the client never determines the final price) and `search_availability()` (marketplace availability + price for published properties). All money is integer kobo; all tax math is integer basis-points — never floating point.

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
│       │       │   └── properties/{new,[propertyId]}/rooms  # Property + rooms mgmt
│       │       └── settings/{profile,password,deactivate}
│       ├── components/
│       │   ├── ui/                # Reusable primitives (Button, Input, Card, Label, Badge)
│       │   └── dashboard/         # Header, SettingsNav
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
│   │   ├── 20261208000006_organization_invitations.sql
│   │   ├── 20261208000007_guard_bypass_mechanism.sql
│   │   ├── 20261208000008_property_details_amenities_policies.sql
│   │   ├── 20261208000009_property_images_storage.sql
│   │   ├── 20261208000010_room_types_units_maintenance.sql
│   │   ├── 20261208000011_inventory_days_functions.sql
│   │   ├── 20261208000012_rate_plans_pricing.sql
│   │   └── 20261208000013_pricing_availability_functions.sql
│   ├── functions/                 # Edge Functions (added in later phases)
│   └── tests/                     # pgTAP database tests
│       ├── 0001_extensions_enums.test.sql
│       ├── 0002_profiles_platform_admins.test.sql
│       ├── 0003_organizations_multi_tenant.test.sql
│       ├── 0004_property_management.test.sql
│       ├── 0005_inventory_model.test.sql
│       └── 0006_pricing_availability.test.sql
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
│   ├── roles-and-permissions.md   # Phase 3 RBAC + permission taxonomy
│   ├── property-management.md     # Phase 4 properties + storage + lifecycle
│   ├── inventory-model.md         # Phase 5 rooms, units, inventory, concurrency
│   └── pricing-and-availability.md # Phase 6 rate plans, pricing, availability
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
- Phase 4 ships `0007_guard_bypass_mechanism.sql` (transaction-local bypass flag for protected-field triggers; fixes deactivate_own_account), `0008_property_details_amenities_policies.sql` (extends properties with full details, amenities catalog, property_amenities, property_policies, property_contacts, status guard, submit/archive/revive functions), and `0009_property_images_storage.sql` (property_images, public + private storage buckets, path-based storage RLS).
- Phase 5 ships `0010_room_types_units_maintenance.sql` (room_types categories, physical units, maintenance_blocks with EXCLUDE no-overlap) and `0011_inventory_days_functions.sql` (per-day inventory with total/held/booked/blocked/available, non-negative CHECK, row-locked hold/release/confirm/block/maintenance functions, capacity auto-sync).
- Phase 6 ships `0012_rate_plans_pricing.sql` (rate_plans, nightly_rates, seasonal_rates, rate_plan_restrictions, discounts, taxes — all integer minor units + basis-point tax rates) and `0013_pricing_availability_functions.sql` (calculate_price + search_availability — server-authoritative pricing, the single source of truth).
- Business tables for the marketplace (bookings, payments, ledger) arrive in subsequent phases.

---

## Phase roadmap

| Phase | Scope | Status |
|---|---|---|
| 1 — Foundation | Architecture, Supabase integration, env, migration dir, tests scaffold, docs, deploy scripts | Done |
| 2 — Identity & Authentication | profiles, account status, platform admins, RLS, auth flows, pgTAP tests | Done |
| 3 — Organizations & tenancy | organizations, members, property memberships, invitations, RBAC + permission taxonomy, audit, org-management UI, pgTAP tests | Done |
| 4 — Property management | property details, amenities, policies, contacts, images, storage buckets + RLS, publication lifecycle, status guard, guard-bypass fix, property-mgmt UI, pgTAP tests | Done |
| 5 — Accommodation & inventory | room types vs physical units, per-day inventory (total/held/booked/blocked/available), non-negative CHECK, row-locked hold/release/confirm/block functions, maintenance blocks, capacity auto-sync, rooms UI, pgTAP tests | Done |
| **6 — Pricing & availability** | rate plans, nightly/seasonal/weekend rates, occupancy & child charges, restrictions, discounts, basis-point taxes, calculate_price + search_availability (server-authoritative), pgTAP tests | **This phase** |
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

**Phase 4 (property management):**
- Every property belongs to an organization (FK enforced); `organization_id` and `slug` cannot be changed after creation (guard trigger).
- Publication `status` cannot be changed via direct client UPDATE — only via `submit_property_for_review()` / `archive_property()` / `revive_property()` (SECURITY DEFINER, `manage_property_settings` required). Publishing/suspending is a platform-admin action (Phase 14).
- Property child tables (amenities, policies, contacts, images) share the property's visibility (org member OR property member for SELECT; `manage_property_settings` for writes).
- Property-specific staff see only their assigned property — cross-property and cross-org access is blocked by RLS.
- Two storage buckets: `property-images` (public read, writes gated by path-based ownership check) and `property-documents` (private — no public read, only signed URLs). The `can_manage_property_storage_path()` helper extracts the property_id from the path and checks `manage_property_settings`, so uploads to a property you don't manage are rejected even if you know the path.
- Migration 0007 fixes the Phase 2 `deactivate_own_account()` guard interaction via a transaction-local `netlodge.bypass_guard` flag that only trusted SECURITY DEFINER functions can set; clients cannot set it.
- See [docs/property-management.md](docs/property-management.md) for the full lifecycle, storage, and permission model.

**Phase 5 (accommodation & inventory):**
- Room types (categories) and physical units are distinct tables — never conflated. A hotel has many units per category; a whole-apartment rental has one exclusive unit (`is_exclusive_unit`).
- `inventory_days` enforces **Available = Total − Held − Booked − Blocked ≥ 0** via a database CHECK constraint. No application bug or race can produce negative availability.
- Hold/confirm/release/block functions use `SELECT ... FOR UPDATE` row locking on inventory_days rows, so concurrent reservations serialize correctly — the second transaction waits on the lock, then sees updated counters and fails if insufficient.
- `hold_inventory` auto-creates missing inventory rows and processes dates in ascending order to avoid deadlocks.
- Maintenance blocks use an EXCLUDE constraint (`btree_gist`) to prevent overlapping blocks on the same unit; creating/removing a block syncs `blocked` inventory.
- A trigger on `units` auto-syncs `inventory_days.total` to the active unit count when units are added/activated/deactivated.
- Only authorized staff manage inventory: room_types/units require `manage_property_settings`; maintenance blocks require `manage_maintenance` or `manage_property_settings`.
- See [docs/inventory-model.md](docs/inventory-model.md) for the full model and concurrency guarantees.

**Phase 6 (pricing & availability):**
- The client **never** determines the final booking price. `calculate_price()` is the single source of truth; `search_availability()` wraps it. Both are SECURITY DEFINER (bypass RLS) so guests can browse published properties without org membership.
- All money is **integer minor units** (kobo for NGN). Tax rates are **basis points** (750 = 7.5%). All money math is integer — `tax = (subtotal * rate_bps) / 10000`, `discount = (accom * value_bps) / 10000`. No floating point anywhere in financial calculations.
- Currency is stored explicitly on every rate plan, nightly rate, seasonal rate, and returned in the price result.
- Rate precedence is enforced server-side: nightly_rates > seasonal_rates > weekend_rate > base_rate. Occupancy/child charges, min/max stay, closed-to-arrival/departure, discounts, and taxes are all computed server-side.
- `search_availability` only returns **published** properties and only room_types with available inventory (≥1 unit) for every night of the stay. Missing inventory rows are treated as fully available.
- `calculate_price` is `STABLE` and deterministic — the same request always produces the same total, so the price the guest sees and the price the booking engine charges cannot diverge.
- Restriction violations are returned in an `errors` array (non-empty means the booking must not proceed); totals are still computed for display.
- See [docs/pricing-and-availability.md](docs/pricing-and-availability.md) for the full pricing model, precedence, and function signatures.

---

## License

Proprietary. All rights reserved.
