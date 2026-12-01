# Current-source local PHP 8.5 security-report contract validation

## Test identity

- Repository source revision: `4eb1449fe044d794e57059c303df2f2d95b567b3` (`origin/main`).
- Runtime: PHP 8.5.12 CLI, ZTS, Windows x64.
- `src/Orm/Security/WhmSecurityReport.php` SHA-256: `35fb1a0f0754b54b32fe16e2429196e01c940758e0e89878ceae8ea61b292fa7`.
- `src/Orm/Security/WhmSecurityReportPolicyStore.php` SHA-256: `3f7c151ffde92074710682f98a57787b7036da13f3c7271fa00e632ead6fd74f`.
- `tests/whm-security-report.php` SHA-256: `efbff4a0ff67aa19da2cf84e4e1fdfc1250aca8cfad848e3cb4cdb8ad564afbf`.
- `tests/whm-security-report-policy.php` SHA-256: `086eeb4ac44cbec9cbca77898b3feb5f67ded727228e053c36952287bd3361ce`.
- Both test scripts ran from the checked-out repository at this revision. No cPanel server was used.

## Results

| Suite | Result | Platform limits |
|---|---|---|
| `tests/whm-security-report.php` | PASS — 33 checks | POSIX rate-limit ownership checks were skipped on Windows. |
| `tests/whm-security-report-policy.php` | PASS — 6 checks | POSIX file checks were skipped on Windows. |

The report contract checks cover report-only findings, input bounds, unknown and partial data, backend attribution, redaction, and rate limits. The policy contract checks validate stored threshold policy behavior.

## Scope and limits

This is deterministic local contract evidence for the current source revision. It does not validate cPanel integration, POSIX ownership and ACL behavior, Redis/Valkey services, the authenticated WHM form, a live incomplete-fleet scenario, another host or operating system, or production support. Issue #71 remains open for those live and compatibility gates.

No hostname, IP address, domain, account identifier, credentials, session material, report contents, metric values, or Redis/Valkey key or value data are included.
