# Roles & Permissions (Phase 3)

Netlodge uses granular, server-enforced role-based access control. Permissions
are checked **explicitly** at the database layer — never assumed.

## Two membership layers

| Layer | Table | Scope |
|---|---|---|
| Organization-wide | `organization_members` | All properties in the organization |
| Property-specific | `property_memberships` | One property only |

A user may be in either or both. A property-specific staff member (e.g. a
receptionist at Property A1) has **no** access to other properties unless they
also hold an org-wide role that grants it. An org-wide role does **not**
silently grant property operations — the property permission check is explicit.

## Roles (mirrors the `organization_role` Postgres enum)

| Role | Typical placement |
|---|---|
| `owner` | org-wide (one or more per org) |
| `administrator` | org-wide |
| `property_manager` | org-wide or property-specific |
| `receptionist` | usually property-specific |
| `reservation_staff` | usually property-specific |
| `finance_staff` | org-wide |
| `housekeeping_staff` | property-specific |
| `maintenance_staff` | property-specific |
| `custom` | reserved for future per-property custom roles |

## Permission taxonomy

Defined in `public.role_has_permission(role, permission)` (migration 0004).
`owner` and `administrator` can do everything listed here.

| Permission | Granted to (besides owner/admin) |
|---|---|
| `manage_organization` | — |
| `manage_staff` | — |
| `view_org_reports` | `finance_staff` |
| `manage_properties` | `property_manager` |
| `manage_property_settings` | `property_manager` |
| `manage_reservations` | `property_manager`, `reservation_staff`, `receptionist` |
| `view_reservations` | `property_manager`, `reservation_staff`, `receptionist`, `finance_staff` |
| `view_guest_info` | `property_manager`, `reservation_staff`, `receptionist` |
| `view_financials` | `finance_staff` |
| `process_refunds` | `finance_staff` |
| `manage_housekeeping` | `property_manager`, `housekeeping_staff` |
| `manage_maintenance` | `property_manager`, `maintenance_staff` |

## Permission check functions

| Function | Scope | Meaning |
|---|---|---|
| `has_org_permission(org_id, permission)` | org-wide | Does the caller's **org-wide** role grant this permission? |
| `has_property_permission(property_id, permission)` | property | Does the caller's org-wide role OR a property-specific role grant this for **this** property? |

`has_property_permission` is the union:
- org-wide role grants the permission → applies to **all** properties in the org, **or**
- a `property_memberships` row for that specific property grants it → that property only.

## Explicit checks required for

| Concern | Permission / mechanism |
|---|---|
| Property access | `current_user_is_org_member(org)` or `current_user_is_property_member(property)` (RLS on `properties`) |
| Reservation access | `has_property_permission(property, 'manage_reservations' \| 'view_reservations')` |
| Guest information | `has_property_permission(property, 'view_guest_info')` |
| Financial information | `has_org_permission(org, 'view_financials')` or property-scoped equivalent |
| Refunds | `has_org_permission(org, 'process_refunds')` |
| Staff management | `has_org_permission(org, 'manage_staff')` (invite/revoke); `manage_properties` for property staff |
| Property settings | `has_org_permission(org, 'manage_property_settings')` |
| Reports | `has_org_permission(org, 'view_org_reports')` |

## Anti-escalation guarantees

- A user cannot change their own org role (`guard_membership_self_role` trigger + `change_member_role` check).
- A user cannot change their own property role (`change_property_member_role` check).
- The last owner of an org cannot be removed or downgraded (`guard_last_owner` trigger).
- Only an **owner** may invite a new owner or grant the owner role (`invite_user` / `change_member_role` checks).
- A user cannot invite themselves.
- Only the invitee (email match) may accept or reject an invitation.
- Direct INSERT/UPDATE/DELETE on `organization_members`, `property_memberships`, and `organization_invitations` is denied by RLS — all mutations go through SECURITY DEFINER functions.
- Cross-organization access is blocked by RLS (membership-scoped policies).
- Property-specific staff cannot access other properties (no membership row → RLS hides them; permission check returns false).
- Guessed UUIDs don't help: even if a user knows an org/property/member UUID, RLS returns no rows unless they have a membership.

## Membership audit

Every membership and invitation change writes a row to
`organization_membership_events` (migration 0004):
`member_added`, `member_removed`, `role_changed`, `invitation_created`,
`invitation_accepted`, `invitation_revoked`, `invitation_rejected`.
Visible to org members and the target user.

## Guest identity

A guest is just `auth.users` + `profiles` — **no** organization membership is
required to book. A guest can book accommodation across completely unrelated
organizations. Org membership is only for operators/staff.
