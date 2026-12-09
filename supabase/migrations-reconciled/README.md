# Reconciled Supabase migration snapshots

This directory contains the exact SQL statement text recorded by the connected Supabase project's `supabase_migrations.schema_migrations.statements` column for all 25 migration records observed on 2026-12-08.

These files are an archival/reconciliation set, **not yet the active Supabase CLI migration directory**. They are intentionally kept separate from `supabase/migrations/` until a clean-database replay has been validated. Do not run `supabase db push` against production based on this directory.

## Why this exists

The live database was changed directly through Supabase migration operations. Its generated migration-history versions do not match the original timestamped filenames in GitHub. The original `supabase/migrations/` directory also contained two files with the same `20261208000011` prefix, and the database contains corrective SQL that was not previously committed as migration source.

To avoid losing or guessing any SQL, the contents here were read back from the live migration-history statements and committed verbatim. Filenames are normalized into a unique sequential order for review.

## Proposed replay order

| Reconciled file | Recorded live migration name |
|---|---|
| 0001–0009 | Foundation migrations: extensions/enums through property image storage |
| 0010 | 0010_room_types_units_maintenance_repaired |
| 0011 | corrective_security_integrity_fixes |
| 0012 | 0011_inventory_days_authorization_hardening |
| 0013 | 0012_rate_plans_property_scope_hardening |
| 0014 | 0013_pricing_availability_function_fixes |
| 0015 | 0014_bookings_tables_audit_trigger_hardening |
| 0016 | 0015_booking_functions_authorization_and_integrity |
| 0017 | 0016_payments_paystack_rpc_lockdown |
| 0018 | 0017_ledger_rpc_lockdown_idempotency |
| 0019 | 0018_refunds_payouts_reconciliation_safe_flow |
| 0020 | 0019_payment_ledger_and_verification_integrity |
| 0021 | 0020_core_security_and_integrity_hardening |
| 0022 | 0021_deactivated_account_enforcement |
| 0023 | 0022_safe_rls_helper_grants |
| 0024 | 0023_booking_refund_and_invitation_followup_fixes |
| 0025 | 0024_service_refund_cancellation_for_inactive_guests |

The corrective migration is placed after 0010 in this proposed replay order because its own header says it follows 0010. The live database's generated history records it before the foundation migrations due to the order in which the earlier direct operations were recorded. This difference must be checked against a clean database before promoting this sequence.

## Required before activation

1. Create an isolated Supabase development branch/project with no production data.
2. Replay these 25 files in order and resolve any dependency or SQL errors.
3. Compare the resulting schema, functions, triggers, RLS policies, grants, storage configuration, and extensions with the live project.
4. Only after a successful replay, decide how to normalize the active `supabase/migrations/` directory and align migration-history versions. Use migration repair only after reviewing the exact before/after version mapping.
5. Do not reset, repair, or push migrations to the existing production project as part of this review.

## Scope and limitations

- The SQL snapshots are copied from the live migration history; they are not independently validated as a clean-install sequence.
- No live database schema or data was changed by creating this archive.
- No migration-history rows were modified.
- No Supabase development branch was created; branch creation may incur additional usage charges and requires a separate cost check.
