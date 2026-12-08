/**
 * @netlodge/shared — cross-app TypeScript types.
 *
 * These mirror the Postgres enum types defined in migration 0001 and the
 * domain types introduced in later phases. Keeping them in a shared package
 * means the web app, Edge Functions, and any future clients all use the same
 * contracts.
 */

// ---------------------------------------------------------------------------
// Currency
// ---------------------------------------------------------------------------

/** Mirrors the `public.currency_code` Postgres enum (migration 0001). */
export type CurrencyCode =
  | "NGN"
  | "USD"
  | "GHS"
  | "EUR"
  | "GBP"
  | "KES"
  | "ZAR";

export const CURRENCY_CODES: readonly CurrencyCode[] = [
  "NGN",
  "USD",
  "GHS",
  "EUR",
  "GBP",
  "KES",
  "ZAR",
] as const;

export const DEFAULT_CURRENCY: CurrencyCode = "NGN";

/**
 * Money is ALWAYS represented as integer minor units (kobo for NGN).
 * Never use floating-point for monetary values.
 */
export type Money = {
  /** Integer minor units (e.g. kobo). 100 kobo = 1 naira. */
  amount: number;
  currency: CurrencyCode;
};

// ---------------------------------------------------------------------------
// Accommodation
// ---------------------------------------------------------------------------

/** Mirrors the `public.accommodation_type` Postgres enum (migration 0001). */
export type AccommodationType =
  | "hotel"
  | "lodge"
  | "guest_house"
  | "resort"
  | "hostel"
  | "serviced_apartment"
  | "individual_apartment"
  | "entire_property_rental"
  | "other";

export const ACCOMMODATION_TYPES: readonly AccommodationType[] = [
  "hotel",
  "lodge",
  "guest_house",
  "resort",
  "hostel",
  "serviced_apartment",
  "individual_apartment",
  "entire_property_rental",
  "other",
] as const;

// ---------------------------------------------------------------------------
// Organization RBAC
// ---------------------------------------------------------------------------

/** Mirrors the `public.organization_role` Postgres enum (migration 0001). */
export type OrganizationRole =
  | "owner"
  | "administrator"
  | "property_manager"
  | "receptionist"
  | "reservation_staff"
  | "finance_staff"
  | "housekeeping_staff"
  | "maintenance_staff"
  | "custom";

export const ORGANIZATION_ROLES: readonly OrganizationRole[] = [
  "owner",
  "administrator",
  "property_manager",
  "receptionist",
  "reservation_staff",
  "finance_staff",
  "housekeeping_staff",
  "maintenance_staff",
  "custom",
] as const;

/** Roles that can administer an organization (used in later phases). */
export const ADMIN_ROLES: readonly OrganizationRole[] = [
  "owner",
  "administrator",
] as const;

// ---------------------------------------------------------------------------
// Result helper for server actions / edge functions
// ---------------------------------------------------------------------------

export type Result<T, E = string> =
  | { ok: true; data: T }
  | { ok: false; error: E };
