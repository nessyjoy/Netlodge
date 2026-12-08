"use server";

import { revalidatePath } from "next/cache";
import { redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";

/**
 * Update the caller's own profile.
 *
 * Only the permitted columns (full_name, avatar_url, phone, default_currency)
 * are sent in the UPDATE. The guard_profile_update trigger (migration 0002)
 * blocks any attempt to change protected columns (email, account_status,
 * deactivated_at, phone_verified_at, id). RLS restricts the UPDATE to the
 * caller's own row. The client never supplies a user id — auth.uid() is the
 * source of truth via the RLS policy.
 */
export async function updateProfileAction(formData: FormData) {
  const supabase = await createClient();
  const {
    data: { user },
  } = await supabase.auth.getUser();
  if (!user) redirect("/sign-in");

  const full_name = String(formData.get("full_name") ?? "").trim() || null;
  const avatar_url = String(formData.get("avatar_url") ?? "").trim() || null;
  const phone = String(formData.get("phone") ?? "").trim() || null;
  const default_currency = String(formData.get("default_currency") ?? "NGN");

  const { error } = await supabase
    .from("profiles")
    .update({ full_name, avatar_url, phone, default_currency })
    .eq("id", user.id);

  if (error) {
    redirect(`/dashboard/settings/profile?error=${encodeURIComponent("Could not update profile.")}`);
  }

  revalidatePath("/dashboard/settings/profile");
  redirect("/dashboard/settings/profile?notice=saved");
}
