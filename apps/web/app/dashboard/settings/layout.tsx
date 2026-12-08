import { SettingsNav } from "@/components/dashboard/settings-nav";

/**
 * Settings sub-layout. Renders a tabbed nav (Profile / Password / Account)
 * above the page content. Sits inside the dashboard layout, so the user is
 * already authenticated.
 */
export default async function SettingsLayout({
  children,
}: {
  children: React.ReactNode;
}) {
  return (
    <div className="mx-auto max-w-2xl space-y-6">
      <div>
        <h1 className="text-2xl font-bold tracking-tight">Settings</h1>
        <p className="text-sm text-muted-foreground">Manage your account.</p>
      </div>
      <SettingsNav />
      <div>{children}</div>
    </div>
  );
}
