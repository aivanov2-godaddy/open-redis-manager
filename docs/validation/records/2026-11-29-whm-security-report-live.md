# Live WHM security report on current test build — 2026-11-29

## Test identity

- Repository source: merged `main` commit `c3bccc55685cd6e07c16a78c9aa4d6f6de56ffba` (PR #266).
- cPanel & WHM: `138.0 (build 29)`, RELEASE tier, AlmaLinux 10.3.
- ORM package: `0.1.0-rc.14`.
- The report engine and authenticated WHM form harnesses were copied from the repository, SHA-256 checked, run with cPanel's PHP CLI, and removed from the host afterward.
- Harness SHA-256: `tests/whm-live-security-report-engine.php` `d70d02d6a244896f4ed2e7d1033126bc54ff1a5c26716de82545c76e4fa3442a`; `tests/whm-live-security-report-form.php` `d5c07c7ee649c5b4a690446e2dcac67587b287296434731ea92728a0c55d9531`.
- The four installed report-path PHP components matched the repository SHA-256 digests at test time.

## Results

| Scenario | Result | Sanitized evidence |
|---|---|---|
| Read-only report engine | PASS | Broker fleet summary, report-only construction, and bounded audit read succeeded. The report correctly marked its evidence partial. |
| Authenticated WHM form | PASS | Root SSO rendered the report and the report-only POST; generated timestamp and eviction, operation, and optional client-authentication finding labels were present. The `security.report` success audit event was verified. |
| Report policy and service actions | NOT RUN | The check did not change policy, Redis/Valkey services, accounts, or backends. |
| Cache contents and secrets | NOT READ | No Redis keys, values, credentials, or client identities were queried or retained. |

The authenticated report POST intentionally consumed the report throttle and wrote its documented metadata-only success audit event. The separate report-engine check was read-only. The report form check's Valkey evidence gate verifies finding labels, not backend-attributed rows; this record therefore establishes one-host form coverage and does not claim per-backend attribution.

## Scope and limits

This run confirms the existing report path against the current cPanel build and source-matched ORM installation. It does not broaden supported-host coverage or establish production support. The generated report remained partial, and the live report content was not retained. Broader cPanel/WHM/OS and backend-version coverage remains open.

The record omits hostnames, IP addresses, domains, account identifiers, socket paths, credentials, SSO URLs/cookies, raw reports, journal lines, metrics, and Redis/Valkey key or value data.
