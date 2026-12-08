"use server";

import { redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";

/**
 * Request a password reset email via Supabase Auth.
 *
 * The reset link redirects to /auth/callback?next=/dashboard/settings/password,
 * which exchanges the recovery code for a session and sends the user to the
 * password-change page.
 *
 * Security: Supabase always returns success-like behavior here (it sends an
 * email only if the account exists). We surface a generic "sent" notice
 * regardless, to avoid leaking which emails are registered.
 */
export async function forgotPasswordAction(formData: FormData) {
  const email = String(formData.get("email") ?? "");

  const supabase = await createClient();
  await supabase.auth.resetPasswordForEmail(email, {
    redirectTo: `${process.env.NEXT_PUBLIC_APP_URL ?? ""}/auth/callback?next=/dashboard/settings/password`,
  });

  redirect("/forgot-password?notice=sent");
}
