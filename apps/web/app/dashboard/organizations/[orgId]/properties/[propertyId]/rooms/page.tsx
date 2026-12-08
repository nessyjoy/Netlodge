import Link from "next/link";
import { notFound, redirect } from "next/navigation";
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
import {
  createRoomTypeAction,
  createUnitAction,
  toggleUnitAction,
} from "./actions";
import { ArrowLeft, BedDouble, Plus } from "lucide-react";

export const dynamic = "force-dynamic";

export default async function RoomsPage({
  params,
  searchParams,
}: {
  params: Promise<{ orgId: string; propertyId: string }>;
  searchParams: Promise<{ error?: string }>;
}) {
  const { orgId, propertyId } = await params;
  const { error } = await searchParams;
  const supabase = await createClient();
  const {
    data: { user },
  } = await supabase.auth.getUser();
  if (!user) redirect("/sign-in");

  const { data: myMembership } = await supabase
    .from("organization_members")
    .select("role")
    .eq("organization_id", orgId)
    .maybeSingle();
  if (!myMembership) notFound();

  const { data: property } = await supabase
    .from("properties")
    .select("name, slug")
    .eq("id", propertyId)
    .maybeSingle();
  if (!property) notFound();

  const canManage =
    myMembership.role === "owner" ||
    myMembership.role === "administrator" ||
    myMembership.role === "property_manager";

  // Room types with their unit counts.
  const { data: roomTypes } = await supabase
    .from("room_types")
    .select("id, name, slug, max_occupancy, max_adults, max_children, bed_configuration, is_exclusive_unit, default_price_amount, default_price_currency")
    .eq("property_id", propertyId)
    .order("sort_order, name");

  // Units grouped by room type.
  const { data: units } = await supabase
    .from("units")
    .select("id, room_type_id, unit_number, floor, building, is_active")
    .eq("property_id", propertyId)
    .order("unit_number");

  const unitsByType = new Map<string, typeof units>();
  for (const u of units ?? []) {
    const arr = unitsByType.get(u.room_type_id) ?? [];
    arr.push(u);
    unitsByType.set(u.room_type_id, arr);
  }

  return (
    <div className="mx-auto max-w-4xl space-y-8">
      <Link
        href={`/dashboard/organizations/${orgId}/properties/${propertyId}`}
        className="inline-flex items-center gap-1 text-sm text-muted-foreground hover:underline"
      >
        <ArrowLeft className="h-3 w-3" /> {property.name}
      </Link>
      <div className="flex items-center justify-between">
        <div>
          <h1 className="text-2xl font-bold tracking-tight">Rooms &amp; inventory</h1>
          <p className="text-sm text-muted-foreground">
            Room categories (types) and physical units.
          </p>
        </div>
      </div>

      {error ? (
        <div className="rounded-md border border-destructive/40 bg-destructive/10 px-4 py-3 text-sm text-destructive">
          {decodeURIComponent(error)}
        </div>
      ) : null}

      {/* Room types */}
      {(roomTypes ?? []).length === 0 ? (
        <Card className="border-dashed">
          <CardHeader className="text-center">
            <div className="mx-auto flex h-12 w-12 items-center justify-center rounded-full bg-primary/10 text-primary">
              <BedDouble className="h-6 w-6" />
            </div>
            <CardTitle className="mt-4">No room types yet</CardTitle>
            <CardDescription>
              {canManage
                ? "Create a room category (e.g. Standard, Deluxe) then add physical units."
                : "No room categories have been added."}
            </CardDescription>
          </CardHeader>
        </Card>
      ) : (
        <div className="space-y-4">
          {(roomTypes ?? []).map((rt) => {
            const typeUnits = unitsByType.get(rt.id) ?? [];
            const activeCount = typeUnits.filter((u) => u.is_active).length;
            return (
              <Card key={rt.id}>
                <CardHeader>
                  <div className="flex items-center justify-between">
                    <div>
                      <CardTitle className="text-lg">
                        {rt.name}
                        {rt.is_exclusive_unit ? (
                          <Badge variant="secondary" className="ml-2">Exclusive</Badge>
                        ) : null}
                      </CardTitle>
                      <CardDescription>
                        Sleeps {rt.max_occupancy} · {rt.bed_configuration ?? "—"} ·{" "}
                        {activeCount} active unit{activeCount === 1 ? "" : "s"}
                      </CardDescription>
                    </div>
                    {rt.default_price_amount ? (
                      <Badge variant="outline">
                        ₦{(Number(rt.default_price_amount) / 100).toLocaleString()} base
                      </Badge>
                    ) : null}
                  </div>
                </CardHeader>
                <CardContent className="space-y-3">
                  {typeUnits.length === 0 ? (
                    <p className="text-sm text-muted-foreground">No physical units yet.</p>
                  ) : (
                    <div className="flex flex-wrap gap-2">
                      {typeUnits.map((u) => (
                        <div
                          key={u.id}
                          className="flex items-center gap-2 rounded-md border px-3 py-1.5 text-sm"
                        >
                          <span className={u.is_active ? "" : "text-muted-foreground line-through"}>
                            {u.unit_number}
                          </span>
                          {canManage ? (
                            <form>
                              <input type="hidden" name="orgId" value={orgId} />
                              <input type="hidden" name="propertyId" value={propertyId} />
                              <input type="hidden" name="unitId" value={u.id} />
                              <input type="hidden" name="active" value={String(u.is_active)} />
                              <Button
                                formAction={toggleUnitAction}
                                size="sm"
                                variant="ghost"
                                type="submit"
                                className="h-6 px-2 text-xs"
                              >
                                {u.is_active ? "Disable" : "Enable"}
                              </Button>
                            </form>
                          ) : null}
                        </div>
                      ))}
                    </div>
                  )}
                  {canManage ? (
                    <form className="flex flex-wrap items-end gap-2 border-t pt-3">
                      <input type="hidden" name="orgId" value={orgId} />
                      <input type="hidden" name="propertyId" value={propertyId} />
                      <input type="hidden" name="room_type_id" value={rt.id} />
                      <div className="space-y-1">
                        <Label htmlFor={`u-${rt.id}`} className="text-xs">Add unit #</Label>
                        <Input id={`u-${rt.id}`} name="unit_number" placeholder="104" className="h-9 w-28" />
                      </div>
                      <div className="space-y-1">
                        <Label htmlFor={`f-${rt.id}`} className="text-xs">Floor</Label>
                        <Input id={`f-${rt.id}`} name="floor" placeholder="1" className="h-9 w-20" />
                      </div>
                      <Button formAction={createUnitAction} size="sm" type="submit">
                        <Plus className="h-3 w-3" /> Add unit
                      </Button>
                    </form>
                  ) : null}
                </CardContent>
              </Card>
            );
          })}
        </div>
      )}

      {/* Create room type */}
      {canManage ? (
        <Card>
          <CardHeader>
            <CardTitle className="text-lg">New room type</CardTitle>
            <CardDescription>
              A category of rooms (e.g. Standard, Deluxe, Suite). Add physical
              units after creating it.
            </CardDescription>
          </CardHeader>
          <CardContent>
            <form className="space-y-4">
              <input type="hidden" name="orgId" value={orgId} />
              <input type="hidden" name="propertyId" value={propertyId} />
              <div className="grid gap-4 sm:grid-cols-2">
                <div className="space-y-1">
                  <Label htmlFor="name" className="text-xs">Name</Label>
                  <Input id="name" name="name" required placeholder="Deluxe Room" />
                </div>
                <div className="space-y-1">
                  <Label htmlFor="slug" className="text-xs">Slug (optional)</Label>
                  <Input id="slug" name="slug" placeholder="deluxe" />
                </div>
                <div className="space-y-1">
                  <Label htmlFor="max_occupancy" className="text-xs">Max occupancy</Label>
                  <Input id="max_occupancy" name="max_occupancy" type="number" defaultValue={2} min={1} />
                </div>
                <div className="space-y-1">
                  <Label htmlFor="bed_configuration" className="text-xs">Bed config</Label>
                  <Input id="bed_configuration" name="bed_configuration" placeholder="1 King" />
                </div>
                <div className="space-y-1">
                  <Label htmlFor="default_price_amount" className="text-xs">Base price (kobo)</Label>
                  <Input id="default_price_amount" name="default_price_amount" type="number" placeholder="2500000 (=₦25,000)" />
                </div>
                <div className="flex items-end gap-2">
                  <label className="flex items-center gap-2 text-sm">
                    <input type="checkbox" name="is_exclusive_unit" className="h-4 w-4" />
                    Exclusive unit (whole-property rental)
                  </label>
                </div>
              </div>
              <Button formAction={createRoomTypeAction} type="submit">Create room type</Button>
            </form>
          </CardContent>
        </Card>
      ) : null}
    </div>
  );
}
