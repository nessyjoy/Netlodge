"use server";

import { revalidatePath } from "next/cache";
import { redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";

/**
 * Email + password sign-in via Supabase Auth. On success the session cookie is
 * set by @supabase/ssr and the user is redirected to the dashboard.
 */
export async function signInAction(formData: FormData) {
  const email = String(formData.get("email") ?? "");
  const password = String(formData.get("password") ?? "");

  const supabase = await createClient();
  const { error } = await supabase.auth.signInWithPassword({ email, password });

  if (error) {
    redirect(`/sign-in?error=${encodeURIComponent("Invalid email or password.")}`);
  }

  revalidatePath("/", "layout");
  redirect("/dashboard");
}
