# Existing-instance database count and persistence

**Status:** read-only status source implementation; editor design only. ORM does not offer a database-count or persistence editor for existing instances. This document defines the evidence needed before either control can be exposed. It does not declare a supported Redis, Valkey, cPanel, or host version.

## Current boundary

Root WHM can set a 1–16 logical-database default and package ceiling for **new** direct instances. The chosen value is recorded in the instance manifest. Existing direct instances keep their provisioned count when provider defaults or package rules change. Their canonical configuration uses `save ""` and `appendonly no`; ORM's explicit RDB snapshot/restore feature is a separate, operator-triggered operation. cPanel and WHM currently edit only bounded memory, eviction, client-count, and idle-timeout settings. EA Podman containers and their persistence belong to cPanel and are outside this design.

An account owns its Redis/Valkey process and private socket. It can change runtime behavior through that socket even when ORM's root-owned saved configuration is unchanged. An editor must therefore compare the saved manifest/configuration with a fresh runtime observation and fail closed on drift. A provider policy is a provisioning ceiling, not a way to rewrite existing instances silently.

## Read-only WHM status

Root WHM can inspect one selected, verified ORM-managed direct instance. The broker reads the canonical root-owned manifest/config and returns its provisioned logical-database count plus fixed saved-state labels for scheduled RDB (`save ""`) and AOF (`appendonly no`). If the service is running, its account socket and process generation must verify before the broker runs three fixed `CONFIG GET` queries for `databases`, `save`, and `appendonly`. Each reply is bounded and parsed into `matched`, `changed`, or `unknown`; raw replies never leave the broker. The broker resolves cPanel identity again and checks the manifest, config generation, and process generation after sampling. A stopped service, malformed reply, changed process, or unverified socket produces unknown live settings or no result. This observation is sequential, not an atomic Redis snapshot, and it does not read key names, values, or persistence files or prove that any write is durable.

The WHM response is private and expires after 60 seconds. It contains the account name, backend, saved database count, fixed live classifications, service state, sample time, optional policy evidence, and an optional highest populated index. The index is derived from one additional bounded, fixed `INFO keyspace` request when the live database count matches. No key names or values are returned. The account-scoped root route has the normal broker rate limit. It does not edit configuration, restart a service, repair drift, or target EA Podman. Source fixtures exercise authorization, classification, drift, generation changes, client validation, and WHM rendering. Installed-package behavior still needs disposable-host validation.

After parsing the frame, the broker checks the kernel peer UID, applies the per-account rate limit and permits up to four persistence workers. A non-root peer receives a fixed denial before any worker starts. Each worker enters a confirmed process group before checking the maintenance lock, uninstall transactions and maintenance marker. A refused lock or unsafe state closes the connection without reading any account. A refused attempt counts toward the same one-request-per-account, five-second limit.

