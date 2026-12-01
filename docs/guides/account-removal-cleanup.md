# cPanel account removal cleanup

ORM registers a `Whostmgr::Accounts::Remove` post hook, which cPanel runs as root. On the tested cPanel event envelope, the hook context identifies `Whostmgr`, `Accounts::Remove`, the `main` point, and the `post` stage; the account name is in `data.user`. The hook sends only that account name through the local root broker. It does not read or forward removal options, domains, credentials, or account contents.

The broker serializes cleanup with automatic provisioning, confirms that the account name is absent, validates the old UID/GID against the root-owned ORM manifest, confirms those identities are not assigned to another account, and checks `/proc` for remaining processes using the old UID. It removes the account's instance enablement link only after verifying that it points to ORM's protected systemd template. It then stops and verifies the exact ORM instance, metrics service, and metrics timer before touching account storage.

With a valid manifest and inactive services, ORM removes the private configuration, recognized Redis/Valkey data files, and validated account snapshot files. It leaves the shared instance roots, reseller quota lock, audit journal, provider policy and event files, and EA Podman state untouched. It refuses to follow or unlink symlinks and hard links. Unexpected directories, special files, mismatched ownership, identity reuse, a live UID process, an unexpected unit template or enablement link, or a failed stop make cleanup fail closed. Any remaining direct account path is made root-private where its ownership and location can be safely verified; the broker records `account.remove.cleanup` and returns `cleanup_pending` for WHM audit.

This is post-removal cleanup, so a cleanup failure does not roll back cPanel's committed account removal. If an account process is still exiting, the broker fails closed, makes verified ORM paths private to root, and records `cleanup_pending`; it does not purge files while a process may still use them. After confirming the account is absent, reviewing the audit event, and waiting for the per-account 60-second broker rate limit to expire, an administrator can retry the same validated post-hook event:

```sh
printf '%s\n' '{"context":{"category":"Whostmgr","event":"Accounts::Remove","point":"main","stage":"post"},"data":{"user":"ACCOUNT"}}' \
  | /usr/local/cpanel/3rdparty/bin/orm-account-remove-hook.php
```

Replace `ACCOUNT` with the removed cPanel username. The retry remains subject to the broker's identity, unit, process, ownership, and path checks. No automatic retry queue or purge of uncertain files is installed.

## Live validation

On one owner-designated disposable cPanel 138.0 build 29 host, the installed hook and broker matched the current package manifest. A disposable account was provisioned with a direct Redis instance and an ORM snapshot. WHM removed the account and delivered the expected post-hook payload. The first callback returned `service_unavailable` while systemd was still transitioning the removed account's service; ORM left its account paths root-private. After confirming there was no process with the recorded UID, retrying the same validated event stopped the exact unit and removed the account's ORM configuration, data, snapshot, and enablement link. The audit journal recorded the pending result and the successful retry. The unrelated active ORM instance remained running. The temporary backend selector used for provisioning was removed.

This verifies the callback payload and current-source cleanup/retry path on that cPanel build. It also confirms the operational limit: cleanup can require an administrator retry if the account's service or another process has not exited when the post hook runs. Other cPanel versions and account configurations still require validation.
