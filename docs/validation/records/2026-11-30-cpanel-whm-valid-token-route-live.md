# RC18 cPanel and WHM session-token positive-control live check

**Date:** 2026-11-30

**Platform:** AlmaLinux 10.3 with cPanel & WHM 138.0, build 29

**Installed package manifest:** `0.1.0-rc.18`, schema v3

**Result:** Passed on one owner-designated test system. This is narrow route evidence, not a supported-platform claim.

## Source binding

The installed cPanel page, WHM CGI, and shared session guard matched the corresponding files from merged source commit `694addc77a4d7b63c1f877847dced24208e03f3f`. The live harness came from current main commit `6932ba0f9d8ce80322e5c0b1e1ff4bea605db7f9`, which includes the valid-token positive control merged in PR #317.

| Checked file | SHA-256 |
|---|---|
| cPanel entry point | `618a73f17f4524afcac622f13dcb0ad9c78d7e171172b1daa91497762d31a3ad` |
| WHM CGI | `357b58768a881f679d7a160ea4241d03269dcbee458dcb9fbcbaad1f6803f364` |
| Shared session guard | `93633f51fcf66f0585b973f6ee3d598781f70f48bd5cd6b994c6dc5f3e20885f` |

This binds the three route files checked by the harness; it is not a comparison of every installed package file to current main.

## Probe and results

The harness opened fresh cPanel and root-WHM SSO sessions, loaded each page through its valid `cpsess` route, and sent only the fixed unsupported action `orm-csrf-probe-unsupported`. It then repeated the POST with the same session cookies but without the path token and with a different, syntactically valid ten-digit token.

| Check | cPanel | WHM |
|---|---|---|
| Valid SSO page route | HTTP 200 | HTTP 200 |
| Valid-token unsupported no-op POST | HTTP 200, ORM page returned | HTTP 200, ORM page returned |
| POST without `cpsess` path token | HTTP 401 | HTTP 401 |
| POST with mismatched token | HTTP 401 | HTTP 401 |

The broker remained enabled and active before and after the probe. No account was created or deleted, and no supported ORM action, service lifecycle operation, backend change, or Redis/Valkey data mutation was requested. The temporary harness copy was removed from the host after the run.

## Limits and sanitization

This verifies that both interfaces accept a valid-token POST positive control and reject missing or mismatched tokens on this one host. The POST action is intentionally unsupported; the probe does not validate any supported mutation, every operation-specific authorization path, another host/version, or the complete installed package against current main. ORM production support remains unestablished.

No hostname, IP address, domain, account identifier, password, session URL, cookie, response body, key, or value is included in this record.
