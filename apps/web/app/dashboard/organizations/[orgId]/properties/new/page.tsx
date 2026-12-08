import Link from "next/link";
import { notFound, redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import {
  Card,
  CardContent,
  CardDescription,
  CardHeader,
  CardTitle,
} from "@/components/ui/card";
import { createPropertyAction } from "../actions";
import { ArrowLeft } from "lucide-react";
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

export default async function NewPropertyPage({
  params,
  searchParams,
}: {
  params: Promise<{ orgId: string }>;
  searchParams: Promise<{ error?: string }>;
}) {
  const { orgId } = await params;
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

  const canManage =
    myMembership.role === "owner" ||
    myMembership.role === "administrator" ||
    myMembership.role === "property_manager";
  if (!canManage) {
    return (
      <Card>
        <CardHeader>
          <CardTitle className="text-lg">Not authorized</CardTitle>
          <CardDescription>
            You need the manage_properties permission to create properties.
          </CardDescription>
        </CardHeader>
      </Card>
    );
  }

  const { data: org } = await supabase
    .from("organizations")
    .select("name")
    .eq("id", orgId)
    .maybeSingle();

  return (
    <div className="mx-auto max-w-2xl space-y-6">
      <Link
        href={`/dashboard/organizations/${orgId}/properties`}
        className="inline-flex items-center gap-1 text-sm text-muted-foreground hover:underline"
      >
        <ArrowLeft className="h-3 w-3" /> Back to properties
      </Link>
      <div>
        <h1 className="text-2xl font-bold tracking-tight">New property</h1>
        <p className="text-sm text-muted-foreground">{org?.name}</p>
      </div>
      {error ? (
        <div className="rounded-md border border-destructive/40 bg-destructive/10 px-4 py-3 text-sm text-destructive">
          {decodeURIComponent(error)}
        </div>
      ) : null}
      <Card>
        <CardHeader>
          <CardTitle className="text-lg">Property basics</CardTitle>
          <CardDescription>
            You can fill in full details after creating the property.
          </CardDescription>
        </CardHeader>
        <CardContent>
          <form className="space-y-4">
            <input type="hidden" name="orgId" value={orgId} />
            <div className="space-y-2">
              <Label htmlFor="name">Name</Label>
              <Input id="name" name="name" required placeholder="Sunset Hotel Lagos" />
            </div>
            <div className="space-y-2">
              <Label htmlFor="slug">Slug (optional)</Label>
              <Input id="slug" name="slug" placeholder="sunset-hotel-lagos" />
            </div>
            <div className="space-y-2">
              <Label htmlFor="type">Property type</Label>
              <select
                id="type"
                name="type"
                defaultValue="hotel"
                className="flex h-10 w-full rounded-md border border-input bg-background px-3 text-sm"
              >
                {TYPES.map((t) => (
                  <option key={t.value} value={t.value}>{t.label}</option>
                ))}
              </select>
            </div>
            <Button formAction={createPropertyAction} type="submit">Create property</Button>
          </form>
        </CardContent>
      </Card>
    </div>
  );
}
