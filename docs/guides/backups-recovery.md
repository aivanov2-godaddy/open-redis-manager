# Backups and recovery

## Backup behavior

The cPanel page creates, lists, downloads, and restores explicit RDB snapshots for the signed-in account. Root WHM can list up to three retained snapshots for displayed accounts and run a bounded batch create or restore for at most two running accounts on the current page. Each restore target must use a retained snapshot listed for that account. Operations run account by account and return separate outcomes, including partial success when one account fails. The broker stores snapshots in root-controlled per-account directories, checks staged RDB ownership and size, and validates each new RDB with the installed backend's `redis-check-rdb` or `valkey-check-rdb` before publishing it. A missing trusted checker is reported as a validation-unavailable failure; an invalid RDB is rejected. ORM keeps at most three snapshots. A snapshot is not Redis persistence: ORM does not schedule backups or enable persistence. Transfer is limited to 128 MiB and 60 seconds. An unlimited or all-fleet batch is not supported, and disposable-host validation remains required.

Backup creation writes a root-owned per-account transaction record before staging the RDB. If the broker or host stops during publication or retention, inspect the account's backup state before attempting another backup. Do not treat a failed or interrupted response as proof that no snapshot was created or that retention finished.

If an account reports `backup_recovery_required`, the broker found an interrupted or inconsistent backup transaction or leftover backup/restore stage. Snapshot listing, creation, and restore are blocked for that account. The hosting operator must inspect the private transaction journal and snapshot files before reconciling them; repeating the request or deleting the journal blindly can discard the only recoverable copy. The root-only reconciliation command below handles only provable interrupted *backup creation* transactions. See the [backup transaction design](../design/backup-transaction.md).

## Interrupted backup transaction reconciliation

Run the installed command as root with the exact cPanel account name:

```sh
/usr/local/cpanel/3rdparty/orm/bin/orm-backup-recovery.pl --preview ACCOUNT
```

The preview takes shared maintenance admission, then the instance and backup locks. It reads the existing locks without creating them, checks the active cPanel UID/GID and root-owned manifest, verifies the backup directory inode and the journal's planned snapshot, baseline, preserved restore snapshot, and exact precomputed retirement plan. It inventories only the expected files with strict ownership, mode, link count, size, content hashes, and the trusted backend RDB checker for bytes that would remain. It returns an opaque digest and zero or more permitted actions. A missing, malformed, or ambiguous journal or orphan restore/rollback stage provides no reconciliation action. The command does not start Redis, retry a backup, restore an RDB, or change account files in preview mode.

If the preview offers `abort` or `finalize`, inspect the private backups and decide which result you intend. Confirm one action with the preview's exact digest:

```sh
/usr/local/cpanel/3rdparty/orm/bin/orm-backup-recovery.pl --apply ACCOUNT abort DIGEST
/usr/local/cpanel/3rdparty/orm/bin/orm-backup-recovery.pl --apply ACCOUNT finalize DIGEST
```

`abort` is available only while every baseline snapshot remains in its original place. It keeps all baseline snapshots and preserves any staged or newly published snapshot in a private quarantine. `finalize` requires the new snapshot and every snapshot that should remain to be present and checked. It preserves any excluded retired snapshot in that quarantine. The action reacquires all locks and recomputes the digest. A changed identity, inode, journal, file, validated manifest field, effective setting, or plan fails the confirmation. The command writes and syncs each excluded byte copy and a fixed private audit receipt before unlinking original excluded files. It archives and syncs the quarantine below the root-only backup recovery directory before removing the journal fence as the final step. Keep that archive for operator review; ORM does not delete it automatically.

An interrupted apply can leave an `.active` quarantine directory or an archived receipt while the journal still exists. In that case the command does not resume or retry automatically. Preserve the journal and quarantine for manual inspection. Never remove an active directory, archive, or the journal simply to make the broker accept another backup. The command handles only active, identity-verified accounts; an account removed or reused during the attempt remains blocked. Test a new release on a disposable host before using reconciliation on customer backups.

## Whole-fleet backup planning boundary

