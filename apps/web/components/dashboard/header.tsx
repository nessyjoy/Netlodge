import Link from "next/link";
import { Button } from "@/components/ui/button";
import { signOutAction } from "@/app/sign-out/actions";
import { LogOut } from "lucide-react";

/**
 * Dashboard header. Foundation-phase version: brand + email + sign out only.
 * The organization switcher is added in the Identity & Tenancy phase once the
 * `organization_memberships` table exists.
 */
export function DashboardHeader({ userEmail }: { userEmail?: string }) {
  return (
    <header className="sticky top-0 z-40 border-b bg-background/95 backdrop-blur">
      <div className="container flex h-16 items-center justify-between gap-4">
        <Link href="/dashboard" className="flex items-center gap-2">
          <div className="flex h-8 w-8 items-center justify-center rounded-md bg-primary text-primary-foreground font-bold">
            N
          </div>
          <span className="hidden font-semibold sm:inline">Netlodge</span>
        </Link>

        <div className="flex items-center gap-2">
          {userEmail ? (
            <span className="hidden text-sm text-muted-foreground sm:inline">
              {userEmail}
            </span>
          ) : null}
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
