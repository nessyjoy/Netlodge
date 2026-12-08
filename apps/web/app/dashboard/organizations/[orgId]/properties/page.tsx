import Link from "next/link";
import { notFound, redirect } from "next/navigation";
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
import { ArrowLeft, Plus, Building2 } from "lucide-react";

export const dynamic = "force-dynamic";

export default async function PropertiesPage({
  params,
}: {
  params: Promise<{ orgId: string }>;
}) {
  const { orgId } = await params;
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

  const { data: org } = await supabase
    .from("organizations")
    .select("name, slug")
    .eq("id", orgId)
    .maybeSingle();
  if (!org) notFound();

  const { data: properties } = await supabase
    .from("properties")
    .select("id, name, slug, accommodation_type, status, city, country")
    .eq("organization_id", orgId)
    .order("created_at", { ascending: true });

  const canManage =
    myMembership.role === "owner" ||
    myMembership.role === "administrator" ||
    myMembership.role === "property_manager";

  const statusVariant = (s: string) =>
    s === "published" ? "default" : s === "archived" ? "destructive" : "secondary";

  return (
    <div className="mx-auto max-w-4xl space-y-8">
      <div>
        <Link
          href={`/dashboard/organizations/${orgId}`}
          className="mb-2 inline-flex items-center gap-1 text-sm text-muted-foreground hover:underline"
        >
          <ArrowLeft className="h-3 w-3" /> {org.name}
        </Link>
        <div className="flex items-center justify-between">
          <div>
            <h1 className="text-2xl font-bold tracking-tight">Properties</h1>
            <p className="text-sm text-muted-foreground">{(properties ?? []).length} property(ies)</p>
          </div>
          {canManage ? (
            <Button asChild size="sm">
              <Link href={`/dashboard/organizations/${orgId}/properties/new`}>
                <Plus className="h-4 w-4" /> New property
              </Link>
            </Button>
          ) : null}
        </div>
      </div>

      {(properties ?? []).length === 0 ? (
        <Card className="border-dashed">
          <CardHeader className="text-center">
            <div className="mx-auto flex h-12 w-12 items-center justify-center rounded-full bg-primary/10 text-primary">
              <Building2 className="h-6 w-6" />
            </div>
            <CardTitle className="mt-4">No properties yet</CardTitle>
            <CardDescription>
              {canManage
                ? "Create your first property to start managing rooms and inventory."
                : "No properties have been added to this organization yet."}
            </CardDescription>
          </CardHeader>
        </Card>
      ) : (
        <div className="grid gap-4 sm:grid-cols-2">
          {(properties ?? []).map((p) => (
            <Link
              key={p.id}
              href={`/dashboard/organizations/${orgId}/properties/${p.id}`}
              className="block"
            >
              <Card className="transition-colors hover:border-primary">
                <CardHeader>
                  <div className="flex items-center justify-between">
                    <CardTitle className="text-lg">{p.name}</CardTitle>
                    <Badge variant={statusVariant(p.status)} className="capitalize">
                      {p.status.replace("_", " ")}
                    </Badge>
                  </div>
                  <CardDescription className="capitalize">
                    {p.accommodation_type.replace("_", " ")}
                    {p.city ? ` · ${p.city}, ${p.country}` : ""}
                  </CardDescription>
                </CardHeader>
              </Card>
            </Link>
          ))}
        </div>
      )}
    </div>
  );
}
