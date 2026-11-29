# Current-source native cPanel configuration round-trip — 2026-11-30

## Scope and source

- Host purpose: owner-designated disposable cPanel test system. Hostname, address, domain, account, credentials, and session details are omitted.
- cPanel & WHM: 138.0 build 29 RELEASE.
- OS: AlmaLinux 10.3.
- Tested source: the installed cPanel page, broker manager, broker client, and session guard matched the reviewed checkout by SHA-256 before execution.
- Target: one fresh cPanel account with no ORM instance or EA Podman cache, using a native Redis instance.
- The account-scoped EA Podman preflight used `ea-podman list`, which is available to the default jailed account where `ea-podman containers` is not.

## Scenario results

| Scenario | Result | Sanitized evidence |
|---|---|---|
| Fresh-account preflight | PASS | The source hashes matched, the account had no ORM state, and its owner-context EA Podman inventory was empty. The preflight did not provision an instance. |
| Native provisioning and asynchronous state | PASS | The authenticated setup route provisioned one empty native Redis instance and reached a stable running state. |
| Configuration change and page readback | PASS | One bounded eviction-policy change was submitted and read back through a fresh authenticated page request. |
| Configuration restoration | PASS | The complete original settings were restored and read back. The original configuration-file hash matched after restoration. |
| Data preservation and stop | PASS | The keyspace remained empty; the instance was stopped and the cPanel page and systemd agreed on its final state. |
| Cleanup | PASS | The disposable account, its ORM configuration and data directories, temporary backend and provider policy files, and remote smoke-test scripts were removed. No test instance or service remained. |

## Harness change

The first preflight attempt showed that cPanel's default jailed account cannot invoke `ea-podman containers`. The account-scoped, read-only `ea-podman list` command works in that context. The harness now uses `list`, and focused checks accept an empty inventory while rejecting a non-empty inventory before provisioning.

## Automated checks

- Focused configuration harness checks: 36 assertions passed.
- The configuration smoke `--help` invocation passed.
- `pre-commit run --all-files`: passed.
- Repository CI results are recorded by the associated pull request.

## Limits and sanitization

This validates one native configuration round-trip on one cPanel host. It does not establish the native-missing setup path, EA Podman lifecycle, other PHP handlers, other cPanel releases, other operating systems, or production support. The harness does not delete its disposable account automatically; cleanup was completed manually after the run.

This record excludes hostnames, addresses, domains, account names, credentials, session URLs, socket paths, raw command output, and Redis data. Original host policy files were absent before the run and were restored to that absent state. Existing accounts and their Redis/Valkey services were not selected by the test.
