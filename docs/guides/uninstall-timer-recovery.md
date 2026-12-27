# Interrupted fleet timer uninstall recovery

An uninstall that finds the fleet backup timer writes a root-owned, mode-`0600` journal in `/var/cpanel/orm/updates` and syncs it before stopping the timer. The journal stores the original timer activity and enablement plus hashes of the installed manifest and timer unit. Install, upgrade, signed apply/recovery, maintenance, and uninstall refuse to proceed while the marker or an incomplete journal write remains.

If the uninstall was interrupted **before hook or package mutation**, run the installed recovery command as root:

```sh
sudo bash /usr/local/cpanel/3rdparty/orm/packaging/recover-uninstall-timer.sh
```

The command holds the package lifecycle lock and exclusive broker admission, verifies the complete installed manifest, checks that the fleet step is idle and the job Store is safe, then restores and verifies the recorded timer state. It removes the journal only after restoration succeeds. An ordinary failure before mutation may restore and clear the journal in the uninstall exit handler.

A journal phase of `package-mutation-intent` means hook removal or package unregistration may have begun. The timer-only command refuses that phase even if files appear intact. Keep the marker and obtain administrator review of package files, cPanel registration, hooks, and service state. This release does not provide durable post-removal package/registration rollback. Never delete the marker or force-enable the timer as a shortcut.
