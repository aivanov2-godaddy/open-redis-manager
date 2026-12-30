# Interrupted fleet timer uninstall recovery

## Recovering the current release

The uninstaller checks the fleet queue under exclusive broker admission before creating its `uninstall-transaction` workspace under `/var/cpanel/orm/updates`, including when the fleet timer is absent. It snapshots exact ORM-owned package files, the install manifest, cPanel registration archive, Jupiter registration records, and original service/registration states before changing services or hooks. If a job arrives during preflight, uninstall exits before creating the workspace so the worker can finish. A retained workspace blocks ordinary broker requests, fleet workers and package lifecycle commands, even after a crash. This applies to incomplete snapshots as well. Recovery uses the same trusted source release bytes that began uninstall; that release may be re-extracted to a different directory after a reboot. The installed recovery command itself can be deleted during uninstall:

```sh
sudo bash packaging/recover-uninstall.sh --confirm
```

The command holds the lifecycle lock throughout recovery, takes exclusive broker admission for package changes and accepts only known original or absent package and registration state. Before controlling a fixed ORM unit, it verifies that systemd loaded the expected ORM unit path without foreign drop-ins. In-process rollback also refuses to overwrite a package target recreated with different bytes. Recovery restores exact saved bytes, cPanel and WHM registration, hooks, and service states. If the broker was active, recovery switches to shared admission so the listener can bind. Ordinary requests and fleet workers resume once verification succeeds and recovery retires the transaction. An automatic rollback can also restart the listener. Run the same recovery command to verify that rollback and reopen access. A workspace left incomplete before the first durable journal or an unknown cPanel/WHM state requires administrator review; do not remove its marker manually. This transaction does not copy or restore Redis/Valkey instance data or customer account data.

Both the fleet timer and its service must be loaded from the installed ORM unit paths. A different fragment, generated unit, or systemd drop-in stops recovery. If the origin changes after the timer stops, the command keeps the journal for review. Check both unit definitions before retrying.

### A snapshot completed before the crash

If the last durable phase is `prepared`, uninstall saved its snapshot before
stopping services. If it is `restored-verified`, recovery already verified
the restoration. In either case run the same `--confirm` command from the
original release. ORM rechecks the saved package and registration records,
hook state, service origins, activity and timer enablement. An originally
active broker must have a ready socket. The fleet queue must be safe and the
backup step idle.

When these checks pass, ORM retires the transaction without reinstalling the
plugin or restarting services. A second interruption before retirement leaves
the same checks available on the next retry. A missing file, changed timer
or unverifiable registration keeps the journal and blocks ordinary requests.
Review the discrepancy against the snapshot before retrying. Keep the
transaction directory intact.

### A verified removal

A normal successful uninstall retires the transaction before allowing a fresh install. If power fails after the `removal-verified` phase, the same `--confirm` command checks that files and registrations are still absent and retires the workspace without reinstalling. The final retirement renames the verified workspace before deleting it. If that deletion is interrupted, the hidden residue does not block a fresh install; remove only that residue with the exact source release command:

```sh
sudo bash packaging/recover-uninstall.sh --cleanup-retired
```

The cleanup command requires the lifecycle lock, a root-owned private update directory, no active uninstall transaction, and no signed update transaction. It rejects unknown entries, symlinks, and nested mounts before removing fixed transaction artifacts. It does not touch instance or account data.

This transaction requires util-linux `mountpoint` with its standard exit statuses (0 for a mount, 32 for a non-mount). The uninstall checks those semantics before creating the durable journal, and retirement fails closed if they later become unavailable. The disposable Alpine fixture needs `util-linux-misc`.

If the process dies between a rollback or recovery hard link and removal of its private temporary link, the restored target can have link count 2. Recovery rejects that ambiguous state and retains the durable transaction for administrator review. Do not remove the marker or either link without verifying their identity and contents. Recovery creates missing package targets without overwriting a path that appeared concurrently.

## Older installations with only a timer journal

Use this path only for a timer-only journal without an uninstall transaction. The command refuses even an incomplete transaction directory, a dangling workspace link, or a second journal artifact. If you see both formats, keep the evidence for administrator review. Check the original release before choosing a recovery command.

An uninstall that finds the fleet backup timer writes a root-owned, mode-`0600` journal in `/var/cpanel/orm/updates` and syncs it before stopping the timer. The journal stores the original timer activity and enablement plus hashes of the installed manifest and timer unit. Install, upgrade, signed apply/recovery, maintenance, and uninstall refuse to proceed while the marker or an incomplete journal write remains.

If the uninstall was interrupted **before hook or package mutation**, run the installed recovery command as root:

```sh
sudo bash /usr/local/cpanel/3rdparty/orm/packaging/recover-uninstall-timer.sh
```

The command holds the package lifecycle lock and exclusive broker admission, verifies the complete installed manifest, checks that the fleet step is idle and the job Store is safe, then restores and verifies the recorded timer state. It removes the journal only after restoration succeeds. An ordinary failure before mutation may restore and clear the journal in the uninstall exit handler.

A journal phase of `package-mutation-intent` means hook removal or package unregistration may have begun. The timer-only command refuses that phase even if files appear intact. Keep the marker and obtain administrator review of package files, cPanel registration, hooks, and service state. This release does not provide durable post-removal package/registration rollback. Never delete the marker or force-enable the timer as a shortcut.
