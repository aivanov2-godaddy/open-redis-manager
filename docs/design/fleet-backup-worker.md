# Queued whole-fleet backup design

Status: design for [issue #428](https://github.com/aivanov2-godaddy/open-redis-manager/issues/428). A root-only job store and name-seal worker slice exist on the implementation branch. No target backup worker, WHM action, or scheduled backup is available. The issue stays open.

The per-account publication journal is described in [backup-transaction.md](backup-transaction.md), and its root-only operator recovery command is documented in [backups-recovery.md](../guides/backups-recovery.md). The [job store foundation](fleet-backup-job-store.md) seals bounded metadata but does not supply an executable fleet job.

## Decision and current boundary

The root-only `fleet.backup.plan` request returns live, bounded candidate pages. It is useful for a preview, but its offsets can change while accounts are added or removed. It cannot authorize execution or serve as a job's immutable target list. The existing WHM batch creates or restores snapshots for at most two selected running accounts in one synchronous request.

An executable whole-fleet worker must wait for the backup transaction and shared admission rules below. The earlier `InstanceManager::_create_backup_locked` path chose its snapshot ID inside the operation, published by rename, and removed older retained snapshots without stage or directory fsync. The per-account journal slice now allocates the ID before mutation and blocks interrupted attempts. If the process stops between publication, retention pruning, and the job receipt, the caller cannot prove whether the snapshot was created. It must not retry automatically: another snapshot could be created and an older one pruned. `InstanceManager::backups` now reports `backup_recovery_required` for an interrupted transaction; it also rejects an unexplained excess-entry directory.

Selected-account backup routes now use one durable rate ledger; the batch reserves up to two eligible accounts atomically before either operation. The ledger preserves the 60-second per-account window and one five-second global submission window across cPanel, WHM, process restarts, and a future worker. `InstanceManager` rechecks maintenance admission and consumes the reservation before taking its instance lock. The broker still runs these selected-account requests synchronously. The root-only job store and name seal do not execute targets; verified inventory, target claims, receipts, and UI remain separate release gates.

## Scope and trust boundary

- Only verified ORM-managed direct Redis and Valkey instances are targets. EA Podman containers and data remain under cPanel ownership. There is no whole-fleet restore action.
- Root WHM must require its current ACL, valid session, POST and CSRF context, and an explicit confirmation that names the operation and its possible partial outcome. The browser may not submit target names, paths, snapshot IDs, or commands. The broker must also require a root peer for submit and status.
- A protected job directory under `/var/cpanel/orm/` must be root-owned mode `0700`. Job, inventory, rate, and recovery files must be regular, single-link, root-owned mode `0600`; every path component and opened inode must be checked. Reject symlinks, unexpected files, unknown schema fields, and oversized records. Use a random opaque job ID and fixed installed worker argv.
- One active fleet backup job and one active worker are allowed. A second submission must fail closed while a job is queued, running, interrupted, or has unresolved target outcomes. Keep bounded terminal history; prune only verified terminal records under the queue lock. Status and audit must expose fixed states, counts, times, and account-level outcomes only, never RDB bytes, filesystem paths, credentials, Redis keys or values, socket details, raw command output, or free-form errors.

## Inventory seal before backup work

1. A root-only submit operation persists a `queued` record and returns promptly. A packaged root systemd worker/timer picks up the record; a lost launch acknowledgement must leave the queued record inspectable. No account backup occurs in the WHM request.
2. The worker validates the root instance directory, enumerates and sorts at most 10,000 names once, rejects duplicate or unsafe records, and durably seals this candidate-name list. Account additions after this seal belong to a later job. If the enumeration or its durable write fails or exceeds the cap, stop before any backup and report unknown inventory coverage.
3. Before any backup, the worker verifies the sealed names in work units of at most 16 identities with a bounded time budget; service-state probes use a smaller cap if their timeouts require it. Each eligible row records the username, cPanel UID/GID, instance-directory device/inode, validated backend and manifest digest, active service state, and package-policy retention observed at preflight. Malformed names, symlinks, untrusted metadata, missing or reused identities, invalid manifests, stopped services, and unavailable policy become explicit skipped or unknown coverage. Do not copy Redis data, AUTH values, or manifest contents into the job record.
4. Persist and fsync the complete verified inventory and coverage counters before the first target changes state to `in_progress`. A crash during inventory construction must not continue from an unsealed or partially validated list. It may restart inventory from the immutable name list only after validating its digest; otherwise mark the job unknown and require a new confirmation. The live `fleet.backup.plan` pages are never substituted for this seal.

The record and inventory layout must have explicit byte and file-count caps in addition to the 10,000-name cap. Design targets are one active job, at most 16 retained terminal jobs, at most 2 MiB per sealed inventory, and at most one 16-account verification work unit per activation. A cap failure is a visible partial or unknown result, never silent truncation.

## Per-target transaction and restart policy

The worker processes one account at a time. It holds a validated shared maintenance admission lock for that account operation, so the signed updater's exclusive maintenance transition can wait for it. The per-target order is maintenance admission, durable rate reservation, durable job claim, instance operation lock, then backup lock. Release the rate and job locks before the instance operation. The worker must not hold the queue lock while running Redis or Valkey. Test this order against normal broker backups, account cleanup, and update maintenance.

Before a target operation, reserve a global and per-account cooldown in one root-private, fsynced rate ledger shared by the existing cPanel/WHM backup paths and the worker. Use at least the existing five-second global and 60-second account windows. A reservation consumed before a failed or interrupted attempt is deliberately conservative; a restart cannot erase it. Do not launch a target if the ledger or maintenance state cannot be verified.

Persist `in_progress` and an operation identifier before invoking the backup. Then, inside the account operation lock and immediately before the backup CLI, resolve the cPanel name again and compare saved UID/GID and instance-directory device/inode; re-read and validate the root-owned manifest, backend, service-active state, current package policy, effective retention (including provisioned defaults and enforcement mode), and backup directory. A missing, reused, stopped, changed, or unverified account is skipped without invoking Redis. Recheck after the operation as well; external cPanel account changes are not assumed to honor ORM's lock.

The backup manager needs a durable transaction boundary: allocate the opaque snapshot ID before mutation, persist it with the target claim, validate the RDB with the fixed backend checker, fsync staged bytes, publish safely, fsync the backup directory, and journal retention steps so interruption cannot silently discard existing snapshots or make an excess-entry directory look healthy. Recovery may recognize a verified, retained planned ID; it must never infer success from a CLI exit alone. Any uncertain publication or pruning state is `unknown`, blocks later automatic attempts for that account, and requires operator review. No automatic retry is allowed for an `in_progress` or `unknown` target. A safe preflight failure may be rechecked before any mutation, but it does not become an automatic backup retry.

After a verified operation, atomically persist one fixed per-target result and fsync the record before moving on. An interrupted worker may resume untouched `pending` targets only after verifying the sealed inventory and job lock; it must first turn the old `in_progress` target into `unknown` without calling backup again. The worker must not convert an uncertain outcome to success just because a snapshot name is visible. An unresolved target remains blocked in subsequent jobs until an explicit, audited reconciliation establishes its state.

## Coverage and status contract

Use separate counters for `discovered`, `eligible`, `skipped`, `completed`, `failed`, `unknown`, and `pending`. Preserve a count of malformed entries and a `cap_exceeded` flag; if work stopped at the cap, unscanned count is unknown rather than invented. `discovered` means syntactically valid names in the sealed enumeration; `eligible` means identities verified for running ORM-managed direct instances at preflight. The account-level result is one of `pending`, `in_progress`, `completed`, `failed`, `skipped`, or `unknown`, with a fixed reason code when applicable. Counts must reconcile to the sealed inventory and outcomes; corruption is `unknown`, never zero-filled.

| Job state | Permitted next state | Meaning |
| --- | --- | --- |
| `queued` | `inventory`, `unknown` | No target backup started. |
| `inventory` | `ready`, `unknown` | Name list is sealed; identity and service preflight is incomplete. |
| `ready` | `running`, `partial`, `unknown` | Verified target inventory is sealed; no target claim is active. |
| `running` | `complete`, `partial`, `unknown` | At most one target is `in_progress`; pending targets may resume after interruption. |
| `complete`, `partial`, `unknown` | None without explicit audited reconciliation | Terminal receipt; `unknown` also blocks new attempts for affected identities. |

For a sealed inventory, `discovered = eligible + skipped_preflight + unknown_preflight`. After processing, `eligible = completed + failed + skipped_after_preflight + unknown_after_preflight + pending + in_progress`. The displayed `skipped` and `unknown` totals combine their preflight and later components. Reject a record whose components do not reconcile. An interrupted `in_progress` target becomes `unknown` before any pending target resumes.

A job is a **complete fleet backup** only when the inventory was sealed without cap or identity gaps, every discovered managed direct instance was eligible, and every eligible target has a verified retained snapshot and `completed` receipt. A finished job with any skipped, failed, unknown, pending, or unscanned account is `partial` or `unknown` and must say so in WHM. A stopped service is skipped, not counted as backed up. Historical counts do not claim that later account additions were covered.

## Implementation order and verification gates

1. Harden `src/Orm/Broker/InstanceManager.pm` backup publication and retention with a planned ID and durable transaction/recovery semantics. Add fault injection around stage fsync, rename, directory fsync, each prune, and receipt write. Preserve existing selected-account behavior and retained snapshots on every failure path.
2. The selected-account paths use `BackupRateLedger.pm` and validated maintenance admission. Reuse these exact boundaries in the external worker, and prove concurrent worker and selected-account requests cannot bypass rate or lock ordering across restarts.
3. Add a strictly validated job store and worker with the inventory seal, bounded work units, atomic records, one-worker lock, fixed outcomes, and no retry of uncertain targets. Package the worker and service/timer through the release install map and update-preview allowlists; test install, upgrade, rollback, and uninstall behavior.
4. Add root broker submit/status operations and strict PHP client validation. Wire the existing WHM `SessionRequestGuard` and root ACL to a POST confirmation and private/no-store status view. Audit fixed metadata only; an older broker must leave the control unavailable.
5. Test root denial, CSRF and old-broker responses; malformed/symlinked/oversized metadata; disappearing and reused accounts; service and policy changes; partial and large-fleet coverage; duplicate submission; queue corruption; lock contention; maintenance overlap; persisted cooldown after restart; each interruption point; no automatic retry of unknown targets; and absence of Podman calls. Run Linux filesystem tests and source-matched disposable cPanel host validation before claiming operational support.

No production account, database, or customer data may be used as a fixture or cleanup target. Only explicitly isolated disposable accounts may be used for validation.
