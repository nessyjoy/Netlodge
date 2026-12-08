import Link from "next/link";
import { redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";
import { Button } from "@/components/ui/button";
import { Badge } from "@/components/ui/badge";
import {
  Card,
  CardContent,
  CardDescription,
  CardHeader,
  CardTitle,
} from "@/components/ui/card";
import { cancelBookingAction } from "./actions";
import { formatMoney } from "@/lib/utils";

export const dynamic = "force-dynamic";

const statusVariant = (s: string) =>
  s === "confirmed" ? "default" :
  s === "cancelled" || s === "expired" || s === "no_show" ? "destructive" :
  "secondary";

export default async function BookingsPage({
  searchParams,
}: {
  searchParams: Promise<{ notice?: string }>;
}) {
  const { notice } = await searchParams;
  const supabase = await createClient();
  const {
    data: { user },
  } = await supabase.auth.getUser();
  if (!user) redirect("/sign-in");

  const { data: bookings } = await supabase
    .from("bookings")
    .select("id, reference, property_id, room_type_name, rate_plan_name, check_in, check_out, nights, adults, children, currency, grand_total, status, created_at")
    .eq("guest_user_id", user.id)
    .order("created_at", { ascending: false });

  return (
    <div className="mx-auto max-w-3xl space-y-8 px-4 py-8">
      <div className="flex items-center justify-between">
        <div>
          <h1 className="text-2xl font-bold tracking-tight">My bookings</h1>
          <p className="text-sm text-muted-foreground">{(bookings ?? []).length} reservation(s)</p>
        </div>
        <Button asChild variant="outline" size="sm">
          <Link href="/search">Search &amp; book</Link>
        </Button>
      </div>

      {notice === "created" ? (
        <div className="rounded-md border border-accent/40 bg-accent/10 px-4 py-3 text-sm text-accent-foreground">
          Booking created. Complete payment within 15 minutes to confirm.
        </div>
      ) : null}

      {(bookings ?? []).length === 0 ? (
        <Card className="border-dashed">
          <CardHeader className="text-center">
            <CardTitle className="text-lg">No bookings yet</CardTitle>
            <CardDescription>Search for accommodation to make your first booking.</CardDescription>
          </CardHeader>
        </Card>
      ) : (
        <div className="space-y-4">
          {(bookings ?? []).map((b) => (
            <Card key={b.id}>
              <CardHeader>
                <div className="flex items-center justify-between">
                  <div>
                    <CardTitle className="text-lg">{b.room_type_name}</CardTitle>
                    <CardDescription>
                      {b.reference} · {b.rate_plan_name} · {b.nights} night(s)
                    </CardDescription>
                  </div>
                  <Badge variant={statusVariant(b.status)} className="capitalize">
                    {b.status.replace("_", " ")}
                  </Badge>
                </div>
              </CardHeader>
              <CardContent className="space-y-2 text-sm">
                <div className="flex justify-between">
                  <span className="text-muted-foreground">
                    {b.check_in} → {b.check_out} · {b.adults} adult(s)
                  </span>
                  <span className="font-semibold">{formatMoney(b.grand_total, b.currency)}</span>
                </div>
                {(b.status === "awaiting_payment" || b.status === "confirmed") && (
                  <form>
                    <input type="hidden" name="bookingId" value={b.id} />
                    <Button formAction={cancelBookingAction} size="sm" variant="outline" type="submit">
                      Cancel booking
                    </Button>
                  </form>
                )}
              </CardContent>
            </Card>
          ))}
        </div>
      )}
    </div>
  );
}
