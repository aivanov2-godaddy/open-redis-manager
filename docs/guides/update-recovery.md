# Recovering an interrupted ORM file update

ORM updates have two recovery layers: the file transaction workspace and, for broker/service-unit maintenance, an outer maintenance journal. Resolve any retained file transaction first; only then use maintenance recovery to verify the installed package and restore the recorded service/timer states.

`packaging/apply-release.sh` writes its transaction workspace under `/var/cpanel/orm/updates/transaction.*` before replacing managed files. Ordinary command failures trigger an automatic rollback. A handled interruption during a file or manifest rename is included in rollback; unknown content or a surviving temporary file retains recovery material for review. Not every interruption window is recoverable: see the limitations below before relying on this mechanism.

## Current limitations

- WHM does not infer a result for a queued or running job from an absent or inactive transient unit. A persisted queue record can exist before systemd starts its unit, and systemd may collect a completed unit. Those jobs stay unresolved unless the worker records a terminal result.
- SIGKILL, a machine reset, and power loss can interrupt workspace preparation, directory creation, temporary-file creation, journal publication, completion, or workspace cleanup. These windows are not all covered by the recovery command, and the journal and file changes are not guaranteed durable across power loss.
- A signal while creating a new target directory can leave a directory outside the recorded rollback list. A hard interruption can also leave temporary files or incomplete transaction material. Preserve unexpected files and use a host snapshot or administrator review; do not assume recovery has removed every extra file.
- Path checks do not establish race-proof protection against a writable or replaceable parent directory. Updates require trusted, administrator-controlled parent directories; safe exclusion of hostile parent changes remains a validation gate.
- A transaction recorded as complete is not rolled back or finalized by the recovery command. `--preview` can compare its candidate file digests and manifest with the journal; a match does not establish a committed update, audit outcome, broker state, durability, or absence of untracked files. An interruption during completion or audit finalization requires administrator review.

## Before recovery

Current install, upgrade, uninstall, and manifest adoption refuse to run while a signed-update transaction workspace remains or its state directory cannot be verified. Recovery remains available. Older installed packaging code does not enforce this check, and the check does not prove that the interrupted updater or its helpers have stopped.

After taking the lifecycle lock, install, upgrade, uninstall, manifest adoption, signed apply, and recovery inspect the fixed native-package job directory. They refuse pending, interrupted, malformed, locked, or otherwise unverifiable state. An existing job directory also requires the native installer files to match their fixed paths, modes and digests in a trusted v3 install manifest. An empty journal or a canonical `succeeded` record is eligible to pass this check. Do not remove a record merely to bypass it: review the native package operation and all remaining processes and systemd jobs first. This gate alone does not establish that DNF descendants or delegated work stopped. The updater lock supervisor can die while work it started continues; verify that all update processes have stopped before starting a native package job.

During signed-update recovery, a partially replaced native helper can temporarily differ from the installed manifest. The native job gate still verifies the journal and helper paths, ownership and modes; recovery then validates each target against the protected old manifest and journal-derived candidate before changing any file. Unexpected content remains blocked for administrator review.

Older packaging code does not know this gate. Before upgrading to a version that uses it, ensure no older lifecycle operation or native package job is running. During a signed update, the already-running old updater continues to use its old loaded code even after new files are installed; do not start a native package job until the update and any recovery are fully complete.

1. Do not start another update, install, upgrade, or uninstall operation.
2. Confirm no updater process is still running and take a server snapshot using the host's normal procedure.
3. As root, inspect the retained workspace, `journal`, `actions.txt`, `backup/`, and `install-manifest.old`. Do not follow symlinks or run commands copied from the workspace.
4. Verify the workspace is a real directory owned by root with mode `0700`; its journal and backup files must be regular root-owned files.

The normal recovery path contains the old v3 install manifest and a copy of each file that was replaced or normalized. An `add` action had no prior file. An `adopt` action means a regular, root-owned file already matched the candidate's signed content and mode but was missing from the old manifest; recovery validates that exact file and leaves it in place while restoring the old manifest. A `normalize` action records the prior file digest and backs up its original CRLF bytes; recovery restores those bytes and the old manifest. The action records include the fixed target and candidate digest; the signed install map and its hard-coded allowlist constrain those targets to ORM-owned paths.

## Recovery command

