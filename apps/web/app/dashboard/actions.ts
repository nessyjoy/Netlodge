"use server";

import { revalidatePath } from "next/cache";
import { redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";
import { slugify } from "@/lib/utils";

/**
 * Create an organization via the create_organization() RPC.
 *
 * The RPC is SECURITY DEFINER: it re-slugifies the slug server-side, validates
 * the name, and atomically inserts the org + the caller's owner membership.
 * The client never supplies a user id or role — auth.uid() is the source of
 * truth inside the function.
 */
export async function createOrganizationAction(formData: FormData) {
  const supabase = await createClient();
  const name = String(formData.get("name") ?? "").trim();
  const slugInput = String(formData.get("slug") ?? "").trim();
  const slug = slugify(slugInput || name);

  if (name.length < 2 || name.length > 120) {
    redirect(`/dashboard?error=${encodeURIComponent("Organization name must be 2-120 characters.")}`);
  }

  const { data, error } = await supabase.rpc("create_organization", {
    p_name: name,
    p_slug: slug,
  });

  if (error) {
    if (error.code === "23505") {
      redirect(`/dashboard?error=${encodeURIComponent("That slug is already taken.")}`);
    }
    redirect(`/dashboard?error=${encodeURIComponent("Could not create organization.")}`);
  }

  const org = (data ?? null) as { id: string } | null;
  revalidatePath("/dashboard");
  if (org?.id) {
    redirect(`/dashboard/organizations/${org.id}`);
  }
  redirect("/dashboard");
}

/**
 * Accept a pending organization invitation addressed to the current user.
 */
export async function acceptInvitationAction(formData: FormData) {
  const supabase = await createClient();
  const invitationId = String(formData.get("invitationId") ?? "");
  const { error } = await supabase.rpc("accept_invitation", { p_invitation_id: invitationId });
  if (error) {
    redirect(`/dashboard?error=${encodeURIComponent("Could not accept invitation.")}`);
  }
  revalidatePath("/dashboard");
  redirect("/dashboard");
}

/**
 * Reject a pending organization invitation addressed to the current user.
 */
export async function rejectInvitationAction(formData: FormData) {
  const supabase = await createClient();
  const invitationId = String(formData.get("invitationId") ?? "");
  const { error } = await supabase.rpc("reject_invitation", { p_invitation_id: invitationId });
  if (error) {
    redirect(`/dashboard?error=${encodeURIComponent("Could not reject invitation.")}`);
  }
  revalidatePath("/dashboard");
  redirect("/dashboard");
}
