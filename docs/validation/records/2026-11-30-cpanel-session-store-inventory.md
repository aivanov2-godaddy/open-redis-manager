# Metadata-only cPanel session-storage inventory

**Observed:** 2026-11-30
**Reference documentation version shown:** v2.6.11
**Host purpose:** Owner-designated disposable cPanel test system; identifiers omitted
**cPanel & WHM:** 138.0, build 29; release tier not captured

## Reference behavior

REA captured the public documentation page in a browser. It describes a “Scan Sessions” action that checks each account’s plugin session storage, then a selected-account repair that fixes session-directory ownership and permissions, including a root-owned parent. The page does not name the target path or specify expected owner, group, mode, ACL, or immutable-attribute behavior for each component.

## cPanel session stores observed

cPanel documents the EasyApache 4 PHP session store under /var/cpanel/php/sessions, with per-PHP-version directories. Its documentation describes mode 1733 for a cPanel-managed session directory configured through PHP session.save_path.

On the test host, metadata-only inspection observed:

| Store component | Owner and group | Mode | ACL / immutable flags |
|---|---|---:|---|
| EA4 session root | root:root | 0711 | No extended ACL entries; no immutable flags |
| EA4 per-version directories | root:root | 1733 | No extended ACL entries; no immutable flags |
| cPanel authentication-session root and immediate directories | root:root | 0700 | No extended ACL entries; no immutable flags |

The inspected EasyApache PHP configuration entries with an explicit session.save_path pointed into the documented global EA4 tree. No session filenames or contents were read. The separate authentication-session directory is root-only and is not an account-scoped plugin directory.

## Result and limits

This confirms the standard global cPanel stores and their current directory metadata on one cPanel 138.0 build 29 test host. It does not establish that either store is the commercial plugin’s target or reveal the account-specific directory and repair policy. No ORM file, cPanel account, permission, session, or Redis/Valkey data was changed. No production support claim follows from this single-host observation.

Keep issue #333 open until product-specific path and permission-policy evidence is available. Do not use these global session trees as a repair target by inference.

## Sources

- [Reference product documentation](https://cpanelredismanager.com/documentation.php)
- [cPanel MultiPHP INI Editor: PHP session files](https://docs.cpanel.net/whm/software/multiphp-ini-editor/)
- [PHP session configuration](https://www.php.net/manual/en/session.configuration.php)

## Sanitization

This record contains no hostname, IP address, domain, account name, session filename, token, credential, session content, or raw operational log.
