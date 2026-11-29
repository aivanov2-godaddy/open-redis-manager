# Native cPanel configuration round-trip — 2026-11-29

## Scope and source

- Host purpose: owner-designated disposable cPanel test system. Hostname, address, domain, account, credentials, and session details are omitted.
- cPanel & WHM: 138.0 build 29 RELEASE.
- OS: AlmaLinux 10.3.
- Repository base revision: `f69b4823baae`; the tested broker module matched the worktree source by SHA-256.
- Installed cPanel page SHA-256: `618a73f17f4524afcac622f13dcb0ad9c78d7e171172b1daa91497762d31a3ad`.
- Broker manager SHA-256 during the test: `1cdc9bec144163841309785059869adc30fabb9bbb0e1f4eaa833098234dbb66`.
- PHP handler details were not separately recorded for this scenario.
- Target: one fresh, empty native Redis instance on a disposable test account.

## Scenario results

| Scenario | Result | Sanitized evidence |
|---|---|---|
| Native provisioning and asynchronous state | PASS | Provisioning returned an accepted `starting` state. Fresh authenticated page reads waited for the page and systemd to report a stable running instance before proceeding. |
| Configuration change and page readback | PASS | One bounded eviction-policy change was submitted; a subsequent authenticated GET read back the exact requested settings. |
| Configuration restoration | PASS | The original settings were submitted and read back exactly. The original configuration-file hash matched after restoration. |
| Data preservation and stop | PASS | The keyspace remained empty throughout; the test instance was stopped, and cPanel and systemd agreed on the final state. |
| Test cleanup and host baseline | PASS | The disposable account and its account-scoped ORM directories and systemd timer stamp were removed. Temporary policy files and temporary test backup/staging directories were removed. The original broker manager file was restored; the broker and pre-existing account instance remained active. Existing root and account EA Podman Redis containers were unchanged. |

## Automated checks

- Focused configuration harness checks: 33 assertions passed.
- Focused authenticated cPanel smoke checks: 18 assertions passed.
- `pre-commit` checks passed after clearing inherited malformed `GIT_CONFIG_*` values for the hook process; the prior values were restored afterward.
- `git diff --check` passed.

## Limits

This validates one native configuration round-trip on one cPanel host. It does not establish the full lifecycle, native-missing setup path, EA Podman lifecycle, other PHP handlers, other cPanel releases, other operating systems, or production support. The test harness does not delete its disposable account automatically; manual cleanup was completed after this run.

## Sanitization

This record excludes hostnames, addresses, domains, account names, credentials, session URLs, socket paths, raw output, and Redis data. Existing host policy and pre-test broker state were restored and checked after the test.
