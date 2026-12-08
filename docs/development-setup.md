# Development Setup

## Prerequisites

| Requirement | Version | Why |
|---|---|---|
| Node.js | 20+ | Next.js runtime |
| npm | 10+ | Package management |
| Supabase CLI | 3.x | Migrations + local stack |
| Docker | any recent | Local Supabase stack (Postgres/Auth/Storage) |
| Git | 2.x | Version control |

Install the Supabase CLI globally:

```bash
npm install -g supabase
supabase --version   # should print 3.x
```

## 1. Clone and install

```bash
git clone https://github.com/nessyjoy/Netlodge.git
cd Netlodge
```

The web app lives in `apps/web`. The shared types package lives in
`packages/shared`.

```bash
cd apps/web
npm install
```

## 2. Configure environment

```bash
cd ../..   # back to repo root
cp .env.example apps/web/.env.local
```

Edit `apps/web/.env.local` and fill in:

- `NEXT_PUBLIC_SUPABASE_URL` — your Supabase project URL
- `NEXT_PUBLIC_SUPABASE_ANON_KEY` — the publishable/anon key
- `SUPABASE_SERVICE_ROLE_KEY` — the secret/service-role key (server only)
- `SUPABASE_PROJECT_REF` — the project reference id
- `SUPABASE_DB_URL` — direct Postgres connection string
- `PAYSTACK_*` — Paystack test keys (payment phase)

Next.js loads `.env.local` from the app directory (`apps/web/`). **Never commit
`apps/web/.env.local`.** It is gitignored.

See [environment-variables.md](environment-variables.md) for which are public
vs server-only.

## 3. Run the web app

```bash
cd apps/web
npm run dev
```

Open http://localhost:3000.

## 4. (Optional) Run the local Supabase stack

The local stack lets you run migrations and pgTAP tests without touching your
remote project. **Requires Docker.**

```bash
cd ..   # repo root
supabase start         # starts Postgres + Auth + Storage + Studio (Docker)
supabase db reset      # applies all migrations to the local DB
supabase test          # runs pgTAP tests in supabase/tests/
```

Or use the helper script:

```bash
./scripts/supabase-start.sh
```

Local endpoints after `supabase start`:

| Service | URL |
|---|---|
| Studio | http://localhost:54323 |
| API | http://localhost:54321 |
| Postgres | `postgresql://postgres:postgres@localhost:54322/postgres` |
| Inbucket (email) | http://localhost:54324 |

## 5. Verification commands

```bash
cd apps/web
npm run typecheck   # tsc --noEmit
npm run lint        # next lint
npm run build       # production build
npm run test        # vitest (application tests)
```

Database tests (requires Docker):

```bash
supabase db reset
supabase test
```

## 6. Linking to your remote project (for deploying migrations later)

```bash
supabase link --project-ref <your-project-ref>
supabase migration list   # compare local vs remote
```

**Do not run `supabase db push` against production without explicit
authorization.** Review every migration first.

## 7. Creating a new migration

```bash
supabase migration new <descriptive_name>
# edits the generated supabase/migrations/<timestamp>_<name>.sql file
```

Never edit an already-applied migration. Create a new one to change schema.

## Troubleshooting

- **`supabase start` hangs / Docker errors**: ensure Docker Desktop is running.
- **Auth callback loops**: verify `NEXT_PUBLIC_SUPABASE_URL` and the
  `additional_redirect_urls` in `supabase/config.toml` include
  `http://localhost:3000/auth/callback`.
- **Type errors in `lib/supabase/*.ts`**: ensure `@supabase/ssr` is installed
  (`npm install`) — the cookie callback types come from that package.
