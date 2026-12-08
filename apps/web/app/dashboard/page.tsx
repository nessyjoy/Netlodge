import Link from "next/link";
import { redirect } from "next/navigation";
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
import { Badge } from "@/components/ui/badge";
import {
  createOrganizationAction,
  acceptInvitationAction,
  rejectInvitationAction,
} from "./actions";
import { Building2, Plus, UserCog, Mail } from "lucide-react";

export const dynamic = "force-dynamic";

export default async function DashboardPage({
  searchParams,
}: {
  searchParams: Promise<{ error?: string; notice?: string }>;
}) {
  const { error, notice } = await searchParams;
  const supabase = await createClient();
  const {
    data: { user },
  } = await supabase.auth.getUser();
  if (!user) redirect("/sign-in");

  // Organizations the current user belongs to (RLS scopes to own memberships).
  const { data: memberships } = await supabase
    .from("organization_members")
    .select("role, organizations:organization_id ( id, name, slug )")
    .order("created_at", { ascending: true });

  const orgs = (memberships ?? [])
    .map((m) => {
      const o = m.organizations as unknown as { id: string; name: string; slug: string } | null;
      return o ? { id: o.id, name: o.name, slug: o.slug, role: m.role } : null;
    })
    .filter((x): x is NonNullable<typeof x> => x !== null);

  // Pending invitations addressed to the current user's email.
  const { data: invitations } = await supabase
    .from("organization_invitations")
    .select("id, role, organizations:organization_id ( id, name, slug )")
    .eq("status", "pending")
    .order("created_at", { ascending: true });

  const pendingInvites = (invitations ?? [])
    .map((i) => {
      const o = i.organizations as unknown as { id: string; name: string; slug: string } | null;
      return o ? { id: i.id as string, orgName: o.name, orgSlug: o.slug, role: i.role } : null;
    })
    .filter((x): x is NonNullable<typeof x> => x !== null);

  return (
    <div className="mx-auto max-w-4xl space-y-8">
      <div className="flex items-center justify-between">
        <div>
          <h1 className="text-2xl font-bold tracking-tight">Dashboard</h1>
          <p className="text-sm text-muted-foreground">
            Manage your organizations and account.
          </p>
        </div>
        <Button asChild variant="outline" size="sm">
          <Link href="/dashboard/settings/profile">
            <UserCog className="h-4 w-4" />
            <span className="hidden sm:inline">Settings</span>
          </Link>
        </Button>
      </div>

      {error ? (
        <div className="rounded-md border border-destructive/40 bg-destructive/10 px-4 py-3 text-sm text-destructive">
          {decodeURIComponent(error)}
        </div>
      ) : null}
      {notice ? (
        <div className="rounded-md border border-accent/40 bg-accent/10 px-4 py-3 text-sm text-accent-foreground">
          {decodeURIComponent(notice)}
        </div>
      ) : null}

      {/* Pending invitations */}
      {pendingInvites.length > 0 ? (
        <Card>
          <CardHeader>
            <CardTitle className="flex items-center gap-2 text-lg">
              <Mail className="h-4 w-4" /> Pending invitations
            </CardTitle>
            <CardDescription>
              You&apos;ve been invited to join these organizations.
            </CardDescription>
          </CardHeader>
          <CardContent className="space-y-3">
            {pendingInvites.map((inv) => (
              <div
                key={inv.id}
                className="flex items-center justify-between rounded-md border p-3"
              >
                <div>
                  <p className="font-medium">{inv.orgName}</p>
                  <p className="text-xs text-muted-foreground">
                    Role: <span className="capitalize">{inv.role.replace("_", " ")}</span>
                  </p>
                </div>
                <div className="flex gap-2">
                  <form>
                    <input type="hidden" name="invitationId" value={inv.id} />
                    <Button formAction={acceptInvitationAction} size="sm" type="submit">
                      Accept
                    </Button>
                  </form>
                  <form>
                    <input type="hidden" name="invitationId" value={inv.id} />
                    <Button formAction={rejectInvitationAction} size="sm" variant="outline" type="submit">
                      Reject
                    </Button>
                  </form>
                </div>
              </div>
            ))}
          </CardContent>
        </Card>
      ) : null}

      {/* Organizations */}
      <div className="space-y-4">
        <div className="flex items-center justify-between">
          <h2 className="text-lg font-semibold">Your organizations</h2>
        </div>

        {orgs.length === 0 ? (
          <Card className="border-dashed">
            <CardHeader className="text-center">
              <div className="mx-auto flex h-12 w-12 items-center justify-center rounded-full bg-primary/10 text-primary">
                <Building2 className="h-6 w-6" />
              </div>
              <CardTitle className="mt-4">No organizations yet</CardTitle>
              <CardDescription>
                Create your first organization to start adding properties and staff.
              </CardDescription>
            </CardHeader>
          </Card>
        ) : (
          <div className="grid gap-4 sm:grid-cols-2">
            {orgs.map((org) => (
              <Link key={org.id} href={`/dashboard/organizations/${org.id}`} className="block">
                <Card className="transition-colors hover:border-primary">
                  <CardHeader>
                    <CardTitle className="text-lg">{org.name}</CardTitle>
                    <CardDescription className="font-mono text-xs">{org.slug}</CardDescription>
                  </CardHeader>
                  <CardContent>
                    <Badge variant="secondary" className="capitalize">
                      {org.role.replace("_", " ")}
                    </Badge>
                  </CardContent>
                </Card>
              </Link>
            ))}
          </div>
        )}

        {/* Create organization */}
        <Card>
          <CardHeader>
            <CardTitle className="flex items-center gap-2 text-lg">
              <Plus className="h-4 w-4" /> Create organization
            </CardTitle>
            <CardDescription>
              You will become the owner of the new organization.
            </CardDescription>
          </CardHeader>
          <CardContent>
            <form className="flex flex-col gap-3 sm:flex-row sm:items-end">
              <div className="flex-1 space-y-1">
                <Label htmlFor="name" className="text-xs">Name</Label>
                <Input id="name" name="name" required placeholder="Acme Hotels Ltd" />
              </div>
              <div className="flex-1 space-y-1">
                <Label htmlFor="slug" className="text-xs">Slug (optional)</Label>
                <Input id="slug" name="slug" placeholder="acme-hotels" />
              </div>
              <Button formAction={createOrganizationAction} type="submit">Create</Button>
            </form>
          </CardContent>
        </Card>
      </div>
    </div>
  );
}
