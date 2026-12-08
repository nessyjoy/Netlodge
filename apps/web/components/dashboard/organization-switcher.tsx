"use client";

import { useState, useTransition } from "react";
import { useRouter, usePathname } from "next/navigation";
import Link from "next/link";
import { Button } from "@/components/ui/button";
import { ChevronDown, Building2 } from "lucide-react";

type OrgItem = {
  id: string;
  name: string;
  slug: string;
  role: string;
};

/**
 * Organization switcher dropdown.
 *
 * Lists the organizations the current user belongs to (fetched server-side by
 * the header and passed in). Navigates to the selected org's detail page. Read
 * access to the list itself is enforced server-side by RLS; this component
 * only receives what the header already authorized.
 */
export function OrganizationSwitcher({ orgs }: { orgs: OrgItem[] }) {
  const router = useRouter();
  const pathname = usePathname();
  const [open, setOpen] = useState(false);
  const [, startTransition] = useTransition();

  if (orgs.length === 0) return null;

  // Find the active org from the URL if on an org detail page.
  const activeMatch = pathname.match(/\/dashboard\/organizations\/([^/]+)/);
  const active = orgs.find((o) => o.id === activeMatch?.[1]) ?? orgs[0];
  if (!active) return null;

  return (
    <div className="relative">
      <Button
        variant="outline"
        size="sm"
        onClick={() => setOpen((v) => !v)}
        className="gap-2"
      >
        <Building2 className="h-4 w-4" />
        <span className="max-w-[160px] truncate">{active.name}</span>
        <ChevronDown className="h-4 w-4" />
      </Button>

      {open ? (
        <>
          <button
            className="fixed inset-0 z-40 cursor-default"
            onClick={() => setOpen(false)}
            aria-label="Close menu"
            tabIndex={-1}
          />
          <div className="absolute left-0 top-full z-50 mt-1 w-64 rounded-md border bg-card p-2 shadow-md">
            <p className="px-2 py-1 text-xs font-medium text-muted-foreground">
              Your organizations
            </p>
            {orgs.map((org) => (
              <Link
                key={org.id}
                href={`/dashboard/organizations/${org.id}`}
                onClick={() => {
                  setOpen(false);
                  startTransition(() => {
                    router.push(`/dashboard/organizations/${org.id}`);
                  });
                }}
                className="flex items-center justify-between rounded px-2 py-2 text-sm hover:bg-accent"
              >
                <span className="truncate">{org.name}</span>
                <span className="text-xs capitalize text-muted-foreground">
                  {org.role.replace("_", " ")}
                </span>
              </Link>
            ))}
            <div className="mt-2 border-t pt-2">
              <Link
                href="/dashboard"
                onClick={() => setOpen(false)}
                className="block rounded px-2 py-2 text-sm hover:bg-accent"
              >
                All organizations
              </Link>
            </div>
          </div>
        </>
      ) : null}
    </div>
  );
}
