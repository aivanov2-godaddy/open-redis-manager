# Current-source WHM security report validation

## Test identity

- Repository source revision: `fd1291ddfe43d498268f372bb4921ae410d7a2bf` (merged PR #343).
- cPanel & WHM: `138.0 (build 29)`.
- The report engine, authenticated WHM form, session guard, ACL, and audit components installed on the owner-designated test host matched the repository files by SHA-256 before the checks ran.
- The two live harnesses were copied to temporary paths on the test host, verified by SHA-256, run with cPanel's PHP CLI, and removed afterward. A follow-up check confirmed both temporary files were absent.

## Source match

| Repository file | SHA-256 |
|---|---|
| `src/Orm/Cpanel/BrokerClient.php` | `29a07fd48d9febc279c5ca9b419ac3216edeccda5f43590466a801b69dc7ad3c` |
| `src/Orm/Security/WhmAuditLog.php` | `3a4ad9c8cbc3e07674fc99a28a1efb748a411db56f81bed3c126b8cac5b0a153` |
| `src/Orm/Security/WhmSecurityReportPolicyStore.php` | `3f7c151ffde92074710682f98a57787b7036da13f3c7271fa00e632ead6fd74f` |
| `src/Orm/Security/WhmSecurityReport.php` | `24f1c3191b89ca00163954627f3ac1d42f1cb8b0c0878e7a8bdb1059f97116de` |
| `packaging/whm/cgi/addon_open_redis_manager.php` | `cb50b0a77014c83d42d40de77343f186a534ae51b0c3f6ee5e72e171718864c0` |
| `src/Orm/Security/SessionRequestGuard.php` | `93633f51fcf66f0585b973f6ee3d598781f70f48bd5cd6b994c6dc5f3e20885f` |
| `src/Orm/Security/WhmAcl.php` | `744be523d7fa46e867f121ba24f1bcc18ea1515297c27efff90edf0e5bace7b5` |
| `src/Orm/Security/WhmAuditEventWriter.php` | `cabc896e3307955d42b9c8ab9a0b946af11e439b5b199ccb036a8cd7d022210e` |

Harness hashes:

- `tests/whm-live-security-report-engine.php`: `3c85419e78e06120d2a3279a095c8eceeb2515269a818ee476c37d8b60601fc8`.
- `tests/whm-live-security-report-form.php`: `04616f93a53ea58b75e0e2006518ed440ce221910a6fb967e251f97753bf5c67`.

## Results

| Scenario | Result | Sanitized evidence |
|---|---|---|
| Read-only report engine | PASS | Broker fleet summary, report construction, report-only mode, and bounded audit-source read succeeded. The report correctly remained partial. |
| Authenticated WHM form | PASS | Root SSO rendered the report form; the report-only POST generated a report and its metadata-only `security.report` audit event was verified. |
| Policy and service actions | NOT RUN | No policy, threshold, backend, service, account, or Redis/Valkey state was changed. |
| Cache contents and secrets | NOT READ | The checks did not query keys, values, credentials, or client identities. |
| Temporary harness cleanup | PASS | Both temporary copies were removed; a follow-up check confirmed they were absent. |

The authenticated POST intentionally consumed the one-minute report throttle and wrote one success audit event. The report content and audit journal were not retained. The generated report remained partial, so this run does not establish complete fleet coverage.

## Scope and limits

This verifies the current repository source against one cPanel & WHM build and exercises the report engine and authenticated form on that test host. It does not expand the supported cPanel/WHM, operating-system, Redis, Valkey, or EA Podman matrix, and it does not establish production support. Broader host/version coverage and additional unavailable or partial-source variants remain open under [issue #71](https://github.com/aivanov2-godaddy/open-redis-manager/issues/71).

No hostname, IP address, domain, account identifier, socket path, credential, SSO URL/cookie, raw report, journal line, metric value, or Redis/Valkey key or value is recorded here.
