"use server";

import { revalidatePath } from "next/cache";
import { redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";

/**
 * Create a booking via the create_booking() RPC.
 *
 * Generates a UUID idempotency key so a network-retried request does not
 * create a duplicate booking. The price is recalculated server-side inside
 * the function — the client never sets the price.
 */
export async function createBookingAction(formData: FormData) {
  const supabase = await createClient();
  const {
    data: { user },
  } = await supabase.auth.getUser();
  if (!user) redirect("/sign-in");

  const propertyId = String(formData.get("propertyId") ?? "");
  const roomTypeId = String(formData.get("roomTypeId") ?? "");
  const ratePlanId = String(formData.get("ratePlanId") ?? "");
  const checkIn = String(formData.get("checkIn") ?? "");
  const checkOut = String(formData.get("checkOut") ?? "");
  const adults = Number(formData.get("adults") ?? 2);
  const children = Number(formData.get("children") ?? 0);
  const guestName = String(formData.get("guestName") ?? user.email ?? "");
  const guestEmail = String(formData.get("guestEmail") ?? user.email ?? "");
  const guestPhone = String(formData.get("guestPhone") ?? "");
  const idempotencyKey = crypto.randomUUID();

  const { data, error } = await supabase.rpc("create_booking", {
    p_idempotency_key: idempotencyKey,
    p_property_id: propertyId,
    p_room_type_id: roomTypeId,
    p_rate_plan_id: ratePlanId,
    p_check_in: checkIn,
    p_check_out: checkOut,
    p_adults: adults,
    p_children: children,
    p_discount_code: null,
    p_guest_name: guestName,
    p_guest_email: guestEmail,
    p_guest_phone: guestPhone || null,
    p_hold_ttl_minutes: 15,
  });

  if (error) {
    redirect(`/search?propertyId=${propertyId}&error=${encodeURIComponent(error.message)}`);
  }

  const row = (data ?? []) as Array<{ booking_id: string; errors: string[] }>;
  const result = row[0];
  if (result?.errors && result.errors.length > 0) {
    redirect(`/search?propertyId=${propertyId}&error=${encodeURIComponent(result.errors.join("; "))}`);
  }
  if (result?.booking_id) {
    revalidatePath("/bookings");
    redirect(`/bookings?notice=created`);
  }
  redirect(`/search?propertyId=${propertyId}&error=${encodeURIComponent("Could not create booking.")}`);
}
