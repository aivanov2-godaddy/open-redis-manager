# cPanel first-run wizard visual validation

**Date:** 2026-11-29 UTC
**Product version:** ORM `0.1.0-rc.17`
**Host:** one owner-designated disposable AlmaLinux 10.3 / cPanel & WHM `138.0` build `29` test host
**Source:** merged `main` commit `f1dc0d450343c71b9868e334e78beee00ce987ce`

## Scope and source match

The installed cPanel page and its seven account identity, request guard, backend discovery, Podman discovery/lifecycle, and broker helper files matched the tested `main` source by SHA-256. The installed package was not changed.

An existing disposable cPanel account with no ORM instance and no account-owned EA Podman cache was used. A short-lived cPanel SSO session opened the page in a local headless Chrome browser. Screenshots contain only the first-run setup panel; cPanel navigation, account identity, address bar, session URL, domains, and host identifiers are excluded.

## Results

- The authenticated choice page returned HTTP 200 and displayed the native service and cPanel EA Podman paths.
- The native setup route returned HTTP 200 and detected Redis `7.2.17` and Valkey `8.1.10` server/CLI pairs at the displayed standard paths.
- The Podman setup route returned HTTP 200. The account inventory was verified empty; cPanel advertised the fixed Redis `6.2` and Valkey `7.2` packages. The page displayed the fixed account-level install commands and administrator prerequisites.
- Only GET requests were made. No package installation, ORM provision, service lifecycle operation, provider-policy change, or account-state mutation was performed. The account remained unconfigured.

## Sanitized screenshots

- [Backend choices](../../../screenshots/validation/cpanel-first-run-current-choices-live.png)
- [Native backend discovery](../../../screenshots/validation/cpanel-first-run-current-native-live.png)
- [EA Podman package guidance](../../../screenshots/validation/cpanel-first-run-current-podman-live.png)

The captures show only the live `#orm-first-run-setup` panel. No browser/session data or cPanel account identity is included.

## Limits

This is visual and GET-route evidence for one account and one cPanel build. It does not validate package installation, state-changing actions, missing-native-binary behavior, another cPanel theme, or another host combination. It is not a production support declaration.
