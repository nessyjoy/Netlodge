#!/usr/bin/env bash
# ============================================================================
# Netlodge — deployment helper (NON-DESTRUCTIVE, DOCUMENTED)
# ============================================================================
# This script does NOT deploy to production automatically. It prints the
# exact commands to run, in order, and asks for confirmation before running
# each one. Nothing is pushed, reset, or overwritten without explicit yes/no.
#
# Usage:
#   ./scripts/deploy.sh              # interactive, step-by-step
#   ./scripts/deploy.sh --dry-run    # only print the plan, run nothing
# ============================================================================
set -euo pipefail

DRY_RUN=0
[ "${1:-}" = "--dry-run" ] && DRY_RUN=1

cd "$(dirname "$0")/.."

confirm() {
  if [ "$DRY_RUN" = "1" ]; then
    echo "   [dry-run] would run: $*"
    return 1
  fi
  read -r -p "   Run this? [y/N] " ans
  [ "$ans" = "y" ] || [ "$ans" = "Y" ]
}

echo "Netlodge deployment plan"
echo "========================="
echo
echo "Prerequisites:"
echo "  - supabase CLI linked to the target project (supabase link --project-ref <ref>)"
echo "  - .env.local or production secrets configured"
echo "  - All migrations reviewed"
echo
echo "Steps:"
echo "  1. Show pending migrations (supabase migration list)"
echo "  2. Apply migrations to remote DB (supabase db push)"
echo "  3. Build the web app (npm run build)"
echo "  4. Deploy web app to Vercel (vercel --prod) — manual"
echo "  5. Deploy Edge Functions + set secrets — later phases"
echo

echo "→ Step 1: list migrations"
if confirm "supabase migration list"; then
  supabase migration list
fi
echo

echo "→ Step 2: push migrations to remote DB"
echo "  WARNING: this changes the remote database schema. Review first!"
if confirm "supabase db push"; then
  supabase db push
fi
echo

echo "→ Step 3: build the web app"
if confirm "cd apps/web && npm run build"; then
  (cd apps/web && npm run build)
fi
echo

echo "→ Step 4: deploy to Vercel (run manually when ready)"
echo "  cd apps/web && vercel --prod"
echo

echo "Done. Review each step's output before continuing to the next."
