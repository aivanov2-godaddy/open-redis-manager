# cPanel first-run EA Podman install transition

- **Date:** 2026-11-29
- **Installed ORM version:** `0.1.0-rc.14`
- **Environment:** one disposable AlmaLinux 10.3 / cPanel & WHM `138.0` build `29` host
- **Installed wizard source:** `71fef8fe5708232f1982b67b730957e910f0f1a2`, as recorded in the [source-matched first-run validation](2026-11-29-rc14-first-run-wizard-live.md)
- **Live smoke harness SHA-256:** `dcc8d9f3c49465e44c999b37a94a14b6bb25f5e2d1328167b773892ed4a8e211`

## Scope

This run exercised the first-run wizard's fixed account-scoped Valkey package path from an unconfigured disposable account with an empty EA Podman inventory. It complements the prior read-only first-run route check; it does not establish production support.

## Results

- The wizard advertised the fixed EA Podman Valkey package for the host and account.
- The account-scoped `ea-podman install` completed for the fixed Valkey 7.2 package. The resulting account-owned Unix socket was present, and the cPanel PHP 8.5 Redis extension returned `1` for `PING`.
- The install command ran in the cPanel account's user context through `runuser` from the root SSH session. cPanel/Podman warned that no systemd user session was available and fell back to the cgroupfs manager. This run therefore does not validate installation from an interactive cPanel Terminal or the user systemd service lifecycle.
- The updated read-only `tests/cpanel-live-smoke.py --user USER --require-podman-cache` passed. It verified SSO-bound account identity, independent identity-query spoof resistance, a reachable Podman cache, and suppression of the first-run card after the cache appeared.
- The ORM-managed instance remains unconfigured. No backend policy was selected or changed, and no ORM provisioning or lifecycle action was performed.
- The test Valkey container remains in the dedicated disposable account for further validation. No host package or global policy was changed.

The live check retained no session URL, cookie, account name, container ID, socket path, or page body. A clean identity-free browser screenshot was not saved; desktop screenshot-editor input was unavailable during this run.

## Limits

This covers one account and one cPanel/OS combination. It does not validate the native-missing branch, normal interactive-account install behavior, service restart after host reboot, browser visual capture, or another supported host. ORM production support remains **not established**.