The installed recovery command is `/usr/local/cpanel/3rdparty/orm/packaging/recover-release.sh`. It shares the lifecycle lock with install, upgrade, and update operations. If that command is unavailable, run `packaging/recover-release.sh` from the exact ORM source revision that created the interrupted transaction. First list and inspect the exact retained transaction ID:

```sh
sudo bash /usr/local/cpanel/3rdparty/orm/packaging/recover-release.sh --list
sudo bash /usr/local/cpanel/3rdparty/orm/packaging/recover-release.sh --preview transaction.ID
```

Review the preview and take the host snapshot before explicitly confirming that same ID:

```sh
sudo bash /usr/local/cpanel/3rdparty/orm/packaging/recover-release.sh --confirm transaction.ID
```

The command validates the root-owned journal, action list, old manifest, every required backup, and every current target before the first change. It accepts a target only when its content is the recorded old or candidate digest. It then restores replaced and normalized files atomically, removes only exact candidate files added by the interrupted update, preserves exact adopted files, restores the old manifest, validates the restored installation and WHM registration, appends a rollback audit outcome, and removes the recovery workspace. If interrupted during recovery, run preview and confirmation again with the same ID; already-restored files are recognized by their recorded old digest. A completed transaction is never rolled back by this command. Any unknown file state, malformed journal, unsafe path, or missing backup stops recovery and preserves the workspace for administrator review.

If the recovery command is unavailable or its validation fails, do not guess at manual commands. Preserve the workspace and use the host snapshot with cPanel support.

## Manual restoration (legacy releases)

Use the transaction journal and installed manifest to inspect every action:

- For each `replace`, restore `backup/<key>` to the recorded fixed target, preserving its saved owner and mode. Use a temporary file in the target's directory and atomic rename after verifying the parent path is a real, root-owned directory.
- For each `add`, remove the target only if it is a regular file and its SHA-256 still equals the candidate digest in `actions.txt`. If it differs, preserve it and stop for administrator review.
- For each `adopt`, preserve the existing file; adoption only adds its exact signed identity to the new manifest, and rollback restores the old manifest without changing that file.
- For each `normalize`, require the original digest recorded in the journal and a backup that normalizes to the signed candidate; restore the backup on rollback.
- Restore `install-manifest.old` to the installed-manifest path using a same-directory temporary file, root ownership, mode `0600`, and atomic rename.
- If a systemd unit was changed, run `systemctl daemon-reload` after restoring all unit files. For releases using the maintenance coordinator, keep the maintenance marker in place until the separate outer recovery procedure verifies the restored package and original service state.
- Verify the restored manifest against all installed ORM files, verify WHM registration, and confirm the broker's previous enabled/active state before removing the retained transaction directory.

The updater does not modify Redis/Valkey instance data, account records, credentials, backend choice, provider policy, cPanel plugin registration, or WHM AppConfig. Do not restore or remove those paths as part of ORM update recovery. If any file is missing from the recovery workspace, its digest differs unexpectedly, or service state cannot be verified, stop and use the host snapshot with cPanel support rather than guessing.

Linux integration CI exercises a hard process termination after an atomic managed-file replacement but before the next journal checkpoint. It verifies that the prior manifest, root-owned transaction journal, and file backup remain available, that account and Redis fixture data is unchanged, that no success audit entry is written, and that a retry fails closed. This is isolated fixture evidence; it does not replace live cPanel interruption and manual-recovery validation.

The audit log at `/var/cpanel/orm/updates/update-audit.jsonl` contains fixed metadata fields (actor, versions, artifact digest, timestamp and outcome). New apply and recovery records include the root-private transaction ID; the current WHM viewer also accepts older records without it. It exports only normalized outcome, state, and root/global actor fields, so versions, digests, and transaction IDs remain private. The ID provides an association for future reconciliation; it does not itself make apply audit writes idempotent or implement completed-transaction finalization. Process termination can occur before an outcome record is appended; inspect the retained journal and workspace together, subject to the limitations above.

## Outer maintenance recovery

