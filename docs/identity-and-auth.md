# Identity & Authentication (Phase 2)

This phase implements user identity and authentication on top of Supabase Auth.
Organizations are **not** implemented here — they arrive in Phase 3.

## Identity model

```
auth.users  (Supabase — authoritative authentication identity)
     │  1:1
     ▼
public.profiles  (application profile: display data, account status, phone)
     │
     │  0..1
     ▼
public.platform_admins  (platform administrator role, separate from orgs)
```

- **`auth.users`** is the source of truth for credentials, email verification,
  password hashes, and sessions. Netlodge never stores passwords.
- **`public.profiles`** has one row per user, created automatically by the
  `handle_new_user` SECURITY DEFINER trigger when `auth.users` gets a new row.
  Clients never INSERT into `profiles` (RLS denies it).
- **`public.platform_admins`** is the source of truth for platform admin
  status. It is **separate from organization memberships** (Phase 3).

## Account types

All account types are just `auth.users` + a `profiles` row. The difference is
what the user is *authorized* to do:

| Type | How it becomes that type |
|---|---|
| Guest | Default — any registered user can book (future phases). |
| Property owner | Becomes an organization owner via membership (Phase 3). |
| Staff | Becomes org/property staff via membership (Phase 3). |
| Platform administrator | Gets a row in `platform_admins` (this phase). |

A person has **one** user identity that can act as a guest and also
participate in one or more organizations.

## Authentication flows

| Flow | Endpoint / action | Mechanism |
|---|---|---|
| Registration | `/sign-up` → `signUpAction` | `supabase.auth.signUp` with `full_name` metadata; profile auto-created by trigger |
| Email verification | Supabase email link → `/auth/callback` | `enable_confirmations = true` in `config.toml`; callback exchanges the code for a session |
| Login | `/sign-in` → `signInAction` | `supabase.auth.signInWithPassword` |
| Logout | `signOutAction` | `supabase.auth.signOut` (clears cookie) |
| Password reset | `/forgot-password` → `forgotPasswordAction` | `supabase.auth.resetPasswordForEmail` → email link → `/auth/callback?next=/dashboard/settings/password` |
| Password change | `/dashboard/settings/password` → `changePasswordAction` | `supabase.auth.updateUser({ password })` (requires active session or recovery code) |
| Profile update | `/dashboard/settings/profile` → `updateProfileAction` | RLS UPDATE on own profile; trigger blocks protected columns |
| Account deactivation | `/dashboard/settings/deactivate` → `deactivateAction` | `deactivate_own_account()` RPC + Supabase Auth ban (admin API) + sign out |
| Session management | `middleware.ts` | `@supabase/ssr` refreshes the session on every server request |

### Email verification

Email confirmations are **enabled** (`config.toml` → `enable_confirmations = true`).
After sign-up, Supabase returns no session until the user clicks the
verification link in the email. The link redirects to `/auth/callback`, which
exchanges the code for a session and sends the user to `/dashboard`.

- **Local dev:** confirmation emails are captured by Inbucket at
  http://localhost:54324 — open it to click the link.
- **Production:** enable email delivery in the Supabase dashboard
  (SMTP or a provider).

### Password reset

1. User visits `/forgot-password` and submits their email.
2. `forgotPasswordAction` calls `supabase.auth.resetPasswordForEmail` with a
   `redirectTo` of `/auth/callback?next=/dashboard/settings/password`.
3. Supabase sends a recovery email (only if the account exists; the action
   always shows a generic "sent" notice to avoid leaking which emails are
   registered).
4. The user clicks the link → `/auth/callback` exchanges the recovery code
   for a session and redirects to `/dashboard/settings/password`.
5. The user sets a new password via `changePasswordAction`
   (`supabase.auth.updateUser({ password })`).

### Account deactivation

`deactivateAction` performs three steps:

1. Calls the `deactivate_own_account()` RPC, which uses `auth.uid()` (never a
   client user id) to set `profiles.account_status = 'deactivated'` and
   `deactivated_at = now()`.
