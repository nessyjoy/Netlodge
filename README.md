# Netlodge

An accommodation marketplace and property-management SaaS for the Nigerian market. Guests discover and book hotels, lodges, guest houses, resorts, hostels, and apartments; accommodation operators manage properties, room inventory, reservations, payments, and operations in one secure, multi-tenant platform.

**Current phase: Phase 8 — Paystack Payment Integration complete.** Phases 1–7 established the architecture, identity, multi-tenant organizations, property management, the accommodation/inventory model, the pricing engine, and the booking engine. Phase 8 adds Paystack payment integration via Supabase Edge Functions — `paystack-initiate` (loads the booking total from the database, never trusts a client amount), `paystack-verify` (server-side Paystack API verification), `paystack-webhook` (HMAC-SHA512 raw-body signature verification with constant-time comparison, idempotent event processing), and `reconcile-payments` (cron for expired holds + abandoned attempts). The atomic `confirm_booking_if_paid()` function locks the booking row, verifies amount + currency match the authoritative booking total, creates the payment record, calls `confirm_booking()` (held → booked), and records the reconciliation outcome — all in one transaction. Late payments (expired holds) record the payment but never silently confirm a booking without valid inventory.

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
│       │   ├── search/            # Guest availability search + booking
│       │   ├── bookings/          # Guest's reservations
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
│   │   ├── 20261208000013_pricing_availability_functions.sql
│   │   ├── 20261208000014_bookings_tables.sql
│   │   ├── 20261208000015_booking_functions.sql
│   │   └── 20261208000016_payments_paystack.sql
│   ├── functions/                 # Edge Functions
│   │   ├── paystack-initiate/     # Initialize Paystack transaction
│   │   ├── paystack-verify/       # Server-side transaction verification
│   │   ├── paystack-webhook/      # Webhook (HMAC-SHA512 signature verify)
│   │   └── reconcile-payments/    # Cron: release expired holds + abandoned
│   └── tests/                     # pgTAP database tests
│       ├── 0001_extensions_enums.test.sql
│       ├── 0002_profiles_platform_admins.test.sql
│       ├── 0003_organizations_multi_tenant.test.sql
│       ├── 0004_property_management.test.sql
│       ├── 0005_inventory_model.test.sql
│       ├── 0006_pricing_availability.test.sql
│       ├── 0007_booking_engine.test.sql
│       └── 0008_paystack_payments.test.sql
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
│   ├── pricing-and-availability.md # Phase 6 rate plans, pricing, availability
│   ├── booking-engine.md          # Phase 7 bookings, transactions, state machine
│   └── paystack-payments.md       # Phase 8 Paystack, webhooks, test-mode procedure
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
- Phase 7 ships `0014_bookings_tables.sql` (bookings, booking_items, booking_nights, booking_guests, booking_status_events, booking_idempotency_keys, cancellation_requests, status guard) and `0015_booking_functions.sql` (create_booking / confirm_booking / cancel_booking / release_expired_holds / check_in / check_out / mark_no_show).
- Phase 8 ships `0016_payments_paystack.sql` (payments, payment_attempts, payment_webhook_events, payment_reconciliation, confirm_booking_if_paid atomic function, record_webhook_event idempotent function) + 4 Edge Functions (paystack-initiate, paystack-verify, paystack-webhook, reconcile-payments).
- Business tables for the marketplace (refunds, ledger) arrive in subsequent phases.

---

## Phase roadmap

