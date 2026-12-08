#!/usr/bin/env bash
# ============================================================================
# Netlodge — local web dev startup
# ============================================================================
# Starts the Next.js dev server. Requires dependencies installed.
#
# Usage:
#   ./scripts/dev.sh
# ============================================================================
set -euo pipefail

cd "$(dirname "$0")/.."

if [ ! -f apps/web/node_modules/.package-lock.json ]; then
  echo "→ Installing dependencies (apps/web)…"
  (cd apps/web && npm install)
fi

if [ ! -f apps/web/.env.local ]; then
  echo "→ apps/web/.env.local not found. Copying from .env.example (fill in real values!)…"
  cp .env.example apps/web/.env.local
  echo "  Edit apps/web/.env.local before relying on it."
fi

echo "→ Starting Next.js dev server…"
cd apps/web
exec npm run dev
