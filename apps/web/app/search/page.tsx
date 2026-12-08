import Link from "next/link";
import { redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Badge } from "@/components/ui/badge";
import {
  Card,
  CardContent,
  CardDescription,
  CardHeader,
  CardTitle,
} from "@/components/ui/card";
import { createBookingAction } from "./actions";
import { formatMoney } from "@/lib/utils";

export const dynamic = "force-dynamic";

export default async function SearchPage({
  searchParams,
}: {
  searchParams: Promise<{
    propertyId?: string;
    checkIn?: string;
    checkOut?: string;
    adults?: string;
    error?: string;
  }>;
}) {
  const sp = await searchParams;
  const supabase = await createClient();
  const {
    data: { user },
  } = await supabase.auth.getUser();
  if (!user) redirect("/sign-in");

  const checkIn = sp.checkIn ?? "";
  const checkOut = sp.checkOut ?? "";
  const adults = Number(sp.adults ?? 2);

  let results: Array<{
    room_type_id: string;
    room_type_name: string;
    rate_plan_id: string;
    rate_plan_name: string;
    available_units: number;
    grand_total: number;
    currency: string;
  }> = [];

  if (sp.propertyId && checkIn && checkOut) {
    const { data } = await supabase.rpc("search_availability", {
      p_property_id: sp.propertyId,
      p_check_in: checkIn,
      p_check_out: checkOut,
      p_adults: adults,
      p_children: 0,
    });
    results = (data ?? []) as typeof results;
  }

  return (
    <div className="mx-auto max-w-3xl space-y-8 px-4 py-8">
      <div>
        <h1 className="text-2xl font-bold tracking-tight">Search availability</h1>
        <p className="text-sm text-muted-foreground">
          Enter a property ID and dates to find available accommodation.
        </p>
      </div>

      {sp.error ? (
        <div className="rounded-md border border-destructive/40 bg-destructive/10 px-4 py-3 text-sm text-destructive">
          {decodeURIComponent(sp.error)}
        </div>
      ) : null}

      <Card>
        <CardHeader>
          <CardTitle className="text-lg">Search</CardTitle>
        </CardHeader>
        <CardContent>
          <form className="grid gap-4 sm:grid-cols-2">
            <div className="space-y-1 sm:col-span-2">
              <Label htmlFor="propertyId" className="text-xs">Property ID</Label>
              <Input id="propertyId" name="propertyId" defaultValue={sp.propertyId ?? ""} placeholder="uuid" />
            </div>
            <div className="space-y-1">
              <Label htmlFor="checkIn" className="text-xs">Check-in</Label>
              <Input id="checkIn" name="checkIn" type="date" defaultValue={checkIn} />
            </div>
            <div className="space-y-1">
              <Label htmlFor="checkOut" className="text-xs">Check-out</Label>
              <Input id="checkOut" name="checkOut" type="date" defaultValue={checkOut} />
            </div>
            <div className="space-y-1">
              <Label htmlFor="adults" className="text-xs">Adults</Label>
              <Input id="adults" name="adults" type="number" defaultValue={adults} min={1} />
            </div>
            <div className="flex items-end">
              <Button type="submit" formAction={async (formData: FormData) => {
                "use server";
                const p = String(formData.get("propertyId") ?? "");
                const ci = String(formData.get("checkIn") ?? "");
                const co = String(formData.get("checkOut") ?? "");
                const a = String(formData.get("adults") ?? "2");
                redirect(`/search?propertyId=${p}&checkIn=${ci}&checkOut=${co}&adults=${a}`);
              }}>Search</Button>
            </div>
          </form>
        </CardContent>
      </Card>

      {results.length > 0 ? (
        <div className="space-y-4">
          <h2 className="text-lg font-semibold">{results.length} available option(s)</h2>
          {results.map((r) => (
            <Card key={r.rate_plan_id}>
              <CardHeader>
                <div className="flex items-center justify-between">
                  <div>
                    <CardTitle className="text-lg">{r.room_type_name}</CardTitle>
                    <CardDescription>{r.rate_plan_name} · {r.available_units} available</CardDescription>
                  </div>
                  <Badge variant="default">
                    {formatMoney(r.grand_total, r.currency)} total
                  </Badge>
                </div>
              </CardHeader>
              <CardContent>
                <form className="space-y-3">
                  <input type="hidden" name="propertyId" value={sp.propertyId} />
                  <input type="hidden" name="roomTypeId" value={r.room_type_id} />
                  <input type="hidden" name="ratePlanId" value={r.rate_plan_id} />
                  <input type="hidden" name="checkIn" value={checkIn} />
                  <input type="hidden" name="checkOut" value={checkOut} />
                  <input type="hidden" name="adults" value={adults} />
                  <div className="grid gap-3 sm:grid-cols-3">
                    <div className="space-y-1">
                      <Label htmlFor={`gn-${r.rate_plan_id}`} className="text-xs">Guest name</Label>
                      <Input id={`gn-${r.rate_plan_id}`} name="guestName" defaultValue={user.email ?? ""} />
                    </div>
                    <div className="space-y-1">
                      <Label htmlFor={`ge-${r.rate_plan_id}`} className="text-xs">Email</Label>
                      <Input id={`ge-${r.rate_plan_id}`} name="guestEmail" type="email" defaultValue={user.email ?? ""} />
                    </div>
                    <div className="space-y-1">
                      <Label htmlFor={`gp-${r.rate_plan_id}`} className="text-xs">Phone</Label>
                      <Input id={`gp-${r.rate_plan_id}`} name="guestPhone" placeholder="+234…" />
                    </div>
                  </div>
                  <Button formAction={createBookingAction} type="submit">Book now</Button>
                </form>
              </CardContent>
            </Card>
          ))}
        </div>
      ) : sp.propertyId && checkIn && checkOut ? (
        <Card className="border-dashed">
          <CardHeader>
            <CardTitle className="text-lg">No availability</CardTitle>
            <CardDescription>No rooms available for the selected dates.</CardDescription>
          </CardHeader>
        </Card>
      ) : null}

      <div className="text-sm text-muted-foreground">
        <Link href="/" className="hover:underline">← Back to home</Link>
        {" · "}
        <Link href="/bookings" className="hover:underline">My bookings</Link>
      </div>
    </div>
  );
}
