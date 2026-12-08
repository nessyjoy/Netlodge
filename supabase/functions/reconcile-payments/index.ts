// ============================================================================
// Netlodge Edge Function: reconcile-payments
// ============================================================================
// Reconciles payment attempts. Callable by a cron job (service_role).
// ============================================================================

import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

Deno.serve(async (req: Request) => {
  const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
  const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;

  const adminClient = createClient(supabaseUrl, serviceRoleKey);

  const { data: expiredCount } = await adminClient.rpc("release_expired_holds");

  const { data: unprocessed } = await adminClient
    .from("payment_webhook_events")
    .select("id, event_id, event_type, provider_reference")
    .eq("processed", false)
    .eq("signature_valid", true)
    .order("created_at", { ascending: true })
    .limit(50);

  const results = {
    expired_holds: expiredCount ?? 0,
    unprocessed_webhooks: unprocessed?.length ?? 0,
    details: [] as string[],
  };

  const { data: abandoned } = await adminClient
    .from("payment_attempts")
    .update({ status: "abandoned" })
    .eq("status", "initialized")
    .lt("created_at", new Date(Date.now() - 30 * 60 * 1000).toISOString())
    .select("id, provider_reference");

  if (abandoned && abandoned.length > 0) {
    results.details.push(`${abandoned.length} abandoned attempts marked`);
  }

  return new Response(JSON.stringify(results), {
    status: 200,
    headers: { "Content-Type": "application/json" },
  });
});
