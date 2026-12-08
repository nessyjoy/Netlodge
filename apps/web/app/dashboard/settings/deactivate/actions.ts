"use server";

import { revalidatePath } from "next/cache";
import { redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";
import { createAdminClient } from "@/lib/supabase/admin";

/**
 * Deactivate the current user's account.
 *
 * Three steps, in order:
 *   1. Call the deactivate_own_account() RPC (migration 0002). This uses
 *      auth.uid() internally — the client never supplies a user id — and sets
 *      profiles.account_status = 'deactivated'.
 *   2. Ban the user in Supabase Auth via the admin client (service-role key,
 *      server-only). This prevents new sessions from being created; existing
 *      tokens stop refreshing at JWT expiry.
 *   3. Sign the user out (clears the session cookie).
 *
 * If step 2 fails (e.g. service-role key misconfigured), the profile is still
 * deactivated and the user is signed out — the ban is a belt-and-suspenders
 * measure. We surface a generic error only if the profile deactivation itself
 * fails.
 */
export async function deactivateAction() {
  const supabase = await createClient();
  const {
    data: { user },
  } = await supabase.auth.getUser();

  if (!user) redirect("/sign-in");

  // 1. Deactivate the profile row (server-side, auth.uid() based).
  const { error: rpcError } = await supabase.rpc("deactivate_own_account");
  if (rpcError) {
    redirect(`/dashboard/settings/deactivate?error=${encodeURIComponent("Could not deactivate account.")}`);
  }

  // 2. Ban the user in Supabase Auth (trusted server-side, service role).
  try {
    const admin = createAdminClient();
    await admin.auth.admin.updateUserById(user.id, {
      ban_duration: "876000h", // ~100 years — effectively permanent
    });
  } catch {
    // Non-fatal: the profile is deactivated and the user will be signed out.
    // Log/monitor in production; do not leak details to the client.
  }

  // 3. Sign out (clears cookies).
  await supabase.auth.signOut();
  revalidatePath("/", "layout");
  redirect("/account-deactivated");
}
