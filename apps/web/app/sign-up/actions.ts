"use server";

import { revalidatePath } from "next/cache";
import { redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";

/**
 * Email + password sign-up via Supabase Auth. The `full_name` is passed as
 * user metadata; a later-phase trigger will read it to create a profile row.
 *
 * With email confirmations disabled in dev, the session is established
 * immediately. In production with confirmations enabled, the user must click
 * the email link.
 */
export async function signUpAction(formData: FormData) {
  const email = String(formData.get("email") ?? "");
  const password = String(formData.get("password") ?? "");
  const fullName = String(formData.get("fullName") ?? "");

  const supabase = await createClient();
  const { data, error } = await supabase.auth.signUp({
    email,
    password,
    options: { data: { full_name: fullName } },
  });

  if (error) {
    redirect(`/sign-up?error=${encodeURIComponent(error.message || "Could not create account.")}`);
  }

  if (data.session) {
    revalidatePath("/", "layout");
    redirect("/dashboard");
  }

  redirect("/sign-in?notice=check-email");
}