The parent monitors a bounded reply pipe. Its 12-second monotonic deadline starts before worker creation and covers maintenance admission, account resolution, identity/configuration checks, systemd reads, and up to four CLI queries (three CONFIG GET queries and one conditional INFO keyspace). The child holds shared admission through observation and parent validation of the public reply. The parent acknowledges a valid frame and checks for a clean worker exit before forwarding it. Timeout signals the confirmed child group and returns only a fixed error. This deadline applies to the persistence job. Other synchronous broker operations still share the selector thread. Process-group timeout, descendant cleanup, and concurrent-client behavior still require isolated Linux and installed-package evidence under [issue #451](https://github.com/aivanov2-godaddy/open-redis-manager/issues/451) and the [Actions-free Linux quality gate](https://github.com/aivanov2-godaddy/open-redis-manager/issues/471).

## Read-only database-count impact preview

After inspecting a running direct instance with matching live settings, root
WHM can preview a proposed count from 1 through 16. The preview refreshes the
observation and rejects stale, changed, or unknown settings. It explains the
potential interruption for an increase and the data-loss risk for a decrease.
It displays the current effective package ceiling and policy mode when the broker can verify them. Older brokers or unavailable policy leave eligibility unknown. The ceiling applies to new provisioning and does not change existing instances. The broker can summarize the highest populated index from a bounded `INFO keyspace` response. Only that index is returned, with `-1` representing an observed empty keyspace. Unavailable, unrecognized, or inconsistent replies leave occupancy unknown. The preview reports whether keys were observed in indexes that would be removed. This sequential observation can become stale immediately and cannot prove that a decrease is safe. The preview does not read keys or values, pause writers,
create a snapshot, or authorize an apply. Database and persistence editing
remain host-controlled until the release gates below are satisfied.

## Candidate transitions

| Change | Preconditions before any mutation | Consequence and proposed handling |
|---|---|---|
| Increase database count | Exact backend/version supported; canonical manifest/config; stopped service or a version-proven safe runtime method; sufficient package ceiling. | A restart may interrupt clients. Stage an updated config and verify the restarted service accepts the new count. Do not claim a live change until tested for each version. |
| Decrease database count | All increase checks; application writers paused; a verified safety snapshot; prove every database index that would disappear is empty and stays empty through the switch. | Reject any populated or unprovable high index. Never discard or remap keys automatically. Resume writers only after readback and connectivity checks. |
| Enable scheduled RDB | Exact version and allowlisted `save` schedule; quota, free-space and fork-memory preflight; verified safety snapshot; downtime/write-failure warning. | Snapshot failures can reject writes when the backend's stop-writes policy applies. A successful config write alone does not prove a durable snapshot. Require a completed, validated save and runtime readback. |
| Enable AOF | Separate exact-version design for single-file versus multipart AOF; bounded disk and rewrite headroom; verified safety snapshot; explicit durability and latency choice. | Initial conversion can fork and write substantial data. Do not report success until rewrite completion, validated file state, runtime readback, and a controlled restart test. Never delete uncertain AOF artifacts during rollback. |
| Disable or weaken persistence | Explicit administrator confirmation and application-writer pause; verified independent backup; account and data-retention review. | Restart can lose data written after the last durable point. Warn that ORM's explicit snapshots do not become automatic persistence. Preserve prior files until a separately reviewed cleanup. |

Redis documents `CONFIG SET` as a runtime operation and says enabling AOF starts a background save; this does not establish that ORM can safely apply every setting on each installed version. Redis 7 and later use multipart AOF files. Redis and Valkey describe different RDB/AOF durability, latency, and disk tradeoffs. See [Redis configuration](https://redis.io/docs/latest/management/config/), [Redis persistence](https://redis.io/docs/latest/operate/oss_and_stack/management/persistence/), [Redis CONFIG SET](https://redis.io/docs/latest/commands/config-set/), and [Valkey persistence](https://valkey.io/docs/topics/persistence/).

## Read-only persistence scenarios

Root WHM can preview the consequences of neither persistence mode, scheduled
RDB, AOF, or both after a fresh matching direct-instance observation. The
scenarios describe prerequisites and recovery risks without selecting a save
schedule or fsync policy. They do not inspect disk space, verify backups,
authorize a transition, or change configuration. Drift and stale observations
suppress the preview.

## Required transaction and authorization

The actor must be root WHM for an existing-instance edit. No reseller or cPanel form may submit raw configuration directives. A future request would carry typed, allowlisted values and an exact preview revision, never arbitrary Redis commands. Under the per-account operation lock, the broker must re-resolve trusted cPanel identity and package, validate the manifest, canonical config, service state, backend version, current runtime settings, and revision, then recheck the effective package ceiling. A provider default change must never mutate an existing instance. Direct and EA Podman controls must remain separate.

The preview must show the current and proposed settings, required service interruption or background work, possible write rejection, data-loss window, disk/CPU cost, and rollback limit. The apply path must bind that preview to exact account, manifest/config digests, backend/version, service generation, and requested values. Before mutation it needs a validated safety snapshot with enough protected disk space. Stage and fsync a root-owned canonical config, record a durable operation phase, perform a bounded state transition, verify runtime settings and data shape, then atomically publish and fsync the new state. Do not reuse the four-field live editor's rollback as proof: it does not cover database-index loss, AOF conversion, or writes accepted after a persistence change.

After interruption, timeout, ENOSPC, failed background save/rewrite, restart failure, or failed rollback, report **unknown/recovery required** and block another automatic attempt for that account. Keep the prior config, snapshot, and any uncertain persistence artifacts for operator review. Never call a configuration-file rollback a data rollback. Readback must distinguish saved-file state, live state, snapshot validity, and actual persistence progress.

## Release gates

1. Define and test exact Redis and Valkey package versions and allowlisted directives; include their config-file and runtime behavior, restart requirement, RDB/AOF format, and disk ownership. Redis 6.2.24 and Valkey 7.2.16 from prior isolated probes are candidates, not a support claim.
2. Add account-scoped fixtures for high-index populated/empty databases, concurrent writers, stale preview, package-ceiling reduction, account rename/removal, reseller denial, config drift, ENOSPC, failed save/rewrite, partial restart, interruption at every durable phase, and uncertain rollback. No application key or value may enter status/audit output.
3. Validate source-matched packages on a disposable cPanel host with a recoverable snapshot and **only explicitly owned test accounts**. Record version, service and filesystem effects, real disk pressure, restart/recovery, and sanitized results. A shared production host cannot establish the global release gate.
4. Review data-retention and backup behavior before exposing any toggle. Keep database count and persistence labeled **host controlled** in the UI and feature matrix until all applicable gates pass.
