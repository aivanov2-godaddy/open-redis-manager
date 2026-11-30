# Repeated cPanel Podman page GETs — 2026-11-30

## Scope

Rechecked the earlier observation that later page loads in one cPanel SSO session sometimes omitted the account's EA Podman section. The check used the owner-designated test host and its existing test account. The installed ORM page and `PodmanCacheDiscovery.php` hashes matched this checkout. The host ran cPanel & WHM `138.0 (build 29)`.

## Result

PASS: five ordinary GETs to the same ORM page in one SSO session each returned HTTP 200 on the same cPanel path, verified the authenticated account, and included the EA Podman section. Each response carried `Cache-Control: no-cache, no-store, must-revalidate, private`; no `ETag`, `Last-Modified`, or `Age` header was present.

The probe sent no POST or lifecycle action. The existing account-owned Redis Podman cache was not started, stopped, restarted, or reconfigured. No cache keys or values were read. The account, host, session URL, cookies, container identifier, socket path, response body, and raw command output were excluded from the record.

The 2026-11-21 omission was not reproduced. Its original cause remains unknown. This check covers one account, one host, and five sequential GETs; it does not establish behavior across browsers, cPanel versions, or other accounts.

## Repeatable check

`tests/cpanel-live-podman-repeat-get-smoke.py` performs the same bounded read-only check on a cPanel host. It requires `--confirm-read-only`, creates one temporary SSO session, and prints only sanitized pass/fail evidence. It does not submit form data or perform container actions.
