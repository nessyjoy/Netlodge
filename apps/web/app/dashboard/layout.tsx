import { redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";
import { DashboardHeader } from "@/components/dashboard/header";

/**
 * Operator dashboard layout. Guards every dashboard route: if there is no
 * authenticated session, the visitor is redirected to sign-in. Authorization
 * to specific resources (organizations, properties) is enforced by RLS in
 * later phases.
 */
export default async function DashboardLayout({
  children,
}: {
  children: React.ReactNode;
}) {
  const supabase = await createClient();
  const {
    data: { user },
  } = await supabase.auth.getUser();

  if (!user) {
    redirect("/sign-in");
  }

  return (
    <div className="flex min-h-screen flex-col">
      <DashboardHeader userEmail={user.email ?? undefined} />
      <div className="container flex-1 py-8">{children}</div>
    </div>
  );
}
