# cPanel and WHM mismatched-session-token probe

**Date:** 2026-11-29

**Platform:** AlmaLinux 10.3 with cPanel & WHM 138.0 RELEASE, build 29

**Result:** Passed on the recorded installed source revision; scope is limited to platform session-token rejection.

## Source and method

The live harness created fresh cPanel and root-WHM SSO sessions and loaded each plugin page through its valid `cpsess` route. It then submitted the same unsupported no-op action using the original session cookies in two cases: without a `cpsess` path component, and with a different but correctly formatted ten-digit token. It retained session URLs, cookies, account identity, and response bodies only in memory.

Before the probe, installed components matched source commit `dbd1e9842a6eab4ae0140508a8335aaee1fc1bc4` by SHA-256:

| File | SHA-256 |
|---|---|
| cPanel entry point | `618a73f17f4524afcac622f13dcb0ad9c78d7e171172b1daa91497762d31a3ad` |
| WHM CGI | `9a7e72fafb44338b7fadf2531ad9b6e9af642a5ea0b127a912e2f2893d786c06` |
| Shared session guard | `93633f51fcf66f0585b973f6ee3d598781f70f48bd5cd6b994c6dc5f3e20885f` |

That revision is the first parent of the then-current merge commit `e636cbe7fad074a8c5118a7997af77d8c7f530cb`. Its cPanel entry point and shared guard still match current `main`; the WHM CGI does not, because PR #301 changed the report page. Therefore this record does not claim that the updated current-main WHM page was exercised.

## Results

| Check | Result |
|---|---|
| Valid cPanel SSO route | HTTP 200 |
| cPanel POST without a `cpsess` path token | HTTP 401 |
| cPanel POST with a mismatched ten-digit token and the same SSO cookie | HTTP 401 |
| Valid root-WHM SSO route | HTTP 200 |
| WHM POST without a `cpsess` path token | HTTP 401 |
| WHM POST with a mismatched ten-digit token and the same SSO cookie | HTTP 401 |
| Supported ORM action or Redis/Valkey operation submitted | No |

The temporary harness copy was removed after the run. No Redis/Valkey service, account, policy, or data was changed. No host, domain, account name, IP address, session URL, cookie, or response body is recorded here.

## Limits

This verifies rejection of invalid-session POSTs on one host and one installed source revision. It does not test a supported ORM action, valid-token mutation behavior, the current-main WHM report page, other cPanel releases or operating systems, PHP handlers, or a production support matrix. Re-run it after the current-main WHM CGI is installed to verify the updated report page under the same wrong-token scenario.
