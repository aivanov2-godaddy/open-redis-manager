# cPanel first-run wizard live validation

**Date:** 2026-11-29
**Product version:** ORM `0.1.0-rc.14`
**Host:** one disposable AlmaLinux 10.3 / cPanel & WHM `138.0` build `29` test host
**Source:** commit `71fef8fe5708232f1982b67b730957e910f0f1a2`

## Scope and source match

The installed cPanel page and seven supporting backend-discovery, Podman-discovery/lifecycle, broker, account-identity, and request-guard files matched the source commit by SHA-256. The installed package was not updated during this check.

A dedicated disposable cPanel account with no ORM instance or account-owned EA Podman cache was used. Its identity and test domain are omitted. Existing accounts, ORM instances, and containers were not used as targets or changed.

## Results

- The authenticated first-run page offered the native-service and cPanel EA Podman paths. The reordered setup card appeared immediately below the page's account-verification line.
- Fixed native and Podman setup GET routes returned HTTP 200 and rendered their expected setup guidance.
- Native discovery recognized the host's installed Redis and Valkey server/CLI pairs.
- The verified-empty account's Podman route showed the two fixed cPanel package install commands, the rescan action, and administrator prerequisite guidance.
- The account remained **Not Configured**. No package installation, service lifecycle operation, WHM policy update, or state-changing HTTP request was performed.
- `tests/cpanel-live-smoke.py` passed in first-run setup mode with the disposable account selector. The account-specific command invocation, output, and response bodies were not saved.

## Screenshot status

The updated card placement and Podman setup view were reviewed in the authenticated browser. A clean, identity-free screenshot was not saved. The older screenshots linked from the [setup guide](../../guides/cpanel-first-run-setup.md) predate the card reorder and are not evidence of the current placement.

## Limits

This validates selected GET-only first-run routes on one cPanel build. It does not establish a supported host combination or test installation, mutation, or recovery behavior. The native-missing branch, install flow, screenshot capture, and broader OS/cPanel matrix remain open.
