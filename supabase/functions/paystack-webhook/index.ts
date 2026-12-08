// ============================================================================
// Netlodge Edge Function: paystack-webhook
// ============================================================================
// Receives Paystack webhook events. Verifies the HMAC-SHA512 signature against
// the EXACT RAW request body. Stores every event (verified or not). Processes
// only verified, non-duplicate events.
//
// verify_jwt = false (authenticated by Paystack signature, not Supabase JWT)
// ============================================================================

import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

Deno.serve(async (req: Request) => {
  if (req.method !== "POST") {
    return new Response("Method Not Allowed", { status: 405 });
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
  const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
  const paystackSecret = Deno.env.get("PAYSTACK_SECRET_KEY");

  if (!paystackSecret) {
    return new Response("Server not configured", { status: 500 });
  }

  const rawBodyBytes = new Uint8Array(await req.arrayBuffer());
  const rawBodyText = new TextDecoder().decode(rawBodyBytes);

  const signature = req.headers.get("x-paystack-signature") ??
                    req.headers.get("Paystack-Signature");

  if (!signature) {
    return new Response("Missing signature", { status: 401 });
  }

  let signatureValid = false;

  if (signature.includes("=") && signature.includes(",")) {
    // v2 format: t=<timestamp>,v1=<signature>
    const parts = signature.split(",");
    const tPart = parts.find((p) => p.startsWith("t="));
    const v1Part = parts.find((p) => p.startsWith("v1="));
    if (tPart && v1Part) {
      const t = parseInt(tPart.slice(2));
      const v1 = v1Part.slice(3);
      const nowSec = Math.floor(Date.now() / 1000);
      if (Math.abs(nowSec - t) <= 300) {
        const key = await crypto.subtle.importKey(
          "raw",
          new TextEncoder().encode(paystackSecret),
          { name: "HMAC", hash: "SHA-512" },
          false,
          ["sign"]
        );
        const computedSig = await crypto.subtle.sign(
          "HMAC",
          key,
          new TextEncoder().encode(`${t}.${rawBodyText}`)
        );
        const computedHex = Array.from(new Uint8Array(computedSig))
          .map((b) => b.toString(16).padStart(2, "0")).join("");
        signatureValid = timingSafeEqualHex(computedHex, v1);
      }
    }
  } else {
    // Legacy format: HMAC-SHA512 of the raw body
    const key = await crypto.subtle.importKey(
      "raw",
      new TextEncoder().encode(paystackSecret),
      { name: "HMAC", hash: "SHA-512" },
      false,
      ["sign"]
    );
    const computedSig = await crypto.subtle.sign("HMAC", key, rawBodyBytes);
    const computedHex = Array.from(new Uint8Array(computedSig))
      .map((b) => b.toString(16).padStart(2, "0")).join("");
    signatureValid = timingSafeEqualHex(computedHex, signature);
  }

  if (!signatureValid) {
    try {
      const payload = JSON.parse(rawBodyText);
      const adminClient = createClient(supabaseUrl, serviceRoleKey);
      await adminClient.rpc("record_webhook_event", {
        p_event_id: payload?.event ? `${payload.event}-${payload?.data?.id ?? Date.now()}` : `invalid-${Date.now()}`,
        p_event_type: payload?.event ?? "unknown",
        p_provider_reference: payload?.data?.reference ?? null,
        p_raw_payload: payload,
        p_signature_valid: false,
      });
    } catch {}
    return new Response("Invalid signature", { status: 401 });
  }

  let payload: { event: string; data: { id: number; reference: string; amount: number; currency: string; status: string; gateway_response?: string; channel?: string } };
  try {
    payload = JSON.parse(rawBodyText);
  } catch {
    return new Response("Invalid JSON", { status: 400 });
  }

  const eventType = payload.event;
  const eventData = payload.data;
  const eventId = `${eventType}-${eventData.id}`;

  const adminClient = createClient(supabaseUrl, serviceRoleKey);

  const { data: isNew, error: recordError } = await adminClient.rpc("record_webhook_event", {
    p_event_id: eventId,
    p_event_type: eventType,
    p_provider_reference: eventData.reference,
    p_raw_payload: payload,
    p_signature_valid: true,
  });

  if (recordError) {
    return new Response("Internal error", { status: 500 });
  }

  if (!isNew) {
    return new Response("OK (duplicate)", { status: 200 });
  }

  if (eventType === "charge.success") {
    const { data: attempt } = await adminClient
      .from("payment_attempts")
      .select("booking_id")
      .eq("provider_reference", eventData.reference)
      .maybeSingle();

    if (!attempt) {
      await adminClient.from("payment_reconciliation").insert({
        provider_reference: eventData.reference,
        actual_amount: eventData.amount,
        actual_currency: eventData.currency,
        outcome: "unmatched_reference",
        details: payload,
      });
      await adminClient.from("payment_webhook_events")
        .update({ processed: true, processed_at: new Date().toISOString() })
        .eq("event_id", eventId);
      return new Response("OK (unmatched)", { status: 200 });
    }

    const { data: confirmation, error: confirmError } = await adminClient.rpc("confirm_booking_if_paid", {
      p_booking_id: attempt.booking_id,
      p_provider_reference: eventData.reference,
      p_amount: eventData.amount,
      p_currency: eventData.currency,
      p_provider_transaction_id: eventData.id,
      p_provider_channel: eventData.channel,
      p_provider_response: eventData.gateway_response ?? "success",
      p_verified_by: "webhook",
    });

    if (confirmError) {
      await adminClient.from("payment_webhook_events")
        .update({ processed: true, processed_at: new Date().toISOString(), processing_error: confirmError.message })
        .eq("event_id", eventId);
      return new Response("OK (error)", { status: 200 });
    }

    const confirmationRow = (confirmation ?? [])[0] ?? {};
    const paymentSucceeded = ["verified_success", "duplicate", "late_payment_hold_expired"].includes(confirmationRow.outcome);
    await adminClient.from("payment_attempts")
      .update({ status: paymentSucceeded ? "success" : "failed", failure_reason: paymentSucceeded ? null : `verification outcome: ${confirmationRow.outcome ?? "unknown"}` })
      .eq("provider_reference", eventData.reference);

    await adminClient.from("payment_webhook_events")
      .update({ processed: true, processed_at: new Date().toISOString(), processing_error: paymentSucceeded ? null : `verification outcome: ${confirmationRow.outcome ?? "unknown"}` })
      .eq("event_id", eventId);

  } else if (eventType === "charge.failed") {
    await adminClient.from("payment_attempts")
      .update({ status: "failed", failure_reason: eventData.gateway_response ?? "failed" })
      .eq("provider_reference", eventData.reference);

    const { data: attempt } = await adminClient
      .from("payment_attempts")
      .select("booking_id")
      .eq("provider_reference", eventData.reference)
      .maybeSingle();

    if (attempt) {
      await adminClient.from("payment_reconciliation").insert({
        booking_id: attempt.booking_id,
        provider_reference: eventData.reference,
        actual_amount: eventData.amount,
        actual_currency: eventData.currency,
        outcome: "verified_failed",
        details: payload,
      });
    }

    await adminClient.from("payment_webhook_events")
      .update({ processed: true, processed_at: new Date().toISOString() })
      .eq("event_id", eventId);
  }

  return new Response("OK", { status: 200 });
});

function timingSafeEqualHex(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  const encoder = new TextEncoder();
  const bufA = encoder.encode(a.toLowerCase());
  const bufB = encoder.encode(b.toLowerCase());
  let result = 0;
  for (let i = 0; i < bufA.length; i++) {
    result |= bufA[i] ^ bufB[i];
  }
  return result === 0;
}