2. Bans the user in Supabase Auth via the admin client (service-role key,
   server-only) — `admin.auth.admin.updateUserById(uid, { ban_duration: '876000h' })`.
   This prevents new sessions from being created; existing tokens stop
   refreshing at JWT expiry (1 hour).
3. Signs the user out and redirects to `/account-deactivated`.

Reactivation is **not** available to users — it requires platform support
(a future admin console). Deactivation is one-way from the user's side.

## Phone verification (optional, planned)

Phone verification is **designed for but not mandatory**. The `profiles` table
has `phone` and `phone_verified_at` columns. Two integration paths are
supported:

1. **Supabase Auth phone provider** (recommended): enable the phone provider
   in the Supabase dashboard. When a user confirms their phone via OTP,
   `auth.users.phone_confirmed_at` is set, and the `sync_phone_verified`
   trigger mirrors it into `profiles.phone_verified_at`. No custom code needed.

2. **Custom OTP flow** (Edge Function + SMS gateway): call
   `mark_phone_verified(user_id)` from trusted server code (service role only)
   after confirming the OTP. This function is NOT granted to `authenticated`.

Changing `phone` in the profile automatically resets `phone_verified_at` to
`NULL` (a new number is unverified).

## RLS & security

### profiles

| Operation | Who |
|---|---|
| SELECT | own row, OR a platform admin (`is_platform_admin()`) |
| UPDATE | own row — but the `guard_profile_update` trigger permits only `full_name`, `avatar_url`, `phone`, `default_currency` |
| INSERT | denied (only the `handle_new_user` trigger inserts) |
| DELETE | denied (cascades from `auth.users`) |

Protected columns (blocked by trigger): `id`, `email`, `account_status`,
`deactivated_at`, `phone_verified_at`.

### platform_admins

| Operation | Who |
|---|---|
| SELECT | own row, OR any platform admin |
| INSERT / UPDATE / DELETE | denied — only via `grant_platform_admin()` / `revoke_platform_admin()` / `bootstrap_first_platform_admin()` |

### Anti-escalation guarantees

- A user cannot change their own `account_status` (trigger blocks it).
- A user cannot change `phone_verified_at` directly (trigger blocks it).
- A user cannot INSERT into `platform_admins` (RLS denies it).
- A user cannot call `grant_platform_admin()` (it requires `is_platform_super_admin()`).
- A super_admin cannot grant admin to themselves (the function blocks self-grant).
- The last super_admin cannot be revoked (lockout guard).
- All SECURITY DEFINER functions have `search_path = public`, EXECUTE revoked
  from PUBLIC, and granted only to `authenticated` or `service_role` as appropriate.

## First platform admin — bootstrap procedure

Platform admins cannot be created by an app user (there are none yet to grant
the first one). Bootstrap once, by the project owner, using the service role:

1. Sign up the intended first admin via the app (`/sign-up`), and verify their
   email. This creates their `auth.users` + `profiles` rows.
2. In the **Supabase SQL editor** (or via `supabase db execute` with the
   service role), find their id:
   ```sql
   SELECT id, email FROM auth.users WHERE email = 'admin@example.com';
   ```
3. Bootstrap:
   ```sql
   SELECT public.bootstrap_first_platform_admin(
            '<user-uuid>'::uuid
          );
   ```
   This succeeds **only** if no active platform admins exist. After this, the
   user is `super_admin`.

After bootstrap, that super_admin can grant/revoke admin roles for others
via `grant_platform_admin(user_id, role)` / `revoke_platform_admin(user_id)`
(callable via RPC from an authenticated super_admin session). A future admin
console (Phase 14) will expose this in the UI.

## Database tests

`supabase/tests/0002_profiles_platform_admins.test.sql` covers (22 assertions):

- Profile auto-provisioning on signup
- Profile field population from metadata
- Cross-user profile access denied
- Permitted vs protected column updates
- Phone change resets verification
- Direct INSERT/DELETE denied by RLS
- Self-promotion (platform_admins INSERT + grant call) denied
- `deactivate_own_account()` works; status not UPDATEable directly
- Bootstrap works once, then refuses
- Super_admin can grant; last super_admin protected; self-grant blocked
- Platform admin can read all profiles

Run with `supabase db reset && supabase test` (requires Docker).
