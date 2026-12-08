// ============================================================================
// Netlodge Edge Function: process-refund
// ============================================================================
// Requests a refund from Paystack first. Financial ledger/balance changes are
// finalized only after Paystack reports the refund as processed/successful.
// ============================================================================

import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const PAYSTACK_BASE_URL = "https://api.paystack.co";
const JSON_HEADERS = { "Content-Type": "application/json" };

Deno.serve(async (req: Request) => {
  if (req.method !== "POST") {
    return new Response(JSON.stringify({ error: "method_not_allowed" }), {
      status: 405, headers: JSON_HEADERS,
    });
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const paystackSecret = Deno.env.get("PAYSTACK_SECRET_KEY");

  if (!supabaseUrl || !serviceRoleKey || !paystackSecret) {
    return new Response(JSON.stringify({ error: "server_not_configured" }), {
      status: 500, headers: JSON_HEADERS,
    });
  }

  const authHeader = req.headers.get("Authorization") ?? "";
  const jwt = authHeader.replace(/^Bearer\s+/i, "");
  if (!jwt) {
    return new Response(JSON.stringify({ error: "unauthenticated" }), {
      status: 401, headers: JSON_HEADERS,
    });
  }

  const userClient = createClient(supabaseUrl, serviceRoleKey, {
    global: { headers: { Authorization: `Bearer ${jwt}` } },
  });
  const { data: { user }, error: authError } = await userClient.auth.getUser();
  if (!user || authError) {
    return new Response(JSON.stringify({ error: "unauthenticated" }), {
      status: 401, headers: JSON_HEADERS,
    });
  }

  let body: {
    payment_id?: string;
    amount?: number;
    customer_note?: string;
    merchant_note?: string;
  };
  try {
    body = await req.json();
  } catch {
    return new Response(JSON.stringify({ error: "invalid_json" }), {
      status: 400, headers: JSON_HEADERS,
    });
  }

  if (!body.payment_id || !Number.isSafeInteger(body.amount) || (body.amount ?? 0) <= 0) {
    return new Response(JSON.stringify({ error: "payment_id_and_positive_integer_amount_required" }), {
      status: 400, headers: JSON_HEADERS,
    });
  }

  const adminClient = createClient(supabaseUrl, serviceRoleKey);

  // Creates a pending refund request and enforces the caller's permission.
  // No ledger or balance mutation happens until Paystack confirms completion.
  const { data: refundResult, error: refundError } = await adminClient.rpc("process_refund", {
    p_payment_id: body.payment_id,
    p_amount: body.amount,
    p_customer_note: body.customer_note ?? null,
    p_merchant_note: body.merchant_note ?? null,
    p_requested_by: user.id,
  });

  if (refundError) {
    return new Response(JSON.stringify({ error: "refund_request_failed", message: refundError.message }), {
      status: 500, headers: JSON_HEADERS,
    });
  }

  const row = (refundResult ?? [])[0] ?? {};
  if (row.status === "failed" || !row.refund_id) {
    return new Response(JSON.stringify({ error: row.error ?? "refund_request_rejected" }), {
      status: 400, headers: JSON_HEADERS,
    });
  }

  const { data: payment, error: paymentError } = await adminClient
    .from("payments")
    .select("provider_reference, amount, currency")
    .eq("id", body.payment_id)
    .maybeSingle();

  if (!payment || paymentError) {
    await adminClient.from("refunds")
      .update({ status: "failed", failure_reason: "payment_not_found" })
      .eq("id", row.refund_id);
    return new Response(JSON.stringify({ error: "payment_not_found" }), {
      status: 404, headers: JSON_HEADERS,
    });
  }

  let refundResponse: Response;
  try {
    refundResponse = await fetch(`${PAYSTACK_BASE_URL}/refund`, {
      method: "POST",
      headers: {
        "Authorization": `Bearer ${paystackSecret}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({
        transaction: payment.provider_reference,
        amount: body.amount,
        currency: payment.currency,
        merchant_note: body.merchant_note ?? "Refund requested by Netlodge",
        customer_note: body.customer_note ?? "Your booking refund has been requested",
      }),
    });
  } catch {
    await adminClient.from("refunds")
      .update({ failure_reason: "Paystack request outcome unknown; reconcile before retrying" })
      .eq("id", row.refund_id);
    return new Response(JSON.stringify({
      error: "paystack_outcome_unknown",
      status: "pending_reconciliation",
      refund_id: row.refund_id,
    }), { status: 202, headers: JSON_HEADERS });
  }

  const refundData = await refundResponse.json().catch(() => null);
  if (!refundResponse.ok || !refundData?.status || !refundData?.data?.id) {
    await adminClient.from("refunds")
      .update({ status: "failed", failure_reason: refundData?.message ?? "Paystack refund request failed" })
      .eq("id", row.refund_id);
    return new Response(JSON.stringify({
      error: "paystack_refund_failed",
      message: refundData?.message ?? "Paystack refund request failed",
      refund_id: row.refund_id,
    }), { status: 502, headers: JSON_HEADERS });
  }

  const providerStatus = String(refundData.data.status ?? "pending").toLowerCase();
  if (providerStatus === "processed" || providerStatus === "success") {
    const { data: completion, error: completionError } = await adminClient.rpc(
      "complete_refund_after_provider_success",
      {
        p_refund_id: row.refund_id,
        p_provider_refund_id: refundData.data.id,
        p_provider_status: providerStatus,
      },
    );

    if (completionError) {
      // Paystack has confirmed the refund, but local accounting needs retry/reconciliation.
      await adminClient.from("refunds")
        .update({ provider_refund_id: refundData.data.id })
        .eq("id", row.refund_id);
      return new Response(JSON.stringify({
        refund_id: row.refund_id,
        status: "provider_confirmed_reconciliation_required",
        message: completionError.message,
        paystack_refund_id: refundData.data.id,
      }), { status: 202, headers: JSON_HEADERS });
    }

    return new Response(JSON.stringify({
      refund_id: row.refund_id,
      status: completion?.[0]?.status ?? "processed",
      paystack_refund_id: refundData.data.id,
      amount: body.amount,
    }), { status: 200, headers: JSON_HEADERS });
  }

  // Paystack accepted the request but has not yet confirmed final settlement.
  await adminClient.from("refunds")
    .update({ provider_refund_id: refundData.data.id })
    .eq("id", row.refund_id);

  return new Response(JSON.stringify({
    refund_id: row.refund_id,
    status: "pending",
    paystack_refund_id: refundData.data.id,
    paystack_refund_status: providerStatus,
    amount: body.amount,
  }), { status: 202, headers: JSON_HEADERS });
});
