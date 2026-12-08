import Link from "next/link";
import { Button } from "@/components/ui/button";
import { signOutAction } from "@/app/sign-out/actions";
import { OrganizationSwitcher } from "./organization-switcher";
import { createClient } from "@/lib/supabase/server";
import { LogOut, Settings } from "lucide-react";

/**
 * Dashboard header: brand + org switcher + email + settings + sign out.
 */
export async function DashboardHeader({ userEmail }: { userEmail?: string }) {
  const supabase = await createClient();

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

  return (
    <header className="sticky top-0 z-40 border-b bg-background/95 backdrop-blur">
      <div className="container flex h-16 items-center justify-between gap-4">
        <div className="flex items-center gap-3">
          <Link href="/dashboard" className="flex items-center gap-2">
            <div className="flex h-8 w-8 items-center justify-center rounded-md bg-primary text-primary-foreground font-bold">
              N
            </div>
            <span className="hidden font-semibold sm:inline">Netlodge</span>
          </Link>
          <OrganizationSwitcher orgs={orgs} />
        </div>

        <div className="flex items-center gap-2">
          {userEmail ? (
            <span className="hidden text-sm text-muted-foreground sm:inline">
              {userEmail}
            </span>
          ) : null}
          <Button asChild variant="ghost" size="sm">
            <Link href="/dashboard/settings/profile">
              <Settings className="h-4 w-4" />
              <span className="hidden sm:inline">Settings</span>
            </Link>
          </Button>
          <form action={signOutAction}>
            <Button variant="ghost" size="sm" type="submit">
              <LogOut className="h-4 w-4" />
              <span className="hidden sm:inline">Sign out</span>
            </Button>
          </form>
        </div>
      </div>
    </header>
  );
}
