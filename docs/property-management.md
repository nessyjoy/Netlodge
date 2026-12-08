# Property Management (Phase 4)

## Overview

Every property belongs to exactly one organization (FK enforced). An
organization can own multiple properties. Property staff access is scoped by
memberships and the permission checks from Phase 3.

## Property lifecycle (status)

```
draft ──submit──▶ pending_review ──(platform admin)──▶ published
  ▲                                                   │
  │                                                   │ (platform admin)
  └── revive ◀─ archived ◀──archive──┘                ▼
                                                 suspended
```

| Transition | Who | Mechanism |
|---|---|---|
| draft → pending_review | org owner/admin/property_manager | `submit_property_for_review()` |
| pending_review → published | platform admin | Phase 14 review console |
| published → suspended | platform admin | Phase 14 |
| suspended → published | platform admin | Phase 14 (reinstate) |
| * → archived | org owner/admin/property_manager | `archive_property()` |
| archived → draft | org owner/admin/property_manager | `revive_property()` |

**Only `published` properties appear in public marketplace search** (Phase 6).

The `guard_property_status` trigger blocks **direct** client UPDATE of
`status` (and of `organization_id` / `slug`). Status transitions happen only
through the SECURITY DEFINER functions above, which set a transaction-local
bypass flag (`netlodge.bypass_guard`) — the same mechanism that fixes
`deactivate_own_account()` (migration 0007).

## Property information

The `properties` table (extended in migration 0008) stores: name, description,
accommodation_type, address (line1/line2), city, state/region, country,
latitude/longitude, check_in_time, check_out_time, house_rules, star_rating,
and publication status.

## Property types

Hotels, lodges, guest houses, resorts, hostels, serviced apartments,
individual apartments, whole-property rentals, and other — all via the
`accommodation_type` enum (migration 0001).

## Related tables

| Table | Purpose |
|---|---|
| `amenities` | Catalog of amenities (reference data, seeded, read-only to clients) |
| `property_amenities` | Many-to-many: which amenities a property offers |
| `property_policies` | Structured policies (cancellation, damage, payment, checkin, checkout, house_rules, other) |
| `property_contacts` | Named contacts per property (manager, front_desk, emergency, etc.); one primary |
| `property_images` | Image metadata (storage path, caption, cover flag, sort order) |

## Storage

Two Supabase Storage buckets (migration 0009):

| Bucket | Public | Purpose | Write access |
|---|---|---|---|
| `property-images` | yes | Marketplace listing images (served to guests) | org members with `manage_property_settings` for the property (path-based check) |
| `property-documents` | **no** | Verification documents (licenses, tax certs) | same; readable only via signed URLs (Phase 13/14) |

Image/document path convention: `properties/<property_id>/<filename>`. The
`can_manage_property_storage_path(path)` helper extracts the property_id and
checks `has_org_permission(org, 'manage_property_settings')`. Storage policies
call this helper so a user cannot upload to a property they don't manage —
even if they know the path.

## Permissions

| Action | Required permission |
|---|---|
| Create a property | `manage_properties` (org owner/admin/property_manager) |
| Update property details | `manage_property_settings` |
| Submit/archive/revive | `manage_property_settings` |
| Manage amenities/policies/contacts/images | `manage_property_settings` |
| View properties | org member OR property-specific member |
| Publish/suspend/reinstate | platform admin (Phase 14) |

Property-specific staff (e.g. a receptionist at Property A1) can **view** A1
but cannot edit its settings unless their role grants `manage_property_settings`
— and they cannot see other properties at all (no membership row → RLS hides
them). Platform administrators use the separate `platform_admins` mechanism
(Phase 2) — they are distinct from organization memberships.

## RLS summary

- `amenities`: SELECT to all authenticated; no client writes.
- `property_amenities`, `property_policies`, `property_contacts`,
  `property_images`: SELECT (org member OR property member); writes require
  `manage_property_settings` (FOR ALL policy with WITH CHECK).
- `properties`: SELECT (org member OR property member); UPDATE
  (`manage_property_settings`); no direct INSERT/DELETE (creation via
  `create_property()`; status via submit/archive/revive functions).

## Guard-bypass fix (migration 0007)

Phase 2's `guard_profile_update` trigger blocked `deactivate_own_account()`
because triggers fire even inside SECURITY DEFINER functions. Migration 0007
introduces a transaction-local `netlodge.bypass_guard` flag that trusted
functions set via `set_config(..., true)` before mutating a protected field.
The guard honors the flag; clients cannot set it. The same pattern is used by
the property-status guard.
