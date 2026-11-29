# cPanel account backup/restore smoke — 2026-11-29

## Scope and source revision

- Host purpose: owner-designated cPanel test system. Hostname, address, account name, socket path, snapshot IDs, and credentials are intentionally omitted.
- cPanel & WHM: 138.0.29. OS/version support is not inferred from this single host.
- Target: an existing, isolated ORM-managed native Valkey instance. The separate EA Podman cache was checked and left unchanged.
- Repository revision: `a2930580ff1da499b2589eeb4aa56911dc44fd3f` (`main`, PR #281 merged).
- **Historical run source-match gate: NOT MET.** At that earlier run, the host install remained `0.1.0-rc.14`; the installed cPanel page and complete broker package were not reconciled to the repository revision. The current-source follow-up below supersedes that limitation and records a successful source-matched UI run.

## Scenario results

| Scenario | Result | Sanitized evidence |
|---|---|---|
| cPanel backup page | PASS | The authenticated page created and listed a baseline snapshot before the synthetic post-snapshot writes. The success receipt and list appeared in the page. |
| Account-authenticated broker restore | PASS | The installed `BrokerClient` was invoked as the owning cPanel account. The broker returned success, the selected snapshot ID, a safety snapshot ID, and `running` state. |
| Dataset rollback | PASS | A synthetic marker returned to its baseline value and a synthetic key written after the selected snapshot was absent after restore. Redis `PING` returned `PONG`. |
| Safety snapshot and audit | PASS | The safety snapshot appeared in the account backup list; one successful `backup_restore` audit event with running state was found. |
| Cleanup and service state | PASS | Synthetic keys and only the snapshots created for this smoke were removed. The ORM service and broker remained active. Temporary policy files and broker module overlays were removed/restored. |
| cPanel restore form submission | PASS in current-source follow-up | The authenticated cPanel page submitted the selected snapshot through its Restore form and returned a verified restore receipt. See the current-source follow-up below. |

## Reproduction

Use [`scripts/live-cpanel-backup-restore-smoke.php`](../../../scripts/live-cpanel-backup-restore-smoke.php) for the account-authenticated broker check, or [`scripts/live-cpanel-backup-restore-ui-smoke.py`](../../../scripts/live-cpanel-backup-restore-ui-smoke.py) for the authenticated cPanel form flow. The UI script requires an explicit environment acknowledgement because restore replaces the entire selected instance dataset. Run `--self-test` offline first, then `--preflight`, and only run `--run` on a disposable instance. It does not accept a host, password, cPanel session token, or account name, and prints no snapshot IDs, key names, or values.

## Limits

This verifies one account and one host only. The broader OS/cPanel/PHP/theme matrix, EA Podman lifecycle, WHM fleet restore, visual screenshot review, and production readiness remain unestablished. See [issue #278](https://github.com/aivanov2-godaddy/open-redis-manager/issues/278).

## Sanitization

The repository record contains no hostname, IP address, domain, cPanel account, credentials, cPanel session URL, private key, socket path, snapshot identifier, Redis key/value, or raw command output.

## Current-source follow-up

- Repository revision tested: `d546224f39a8a11be99320b3739e599c99a6ea4d` (current `main` at test time). The install manifest and managed files matched this source revision.
- Authenticated cPanel SSO preflight passed for the designated test account with its instance stopped and no existing backups. The temporary provider exposure change needed to display the Advanced backup section was made through `ProviderPolicyStore`; the exact original implicit Simple policy state was restored and verified afterward.
- The rendered UI successfully created, listed, and downloaded a snapshot in a live attempt. The immediate restore POST was rate-limited because `backup.create` and `backup.restore` share the broker's 60-second lifecycle bucket. The restore receipt and dataset rollback were not verified in that attempt.
- The reusable UI smoke waits 61 seconds between create and restore because both operations share a 60-second broker rate-limit bucket. It checks for the Restore form only after a snapshot is listed, retries transient broker-state responses and download-contract failures, and validates stop state through the broker.
- The cooldown-aware full flow passed: source-matched authenticated cPanel backup create/list/download/restore, baseline marker restored, post-snapshot key removed, PING and dataset size verified, original stopped state restored, and test-created keys and snapshots cleaned. Provider and Podman fingerprints were unchanged.
- The restore wrote successful `backup_restore` events to the authpriv journal. The WHM normalized audit reader initially omitted them because the parser did not assign the `backup.restore` action. That mapping now has a regression fixture, and the updated reader surfaced the recent successful restore event on the test host. The live smoke also asserts the normalized audit event.
- After the run, the test account was verified stopped with an empty backup inventory. The temporary policy file was removed, returning the host to its original implicit Simple exposure. A visual cPanel screenshot was not captured because desktop browser control was unavailable.

The source-match and live authenticated restore gates are met for this single account and host. Do not treat this record as production-readiness evidence.
