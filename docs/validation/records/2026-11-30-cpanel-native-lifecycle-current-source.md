# Current-source native cPanel lifecycle — 2026-11-30

## Scope and source

- Host purpose: owner-designated disposable cPanel test system. Hostname, address, domain, account, credentials, and session details are omitted.
- cPanel & WHM: 138.0 build 29 RELEASE.
- OS: AlmaLinux 10.3.
- Tested source: installed cPanel page, broker manager, broker client, and session guard matched the checkout by SHA-256 before the run.
- Target: one fresh cPanel account with no ORM instance or EA Podman cache; native Redis was selected for the test.
- Test policies: original backend and provider policy files were absent. Temporary Redis selection and Advanced exposure were used only for this test and removed afterward.

## Results

| Scenario | Result | Sanitized evidence |
|---|---|---|
| Fresh-account preflight | PASS | Source hashes matched; the account had no ORM instance or EA Podman inventory. No instance was created during preflight. |
| Native provisioning and configuration | PASS | The authenticated setup route provisioned one native Redis instance. One bounded eviction-policy update was read back, the complete original settings were restored, and the original config-file hash matched. |
| Authenticated native service lifecycle | PASS | The cPanel session submitted stop, start, and stop. After start, the page and systemd reached the running state; the backend and socket were unchanged. |
| Data and configuration preservation | PASS | Redis PING succeeded; the keyspace remained empty; settings and config hash were unchanged after restart. |
| Final state and cleanup | PASS | The service was stopped. The disposable cPanel account, its ORM config/data, service enablement, temporary policy files, and remote test scripts were removed. The original absent-policy state was restored. |

## Automated validation

- Configuration harness assertions: 40 passed.
- AUTH harness assertions: 18 passed.
- `pre-commit run --all-files`: passed.
- `git diff --check`: passed.

## Limits and sanitization

This is one-host evidence for authenticated native Redis lifecycle on AlmaLinux 10.3 and cPanel & WHM 138.0 build 29. It does not establish native Valkey lifecycle, other cPanel releases, operating systems, PHP handlers, themes, or production support. It validates the exercised stop/start/stop route only, not every mutation or all authorization paths.

The record excludes hostnames, addresses, domains, account names, credentials, session URLs, socket paths, raw command output, and Redis data. Existing accounts and services were not selected or changed.