| Phase | Scope | Status |
|---|---|---|
| 1 — Foundation | Architecture, Supabase integration, env, migration dir, tests scaffold, docs, deploy scripts | Done |
| 2 — Identity & Authentication | profiles, account status, platform admins, RLS, auth flows, pgTAP tests | Done |
| 3 — Organizations & tenancy | organizations, members, property memberships, invitations, RBAC + permission taxonomy, audit, org-management UI, pgTAP tests | Done |
| 4 — Property management | property details, amenities, policies, contacts, images, storage buckets + RLS, publication lifecycle, status guard, guard-bypass fix, property-mgmt UI, pgTAP tests | Done |
| 5 — Accommodation & inventory | room types vs physical units, per-day inventory (total/held/booked/blocked/available), non-negative CHECK, row-locked hold/release/confirm/block functions, maintenance blocks, capacity auto-sync, rooms UI, pgTAP tests | Done |
| 6 — Pricing & availability | rate plans, nightly/seasonal/weekend rates, occupancy & child charges, restrictions, discounts, basis-point taxes, calculate_price + search_availability (server-authoritative), pgTAP tests | Done |
| 7 — Booking engine | bookings, immutable price snapshots, status machine + guard, idempotency, create/confirm/cancel/expire/check-in/out functions, row-locked concurrency, booking UI, pgTAP tests | Done |
| **8 — Paystack payments** | payments + attempts + webhooks + reconciliation, confirm_booking_if_paid atomic function, paystack-initiate/verify/webhook/reconcile edge functions, HMAC-SHA512 signature verify, payment UI, pgTAP tests | **This phase** |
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

**Phase 7 (booking engine):**
- `create_booking` is a single SECURITY DEFINER transaction: validate → recalculate price via `calculate_price` (server-authoritative) → `hold_inventory` (row-locked `FOR UPDATE`) → insert booking + snapshot. Two simultaneous guests cannot both reserve the last room — the second serializes behind the first's row lock and fails if insufficient.
- Booking snapshots are **immutable**: `guard_booking_status` blocks any UPDATE to the financial columns (grand_total, accommodation_total, nightly rates, etc.). A later rate-plan or tax change does not alter an existing booking.
- Status transitions are guarded: direct UPDATE of `status` is blocked; only `confirm_booking` / `cancel_booking` / `release_expired_holds` / `check_in_booking` / `check_out_booking` / `mark_no_show` may change status (via the bypass flag). The state machine enforces allowed transitions (e.g. can't confirm an expired booking).
- `create_booking` is **idempotent** by `(user_id, idempotency_key)`: a retried request returns the original booking, no duplicate creation or double hold.
- `release_expired_holds` uses `FOR UPDATE SKIP LOCKED` to process expired holds concurrently; releases held inventory and sets status to `expired`.
- RLS: a guest sees only their own bookings; org staff with `view_reservations` see their org's bookings; platform admins see all. No direct INSERT/UPDATE/DELETE on bookings — all mutations via functions.
- Cancel is authorized: the booking guest or staff with `manage_reservations` (or platform admin). An unauthorized user cannot cancel another's booking.
- See [docs/booking-engine.md](docs/booking-engine.md) for the full workflow, state machine, and concurrency model.

**Phase 8 (Paystack payments):**
- The client **never** supplies a payment amount. `paystack-initiate` loads the booking's immutable `grand_total` from the database and initializes the Paystack transaction with that amount.
- A browser redirect is **never** proof of payment. `paystack-verify` calls the Paystack verify API (`GET /transaction/verify/:reference`) server-side; `paystack-webhook` verifies the HMAC-SHA512 signature on the **raw request body** using constant-time comparison.
- `confirm_booking_if_paid()` is the **atomic** confirmation function: locks the booking row, verifies amount + currency match the authoritative total, creates the payment record (idempotent by provider_reference), calls `confirm_booking()` (held → booked), and records the reconciliation outcome — all in one transaction.
- **Late payments** (hold expired) record the payment but do NOT confirm the booking — `outcome = 'late_payment_hold_expired'`. A late payment must never silently create a confirmed booking without valid inventory.
- **Idempotency:** webhook events are deduplicated by `event_id` (unique in `payment_webhook_events`); payment records are deduplicated by `provider_reference` (ON CONFLICT DO UPDATE); duplicate verification returns `outcome = 'duplicate'`.
- **Reconciliation** records every outcome (verified_success, verified_failed, amount_mismatch, currency_mismatch, hold_expired, late_payment_hold_expired, duplicate, unmatched_reference, timeout) for audit.
- Unverified webhook events are stored but **never processed**.
- Secrets (`PAYSTACK_SECRET_KEY`) are read from Edge Function environment / Supabase Vault, never exposed to the browser or application bundle. Use **test keys** during development.
- See [docs/paystack-payments.md](docs/paystack-payments.md) for the webhook setup guide, test-mode procedure, and API reference.

---

## License

Proprietary. All rights reserved.
