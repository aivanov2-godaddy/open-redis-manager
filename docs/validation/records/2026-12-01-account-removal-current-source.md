# Current-source cPanel account removal validation

## Scope

Validate the `Whostmgr::Accounts::Remove` post-hook payload, the installed ORM hook and broker, and cleanup of a disposable ORM-managed direct Redis instance with a retained snapshot.

## Environment and source match

- cPanel 138.0 build 29 on an owner-designated disposable test server.
- The installed package files matched the current release manifest before the live removal check, including the account-removal hook and broker modules.
- A disposable cPanel account was provisioned with the generic Redis preset, then an ORM snapshot was created through the account broker client.
- The account password and host identifiers were not retained in the repository or validation record.

## Results

1. WHM account removal succeeded and delivered the expected `Whostmgr` / `Accounts::Remove` / `main` / `post` event with the account name in `data.user`.
2. The first callback reached the broker and was audited as `service_unavailable`. The account's service was still transitioning after cPanel removed its Unix identity. The broker failed closed and retained the verified configuration, data, and backup directories as root-private paths.
3. After the exact account was absent and the process check showed no process using its recorded UID, the same validated event was retried. The broker audit recorded success; the exact instance was stopped and its enablement link, configuration, Redis data, and snapshot directory were absent afterward.
4. An unrelated active ORM instance remained active. The temporary backend selector used only to provision the disposable account was removed, restoring the host's prior unset state.

## Limitations

The post hook does not install an automatic retry queue. If an account process is still exiting, the first cleanup attempt can remain pending. A root administrator must inspect the audit record, confirm the account and old UID are absent, wait for the per-account 60-second broker rate limit to expire, and retry the validated event. This check covers one cPanel build and does not establish compatibility with other cPanel versions or account-removal configurations.
