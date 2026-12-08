import Link from "next/link";
import { Button } from "@/components/ui/button";
import {
  Card,
  CardContent,
  CardDescription,
  CardHeader,
  CardTitle,
} from "@/components/ui/card";
import {
  Building2,
  CalendarCheck,
  ShieldCheck,
  Wallet,
  Search,
  Sparkles,
} from "lucide-react";

const accommodationTypes = [
  "Hotels",
  "Lodges",
  "Guest houses",
  "Resorts",
  "Hostels",
  "Serviced apartments",
  "Individual apartments",
  "Whole-property rentals",
];

const features = [
  {
    icon: Search,
    title: "Discover & book",
    body: "Search hotels, lodges, guest houses, resorts, hostels, and apartments across Nigeria. Real availability, server-verified pricing.",
  },
  {
    icon: Building2,
    title: "Multi-property management",
    body: "One organization, many properties. Manage room categories, physical units, inventory, and staff from a single console.",
  },
  {
    icon: CalendarCheck,
    title: "Inventory that never oversells",
    body: "Availability and pricing are recalculated on the server. Booking holds use database transactions with row locking.",
  },
  {
    icon: Wallet,
    title: "Paystack payments, audited",
    body: "Server-side transaction verification, idempotent webhooks with HMAC-SHA512 signature checks, transparent commissions and operator payouts.",
  },
  {
    icon: ShieldCheck,
    title: "Tenant isolation by design",
    body: "Row Level Security on every table. Property-specific staff never see other properties in the same organization.",
  },
  {
    icon: Sparkles,
    title: "Double-entry ledger",
    body: "Every payment, refund, commission, and payout posts to a balanced ledger. Fully auditable financial reporting.",
  },
];

export default function HomePage() {
  return (
    <div className="flex min-h-screen flex-col">
      <header className="sticky top-0 z-40 border-b bg-background/80 backdrop-blur">
        <div className="container flex h-16 items-center justify-between">
          <Link href="/" className="flex items-center gap-2">
            <div className="flex h-8 w-8 items-center justify-center rounded-md bg-primary text-primary-foreground font-bold">
              N
            </div>
            <span className="text-lg font-semibold tracking-tight">Netlodge</span>
          </Link>
          <nav className="flex items-center gap-2">
            <Button asChild variant="ghost" size="sm">
              <Link href="/sign-in">Sign in</Link>
            </Button>
            <Button asChild size="sm">
              <Link href="/sign-up">Get started</Link>
            </Button>
          </nav>
        </div>
      </header>

      <main className="flex-1">
        <section className="border-b">
          <div className="container py-20 md:py-28">
            <div className="mx-auto max-w-3xl text-center">
              <span className="inline-flex items-center rounded-full bg-secondary px-3 py-1 text-xs font-medium text-secondary-foreground">
                Accommodation marketplace + property-management SaaS
              </span>
              <h1 className="mt-6 text-4xl font-bold tracking-tight md:text-6xl">
                Book stays. Manage properties.
                <span className="text-primary"> One platform.</span>
              </h1>
              <p className="mt-6 text-lg text-muted-foreground md:text-xl">
                Netlodge connects guests with hotels, lodges, guest houses,
                resorts, and apartments — and gives accommodation operators the
                tools to manage inventory, reservations, payments, and
                operations securely.
              </p>
              <div className="mt-8 flex flex-col items-center justify-center gap-3 sm:flex-row">
                <Button asChild size="lg">
                  <Link href="/sign-up">List your property</Link>
                </Button>
                <Button asChild size="lg" variant="outline">
                  <Link href="/sign-in">Operator sign in</Link>
                </Button>
              </div>
            </div>
          </div>
        </section>

        <section className="border-b bg-muted/30">
          <div className="container py-12">
            <p className="text-center text-sm font-medium uppercase tracking-wider text-muted-foreground">
              Accommodation types supported
            </p>
            <div className="mt-6 flex flex-wrap justify-center gap-2">
              {accommodationTypes.map((type) => (
                <span
                  key={type}
                  className="rounded-full border bg-background px-4 py-1.5 text-sm"
                >
                  {type}
                </span>
              ))}
            </div>
          </div>
        </section>

        <section className="container py-20">
          <div className="mx-auto max-w-2xl text-center">
            <h2 className="text-3xl font-bold tracking-tight md:text-4xl">
              Built for secure, scalable hospitality
            </h2>
            <p className="mt-4 text-muted-foreground">
              Every layer — from the database to the payment webhook — is
              engineered against the real failure modes of accommodation
              platforms.
            </p>
          </div>
          <div className="mt-12 grid gap-6 md:grid-cols-2 lg:grid-cols-3">
            {features.map(({ icon: Icon, title, body }) => (
              <Card key={title}>
                <CardHeader>
                  <div className="flex h-10 w-10 items-center justify-center rounded-md bg-primary/10 text-primary">
                    <Icon className="h-5 w-5" />
                  </div>
                  <CardTitle className="mt-4 text-lg">{title}</CardTitle>
                </CardHeader>
                <CardContent>
                  <CardDescription>{body}</CardDescription>
                </CardContent>
              </Card>
            ))}
          </div>
        </section>

        <section className="border-t bg-primary text-primary-foreground">
          <div className="container py-16 text-center">
            <h2 className="text-3xl font-bold tracking-tight">
              Ready to get started?
            </h2>
            <p className="mx-auto mt-3 max-w-xl text-primary-foreground/80">
              Create an account, set up your organization, and start managing
              your properties today.
            </p>
            <Button asChild size="lg" variant="secondary" className="mt-6">
              <Link href="/sign-up">Create your account</Link>
            </Button>
          </div>
        </section>
      </main>

      <footer className="border-t">
        <div className="container flex h-16 items-center justify-between text-sm text-muted-foreground">
          <span>© {new Date().getFullYear()} Netlodge</span>
          <span>Nigeria-first · Paystack-powered</span>
        </div>
      </footer>
    </div>
  );
}
