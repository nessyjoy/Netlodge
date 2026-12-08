# Deployment Preparation

> Phase 1 establishes deployment **preparation** only. No production deploys
> are performed. Every step below is manual and requires explicit review.

## Target environments

| Environment | Web app | Database | Edge Functions |
|---|---|---|---|
| Local | `npm run dev` (localhost:3000) | local Supabase stack (Docker) | `supabase functions serve` |
| Preview / Staging | Vercel preview deployment | a Supabase staging project | `supabase functions deploy --no-verify-jwt` to staging |
| Production | Vercel production | the production Supabase project | `supabase functions deploy` to production |

## Web app (Vercel)

The Next.js app is Vercel-ready:

1. Import the repo at https://vercel.com/new.
2. Set the root directory to `apps/web`.
3. Configure environment variables in the Vercel dashboard (see
   [environment-variables.md](environment-variables.md)).
   - All `NEXT_PUBLIC_*` variables are exposed to the browser.
   - `SUPABASE_SERVICE_ROLE_KEY` and `PAYSTACK_SECRET_KEY` are server-only.
4. Build command: `next build` (default). Output: `.next`.
5. Install command: `npm install`.

## Database migrations (Supabase)

Migrations are applied with the Supabase CLI, reviewed first:

```bash
supabase link --project-ref <production-project-ref>
supabase migration list        # see what's applied vs pending
# Review every pending migration file in supabase/migrations/
supabase db push               # applies pending migrations to remote
```

**Never run `supabase db reset` against production** — it drops all data.

## Edge Functions (later phases)

Edge Functions are deployed individually:

```bash
supabase functions deploy paystack-webhook --no-verify-jwt
supabase functions deploy paystack-verify
supabase functions deploy paystack-initiate
```

Secrets are stored in Supabase Vault, never in source:

```bash
supabase secrets set PAYSTACK_SECRET_KEY=sk_live_...
supabase secrets set PAYSTACK_WEBHOOK_SECRET=whk_live_...
supabase secrets list
```

## CI / CD (later phase)

A GitHub Actions workflow (added in the hardening phase) will run on every PR:

1. `npm install`
2. `npm run typecheck`
3. `npm run lint`
4. `npm run test` (vitest)
5. `npm run build`
6. `supabase db reset && supabase test` (in a Docker-enabled runner)

Production deploys remain manual until CI is proven green.

## Deployment helper script

A non-destructive, interactive helper is provided:

```bash
./scripts/deploy.sh             # step-by-step, asks confirmation
./scripts/deploy.sh --dry-run   # prints the plan only
```

It never pushes, resets, or overwrites without an explicit `y`.

## Pre-deployment checklist

- [ ] All migrations reviewed by a second person.
- [ ] `npm run typecheck`, `lint`, `build`, `test` all pass.
- [ ] pgTAP RLS tests pass locally.
- [ ] `.env.local` / Vercel env vars set with production values.
- [ ] No service-role or Paystack secret keys in committed files.
- [ ] `supabase migration list` shows expected pending set.
- [ ] Edge Function secrets set via `supabase secrets set`.
- [ ] Paystack webhook URL configured in the Paystack dashboard pointing to
      the production `paystack-webhook` function URL.
