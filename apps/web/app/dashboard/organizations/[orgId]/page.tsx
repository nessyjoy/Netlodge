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
  inviteMemberAction,
  changeMemberRoleAction,
  removeMemberAction,
  revokeInvitationAction,
} from "./actions";
import { ArrowLeft, Mail } from "lucide-react";
import type { OrganizationRole } from "@netlodge/shared";

export const dynamic = "force-dynamic";

const ROLE_OPTIONS: OrganizationRole[] = [
  "owner",
  "administrator",
  "property_manager",
  "receptionist",
  "reservation_staff",
  "finance_staff",
  "housekeeping_staff",
  "maintenance_staff",
];

export default async function OrganizationDetailPage({
  params,
  searchParams,
}: {
  params: Promise<{ orgId: string }>;
  searchParams: Promise<{ error?: string; notice?: string }>;
}) {
  const { orgId } = await params;
  const { error, notice } = await searchParams;
  const supabase = await createClient();

  const {
    data: { user },
  } = await supabase.auth.getUser();
  if (!user) redirect("/sign-in");

  // Membership check — RLS returns null if the user is not a member.
  const { data: myMembership } = await supabase
    .from("organization_members")
    .select("role")
    .eq("organization_id", orgId)
    .maybeSingle();

  if (!myMembership) notFound();

  const { data: org } = await supabase
    .from("organizations")
    .select("id, name, slug, description, default_currency, status")
    .eq("id", orgId)
    .maybeSingle();
  if (!org) notFound();

  // All members (RLS: visible to org members).
  const { data: members } = await supabase
    .from("organization_members")
    .select("id, user_id, role, created_at, profiles:user_id ( email, full_name )")
    .eq("organization_id", orgId)
    .order("created_at", { ascending: true });

  // Pending invitations (RLS: visible to manage_staff).
  const { data: invitations } = await supabase
    .from("organization_invitations")
    .select("id, invited_email, role, created_at")
    .eq("organization_id", orgId)
    .eq("status", "pending")
    .order("created_at", { ascending: true });

  const canManageStaff =
    myMembership.role === "owner" || myMembership.role === "administrator";

  // Property count for this org.
  const { count: propertyCount } = await supabase
    .from("properties")
    .select("id", { count: "exact", head: true })
    .eq("organization_id", orgId);

  return (
    <div className="mx-auto max-w-3xl space-y-8">
      <div>
        <Link
          href="/dashboard"
          className="mb-2 inline-flex items-center gap-1 text-sm text-muted-foreground hover:underline"
        >
          <ArrowLeft className="h-3 w-3" /> Back to dashboard
        </Link>
        <h1 className="text-2xl font-bold tracking-tight">{org.name}</h1>
        <p className="font-mono text-sm text-muted-foreground">{org.slug}</p>
        <div className="mt-2 flex items-center gap-2">
          <Badge variant="secondary" className="capitalize">
            Your role: {myMembership.role.replace("_", " ")}
          </Badge>
          <Badge variant="outline">{org.status}</Badge>
        </div>
      </div>

      {error ? (
        <div className="rounded-md border border-destructive/40 bg-destructive/10 px-4 py-3 text-sm text-destructive">
          {decodeURIComponent(error)}
        </div>
      ) : null}
      {notice === "invited" ? (
        <div className="rounded-md border border-accent/40 bg-accent/10 px-4 py-3 text-sm text-accent-foreground">
          Invitation sent.
        </div>
      ) : null}

      {/* Properties link */}
      <Link
        href={`/dashboard/organizations/${orgId}/properties`}
        className="block"
      >
        <Card className="transition-colors hover:border-primary">
          <CardHeader className="flex flex-row items-center justify-between space-y-0 pb-2">
            <CardTitle className="text-sm font-medium text-muted-foreground">Properties</CardTitle>
            <ArrowLeft className="h-4 w-4 rotate-180 text-muted-foreground" />
          </CardHeader>
          <CardContent>
            <div className="text-2xl font-bold">{propertyCount ?? 0}</div>
            <p className="text-xs text-muted-foreground">View and manage properties →</p>
          </CardContent>
        </Card>
      </Link>

      {/* Members */}
      <Card>
        <CardHeader>
          <CardTitle className="text-lg">Members</CardTitle>
          <CardDescription>{(members ?? []).length} member(s)</CardDescription>
        </CardHeader>
        <CardContent className="space-y-3">
          {(members ?? []).map((m) => {
            const p = m.profiles as unknown as { email: string; full_name: string | null } | null;
            const isSelf = m.user_id === user.id;
            return (
              <div
                key={m.id}
                className="flex flex-col gap-2 rounded-md border p-3 sm:flex-row sm:items-center sm:justify-between"
              >
                <div>
                  <p className="font-medium">{p?.full_name ?? "Unknown"}</p>
                  <p className="text-xs text-muted-foreground">{p?.email}</p>
                </div>
                <div className="flex items-center gap-2">
                  {canManageStaff && !isSelf ? (
                    <form className="flex items-center gap-2">
                      <input type="hidden" name="orgId" value={orgId} />
                      <input type="hidden" name="memberId" value={m.id} />
                      <select
                        name="newRole"
                        defaultValue={m.role}
                        className="h-9 rounded-md border border-input bg-background px-2 text-sm"
                      >
                        {ROLE_OPTIONS.map((r) => (
                          <option key={r} value={r} className="capitalize">
                            {r.replace("_", " ")}
                          </option>
                        ))}
                      </select>
                      <Button formAction={changeMemberRoleAction} size="sm" variant="outline" type="submit">
                        Save
                      </Button>
                      <Button formAction={removeMemberAction} size="sm" variant="destructive" type="submit">
                        Remove
                      </Button>
                    </form>
                  ) : (
                    <Badge variant="secondary" className="capitalize">
                      {m.role.replace("_", " ")}
                    </Badge>
                  )}
                  {isSelf ? (
                    <form>
                      <input type="hidden" name="orgId" value={orgId} />
                      <input type="hidden" name="memberId" value={m.id} />
                      <Button formAction={removeMemberAction} size="sm" variant="outline" type="submit">
                        Leave
                      </Button>
                    </form>
                  ) : null}
                </div>
              </div>
            );
          })}
        </CardContent>
      </Card>

      {/* Pending invitations */}
      {canManageStaff ? (
        <Card>
          <CardHeader>
            <CardTitle className="flex items-center gap-2 text-lg">
              <Mail className="h-4 w-4" /> Pending invitations
            </CardTitle>
            <CardDescription>
              Invitations awaiting acceptance.
            </CardDescription>
          </CardHeader>
          <CardContent className="space-y-3">
            {(invitations ?? []).length === 0 ? (
              <p className="text-sm text-muted-foreground">No pending invitations.</p>
            ) : (
              (invitations ?? []).map((inv) => (
                <div
                  key={inv.id}
                  className="flex items-center justify-between rounded-md border p-3"
                >
                  <div>
                    <p className="font-medium">{inv.invited_email}</p>
                    <p className="text-xs text-muted-foreground">
                      Role: <span className="capitalize">{inv.role.replace("_", " ")}</span>
                    </p>
                  </div>
                  <form>
                    <input type="hidden" name="orgId" value={orgId} />
                    <input type="hidden" name="invitationId" value={inv.id} />
                    <Button formAction={revokeInvitationAction} size="sm" variant="outline" type="submit">
                      Revoke
                    </Button>
                  </form>
                </div>
              ))
            )}
          </CardContent>
        </Card>
      ) : null}

      {/* Invite form */}
      {canManageStaff ? (
        <Card>
          <CardHeader>
            <CardTitle className="text-lg">Invite a member</CardTitle>
            <CardDescription>
              The invitee will receive a pending invitation they can accept from
              their dashboard.
            </CardDescription>
          </CardHeader>
          <CardContent>
            <form className="flex flex-col gap-3 sm:flex-row sm:items-end">
              <input type="hidden" name="orgId" value={orgId} />
              <div className="flex-1 space-y-1">
                <Label htmlFor="email" className="text-xs">Email</Label>
                <Input id="email" name="email" type="email" required placeholder="colleague@example.com" />
              </div>
              <div className="space-y-1">
                <Label htmlFor="role" className="text-xs">Role</Label>
                <select
                  id="role"
                  name="role"
                  defaultValue="receptionist"
                  className="h-10 rounded-md border border-input bg-background px-3 text-sm"
                >
                  {ROLE_OPTIONS.filter((r) =>
                    myMembership.role === "owner" ? true : r !== "owner",
                  ).map((r) => (
                    <option key={r} value={r} className="capitalize">
                      {r.replace("_", " ")}
                    </option>
                  ))}
                </select>
              </div>
              <Button formAction={inviteMemberAction} type="submit">Invite</Button>
            </form>
          </CardContent>
        </Card>
      ) : null}
    </div>
  );
}
