// ============================================================================
// Netlodge Edge Function: paystack-initiate
// ============================================================================
// Initializes a Paystack transaction for a booking. The amount is loaded from
// the database (booking grand_total) — NEVER from the client request body.
//
// Paystack API: POST https://api.paystack.co/transaction/initialize
// Required fields: email, amount (subunit), reference, currency, callback_url
//
// Secrets: PAYSTACK_SECRET_KEY (from Supabase Vault / Edge Function env)
// ============================================================================

import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const PAYSTACK_BASE_URL = "https://api.paystack.co";

Deno.serve(async (req: Request) => {
  if (req.method !== "POST") {
    return new Response(JSON.stringify({ error: "method_not_allowed" }), {
      status: 405,
      headers: { "Content-Type": "application/json" },
    });
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
  const supabaseKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
  const paystackSecret = Deno.env.get("PAYSTACK_SECRET_KEY");

  if (!paystackSecret) {
    return new Response(JSON.stringify({ error: "paystack_not_configured" }), {
      status: 500,
      headers: { "Content-Type": "application/json" },
    });
  }

  const authHeader = req.headers.get("Authorization") ?? "";
  const jwt = authHeader.replace("Bearer ", "");

  const supabase = createClient(supabaseUrl, supabaseKey, {
    global: { headers: { Authorization: `Bearer ${jwt}` } },
  });

  const { data: { user }, error: authError } = await supabase.auth.getUser();
  if (!user || authError) {
    return new Response(JSON.stringify({ error: "unauthenticated" }), {
      status: 401,
      headers: { "Content-Type": "application/json" },
    });
  }

  let body: { booking_id?: string };
  try {
    body = await req.json();
  } catch {
    return new Response(JSON.stringify({ error: "invalid_json" }), {
      status: 400,
      headers: { "Content-Type": "application/json" },
    });
  }

  const bookingId = body.booking_id;
  if (!bookingId) {
    return new Response(JSON.stringify({ error: "booking_id_required" }), {
      status: 400,
      headers: { "Content-Type": "application/json" },
    });
  }

  const { data: booking, error: bookingError } = await supabase
    .from("bookings")
    .select("id, reference, status, grand_total, currency, guest_user_id, hold_expires_at, room_type_name, check_in, check_out")
    .eq("id", bookingId)
    .maybeSingle();

  if (!booking || bookingError) {
    return new Response(JSON.stringify({ error: "booking_not_found" }), {
      status: 404,
      headers: { "Content-Type": "application/json" },
    });
  }

  if (booking.guest_user_id !== user.id) {
    return new Response(JSON.stringify({ error: "forbidden_booking_owner_required" }), {
      status: 403, headers: { "Content-Type": "application/json" },
    });
  }

  if (booking.status !== "awaiting_payment") {
    return new Response(JSON.stringify({ error: "booking_not_awaiting_payment", status: booking.status }), {
      status: 409,
      headers: { "Content-Type": "application/json" },
    });
  }

  if (booking.hold_expires_at && new Date(booking.hold_expires_at) < new Date()) {
    return new Response(JSON.stringify({ error: "hold_expired" }), {
      status: 409,
      headers: { "Content-Type": "application/json" },
    });
  }

  const paymentRef = `NL-${booking.reference}-${crypto.randomUUID().slice(0, 8)}`;

  const { data: profile } = await supabase
    .from("profiles")
    .select("email, account_status")
    .eq("id", user.id)
    .maybeSingle();

  if (!profile || profile.account_status !== "active") {
    return new Response(JSON.stringify({ error: "account_inactive" }), {
      status: 403, headers: { "Content-Type": "application/json" },
    });
  }
  const customerEmail = profile.email ?? user.email;
  if (!customerEmail) {
    return new Response(JSON.stringify({ error: "verified_email_required" }), {
      status: 400, headers: { "Content-Type": "application/json" },
    });
  }

  const paystackResponse = await fetch(`${PAYSTACK_BASE_URL}/transaction/initialize`, {
    method: "POST",
    headers: {
      "Authorization": `Bearer ${paystackSecret}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify({
      email: customerEmail,
      amount: booking.grand_total,
      currency: booking.currency,
      reference: paymentRef,
      callback_url: `${Deno.env.get("APP_URL") ?? ""}/bookings/${bookingId}/payment/callback`,
      metadata: JSON.stringify({
        booking_id: bookingId,
        booking_reference: booking.reference,
        custom_fields: [
          { display_name: "Booking", variable_name: "booking", value: booking.reference },
          { display_name: "Room", variable_name: "room", value: booking.room_type_name },
        ],
      }),
    }),
  });

  const paystackData = await paystackResponse.json();

  if (!paystackResponse.ok || !paystackData.status) {
    return new Response(JSON.stringify({
      error: "paystack_init_failed",
      message: paystackData.message ?? "Paystack initialization failed",
    }), {
      status: 502,
      headers: { "Content-Type": "application/json" },
    });
  }

  const adminClient = createClient(supabaseUrl, supabaseKey);

  const { error: attemptError } = await adminClient
    .from("payment_attempts")
    .insert({
      booking_id: bookingId,
      provider_reference: paymentRef,
      amount: booking.grand_total,
      currency: booking.currency,
      status: "initialized",
      authorization_url: paystackData.data.authorization_url,
      access_code: paystackData.data.access_code,
      paystack_response: paystackData,
    });

  if (attemptError) {
    return new Response(JSON.stringify({ error: "payment_attempt_persistence_failed" }), {
      status: 500, headers: { "Content-Type": "application/json" },
    });
  }

  return new Response(JSON.stringify({
    authorization_url: paystackData.data.authorization_url,
    reference: paymentRef,
    amount: booking.grand_total,
    currency: booking.currency,
  }), {
    status: 200,
    headers: { "Content-Type": "application/json" },
  });
});
