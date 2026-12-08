import { Button } from "@/components/ui/button";
import { signOutAction } from "@/app/sign-out/actions";
import {
  Card,
  CardContent,
  CardDescription,
  CardHeader,
  CardTitle,
} from "@/components/ui/card";
import { Construction } from "lucide-react";

/**
 * Foundation-phase dashboard. Shows the authenticated session and a clear
 * notice that organization/property management arrives in the next phases.
 * Deliberately queries NO business tables (none exist yet in this phase).
 */
export default function DashboardPage() {
  return (
    <div className="mx-auto max-w-3xl space-y-8">
      <div>
        <h1 className="text-2xl font-bold tracking-tight">Dashboard</h1>
        <p className="text-sm text-muted-foreground">
          You are signed in. Organization and property management arrive in the
          next phase.
        </p>
      </div>

      <Card className="border-dashed">
        <CardHeader>
          <div className="flex h-10 w-10 items-center justify-center rounded-md bg-accent/15 text-accent">
            <Construction className="h-5 w-5" />
          </div>
          <CardTitle className="mt-4 text-lg">Phase 1 — Foundation complete</CardTitle>
          <CardDescription>
            The project scaffold, Supabase integration, environment
            configuration, migration directory, and test harness are in place.
            No business tables have been created yet.
          </CardDescription>
        </CardHeader>
        <CardContent className="space-y-2 text-sm text-muted-foreground">
          <p>
            <span className="font-medium text-foreground">Next phase (Identity &amp; Tenancy):</span>{" "}
            profiles, organizations, memberships, RBAC with Row Level Security,
            the organization switcher, and member invitations.
          </p>
          <p>
            <span className="font-medium text-foreground">Then:</span>{" "}
            property catalog, inventory &amp; pricing, search, booking engine,
            Paystack payments, double-entry ledger, operations, and platform
            administration.
          </p>
        </CardContent>
      </Card>

      <form action={signOutAction}>
        <Button variant="outline" type="submit">Sign out</Button>
      </form>
    </div>
  );
}
