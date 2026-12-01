# Reference session-recovery evidence inventory

**Observed:** 2026-12-01
**Host purpose:** Owner-designated cPanel test system; all identifying details omitted
**Reference documentation version shown:** v2.6.11

## Public behavior documented

The [public WHM recovery guide](https://cpanelredismanager.com/documentation.php) describes a scan that identifies affected accounts, followed by repair of one chosen account or only the accounts flagged by the scan. The documented repair can correct a parent directory owned by root, leave healthy accounts unchanged, retain existing `.cpanel` permission and filesystem-protection settings, and create audit entries. The guide also describes detecting CloudLinux-related isolation and PHP environments.

The public guide does not state the exact session path, the expected owner, group, mode, ACL, or immutable-attribute state for each component, or the supported cPanel/PHP/CageFS layout matrix. It is behavioral guidance, not sufficient authorization to choose a filesystem repair target.

## Read-only host inventory

A read-only inventory of standard cPanel/WHM plugin registrations and installed package names found the ORM plugin and Redis/Valkey runtime components, but no separately registered or packaged reference Redis Manager product. The search was limited to standard application-registration and package locations; it does not rule out unregistered files staged elsewhere.

The vendor's [installation guide](https://cpanelredismanager.com/documentation.php) requires a valid license and says the deployment command is provided after activation. No license-specific command or reference package was supplied for this inspection, so the reference product could not be installed or inspected.

## Result and limits

No reference session path or per-component metadata policy was verified. No session filenames or contents were read, and no account, permission, service, or configuration state was changed. The host inventory does not establish that the standard cPanel PHP or authentication-session stores are the reference plugin's target.

Keep issue #333 open. Implementation of repair requires either a licensed reference installation available for inspection or authoritative vendor evidence for the exact target and supported ownership/permission policy. Do not infer the target from cPanel's global session stores.

## Sanitization

This record contains no hostname, address, domain, account identifier, filesystem path, session filename or content, credential, license key, raw command output, or service data.
