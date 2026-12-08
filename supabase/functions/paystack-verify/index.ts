// ============================================================================
// Netlodge Edge Function: paystack-verify
// ============================================================================
// Verifies a Paystack transaction server-side. A browser redirect is NEVER
// treated as proof of payment.
//
// Paystack API: GET https://api.paystack.co/transaction/verify/:reference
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

  let body: { reference?: string; booking_id?: string };
  try {
    body = await req.json();
  } catch {
    return new Response(JSON.stringify({ error: "invalid_json" }), {
      status: 400, headers: { "Content-Type": "application/json" },
    });
  }

  const reference = body.reference;
  const bookingId = body.booking_id;
  if (!reference || !bookingId) {
    return new Response(JSON.stringify({ error: "reference_and_booking_id_required" }), {
      status: 400, headers: { "Content-Type": "application/json" },
    });
  }

  const { data: booking, error: bookingError } = await userClient
    .from("bookings")
    .select("id, guest_user_id")
    .eq("id", bookingId)
    .maybeSingle();

  if (bookingError || !booking || booking.guest_user_id !== user.id) {
    return new Response(JSON.stringify({ error: "booking_not_found_or_forbidden" }), {
      status: 404, headers: { "Content-Type": "application/json" },
    });
  }

  const verifyResponse = await fetch(
    `${PAYSTACK_BASE_URL}/transaction/verify/${encodeURIComponent(reference)}`,
    { headers: { "Authorization": `Bearer ${paystackSecret}` } }
  );

  if (!verifyResponse.ok) {
    const adminClient = createClient(supabaseUrl, serviceRoleKey);
    await adminClient.from("payment_reconciliation").insert({
      booking_id: bookingId,
      provider_reference: reference,
      outcome: "timeout",
      details: { http_status: verifyResponse.status },
    });
    return new Response(JSON.stringify({ error: "paystack_verify_failed", status: verifyResponse.status }), {
      status: 502, headers: { "Content-Type": "application/json" },
    });
  }

  const verifyData = await verifyResponse.json();

  if (!verifyData.status || !verifyData.data) {
    return new Response(JSON.stringify({ error: "verification_failed" }), {
      status: 400, headers: { "Content-Type": "application/json" },
    });
  }

  const tx = verifyData.data;
  if (tx.reference !== reference) {
    return new Response(JSON.stringify({ error: "provider_reference_mismatch" }), {
      status: 400, headers: { "Content-Type": "application/json" },
    });
  }

  const txStatus = tx.status;
  const txAmount = tx.amount;
  const txCurrency = tx.currency;
  const txId = tx.id;
  const txChannel = tx.channel;

  const adminClient = createClient(supabaseUrl, serviceRoleKey);

  if (txStatus !== "success") {
    await adminClient
      .from("payment_attempts")
      .update({ status: "failed", failure_reason: tx.gateway_response ?? "failed" })
      .eq("provider_reference", reference);

    await adminClient.from("payment_reconciliation").insert({
      booking_id: bookingId,
      provider_reference: reference,
      expected_amount: null,
      actual_amount: txAmount,
      actual_currency: txCurrency,
      outcome: "verified_failed",
      details: verifyData,
    });

    return new Response(JSON.stringify({
      status: "failed",
      outcome: "verified_failed",
      reference: reference,
    }), { status: 200, headers: { "Content-Type": "application/json" } });
  }

  const { data: result, error: rpcError } = await adminClient.rpc("confirm_booking_if_paid", {
    p_booking_id: bookingId,
    p_provider_reference: reference,
    p_amount: txAmount,
    p_currency: txCurrency,
    p_provider_transaction_id: txId,
    p_provider_channel: txChannel,
    p_provider_response: tx.gateway_response ?? "success",
    p_verified_by: "verify_api",
  });

  if (rpcError) {
    return new Response(JSON.stringify({ error: "confirmation_failed", message: rpcError.message }), {
      status: 500, headers: { "Content-Type": "application/json" },
    });
  }

  const row = (result ?? [])[0] ?? {};

  const paymentSucceeded = ["verified_success", "duplicate", "late_payment_hold_expired"].includes(row.outcome);
  await adminClient
    .from("payment_attempts")
    .update({ status: paymentSucceeded ? "success" : "failed" })
    .eq("provider_reference", reference);

  return new Response(JSON.stringify({
    status: paymentSucceeded ? (row.outcome === "late_payment_hold_expired" ? "payment_received_reconciliation_required" : "confirmed") : row.outcome,
    outcome: row.outcome,
    booking_status: row.booking_status,
    payment_id: row.payment_id,
    reference: reference,
  }), { status: 200, headers: { "Content-Type": "application/json" } });
});
