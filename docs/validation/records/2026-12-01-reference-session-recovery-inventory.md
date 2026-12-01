# Reference session-recovery evidence inventory

**Observed:** 2026-12-01
**Host purpose:** Owner-designated cPanel test system; all identifying details omitted
**Reference documentation version shown:** v2.6.11

## Public behavior documented

The [public WHM recovery guide](https://cpanelredismanager.com/documentation.php) describes a scan that identifies affected accounts, followed by repair of one chosen account or only the accounts flagged by the scan. The documented repair can correct a parent directory owned by root, leave healthy accounts unchanged, retain existing `.cpanel` permission and filesystem-protection settings, and create audit entries. The guide also describes detecting CloudLinux-related isolation and PHP environments.

The public guide does not state the exact session path, the expected owner, group, mode, ACL, or immutable-attribute state for each component, or the supported cPanel/PHP/CageFS layout matrix. It is behavioral guidance, not sufficient authorization to choose a filesystem repair target.

## Read-only host inventory

A read-only inventory of standard cPanel/WHM plugin registrations and installed package names found the ORM plugin and Redis/Valkey runtime components, but no separately registered or packaged reference Redis Manager product.

An additional owner-authorized, read-only path-name search covered the system and account-home filesystems for Redis/Valkey manager and cPanel Redis product names. It excluded session stores, logs, and temporary directories. The matches were ORM's own registration, assets, and source/package copies, plus generic framework files named `RedisManager.php`; no separate reference product was found. This was a bounded filename/directory-name search, not a search of file contents, and it cannot rule out a renamed product or files that do not match those names.

The vendor's [installation guide](https://cpanelredismanager.com/documentation.php) requires a valid license and says the deployment command is provided after activation. No license-specific command or reference package was supplied for this inspection, so the reference product could not be installed or inspected.

## Result and limits

No reference session path or per-component metadata policy was verified. No session filenames or contents were read or changed. The reference-product inventory did not modify plugin registrations or session-store state. The host inventory does not establish that the standard cPanel PHP or authentication-session stores are the reference plugin's target.

Keep issue #333 open. Implementation of repair requires either a licensed reference installation available for inspection or authoritative vendor evidence for the exact target and supported ownership/permission policy. Do not infer the target from cPanel's global session stores.

## Sanitization

This record contains no hostname, address, domain, account identifier, filesystem path, session filename or content, credential, license key, raw command output, or service data.