The maintenance journal protects the broker/WHM admission barrier and records the original broker and ORM timer states while a maintenance-required release is applied. If the coordinator reports recovery required, do not remove its marker, start the broker, or queue another update manually. First inspect the file transaction state using the steps above. If a `transaction.*` workspace remains, maintenance recovery refuses to proceed while it exists. An already recovery-required maintenance journal and marker require the separate `--confirm-maintenance` mode with the exact transaction and update job IDs. This mode binds the retained preview, file actions, installed/candidate versions, artifact digest, and timer enablement inventory to the journal. It requires the broker and fleet worker to be stopped, audits the fleet job store, and holds both exclusive locks through rollback. It leaves the maintenance marker and stopped timers in place for the outer recovery command. Ordinary `--confirm` remains limited to direct updates without a maintenance marker.

```sh
sudo bash /usr/local/cpanel/3rdparty/orm/packaging/recover-release.sh --confirm-maintenance transaction.ID JOB_ID
```

The installed journal tool must support this mode and still pass its integrity checks. If partial replacement left the journal tool unavailable or incompatible, recovery fails closed; preserve the workspace and use the exact reviewed source revision or a host snapshot with administrator review. This path remains gated on isolated interruption tests and a disposable cPanel release installation.

After the file transaction is resolved, use the installed root-only command with the exact 32-character update job ID shown by the sanitized WHM job status:

```sh
sudo bash /usr/local/cpanel/3rdparty/orm/packaging/recover-maintenance.sh JOB_ID
```

The recovery tool checks the durable journal, exact installed manifest and file set, broker identity/readiness, and original timer/broker states before reopening admissions. It accepts only the recorded old or candidate package state, never reapplies a release, and retains the marker when any state is ambiguous. It restores the prior service enablement/activity and timer activity only after verification.

Recovery checks for queued systemd jobs and fleet backup activity before restoring the broker and again just before reopening admission. A loaded fleet step must be inactive and dead at both checks. A running, failed or ambiguous step leaves the marker in place. Preserve the journal and investigate the one-shot service before retrying recovery. A newly started job after successful timer restoration can run while WHM verifies the completed update.

After recovery reports completion, return to WHM and submit **Check update status** for the same job ID. ORM verifies the completed journal against the job's release identity, validates the installed manifest and managed-file inventory, confirms no transaction workspace or active or pending apply unit remains, and checks that broker/timer state matches the journal. A verified candidate is recorded as succeeded; a verified rollback is recorded as failed. Status reconciliation does not remove the maintenance journal, but terminal job records are bounded by the 100-record queue cap: when another release is queued, ORM may prune the oldest succeeded, failed, or interrupted records. Do not rely on a terminal job record as a permanent audit archive. If any evidence is missing, malformed, or mismatched, the job stays recovery-required and blocks another update; preserve the evidence and ask an administrator to review it. If the installed coordinator or recovery tool is missing, use the exact reviewed source revision that created the journal. This path has isolated fixture coverage but still requires validation on a live disposable cPanel host.

From a repository checkout on the disposable cPanel host, run this command from a root shell or with sudo:

    sudo php tests/whm-live-update-reconciliation.php --job-id=JOB_ID --confirm-live-reconciliation

The harness requires a matching terminal job record and completed maintenance journal, verifies that journal with the installed recovery tool, and creates a root WHM SSO session. Under the updater queue lock it temporarily changes only that job's state to recovery-required, then submits the normal WHM **Check update status** form. The production status path must verify the live journal and write the corresponding terminal result. It never removes the job or journal or retries the update; if the request cannot be verified, it restores the original job record only when the seeded record is still unchanged.
Rollback flushes each affected package filesystem and the rollback audit before
retiring the retained transaction. If a flush fails, preserve the workspace
and retry recovery after resolving the filesystem error. A failure to sync
the final retirement is reported separately because the package rollback
has already been verified.

## Completed maintenance journal retention

Before starting another maintenance cycle, ORM preserves the validated completed
maintenance journal in the root-only `maintenance-history` directory under the
update state directory. Each file is named for its job identifier and is
published without replacing an existing entry. An interrupted publication can
resume when its private pending file matches the completed journal. Conflicting
or unsafe entries, a reused job identifier, or a full history block the next
cycle for administrator review. The live journal remains the authority for
status reconciliation. Retained copies provide evidence and do not authorize
an apply or recovery.

The history is limited to 256 completed journals. ORM never automatically
prunes these copies. Before retiring any records, preserve and verify them in
an access-controlled archive and review the current journal and outstanding
jobs. Do not remove pending files or change the live journal to bypass a
failure. Job records have their own bounded retention policy.
