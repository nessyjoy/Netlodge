#!/usr/bin/env bash
# ============================================================================
# Netlodge — local Supabase stack startup
# ============================================================================
# Starts the local Supabase stack (Postgres + Auth + Storage + Studio) and
# applies all migrations + runs pgTAP tests. Requires Docker.
#
# Usage:
#   ./scripts/supabase-start.sh
# ============================================================================
set -euo pipefail

cd "$(dirname "$0")/.."

if ! command -v supabase >/dev/null 2>&1; then
  echo "✗ supabase CLI is not installed. Install with: npm install -g supabase"
  exit 1
fi

if ! command -v docker >/dev/null 2>&1; then
  echo "✗ docker is not installed. The local Supabase stack requires Docker."
  echo "  Install Docker Desktop or Docker Engine, then re-run this script."
  exit 1
fi

echo "→ Starting local Supabase stack…"
supabase start

echo "→ Resetting local database (applies all migrations)…"
supabase db reset

echo "→ Running pgTAP database tests…"
supabase test

echo
echo "✓ Local Supabase is running."
echo "  Studio:  http://localhost:54323"
echo "  API:     http://localhost:54321"
echo "  Postgres: postgresql://postgres:postgres@localhost:54322/postgres"
