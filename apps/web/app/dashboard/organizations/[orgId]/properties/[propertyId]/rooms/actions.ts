"use server";

import { revalidatePath } from "next/cache";
import { redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";
import { slugify } from "@/lib/utils";
import type { AccommodationType } from "@netlodge/shared";

/** Create a room type (category). */
export async function createRoomTypeAction(formData: FormData) {
  const orgId = String(formData.get("orgId") ?? "");
  const propertyId = String(formData.get("propertyId") ?? "");
  const name = String(formData.get("name") ?? "").trim();
  const slug = slugify(String(formData.get("slug") ?? "").trim() || name);
  const maxOccupancy = Number(formData.get("max_occupancy") ?? 2);
  const maxAdults = Number(formData.get("max_adults") ?? 2);
  const maxChildren = Number(formData.get("max_children") ?? 0);
  const bedConfig = String(formData.get("bed_configuration") ?? "").trim() || null;
  const isExclusive = formData.get("is_exclusive_unit") === "on";
  const priceAmount = String(formData.get("default_price_amount") ?? "").trim();
  const type = String(formData.get("accommodation_type") ?? "hotel") as AccommodationType;

  const supabase = await createClient();
  const { error } = await supabase.from("room_types").insert({
    property_id: propertyId,
    name,
    slug,
    max_occupancy: maxOccupancy,
    max_adults: maxAdults,
    max_children: maxChildren,
    bed_configuration: bedConfig,
    is_exclusive_unit: isExclusive || type === "entire_property_rental",
    default_price_amount: priceAmount ? BigInt(priceAmount) : null,
  });

  if (error) {
    redirect(`/dashboard/organizations/${orgId}/properties/${propertyId}/rooms?error=${encodeURIComponent(error.message)}`);
  }
  revalidatePath(`/dashboard/organizations/${orgId}/properties/${propertyId}/rooms`);
  redirect(`/dashboard/organizations/${orgId}/properties/${propertyId}/rooms`);
}

/** Create a physical unit under a room type. */
export async function createUnitAction(formData: FormData) {
  const orgId = String(formData.get("orgId") ?? "");
  const propertyId = String(formData.get("propertyId") ?? "");
  const roomTypeId = String(formData.get("room_type_id") ?? "");
  const unitNumber = String(formData.get("unit_number") ?? "").trim();
  const floor = String(formData.get("floor") ?? "").trim() || null;
  const building = String(formData.get("building") ?? "").trim() || null;

  const supabase = await createClient();
  const { error } = await supabase.from("units").insert({
    room_type_id: roomTypeId,
    property_id: propertyId,
    unit_number: unitNumber,
    floor,
    building,
  });

  if (error) {
    redirect(`/dashboard/organizations/${orgId}/properties/${propertyId}/rooms?error=${encodeURIComponent(error.message)}`);
  }
  revalidatePath(`/dashboard/organizations/${orgId}/properties/${propertyId}/rooms`);
  redirect(`/dashboard/organizations/${orgId}/properties/${propertyId}/rooms`);
}

/** Toggle a unit's active state. */
export async function toggleUnitAction(formData: FormData) {
  const orgId = String(formData.get("orgId") ?? "");
  const propertyId = String(formData.get("propertyId") ?? "");
  const unitId = String(formData.get("unitId") ?? "");
  const active = formData.get("active") === "true";

  const supabase = await createClient();
  const { error } = await supabase
    .from("units")
    .update({ is_active: !active })
    .eq("id", unitId);

  if (error) {
    redirect(`/dashboard/organizations/${orgId}/properties/${propertyId}/rooms?error=${encodeURIComponent(error.message)}`);
  }
  revalidatePath(`/dashboard/organizations/${orgId}/properties/${propertyId}/rooms`);
  redirect(`/dashboard/organizations/${orgId}/properties/${propertyId}/rooms`);
}
