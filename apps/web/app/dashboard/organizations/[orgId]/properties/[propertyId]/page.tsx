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
  updatePropertyAction,
  submitForReviewAction,
  archivePropertyAction,
  revivePropertyAction,
} from "../actions";
import { ArrowLeft, Send, Archive, RotateCcw } from "lucide-react";
import type { AccommodationType } from "@netlodge/shared";

export const dynamic = "force-dynamic";

const TYPES: { value: AccommodationType; label: string }[] = [
  { value: "hotel", label: "Hotel" },
  { value: "lodge", label: "Lodge" },
  { value: "guest_house", label: "Guest house" },
  { value: "resort", label: "Resort" },
  { value: "hostel", label: "Hostel" },
  { value: "serviced_apartment", label: "Serviced apartment" },
  { value: "individual_apartment", label: "Individual apartment" },
  { value: "entire_property_rental", label: "Whole-property rental" },
  { value: "other", label: "Other" },
];

export default async function PropertyDetailPage({
  params,
  searchParams,
}: {
  params: Promise<{ orgId: string; propertyId: string }>;
  searchParams: Promise<{ error?: string; notice?: string }>;
}) {
  const { orgId, propertyId } = await params;
  const { error, notice } = await searchParams;
  const supabase = await createClient();
  const {
    data: { user },
  } = await supabase.auth.getUser();
  if (!user) redirect("/sign-in");

  // Membership check.
  const { data: myMembership } = await supabase
    .from("organization_members")
    .select("role")
    .eq("organization_id", orgId)
    .maybeSingle();
  if (!myMembership) notFound();

  const { data: property } = await supabase
    .from("properties")
    .select("id, name, slug, accommodation_type, status, description, address_line1, city, state_region, country, check_in_time, check_out_time, house_rules")
    .eq("id", propertyId)
    .maybeSingle();
  if (!property) notFound();

  const canManage =
    myMembership.role === "owner" ||
    myMembership.role === "administrator" ||
    myMembership.role === "property_manager";

  // Amenities for this property + full catalog.
  const { data: propertyAmenities } = await supabase
    .from("property_amenities")
    .select("amenity_id")
    .eq("property_id", propertyId);
  const selectedAmenityIds = new Set((propertyAmenities ?? []).map((a) => a.amenity_id as string));

  const { data: catalog } = await supabase
    .from("amenities")
    .select("id, name, category")
    .order("category, name");

  const statusVariant = (s: string) =>
    s === "published" ? "default" : s === "archived" ? "destructive" : "secondary";

  return (
    <div className="mx-auto max-w-3xl space-y-8">
      <Link
        href={`/dashboard/organizations/${orgId}/properties`}
        className="inline-flex items-center gap-1 text-sm text-muted-foreground hover:underline"
      >
        <ArrowLeft className="h-3 w-3" /> Back to properties
      </Link>

      <div className="flex items-start justify-between gap-4">
        <div>
          <h1 className="text-2xl font-bold tracking-tight">{property.name}</h1>
          <p className="font-mono text-sm text-muted-foreground">{property.slug}</p>
        </div>
        <Badge variant={statusVariant(property.status)} className="capitalize">
          {property.status.replace("_", " ")}
        </Badge>
      </div>

      {error ? (
        <div className="rounded-md border border-destructive/40 bg-destructive/10 px-4 py-3 text-sm text-destructive">
          {decodeURIComponent(error)}
        </div>
      ) : null}
      {notice === "saved" ? (
        <div className="rounded-md border border-accent/40 bg-accent/10 px-4 py-3 text-sm text-accent-foreground">
          Property saved.
        </div>
      ) : null}

      {/* Rooms & inventory link */}
      <Link
        href={`/dashboard/organizations/${orgId}/properties/${propertyId}/rooms`}
        className="block"
      >
        <Card className="transition-colors hover:border-primary">
          <CardHeader className="flex flex-row items-center justify-between space-y-0 pb-2">
            <CardTitle className="text-sm font-medium text-muted-foreground">Rooms &amp; inventory</CardTitle>
            <ArrowLeft className="h-4 w-4 rotate-180 text-muted-foreground" />
          </CardHeader>
          <CardContent>
            <p className="text-sm">Room categories, physical units &amp; availability →</p>
          </CardContent>
        </Card>
      </Link>

      {/* Lifecycle actions */}
      {canManage ? (
        <Card>
          <CardHeader>
            <CardTitle className="text-lg">Publication</CardTitle>
            <CardDescription>
              Submit for platform review, archive, or revive this property.
              Publishing is performed by platform administrators after review.
            </CardDescription>
          </CardHeader>
          <CardContent className="flex flex-wrap gap-2">
            {(property.status === "draft" || property.status === "pending_review") && (
              <form>
                <input type="hidden" name="orgId" value={orgId} />
                <input type="hidden" name="propertyId" value={propertyId} />
                <Button formAction={submitForReviewAction} size="sm" variant="outline" type="submit">
                  <Send className="h-4 w-4" /> Submit for review
                </Button>
              </form>
            )}
            {property.status !== "archived" && (
              <form>
                <input type="hidden" name="orgId" value={orgId} />
                <input type="hidden" name="propertyId" value={propertyId} />
                <Button formAction={archivePropertyAction} size="sm" variant="outline" type="submit">
                  <Archive className="h-4 w-4" /> Archive
                </Button>
              </form>
            )}
            {property.status === "archived" && (
              <form>
                <input type="hidden" name="orgId" value={orgId} />
                <input type="hidden" name="propertyId" value={propertyId} />
                <Button formAction={revivePropertyAction} size="sm" variant="outline" type="submit">
                  <RotateCcw className="h-4 w-4" /> Revive
                </Button>
              </form>
            )}
          </CardContent>
        </Card>
      ) : null}

      {/* Details form */}
      {canManage ? (
        <Card>
          <CardHeader>
            <CardTitle className="text-lg">Details</CardTitle>
            <CardDescription>Update property information.</CardDescription>
          </CardHeader>
          <CardContent>
            <form className="space-y-4">
              <input type="hidden" name="orgId" value={orgId} />
              <input type="hidden" name="propertyId" value={propertyId} />
              <div className="space-y-2">
                <Label htmlFor="name">Name</Label>
                <Input id="name" name="name" defaultValue={property.name} required />
              </div>
              <div className="space-y-2">
                <Label htmlFor="accommodation_type">Type</Label>
                <select
                  id="accommodation_type"
                  name="accommodation_type"
                  defaultValue={property.accommodation_type}
                  className="flex h-10 w-full rounded-md border border-input bg-background px-3 text-sm"
                >
                  {TYPES.map((t) => (
                    <option key={t.value} value={t.value}>{t.label}</option>
                  ))}
                </select>
              </div>
              <div className="space-y-2">
                <Label htmlFor="description">Description</Label>
                <textarea
                  id="description"
                  name="description"
                  rows={4}
                  defaultValue={property.description ?? ""}
                  className="flex w-full rounded-md border border-input bg-background px-3 py-2 text-sm"
                />
              </div>
              <div className="grid gap-4 sm:grid-cols-2">
                <div className="space-y-2">
                  <Label htmlFor="address_line1">Address</Label>
                  <Input id="address_line1" name="address_line1" defaultValue={property.address_line1 ?? ""} />
                </div>
                <div className="space-y-2">
                  <Label htmlFor="city">City</Label>
                  <Input id="city" name="city" defaultValue={property.city ?? ""} />
                </div>
                <div className="space-y-2">
                  <Label htmlFor="state_region">State / Region</Label>
                  <Input id="state_region" name="state_region" defaultValue={property.state_region ?? ""} />
                </div>
                <div className="space-y-2">
                  <Label htmlFor="country">Country</Label>
                  <Input id="country" name="country" defaultValue={property.country ?? "Nigeria"} />
                </div>
                <div className="space-y-2">
                  <Label htmlFor="check_in_time">Check-in time</Label>
                  <Input id="check_in_time" name="check_in_time" type="time" defaultValue={property.check_in_time ?? ""} />
                </div>
                <div className="space-y-2">
                  <Label htmlFor="check_out_time">Check-out time</Label>
                  <Input id="check_out_time" name="check_out_time" type="time" defaultValue={property.check_out_time ?? ""} />
                </div>
              </div>
              <div className="space-y-2">
                <Label htmlFor="house_rules">House rules</Label>
                <textarea
                  id="house_rules"
                  name="house_rules"
                  rows={3}
                  defaultValue={property.house_rules ?? ""}
                  className="flex w-full rounded-md border border-input bg-background px-3 py-2 text-sm"
                />
              </div>
              <Button formAction={updatePropertyAction} type="submit">Save changes</Button>
            </form>
          </CardContent>
        </Card>
      ) : (
        <Card>
          <CardHeader>
            <CardTitle className="text-lg">Details</CardTitle>
          </CardHeader>
          <CardContent className="space-y-2 text-sm">
            <p><span className="text-muted-foreground">Type:</span> <span className="capitalize">{property.accommodation_type.replace("_", " ")}</span></p>
            <p><span className="text-muted-foreground">Description:</span> {property.description ?? "—"}</p>
            <p><span className="text-muted-foreground">Location:</span> {property.city ? `${property.city}, ${property.country}` : "—"}</p>
          </CardContent>
        </Card>
      )}

      {/* Amenities */}
      <Card>
        <CardHeader>
          <CardTitle className="text-lg">Amenities</CardTitle>
          <CardDescription>
            {canManage ? "Toggle the amenities available at this property." : "Amenities available at this property."}
          </CardDescription>
        </CardHeader>
        <CardContent>
          <div className="flex flex-wrap gap-2">
            {(catalog ?? []).map((a) => {
              const selected = selectedAmenityIds.has(a.id);
              return (
                <span
                  key={a.id}
                  className={`rounded-full border px-3 py-1 text-xs ${selected ? "border-primary bg-primary/10 text-primary" : "text-muted-foreground"}`}
                >
                  {a.name}
                </span>
              );
            })}
          </div>
          {!canManage ? null : (
            <p className="mt-3 text-xs text-muted-foreground">
              Amenity editing UI is stubbed for this phase — manage via SQL or the upcoming enhanced editor.
            </p>
          )}
        </CardContent>
      </Card>
    </div>
  );
}
