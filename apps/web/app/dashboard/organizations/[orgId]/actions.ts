"use server";

import { revalidatePath } from "next/cache";
import { redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";

/** Invite a user by email to this organization. */
export async function inviteMemberAction(formData: FormData) {
  const orgId = String(formData.get("orgId") ?? "");
  const email = String(formData.get("email") ?? "").trim();
  const role = String(formData.get("role") ?? "receptionist");

  const supabase = await createClient();
  const { error } = await supabase.rpc("invite_user", {
    p_org_id: orgId,
    p_email: email,
    p_role: role,
  });

  if (error) {
    redirect(`/dashboard/organizations/${orgId}?error=${encodeURIComponent(error.message)}`);
  }
  revalidatePath(`/dashboard/organizations/${orgId}`);
  redirect(`/dashboard/organizations/${orgId}?notice=invited`);
}

/** Change a member's role. */
export async function changeMemberRoleAction(formData: FormData) {
  const orgId = String(formData.get("orgId") ?? "");
  const memberId = String(formData.get("memberId") ?? "");
  const newRole = String(formData.get("newRole") ?? "");

  const supabase = await createClient();
  const { error } = await supabase.rpc("change_member_role", {
    p_member_id: memberId,
    p_new_role: newRole,
  });

  if (error) {
    redirect(`/dashboard/organizations/${orgId}?error=${encodeURIComponent(error.message)}`);
  }
  revalidatePath(`/dashboard/organizations/${orgId}`);
  redirect(`/dashboard/organizations/${orgId}`);
}

/** Remove a member (or leave, if it's yourself). */
export async function removeMemberAction(formData: FormData) {
  const orgId = String(formData.get("orgId") ?? "");
  const memberId = String(formData.get("memberId") ?? "");

  const supabase = await createClient();
  const { error } = await supabase.rpc("remove_member", { p_member_id: memberId });

  if (error) {
    redirect(`/dashboard/organizations/${orgId}?error=${encodeURIComponent(error.message)}`);
  }
  revalidatePath(`/dashboard/organizations/${orgId}`);
  redirect(`/dashboard/organizations/${orgId}`);
}

/** Revoke a pending invitation. */
export async function revokeInvitationAction(formData: FormData) {
  const orgId = String(formData.get("orgId") ?? "");
  const invitationId = String(formData.get("invitationId") ?? "");

  const supabase = await createClient();
  const { error } = await supabase.rpc("revoke_invitation", { p_invitation_id: invitationId });

  if (error) {
    redirect(`/dashboard/organizations/${orgId}?error=${encodeURIComponent(error.message)}`);
  }
  revalidatePath(`/dashboard/organizations/${orgId}`);
  redirect(`/dashboard/organizations/${orgId}`);
}
