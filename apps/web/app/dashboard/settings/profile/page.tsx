import { redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";
import { updateProfileAction } from "./actions";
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

export const dynamic = "force-dynamic";

export default async function ProfileSettingsPage({
  searchParams,
}: {
  searchParams: Promise<{ notice?: string; error?: string }>;
}) {
  const { notice, error } = await searchParams;
  const supabase = await createClient();
  const {
    data: { user },
  } = await supabase.auth.getUser();
  if (!user) redirect("/sign-in");

  const { data: profile } = await supabase
    .from("profiles")
    .select("email, full_name, avatar_url, phone, phone_verified_at, default_currency, account_status")
    .eq("id", user.id)
    .maybeSingle();

  if (!profile) {
    return (
      <Card>
        <CardHeader>
          <CardTitle className="text-lg">Profile not found</CardTitle>
          <CardDescription>
            Your profile could not be loaded. Try signing out and back in.
          </CardDescription>
        </CardHeader>
      </Card>
    );
  }

  return (
    <Card>
      <CardHeader>
        <CardTitle className="text-lg">Profile</CardTitle>
        <CardDescription>
          Update your display details. Email and account status are managed
          separately.
        </CardDescription>
      </CardHeader>
      <CardContent className="space-y-6">
        {notice === "saved" ? (
          <div className="rounded-md border border-accent/40 bg-accent/10 px-4 py-3 text-sm text-accent-foreground">
            Profile updated.
          </div>
        ) : null}
        {error ? (
          <div className="rounded-md border border-destructive/40 bg-destructive/10 px-4 py-3 text-sm text-destructive">
            {decodeURIComponent(error)}
          </div>
        ) : null}
        <div className="space-y-1">
          <Label className="text-xs text-muted-foreground">Email</Label>
          <p className="text-sm">{profile.email}</p>
          <p className="text-xs text-muted-foreground">
            Email changes are handled through Supabase Auth.
          </p>
        </div>

        <div className="space-y-1">
          <Label className="text-xs text-muted-foreground">Account status</Label>
          <div className="flex items-center gap-2">
            <Badge variant={profile.account_status === "active" ? "default" : "destructive"}>
              {profile.account_status}
            </Badge>
          </div>
        </div>

        <form className="space-y-4">
          <div className="space-y-2">
            <Label htmlFor="full_name">Full name</Label>
            <Input id="full_name" name="full_name" defaultValue={profile.full_name ?? ""} />
          </div>
          <div className="space-y-2">
            <Label htmlFor="avatar_url">Avatar URL</Label>
            <Input id="avatar_url" name="avatar_url" type="url" defaultValue={profile.avatar_url ?? ""} placeholder="https://…" />
          </div>
          <div className="space-y-2">
            <Label htmlFor="phone">Phone</Label>
            <Input id="phone" name="phone" type="tel" defaultValue={profile.phone ?? ""} placeholder="+234…" />
            <p className="text-xs text-muted-foreground">
              {profile.phone_verified_at
                ? "Phone verified."
                : "Phone is unverified. Updating it will mark it unverified."}
            </p>
          </div>
          <div className="space-y-2">
            <Label htmlFor="default_currency">Default currency</Label>
            <select
              id="default_currency"
              name="default_currency"
              defaultValue={profile.default_currency}
              className="flex h-10 w-full rounded-md border border-input bg-background px-3 py-2 text-sm"
            >
              {["NGN", "USD", "GHS", "EUR", "GBP", "KES", "ZAR"].map((c) => (
                <option key={c} value={c}>{c}</option>
              ))}
            </select>
          </div>
          <Button formAction={updateProfileAction} type="submit">Save changes</Button>
        </form>
      </CardContent>
    </Card>
  );
}
