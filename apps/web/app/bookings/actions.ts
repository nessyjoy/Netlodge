"use server";

import { revalidatePath } from "next/cache";
import { redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";

/** Cancel a booking (guest or authorized staff). */
export async function cancelBookingAction(formData: FormData) {
  const supabase = await createClient();
  const bookingId = String(formData.get("bookingId") ?? "");
  const { error } = await supabase.rpc("cancel_booking", {
    p_booking_id: bookingId,
    p_reason: "Cancelled by user",
  });
  if (error) {
    redirect(`/bookings?error=${encodeURIComponent(error.message)}`);
  }
  revalidatePath("/bookings");
  redirect("/bookings");
}
