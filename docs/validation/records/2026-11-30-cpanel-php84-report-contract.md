# cPanel PHP 8.4 report contract validation

## Test identity

- Repository source revision: `ba1e9c0eb87643f788d4253223fc93bf8c7a8d3c`.
- cPanel & WHM: `138.0 (build 29)`.
- cPanel bundled PHP CLI: `8.4.28` (NTS).
- The installed report-engine and policy-store source files matched this revision by SHA-256 before the tests ran. Their hashes are also recorded in the [current-source WHM report record](2026-11-30-whm-security-report-current-source.md).
- The test bundle contained only the two report test scripts and their two required source files. Its SHA-256 was `e277a0ec218b16236b01825857477337a5723e64fa821fe8318012500afc9820`.

## Results

| Suite | Result | Coverage |
|---|---|---|
| `tests/whm-security-report.php` | PASS — 36 checks | Report-only thresholds, unavailable and partial input states, stale or unknown counter evidence, bounded rate limiting, and POSIX rate-limit-file safety. |
| `tests/whm-security-report-policy.php` | PASS — 12 checks | Disabled defaults, validation, atomic persistence in a temporary directory, owner/mode enforcement, and symlink rejection. |

The test bundle and extraction directory were removed after the run. The tests used private temporary directories and did not change ORM policy, accounts, services, Redis/Valkey state, or keys.

## Scope and limits

This verifies selected report and policy contracts under the bundled PHP runtime on one cPanel build. The unavailable/partial inputs are fixtures, not a live incomplete-fleet scenario. It does not establish a supported cPanel, operating-system, Redis/Valkey, or PHP release matrix, and it does not establish production support.

No hostname, IP address, domain, account identifier, credentials, session material, report contents, metric values, or Redis/Valkey data are included.
