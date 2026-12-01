# RC22 authenticated cPanel EA Podman Redis install

- **Date:** 2026-12-02
- **ORM version:** `0.1.0-rc.22` (test-only signed candidate)
- **Repository source:** `bed69665f87bb68ef14737bec40aff3997a94e06` (PR #404)
- **Environment:** one disposable AlmaLinux 10.3 / cPanel & WHM `138.0` build `29` host

## Scope

This run validated the RC22 account-scoped install worker through an authenticated cPanel session, using the fixed EA Podman Redis 6.2 package. It does not establish production support or a supported host matrix.

## Results

- The signed RC22 update was verified and applied from the exact source commit. The installed package, manifest, WHM registration, and broker state were verified afterward.
- The authenticated cPanel first-run page verified the current account identity and offered the native and EA Podman setup paths while the account inventory was empty.
- The cPanel form submitted an install request for the fixed `ea-redis62` package. The account-scoped job reached `succeeded`; the account inventory then contained the requested package.
- A refreshed authenticated cPanel page verified the same account identity, showed the Podman cache as reachable, and suppressed the first-run wizard. The live smoke also passed its query-parameter identity-spoof checks.
- No ORM-managed Redis instance was provisioned, no backend selection or provider policy was changed, and no existing Redis/Valkey service was modified.
- After all test jobs reached terminal states, both disposable cPanel accounts used for ORM validation were removed. Their account files, home directories, and ORM instance data were confirmed absent.

## Limits

The successful RC22 install covered one disposable account on one host. Valkey install through the new job, interactive cPanel Terminal behavior, reboot recovery, other supported cPanel/OS versions, and a production support matrix remain unverified. A new browser screenshot was not captured during this run. ORM production support remains **not established**.
