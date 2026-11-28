# Source-matched ORM rc.14 cPanel and WHM session-token smoke — 2026-11-29

## Test identity

- Installed ORM version: `0.1.0-rc.14`.
- Installed plugin source: commit `71fef8fe5708232f1982b67b730957e910f0f1a2` (PR #259).
- Smoke harness source: `tests/cpanel-live-session-token-smoke.py` from merged commit `2bdebf172f0800faed21678434d2dd70d84ee2d5` (PR #268).
- Host purpose: owner-designated disposable cPanel test system.
- cPanel & WHM: 138.0, build 29.
- The installed cPanel entry point, WHM entry point, and session request guard each matched the recorded plugin source commit by SHA-256 before the test ran.

## Scenario results

| Scenario | Result | Sanitized observation |
|---|---|---|
| Installed-source identity | PASS | All three installed entrypoint/security files matched commit `71fef8f`. |
| Authenticated cPanel entrypoint | PASS | A fresh cPanel SSO session loaded the plugin through its valid `cpsess` route with HTTP 200. |
| cPanel POST without path token | PASS | An unsupported no-op action submitted with the valid session cookie but without the `cpsess` path token was rejected with HTTP 401. |
| Authenticated WHM entrypoint | PASS | A fresh WHM SSO session loaded the plugin through its valid `cpsess` route with HTTP 200. |
| WHM POST without path token | PASS | The same unsupported no-op probe without the `cpsess` path token was rejected with HTTP 401. |
| Persistent state changes | NONE | The harness only created temporary SSO sessions and sent unsupported no-op probes; it did not change service, configuration, or Redis/Valkey data. |
| Browser screenshot | NOT RUN | This was an HTTP route/session smoke, not a visual browser review. |

## Result and limitations

- Current cPanel and WHM session-token route behavior passed on this one test host for the source-matched rc.14 entrypoints.
- This provides evidence for valid-session routing and rejection of POSTs without the path token. It does not validate valid-token lifecycle mutations, WHM ACL matrices, account isolation, fresh install, upgrades, backups, restore, migration, recovery, uninstall, AUTH behavior, other operating systems/themes, or a supported host matrix.
- ORM support decision: `NOT ESTABLISHED`.

## Sanitization review

This record contains no hostname, IP address, domain, account name, container identifier, socket path, credentials, API tokens, session URL, private key material, key/value data, or raw command output.
