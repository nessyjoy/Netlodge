// ============================================================================
// Netlodge Edge Function: process-refund
// ============================================================================
// Calls the Paystack Refund API: POST https://api.paystack.co/refund
// Body: { transaction (ref), amount (subunit), currency, merchant_note, customer_note }
// ============================================================================

import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const PAYSTACK_BASE_URL = "https://api.paystack.co";

Deno.serve(async (req: Request) => {
  if (req.method !== "POST") {
    return new Response(JSON.stringify({ error: "method_not_allowed" }), {
      status: 405, headers: { "Content-Type": "application/json" },
    });
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
  const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
  const paystackSecret = Deno.env.get("PAYSTACK_SECRET_KEY");

  if (!paystackSecret) {
    return new Response(JSON.stringify({ error: "paystack_not_configured" }), {
      status: 500, headers: { "Content-Type": "application/json" },
    });
  }

  const authHeader = req.headers.get("Authorization") ?? "";
  const jwt = authHeader.replace("Bearer ", "");

  const userClient = createClient(supabaseUrl, serviceRoleKey, {
    global: { headers: { Authorization: `Bearer ${jwt}` } },
  });

  const { data: { user } } = await userClient.auth.getUser();
  if (!user) {
    return new Response(JSON.stringify({ error: "unauthenticated" }), {
      status: 401, headers: { "Content-Type": "application/json" },
    });
  }

  let body: { payment_id?: string; amount?: number; customer_note?: string; merchant_note?: string };
  try { body = await req.json(); } catch {
    return new Response(JSON.stringify({ error: "invalid_json" }), {
      status: 400, headers: { "Content-Type": "application/json" },
    });
  }

  if (!body.payment_id || !body.amount) {
    return new Response(JSON.stringify({ error: "payment_id_and_amount_required" }), {
      status: 400, headers: { "Content-Type": "application/json" },
    });
  }

  const adminClient = createClient(supabaseUrl, serviceRoleKey);

  // Call process_refund() — handles authorization, ledger posting, operator
  // balance update, and booking cancellation.
  const { data: refundResult, error: refundError } = await adminClient.rpc("process_refund", {
    p_payment_id: body.payment_id,
    p_amount: body.amount,
    p_customer_note: body.customer_note ?? null,
    p_merchant_note: body.merchant_note ?? null,
  });

  if (refundError) {
    return new Response(JSON.stringify({ error: "refund_failed", message: refundError.message }), {
      status: 500, headers: { "Content-Type": "application/json" },
    });
  }

  const row = (refundResult ?? [])[0] ?? {};
  if (row.status === "failed") {
    return new Response(JSON.stringify({ error: row.error }), {
      status: 400, headers: { "Content-Type": "application/json" },
    });
  }

  // Call the Paystack Refund API.
  const { data: payment } = await adminClient
    .from("payments")
    .select("provider_reference, amount, currency")
    .eq("id", body.payment_id)
    .maybeSingle();

  if (!payment) {
    return new Response(JSON.stringify({ error: "payment_not_found" }), {
      status: 404, headers: { "Content-Type": "application/json" },
    });
  }

  const refundResponse = await fetch(`${PAYSTACK_BASE_URL}/refund`, {
    method: "POST",
    headers: {
      "Authorization": `Bearer ${paystackSecret}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify({
      transaction: payment.provider_reference,
      amount: body.amount,
      currency: payment.currency,
      merchant_note: body.merchant_note ?? "Refund processed by Netlodge",
      customer_note: body.customer_note ?? "Your booking has been refunded",
    }),
  });

  const refundData = await refundResponse.json();

  if (!refundResponse.ok || !refundData.status) {
    await adminClient
      .from("refunds")
      .update({ status: "failed", failure_reason: refundData.message ?? "Paystack refund failed" })
      .eq("id", row.refund_id);
    return new Response(JSON.stringify({
      error: "paystack_refund_failed",
      message: refundData.message,
      refund_id: row.refund_id,
    }), { status: 502, headers: { "Content-Type": "application/json" } });
  }

  await adminClient
    .from("refunds")
    .update({ provider_refund_id: refundData.data.id, processed_at: new Date().toISOString() })
    .eq("id", row.refund_id);

  return new Response(JSON.stringify({
    refund_id: row.refund_id,
    status: "processed",
    paystack_refund_id: refundData.data.id,
    paystack_refund_status: refundData.data.status,
    amount: body.amount,
  }), { status: 200, headers: { "Content-Type": "application/json" } });
});
