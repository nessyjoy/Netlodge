import { createClient as supabaseCreateClient } from "@supabase/supabase-js";

/**
 * SERVER-ONLY Supabase client using the service-role key.
 *
 * This bypasses RLS. It must NEVER be imported in a client component or
 * bundled for the browser. Use it only for trusted server-side admin
 * operations (e.g. banning a user after account deactivation).
 *
 * The service-role key is read from SUPABASE_SERVICE_ROLE_KEY (server env),
 * never from a NEXT_PUBLIC_* variable.
 */
export function createAdminClient() {
  const url = process.env.NEXT_PUBLIC_SUPABASE_URL;
  const serviceRoleKey = process.env.SUPABASE_SERVICE_ROLE_KEY;

  if (!url || !serviceRoleKey) {
    throw new Error(
      "Missing NEXT_PUBLIC_SUPABASE_URL or SUPABASE_SERVICE_ROLE_KEY.",
    );
  }

  return supabaseCreateClient(url, serviceRoleKey, {
    auth: {
      autoRefreshToken: false,
      persistSession: false,
    },
  });
}
