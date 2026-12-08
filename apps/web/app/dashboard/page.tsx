import Link from "next/link";
import { Button } from "@/components/ui/button";
import {
  Card,
  CardContent,
  CardDescription,
  CardHeader,
  CardTitle,
} from "@/components/ui/card";
import { UserCog, Building2 } from "lucide-react";

/**
 * Dashboard home. Phase 2 (Identity & Authentication) is complete — the user
 * has a profile, account status, and settings. Organizations and properties
 * arrive in the next phase.
 */
export default function DashboardPage() {
  return (
    <div className="mx-auto max-w-3xl space-y-8">
      <div>
        <h1 className="text-2xl font-bold tracking-tight">Dashboard</h1>
        <p className="text-sm text-muted-foreground">
          You are signed in. Manage your account or set up your organization
          (coming next).
        </p>
      </div>

      <div className="grid gap-4 sm:grid-cols-2">
        <Link href="/dashboard/settings/profile">
          <Card className="transition-colors hover:border-primary">
            <CardHeader>
              <div className="flex h-10 w-10 items-center justify-center rounded-md bg-primary/10 text-primary">
                <UserCog className="h-5 w-5" />
              </div>
              <CardTitle className="mt-4 text-lg">Account settings</CardTitle>
            </CardHeader>
            <CardContent>
              <CardDescription>
                Update your profile, change your password, or deactivate your
                account.
              </CardDescription>
            </CardContent>
          </Card>
        </Link>

        <Card className="border-dashed">
          <CardHeader>
            <div className="flex h-10 w-10 items-center justify-center rounded-md bg-muted text-muted-foreground">
              <Building2 className="h-5 w-5" />
            </div>
            <CardTitle className="mt-4 text-lg">Organizations</CardTitle>
          </CardHeader>
          <CardContent>
            <CardDescription>
              Create or manage organizations, properties, and staff — arriving
              in the next phase.
            </CardDescription>
          </CardContent>
        </Card>
      </div>
    </div>
  );
}
