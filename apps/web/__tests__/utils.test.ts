import { describe, expect, it } from "vitest";
import { cn, slugify, formatMoney } from "@/lib/utils";

describe("cn", () => {
  it("merges class names", () => {
    expect(cn("px-2", "py-1")).toBe("px-2 py-1");
  });

  it("resolves tailwind conflicts (last wins)", () => {
    expect(cn("px-2", "px-4")).toBe("px-4");
  });

  it("handles conditional and falsy values", () => {
    expect(cn("a", false && "b", undefined, "c")).toBe("a c");
  });
});

describe("slugify", () => {
  it("lowercases and trims", () => {
    expect(slugify("  Hello World  ")).toBe("hello-world");
  });

  it("strips non-alphanumeric characters", () => {
    expect(slugify("Acme Hotels & Resorts!!")).toBe("acme-hotels-resorts");
  });

  it("collapses repeated separators", () => {
    expect(slugify("a   b___c--d")).toBe("a-b-c-d");
  });

  it("strips leading/trailing hyphens", () => {
    expect(slugify("---hello---")).toBe("hello");
  });

  it("returns empty string for non-alphanumeric input", () => {
    expect(slugify("!!!@@@###")).toBe("");
  });

  it("mirrors the Postgres slugify() behavior", () => {
    // This must match public.slugify() in migration 0001 exactly.
    expect(slugify("  Acme Hotels & Resorts!! ")).toBe("acme-hotels-resorts");
  });
});

describe("formatMoney", () => {
  it("formats NGN kobo as naira", () => {
    expect(formatMoney(150000, "NGN")).toBe("₦1,500.00");
  });

  it("formats zero", () => {
    expect(formatMoney(0, "NGN")).toBe("₦0.00");
  });

  it("formats USD cents as dollars", () => {
    expect(formatMoney(1999, "USD")).toBe("$19.99");
  });

  it("defaults to NGN", () => {
    expect(formatMoney(500)).toBe("₦5.00");
  });
});
