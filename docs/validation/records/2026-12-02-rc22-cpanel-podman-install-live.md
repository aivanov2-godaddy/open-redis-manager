# RC22 authenticated cPanel EA Podman install jobs

- **Date:** 2026-12-02
- **ORM version:** `0.1.0-rc.22` (test-only signed candidate)
- **Repository source:** `bed69665f87bb68ef14737bec40aff3997a94e06` (PR #404)
- **Environment:** one disposable AlmaLinux 10.3 / cPanel & WHM `138.0` build `29` host

## Scope

This run validated the RC22 account-scoped install worker through authenticated cPanel sessions, using the fixed EA Podman Redis 6.2 and Valkey 7.2 packages on separate disposable accounts. It does not establish production support or a supported host matrix.

## Results

- The signed RC22 update was verified and applied from the exact source commit. The installed package, manifest, WHM registration, and broker state were verified afterward.
- On each account, the authenticated cPanel first-run page verified the current account identity and offered native and EA Podman setup while the account inventory was empty.
- The cPanel form submitted install requests for fixed `ea-redis62` and `ea-valkey72`. Each account-scoped job record reached `succeeded`, and each account inventory contained its requested package.
- Refreshed authenticated cPanel pages verified account identity, showed the installed cache as reachable, and suppressed the first-run wizard. The live smoke passed query-parameter identity-spoof checks.
- The Valkey account's cPanel PHP 8.5 PhpRedis client connected to its account-owned `valkey.sock` and returned a successful `PING`.
- The Valkey composite polling helper exited before reporting the terminal state after the cPanel form accepted the request. An independent account-owned job-record check confirmed `succeeded`, followed by separate inventory, authenticated UI, and PhpRedis checks.
- No ORM-managed Redis instance was provisioned, no backend selection or provider policy was changed, and no existing Redis/Valkey service was modified.
- After all test jobs reached terminal states, all disposable cPanel accounts used for these checks were removed. Their cPanel account records and home directories were confirmed absent.

## Limits

Both fixed-package install paths passed on separate disposable accounts on one host. Interactive cPanel Terminal behavior, reboot recovery, other supported cPanel/OS versions, and a production support matrix remain unverified. A new browser screenshot was not captured during this run. ORM production support remains **not established**.
