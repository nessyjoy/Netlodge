"use server";

import { redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";

/**
 * Change the current user's password via Supabase Auth.
 *
 * This server action runs after a password-reset email flow (the user clicked
 * the link, /auth/callback exchanged the code for a session, and redirected
 * here) OR while the user is already signed in and wants to change their
 * password. Either way, `updateUser({ password })` sets the new password
 * server-side; the user must be authenticated.
 *
 * The client never handles the old password — Supabase Auth relies on the
 * active session (or the recovery code) as proof of identity.
 */
export async function changePasswordAction(formData: FormData) {
  const password = String(formData.get("password") ?? "");
  const confirm = String(formData.get("confirm") ?? "");

  if (password.length < 8) {
    redirect(`/dashboard/settings/password?error=${encodeURIComponent("Password must be at least 8 characters.")}`);
  }
  if (password !== confirm) {
    redirect(`/dashboard/settings/password?error=${encodeURIComponent("Passwords do not match.")}`);
  }

  const supabase = await createClient();
  const { error } = await supabase.auth.updateUser({ password });

  if (error) {
    redirect(`/dashboard/settings/password?error=${encodeURIComponent(error.message)}`);
  }

  redirect("/dashboard/settings/password?notice=updated");
}
