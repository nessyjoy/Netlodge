import type { Metadata } from "next";
import Link from "next/link";
import { signInAction } from "./actions";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import {
  Card,
  CardContent,
  CardDescription,
  CardFooter,
  CardHeader,
  CardTitle,
} from "@/components/ui/card";

export const metadata: Metadata = { title: "Sign in" };

export default async function SignInPage({
  searchParams,
}: {
  searchParams: Promise<{ error?: string; notice?: string }>;
}) {
  const { error, notice } = await searchParams;

  return (
    <div className="flex min-h-screen items-center justify-center bg-muted/30 px-4">
      <Card className="w-full max-w-md">
        <CardHeader className="space-y-1">
          <CardTitle className="text-2xl">Sign in to Netlodge</CardTitle>
          <CardDescription>
            Enter your email and password to access your account.
          </CardDescription>
        </CardHeader>
        <CardContent>
          {error ? (
            <div className="mb-4 rounded-md border border-destructive/40 bg-destructive/10 px-4 py-3 text-sm text-destructive">
              {error === "auth_callback_failed"
                ? "Email verification failed. The link may have expired — please request a new one."
                : error === "check-email"
                  ? "Check your inbox for a verification email before signing in."
                  : decodeURIComponent(error)}
            </div>
          ) : null}
          {notice === "check-email" ? (
            <div className="mb-4 rounded-md border border-accent/40 bg-accent/10 px-4 py-3 text-sm text-accent-foreground">
              Account created. Check your inbox for a verification email, then
              sign in.
            </div>
          ) : null}
          {notice === "password-reset-sent" ? (
            <div className="mb-4 rounded-md border border-accent/40 bg-accent/10 px-4 py-3 text-sm text-accent-foreground">
              If an account exists for that email, a password reset link has
              been sent.
            </div>
          ) : null}
          {notice === "password-updated" ? (
            <div className="mb-4 rounded-md border border-accent/40 bg-accent/10 px-4 py-3 text-sm text-accent-foreground">
              Your password was updated. Sign in with your new password.
            </div>
          ) : null}
          {notice === "deactivated" ? (
            <div className="mb-4 rounded-md border border-destructive/40 bg-destructive/10 px-4 py-3 text-sm text-destructive">
              Your account has been deactivated.
            </div>
          ) : null}

          <form className="space-y-4">
            <div className="space-y-2">
              <Label htmlFor="email">Email</Label>
              <Input id="email" name="email" type="email" placeholder="you@example.com" required autoComplete="email" />
            </div>
            <div className="space-y-2">
              <div className="flex items-center justify-between">
                <Label htmlFor="password">Password</Label>
                <Link href="/forgot-password" className="text-xs text-primary hover:underline">
                  Forgot password?
                </Link>
              </div>
              <Input id="password" name="password" type="password" required autoComplete="current-password" />
            </div>
            <Button formAction={signInAction} className="w-full">Sign in</Button>
          </form>
        </CardContent>
        <CardFooter className="flex flex-col gap-2 border-t pt-6">
          <p className="text-sm text-muted-foreground">
            Don&apos;t have an account?{" "}
            <Link href="/sign-up" className="text-primary hover:underline">Sign up</Link>
          </p>
          <Link href="/" className="text-xs text-muted-foreground hover:underline">← Back to home</Link>
        </CardFooter>
      </Card>
    </div>
  );
}
