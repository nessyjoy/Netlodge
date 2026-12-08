import type { Metadata } from "next";
import "./globals.css";

export const metadata: Metadata = {
  title: {
    default: "Netlodge — Accommodation marketplace & property management",
    template: "%s · Netlodge",
  },
  description:
    "Discover and book hotels, lodges, guest houses, resorts, and apartments across Nigeria. Manage your properties, inventory, and reservations with Netlodge.",
};

export default function RootLayout({
  children,
}: Readonly<{ children: React.ReactNode }>) {
  return (
    <html lang="en" suppressHydrationWarning>
      <body className="min-h-screen bg-background font-sans">{children}</body>
    </html>
  );
}
