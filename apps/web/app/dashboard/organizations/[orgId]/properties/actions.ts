"use server";

import { revalidatePath } from "next/cache";
import { redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";
import { slugify } from "@/lib/utils";
import type { AccommodationType } from "@netlodge/shared";

const ACCOMMODATION_TYPES: AccommodationType[] = [
  "hotel", "lodge", "guest_house", "resort", "hostel",
  "serviced_apartment", "individual_apartment", "entire_property_rental", "other",
];

/** Create a property via the create_property() RPC. */
export async function createPropertyAction(formData: FormData) {
  const orgId = String(formData.get("orgId") ?? "");
  const name = String(formData.get("name") ?? "").trim();
  const slugInput = String(formData.get("slug") ?? "").trim();
  const slug = slugify(slugInput || name);
  const type = String(formData.get("type") ?? "hotel") as AccommodationType;

  const supabase = await createClient();
  if (!ACCOMMODATION_TYPES.includes(type)) {
    redirect(`/dashboard/organizations/${orgId}/properties/new?error=${encodeURIComponent("Invalid property type.")}`);
  }

  const { data, error } = await supabase.rpc("create_property", {
    p_org_id: orgId,
    p_name: name,
    p_slug: slug,
    p_type: type,
  });

  if (error) {
    redirect(`/dashboard/organizations/${orgId}/properties/new?error=${encodeURIComponent(error.message)}`);
  }

  const propertyId = data as string | null;
  revalidatePath(`/dashboard/organizations/${orgId}/properties`);
  if (propertyId) {
    redirect(`/dashboard/organizations/${orgId}/properties/${propertyId}`);
  }
  redirect(`/dashboard/organizations/${orgId}/properties`);
}

/** Update property details (RLS: manage_property_settings). */
export async function updatePropertyAction(formData: FormData) {
  const orgId = String(formData.get("orgId") ?? "");
  const propertyId = String(formData.get("propertyId") ?? "");
  const supabase = await createClient();

  const payload = {
    name: String(formData.get("name") ?? "").trim(),
    description: String(formData.get("description") ?? "").trim() || null,
    accommodation_type: String(formData.get("accommodation_type") ?? "hotel"),
    address_line1: String(formData.get("address_line1") ?? "").trim() || null,
    city: String(formData.get("city") ?? "").trim() || null,
    state_region: String(formData.get("state_region") ?? "").trim() || null,
    country: String(formData.get("country") ?? "Nigeria").trim() || "Nigeria",
    check_in_time: String(formData.get("check_in_time") ?? "") || null,
    check_out_time: String(formData.get("check_out_time") ?? "") || null,
    house_rules: String(formData.get("house_rules") ?? "").trim() || null,
  };

  const { error } = await supabase
    .from("properties")
    .update(payload)
    .eq("id", propertyId);

  if (error) {
    redirect(`/dashboard/organizations/${orgId}/properties/${propertyId}?error=${encodeURIComponent(error.message)}`);
  }
  revalidatePath(`/dashboard/organizations/${orgId}/properties/${propertyId}`);
  redirect(`/dashboard/organizations/${orgId}/properties/${propertyId}?notice=saved`);
}

/** Submit a property for review (draft -> pending_review). */
export async function submitForReviewAction(formData: FormData) {
  const orgId = String(formData.get("orgId") ?? "");
  const propertyId = String(formData.get("propertyId") ?? "");
  const supabase = await createClient();
  const { error } = await supabase.rpc("submit_property_for_review", { p_property_id: propertyId });
  if (error) {
    redirect(`/dashboard/organizations/${orgId}/properties/${propertyId}?error=${encodeURIComponent(error.message)}`);
  }
  revalidatePath(`/dashboard/organizations/${orgId}/properties/${propertyId}`);
  redirect(`/dashboard/organizations/${orgId}/properties/${propertyId}`);
}

/** Archive a property. */
export async function archivePropertyAction(formData: FormData) {
  const orgId = String(formData.get("orgId") ?? "");
  const propertyId = String(formData.get("propertyId") ?? "");
  const supabase = await createClient();
  const { error } = await supabase.rpc("archive_property", { p_property_id: propertyId });
  if (error) {
    redirect(`/dashboard/organizations/${orgId}/properties/${propertyId}?error=${encodeURIComponent(error.message)}`);
  }
  revalidatePath(`/dashboard/organizations/${orgId}/properties/${propertyId}`);
  redirect(`/dashboard/organizations/${orgId}/properties/${propertyId}`);
}

/** Revive an archived property (archived -> draft). */
export async function revivePropertyAction(formData: FormData) {
  const orgId = String(formData.get("orgId") ?? "");
  const propertyId = String(formData.get("propertyId") ?? "");
  const supabase = await createClient();
  const { error } = await supabase.rpc("revive_property", { p_property_id: propertyId });
  if (error) {
    redirect(`/dashboard/organizations/${orgId}/properties/${propertyId}?error=${encodeURIComponent(error.message)}`);
  }
  revalidatePath(`/dashboard/organizations/${orgId}/properties/${propertyId}`);
  redirect(`/dashboard/organizations/${orgId}/properties/${propertyId}`);
}
