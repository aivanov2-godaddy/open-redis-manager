# Live Redis-to-Valkey migration preflight — 2026-11-29

## Test identity

- ORM source commit: `faf6c3b0a66bdc3640a5c202f7b70aa4399c6e61` (merged PR #273).
- Test system: one disposable cPanel host; host, account, and version identifiers are intentionally omitted.
- Execution: the exact public source commit was unpacked into a temporary directory, then its `AccountResolver` and `InstanceManager::migration_preflight` were invoked as root against one ORM-managed Redis instance and one ORM-managed Valkey instance. The temporary source directory was removed after execution.
- The WHM entry point and installed package files were not changed.

## Results

| Scenario | Result | Sanitized observation |
|---|---|---|
| Redis migration eligibility | PASS | Returned `ready` with `checks_passed`. |
| Valkey source rejection | PASS | Returned `blocked` with `source_backend_unsupported`. |
| Service state after the checks | PASS | Both tested ORM service units were still active. |
| Migration, snapshots, and backend switch | NOT RUN | The test invoked only the read-only preflight method. It did not pause writers, create or validate an RDB snapshot, change a manifest, stop a service, or switch a backend. |
| Authenticated WHM form and rendered result | NOT RUN | The code path was exercised directly through the exact source checkout; the updated WHM page was not installed or rendered. |

## Scope and limits

This verifies the read-only broker-side eligibility logic on one disposable test system for one Redis source and one Valkey source. It does not prove the check will display correctly in an authenticated WHM session, establish a supported host matrix, or validate the full Redis-to-Valkey migration and its rollback behavior.

No hostnames, IP addresses, domains, account identifiers, socket paths, credentials, SSO data, logs, Redis keys, or values are included in this record.