The root-only broker offers an internal, read-only `fleet.backup.plan` candidate page for a future queued backup job. It scans no more than 10,000 names from the root-owned instance directory and checks at most 16 candidates per request. A candidate is returned only after the account directory, cPanel name and UID, resolver identity, ORM backend manifest, and effective package backup retention validate. The response includes candidate identity and package retention metadata, plus the total candidate count, names excluded as malformed, identities that could not be verified on this page, and the next offset. The package retention value is not a promise of the instance's effective retention, which can depend on its provisioned defaults and enforcement mode. It does not read Redis data or create snapshots. A malformed or symlinked account directory is not an eligible target.

These pages are live reads. They cannot establish stable target identity or prove a backup will succeed. See the [worker design](../design/fleet-backup-worker.md) for the sealed inventory and per-account checks.

### Reviewing whole-fleet receipts in WHM

In root WHM, open **Whole-fleet backup jobs** and select **Check readiness and recent jobs**. The broker returns up to 16 recent receipts. Select **View status** to review counts and page through up to 16 account outcomes at a time. Refresh the current page to see newly recorded results. The receipt covers the sealed inventory only. Treat skipped, failed, unresolved and unscanned accounts as gaps.

An active job, unresolved coverage or a full history of 16 terminal receipts blocks a new request. Preserve the queue for operator review. For first use on a disposable installation, follow the [root queue setup procedure](../design/fleet-backup-job-store.md#first-use-in-an-isolated-installation). An unavailable history can also mean the queue has never been initialized. If a submission response was lost, retry only the same request ID and timestamp using the original form.

The broker currently disables new whole-fleet submissions while worker scheduling and disposable-host validation remain outstanding under [#428](https://github.com/aivanov2-godaddy/open-redis-manager/issues/428). Selected-account backups and restores use the separate bounded controls above.

## Restore behavior

The cPanel restore control is available only while the account's service is running. It accepts an opaque ID from that account's validated backup list; it never accepts a filesystem path. Before confirmation, the page explains that cache access will pause briefly and writes newer than the selected snapshot can be lost.

The broker stages and validates the selected RDB with the installed `redis-check-rdb` or `valkey-check-rdb` binary, creates a safety snapshot, validates that copy, and stops the account service. It atomically installs the selected RDB with account ownership and restrictive permissions, starts the service, and confirms the active state. If startup fails, it attempts to stop the failed process, restore the safety copy, and start the service again. The selected snapshot and new safety snapshot are retained within the three-item limit. A successful receipt identifies both snapshots and the verified service state; a failed receipt includes the safety ID when one was created. The operation is rate-limited and records an audit event without credentials.

If the RDB checker is unavailable, validation fails, or rollback cannot be verified, ORM stops and reports the operation as failed; it does not claim recovery succeeded. Keep independent copies of important data and verify the restored service from the application after the operation. WHM batch restore uses the same validation, per-account safety snapshot, and rollback flow for each selected account. Each target is rate-limited independently, and the batch stops at two accounts per submission; all-fleet batch restore is not supported.

## Recovery behavior

Run a read-only scan first. Show exact account-level findings and suggested repair. WHM can start a verified stopped or failed service. It can also rebuild a noncanonical config only when the root-owned manifest, account paths, config ownership and permissions, database count, bounded core settings, and optional AUTH directive remain valid. The config file must still exist as a safe regular file: ORM cannot recover settings or an AUTH secret that are missing or malformed. Rebuild requires a second confirmation, replaces unrecognized additions with the canonical ORM config, preserves the validated settings and AUTH value, verifies the result, and does not start the service. A fresh scan is required before starting it.

When configuration is missing or malformed, WHM can reset it to a fixed 8 MiB / 10-client profile after verifying the trusted manifest, canonical paths, account data directory, ownership, and modes. Reset generates a new AUTH password, preserves Redis data, and leaves the service stopped; update applications before starting it. WHM also offers scan-guided ownership repair for a stopped or failed instance when its root-owned manifest and account identity are verified. Repair restores private ownership and modes only for supported entries in the bounded account data tree, preserves file bytes, and leaves the service stopped. See the [WHM recovery guide](whm.md#dashboard-and-accounts) and the [one-host live validation record](../validation/records/2026-11-22-whm-ownership-recovery-installed-live.md). These checks do not establish the broader cPanel/OS support matrix. Never use a global permissions reset as a routine recovery shortcut.
