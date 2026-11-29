# cPanel account backup/restore smoke — 2026-11-29

## Scope and source revision

- Host purpose: owner-designated cPanel test system. Hostname, address, account name, socket path, snapshot IDs, and credentials are intentionally omitted.
- cPanel & WHM: 138.0.29. OS/version support is not inferred from this single host.
- Target: an existing, isolated ORM-managed native Valkey instance. The separate EA Podman cache was checked and left unchanged.
- Repository revision: `a2930580ff1da499b2589eeb4aa56911dc44fd3f` (`main`, PR #281 merged).
- **Source-match gate: NOT MET.** The host install remained `0.1.0-rc.14`; the installed cPanel page and complete broker package were not reconciled to this repository revision. The reviewed broker changes for PRs #280 and #281 had been overlaid temporarily for the restore smoke, then the saved pretest modules were restored. This record is therefore limited live behavior evidence and does not close the current-source acceptance gate.

## Scenario results

| Scenario | Result | Sanitized evidence |
|---|---|---|
| cPanel backup page | PASS | The authenticated page created and listed a baseline snapshot before the synthetic post-snapshot writes. The success receipt and list appeared in the page. |
| Account-authenticated broker restore | PASS | The installed `BrokerClient` was invoked as the owning cPanel account. The broker returned success, the selected snapshot ID, a safety snapshot ID, and `running` state. |
| Dataset rollback | PASS | A synthetic marker returned to its baseline value and a synthetic key written after the selected snapshot was absent after restore. Redis `PING` returned `PONG`. |
| Safety snapshot and audit | PASS | The safety snapshot appeared in the account backup list; one successful `backup_restore` audit event with running state was found. |
| Cleanup and service state | PASS | Synthetic keys and only the snapshots created for this smoke were removed. The ORM service and broker remained active. Temporary policy files and broker module overlays were removed/restored. |
| cPanel restore form submission | NOT VERIFIED | Browser control could not establish the page URL, so the restore action was sent through the installed account BrokerClient rather than the authenticated cPanel form. The broker restore path is exercised, but the UI submission/confirmation flow remains open. |

## Reproduction

Use [`scripts/live-cpanel-backup-restore-smoke.php`](../../../scripts/live-cpanel-backup-restore-smoke.php) as the cPanel account that owns a disposable ORM-managed instance. The script requires an explicit environment acknowledgement because restore replaces the entire selected instance dataset. Run `--self-test` offline first, then `--preflight`, and only run `--run` on a disposable instance. It does not accept a host, password, cPanel session token, or account name, and prints no snapshot IDs, key names, or values.

## Limits

This verifies one account and one host only. The installation/source match, browser restore submission, broader OS/cPanel/PHP/theme matrix, EA Podman lifecycle, WHM fleet restore, and production readiness remain unestablished. See [issue #278](https://github.com/aivanov2-godaddy/open-redis-manager/issues/278).

## Sanitization

The repository record contains no hostname, IP address, domain, cPanel account, credentials, cPanel session URL, private key, socket path, snapshot identifier, Redis key/value, or raw command output.
