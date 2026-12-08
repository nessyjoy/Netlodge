import { redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";
import { Button } from "@/components/ui/button";
import {
  Card,
  CardContent,
  CardDescription,
  CardHeader,
  CardTitle,
} from "@/components/ui/card";
import { Badge } from "@/components/ui/badge";
import { formatMoney } from "@/lib/utils";
import { ArrowLeft, CreditCard, Loader2 } from "lucide-react";
import Link from "next/link";

export const dynamic = "force-dynamic";

export default async function PaymentPage({
  params,
}: {
  params: Promise<{ bookingId: string }>;
}) {
  const { bookingId } = await params;
  const supabase = await createClient();
  const {
    data: { user },
  } = await supabase.auth.getUser();
  if (!user) redirect("/sign-in");

  const { data: booking } = await supabase
    .from("bookings")
    .select("id, reference, status, grand_total, currency, room_type_name, check_in, check_out, nights, hold_expires_at")
    .eq("id", bookingId)
    .maybeSingle();

  if (!booking) {
    return (
      <Card>
        <CardHeader>
          <CardTitle className="text-lg">Booking not found</CardTitle>
        </CardHeader>
      </Card>
    );
  }

  const isAwaiting = booking.status === "awaiting_payment";
  const holdExpired = booking.hold_expires_at && new Date(booking.hold_expires_at) < new Date();

  return (
    <div className="mx-auto max-w-md space-y-6 px-4 py-8">
      <Link
        href="/bookings"
        className="inline-flex items-center gap-1 text-sm text-muted-foreground hover:underline"
      >
        <ArrowLeft className="h-3 w-3" /> Back to bookings
      </Link>

      <div>
        <h1 className="text-2xl font-bold tracking-tight">Payment</h1>
        <p className="text-sm text-muted-foreground">{booking.reference}</p>
      </div>

      <Card>
        <CardHeader>
          <CardTitle className="text-lg">Booking summary</CardTitle>
        </CardHeader>
        <CardContent className="space-y-2 text-sm">
          <div className="flex justify-between">
            <span className="text-muted-foreground">Room</span>
            <span>{booking.room_type_name}</span>
          </div>
          <div className="flex justify-between">
            <span className="text-muted-foreground">Dates</span>
            <span>{booking.check_in} → {booking.check_out} ({booking.nights} nights)</span>
          </div>
          <div className="flex justify-between border-t pt-2">
            <span className="font-medium">Total</span>
            <span className="font-bold">{formatMoney(booking.grand_total, booking.currency)}</span>
          </div>
          <div className="flex justify-between">
            <span className="text-muted-foreground">Status</span>
            <Badge variant={isAwaiting ? "secondary" : "default"} className="capitalize">
              {booking.status.replace("_", " ")}
            </Badge>
          </div>
        </CardContent>
      </Card>

      {isAwaiting && !holdExpired ? (
        <Card>
          <CardHeader>
            <CardTitle className="text-lg flex items-center gap-2">
              <CreditCard className="h-5 w-5" /> Pay with Paystack
            </CardTitle>
            <CardDescription>
              You will be redirected to Paystack's secure checkout. The amount
              is loaded from your booking — it cannot be changed.
            </CardDescription>
          </CardHeader>
          <CardContent>
            <form action={async () => {
              "use server";
              const supabase = await createClient();
              const { data: { user } } = await supabase.auth.getUser();
              if (!user) redirect("/sign-in");
              const session = (await supabase.auth.getSession()).data.session;
              const supabaseUrl = process.env.NEXT_PUBLIC_SUPABASE_URL;
              const res = await fetch(`${supabaseUrl}/functions/v1/paystack-initiate`, {
                method: "POST",
                headers: {
                  "Content-Type": "application/json",
                  "Authorization": `Bearer ${session?.access_token ?? ""}`,
                },
                body: JSON.stringify({ booking_id: bookingId }),
              });
              const data = await res.json();
              if (data.authorization_url) {
                redirect(data.authorization_url);
              }
              redirect(`/bookings/${bookingId}/payment?error=${encodeURIComponent(data.error ?? "init_failed")}`);
            }}>
              <Button type="submit" className="w-full">
                Pay {formatMoney(booking.grand_total, booking.currency)}
              </Button>
            </form>
          </CardContent>
        </Card>
      ) : isAwaiting && holdExpired ? (
        <Card className="border-destructive/30">
          <CardHeader>
            <CardTitle className="text-lg text-destructive">Hold expired</CardTitle>
            <CardDescription>
              Your booking hold has expired. Please search for availability and
              create a new booking.
            </CardDescription>
          </CardHeader>
        </Card>
      ) : (
        <Card>
          <CardHeader>
            <CardTitle className="text-lg">Payment complete</CardTitle>
            <CardDescription>
              This booking is {booking.status.replace("_", " ")}.
            </CardDescription>
          </CardHeader>
        </Card>
      )}
    </div>
  );
}
