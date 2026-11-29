# Current-source cPanel and WHM session-token check

**Date:** 2026-11-29

**Platform:** AlmaLinux 10.3 with cPanel & WHM 138.0 RELEASE, build 29

**Result:** Passed for source-matched routes and no-token POST rejection on both plugin surfaces.

## Source and method

The installed cPanel page, WHM CGI, and shared session-request guard matched the repository source by SHA-256 before the test:

| File | SHA-256 |
|---|---|
| `packaging/cpanel/files/orm/index.live.php` | `618a73f17f4524afcac622f13dcb0ad9c78d7e171172b1daa91497762d31a3ad` |
| `packaging/whm/cgi/addon_open_redis_manager.php` | `9a7e72fafb44338b7fadf2531ad9b6e9af642a5ea0b127a912e2f2893d786c06` |
| `src/Orm/Security/SessionRequestGuard.php` | `93633f51fcf66f0585b973f6ee3d598781f70f48bd5cd6b994c6dc5f3e20885f` |

The root-only `tests/cpanel-live-session-token-smoke.py` harness opened fresh cPanel and WHM SSO sessions, loaded each ORM page through its valid `cpsess` route, and sent an unsupported no-op POST with the session cookies but without the `cpsess` path token. The harness kept the session URLs, cookies, account identity, and response bodies in memory; it emitted only sanitized status text. No supported ORM action was submitted.

## Results

| Check | Result |
|---|---|
| Installed source matched repository | Pass |
| Valid cPanel SSO route | HTTP 200 |
| cPanel POST without `cpsess` | HTTP 401 |
| Valid root WHM SSO route | HTTP 200 |
| WHM POST without `cpsess` | HTTP 401 |
| Redis/Valkey lifecycle or data operation requested | No |

The check confirms the token guard on one source-matched cPanel & WHM 138.0 build 29 host. cPanel documents the per-session security token as its request-forgery protection ([cPanel glossary](https://docs.cpanel.net/knowledge-base/cpanel-product/cpanel-glossary/)).

## Limits

This test covers rejection of no-token requests only. It does not exercise valid-token state-changing behavior, operation-specific authorization for every action, other cPanel releases, OS images, PHP handlers, or the install/uninstall matrix. The broader ORM host support gate remains open.
