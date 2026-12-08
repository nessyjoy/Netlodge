import { deactivateAction } from "./actions";
import { Button } from "@/components/ui/button";
import {
  Card,
  CardContent,
  CardDescription,
  CardHeader,
  CardTitle,
} from "@/components/ui/card";

export const dynamic = "force-dynamic";

export default function DeactivateSettingsPage() {
  return (
    <Card className="border-destructive/30">
      <CardHeader>
        <CardTitle className="text-lg text-destructive">Deactivate account</CardTitle>
        <CardDescription>
          Deactivating your account disables sign-in and removes your access.
          This action is permanent — you will not be able to sign back in.
        </CardDescription>
      </CardHeader>
      <CardContent className="space-y-4">
        <ul className="list-disc space-y-1 pl-5 text-sm text-muted-foreground">
          <li>Your profile is marked deactivated and you are signed out.</li>
          <li>Your Supabase Auth account is banned — new sessions are blocked.</li>
          <li>Your bookings and organization memberships (future phases) are not deleted.</li>
          <li>Reactivation requires contacting platform support.</li>
        </ul>
        <form>
          <Button formAction={deactivateAction} variant="destructive" type="submit">
            Deactivate my account
          </Button>
        </form>
      </CardContent>
    </Card>
  );
}
