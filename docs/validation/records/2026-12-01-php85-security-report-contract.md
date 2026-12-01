# Local PHP 8.5 security-report contract validation

## Test identity

- Repository source revision: `10b67cb63bd7fc321b8e978ec970447f250e7662`.
- Runtime: PHP 8.5.12 CLI, ZTS, Windows x64.
- `src/Orm/Security/WhmSecurityReport.php` SHA-256: `35fb1a0f0754b54b32fe16e2429196e01c940758e0e89878ceae8ea61b292fa7`.
- `src/Orm/Security/WhmSecurityReportPolicyStore.php` SHA-256: `3f7c151ffde92074710682f98a57787b7036da13f3c7271fa00e632ead6fd74f`.
- The report, policy, audit-log, and ACL tests ran from the checked-out repository at this revision. No cPanel server was used for this local run.

## Results

| Suite | Result | Scope and platform limits |
|---|---|---|
| `tests/whm-security-report.php` | PASS — 33 checks | Report-only findings, input bounds, unknown and partial data, backend attribution, redaction, and rate limits. POSIX ownership checks were skipped on Windows. |
| `tests/whm-security-report-policy.php` | PASS — 6 checks | Policy validation and behavior. POSIX file checks were skipped on Windows. |
| `tests/whm-audit-log.php` | PASS — 70 checks | Normalized audit parsing and export behavior. |
| `tests/whm-acl.php` | PASS — 19 checks | WHM authorization contract. |
| Deterministic PHP contract suite | 21 scripts passed; 2 platform skips; backup/restore self-test passed | Podman discovery and lifecycle suites skipped because this Windows runtime does not provide Linux Unix-socket ownership semantics. Several POSIX-only subchecks are also skipped as listed above. |

The PHP 8.5 runtime is included in the repository's PHP compatibility CI matrix. CI results are tracked by the pull request that adds the matrix entry.

## Scope and limits

This is local PHP-runtime compatibility evidence only. It does not validate cPanel integration, POSIX ownership and ACL behavior, Redis/Valkey services, a second host or operating system, or production support. The test suites use deterministic fixtures; they do not represent a live incomplete-fleet scenario.

No hostname, IP address, domain, account identifier, credentials, session material, report contents, metric values, or Redis/Valkey key or value data are included.
