# cPanel account removal cleanup

ORM registers a `Whostmgr::Accounts::Remove` post hook, which cPanel runs as root. cPanel documents this event as root-run with privilege escalation not applicable. On the tested cPanel build, `manage_hooks list` reports `escalateprivs: 0`; ORM requires that exact value, the expected post event and script invocation, no check descriptor, and no blocking flag other than an explicit `0` when verifying its registration. Missing, duplicate, malformed, or unexpected fields fail closed and need administrator review. Other cPanel versions may represent the field differently and require validation. On the tested cPanel event envelope, the hook context identifies `Whostmgr`, `Accounts::Remove`, the `main` point, and the `post` stage; the account name is in `data.user`. The hook sends only that account name through the local root broker. It does not read or forward removal options, domains, credentials, or account contents. See cPanel's [Whostmgr event reference](https://api.docs.cpanel.net/guides/guide-to-standardized-hooks/guide-to-standardized-hooks-hookable-events/guide-to-standardized-hooks-whostmgr-functions) and [hook registration reference](https://api.docs.cpanel.net/guides/guide-to-standardized-hooks/guide-to-standardized-hooks-the-manage-hooks-utility).

The broker serializes cleanup with automatic provisioning, confirms that the account name is absent, validates the old UID/GID against the root-owned ORM manifest, confirms those identities are not assigned to another account, and checks `/proc` for remaining processes using the old UID. It removes the account's instance enablement link only after verifying that it points to ORM's protected systemd template. It then stops and verifies the exact ORM instance, metrics service, and metrics timer before touching account storage.

With a valid manifest and inactive services, ORM removes the private configuration, recognized Redis/Valkey data files, and validated account snapshot files. It leaves the shared instance roots, reseller quota lock, audit journal, provider policy and event files, and EA Podman state untouched. It refuses to follow or unlink symlinks and hard links. Unexpected directories, special files, mismatched ownership, identity reuse, a live UID process, an unexpected unit template or enablement link, or a failed stop make cleanup fail closed. Any remaining direct account path is made root-private where its ownership and location can be safely verified; the broker records `account.remove.cleanup` and returns `cleanup_pending` for WHM audit.

If the post hook cannot confirm delivery to the broker, it attempts to record an `account.remove.cleanup` event in the WHM audit log with result `unknown` and state `delivery_unconfirmed`. The event contains no account name, domain, event payload or raw error. The broker may have processed the request before the response was lost, so an administrator must consult cPanel's own protected account-removal records and inspect the relevant ORM state before deciding whether to retry. This is not a retry queue and does not guarantee delivery or cleanup. If syslog reports a write failure, the hook emits a fixed warning to stderr; neither destination is a durable delivery guarantee.

A recognizable broker response that lacks a confirmed broker audit produces `audit_unconfirmed`; an ambiguous response produces `outcome_unconfirmed`. A fixed rate-limit or authorization rejection produces `broker_rejected` with result `failure`. These account-free events are advisory and cannot identify the account or guarantee a journal record. A missing or malformed audit writer produces a fixed stderr warning while the post hook still exits successfully.

This is post-removal cleanup, so a cleanup failure does not roll back cPanel's committed account removal. If an account process is still exiting, the broker fails closed, makes verified ORM paths private to root, and records `cleanup_pending`; it does not purge files while a process may still use them. After confirming the account is absent, reviewing the audit event, and waiting for the per-account 60-second broker rate limit to expire, an administrator can retry the same validated post-hook event:

```sh
printf '%s\n' '{"context":{"category":"Whostmgr","event":"Accounts::Remove","point":"main","stage":"post"},"data":{"user":"ACCOUNT"}}' \
  | /usr/local/cpanel/3rdparty/bin/orm-account-remove-hook.php
```

Replace `ACCOUNT` with the removed cPanel username. The retry remains subject to the broker's identity, unit, process, ownership, and path checks. No automatic retry or purge of uncertain files is installed.

## Pending hook recovery

Before a valid account-create or account-removal callback contacts the broker, the hook attempts to persist a record in the root-owned, mode-0700 `/var/lib/orm-hook-recovery` directory. Only a validated successful response with a confirmed broker audit clears it. A failure, lost response, audit uncertainty or process interruption leaves the record for administrator review. The callback still attempts its broker request when recovery storage is unavailable and emits a fixed stderr warning; storage failure, a full queue, a crash before persistence, and cPanel failing to deliver the hook can leave no record. The queue is bounded to 256 records and never silently expires unresolved entries.

Run the following as root to list pending record IDs, actions, usernames and creation times. This output contains account identifiers and must be treated as private:

```sh
/usr/local/cpanel/3rdparty/bin/orm-hook-recovery.php --list
```

Review cPanel's protected account records and ORM's audit and instance state before deciding whether work is needed. A pending record is visible before the hook finishes its broker request and is not proof the broker did nothing. Before resolving a record, confirm the affected hook and broker request are no longer in flight, then independently verify that the intended work is complete or that no action is needed. In particular, account names and UIDs can be reused: a queued create request must not be blindly replayed against a later account. Remove the reviewed record explicitly:

```sh
/usr/local/cpanel/3rdparty/bin/orm-hook-recovery.php --resolve RECORD_ID --confirm-resolved
```

If the process was interrupted while publishing a record, `--list` can report that storage needs inspection. After confirming no ORM hook is running and preserving a root-private copy of the directory, run the narrowly scoped recovery command:

```sh
/usr/local/cpanel/3rdparty/bin/orm-hook-recovery.php --recover-interrupted --confirm-recovery
```

This command validates the complete bounded inventory before changing any entry, then retains complete interrupted records as pending, including a temporary file linked to its final record. It synchronizes the directory after linking the final name and again after removing the temporary name. It does not contact the broker or resolve an event. A malformed or partial temporary record, mismatched hard links, unexpected files, unsafe ownership or modes, and lock contention stop recovery; preserve the directory and inspect it as root rather than deleting guessed files. An I/O failure after preflight can leave some records recovered and others untouched; all remain pending and the command can be retried after reviewing storage health. Re-run `--list` and review each recovered record. The queue checks the directory and lock identity after locking and immediately before each mutation, but its path-based operations assume trusted root processes do not replace them concurrently; it is not fencing against a privileged administrator replacing the lock. The implementation uses PHP 8.1 or later with POSIX identity, `fsync`, and Linux directory sync support. Uninstall preserves this directory and its records. This is an operator reconciliation queue; it does not provide automatic retry or exactly-once delivery.

## Live validation

On one owner-designated disposable cPanel 138.0 build 29 host, the installed hook and broker matched the current package manifest. A disposable account was provisioned with a direct Redis instance and an ORM snapshot. WHM removed the account and delivered the expected post-hook payload. The first callback returned `service_unavailable` while systemd was still transitioning the removed account's service; ORM left its account paths root-private. After confirming there was no process with the recorded UID, retrying the same validated event stopped the exact unit and removed the account's ORM configuration, data, snapshot, and enablement link. The audit journal recorded the pending result and the successful retry. The unrelated active ORM instance remained running. The temporary backend selector used for provisioning was removed.

This verifies the callback payload and current-source cleanup/retry path on that cPanel build. It also confirms the operational limit: cleanup can require an administrator retry if the account's service or another process has not exited when the post hook runs. Other cPanel versions and account configurations still require validation.
