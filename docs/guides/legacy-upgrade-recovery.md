# Legacy upgrade recovery

`packaging/upgrade.sh` supports only the exact identity-only v1 or managed-v1 installation baselines documented in the [update lifecycle guide](update-lifecycle.md). It keeps a root-private transaction under `/var/cpanel/orm/updates` while it updates the cPanel package files. If the process is interrupted, the retained transaction blocks another package operation until an administrator reviews and resolves it.

Run the recovery helper from the same ORM source tree used for the interrupted upgrade. Keep that source tree available until the upgrade completes or recovery finishes.

```sh
sudo python3 packaging/recover-legacy-upgrade.py --list
sudo python3 packaging/recover-legacy-upgrade.py --preview legacy-upgrade.IDENTIFIER
sudo python3 packaging/recover-legacy-upgrade.py --confirm legacy-upgrade.IDENTIFIER
```

`--preview` checks the journal, saved files, fixed package targets, WHM AppConfig state, Jupiter's generated feature and group registration files, service state, and runtime paths without changing them. The generated `dynamicui` records are parsed as complete comma-separated maps: malformed fields, duplicate keys, missing fields, and unexpected directives fail closed. Files must be regular root-owned single-link files with mode `0644`; parent directories must have safe ownership and write permissions. The bridge verifies this exact registration before mutation and after candidate installation or rollback. To inspect registration without a transaction, run `sudo python3 packaging/recover-legacy-upgrade.py --verify-jupiter-registration`.

`--confirm` restores the verified v1 package and cPanel registration, verifies Jupiter's generated registration again after `install_plugin`, restores the exact saved AppConfig through cPanel's registration utilities only if needed, removes only transaction-created empty runtime paths whose recorded identities still match, then restores the captured service and timer states. Replaced package files and the manifest are flushed before their transaction checkpoints. A byte-identical registered AppConfig is not re-registered or restarted unless a prior recovery journal records that a `cpsrvd` restart is still pending; AppConfig bytes are preserved on the normal identity-v1 and managed-v1 bridge paths.

After a verified completion or rollback, the transaction directory is atomically renamed to a hidden cleanup tombstone in the same private state directory, and the directory update is flushed before recursive deletion. If the process stops during deletion, the hidden tombstone does not match the retained-transaction gate and cannot block later package operations. An incomplete rollback keeps its visible journal and backups instead. An empty workspace created before journaling can be removed with one atomic directory operation. The recovery utility does not start, stop, reconfigure, or alter Redis/Valkey instances or their data.

Recovery stops at the first unrecognized file digest, path, registration state, ownership or mode, directory identity, or service state. In that case it retains the transaction material and leaves the broker stopped if recovery had already begun. Preserve the retained transaction and source tree for investigation; do not delete the journal or backups to bypass the package-operation gate.

This procedure and its interrupted-upgrade fixtures still require validation on a disposable supported cPanel host before the compatibility bridge is considered production-ready.
