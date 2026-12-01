# Reference site: feature inventory

**Sources:** [product home](https://cpanelredismanager.com/index.php) and [public documentation](https://cpanelredismanager.com/documentation.php)
**Observed:** 2026-12-01. This is a paraphrased catalog of public claims and does not imply feature parity or independently verified behavior in ORM.

## cPanel account features

- Guided setup and preflight checks for the selected Redis or Valkey backend.
- Service lifecycle and health information, connection details, and application-ready snippets.
- Presets and bounded advanced configuration for memory, limits, and service settings.
- Instance monitoring, graphs, diagnostics, and cache management.
- Backup creation and restore workflows.
- Application-oriented help, including WordPress/WooCommerce and common PHP framework integrations. The site also links examples for Node.js and Python.
- A diagnostics export intended to omit or mask connection credentials.

## WHM administrator features

- Server-wide status and account-level instance oversight.
- Per-account start, stop, restart, configuration, authentication, and file-recovery operations.
- A Redis command interface for administrators, plus maintenance and diagnostics tools.
- Backup management and recovery. The documentation describes scanning plugin session storage, showing affected accounts, and repairing one selected account or only accounts that need attention. It says repairs can correct parent directories owned by root, leave healthy accounts alone, retain existing `.cpanel` permissions, ACL rules, and immutable status, and create audit entries. CloudLinux, CageFS, Isolates, and PHP Selector detection are also described.
- Backend discovery and selection, global defaults, and policy controls.
- Package tiers, reseller quotas, and interface branding.
- Update availability and an in-panel update workflow, followed by a verification checklist.

## Backends, applications, and platform claims

- Redis and Valkey are both presented as supported engines. The site says existing Redis installations remain on Redis until an administrator chooses migration.
- CloudLinux is covered in a separate compatibility section.
- The advertised application use cases include WordPress object cache, WooCommerce, Laravel cache/session/queue workloads, Magento, and custom application integrations.
- Connection guidance is linked for PHP, Node.js, Python, WordPress, Laravel, Magento, and LiteSpeed Cache.

## Roadmap claims shown on the site

The home page places security, Redis authentication, and licensing work in the next release family. It also lists REST/webhooks, slow-log and observability tools, background workers, cross-server backups, clustering/Sentinel, and DirectAdmin among future themes. See [roadmap.md](roadmap.md) for the version labels captured from the site.

## ORM parity and safety notes

The [ORM feature catalog](../features/catalog.md) is the source of truth for implementation status. ORM includes fixed read-only WHM probes and a root-only, bounded Redis/Valkey command console for ORM-managed direct instances; it does not execute shell commands or target EA Podman containers. The public site's session-storage scan/repair description is not implemented; its exact path and per-component ownership policy remain unverified. It is tracked in [issue #333](https://github.com/aivanov2-godaddy/open-redis-manager/issues/333), with scan-first and affected-account-only safeguards. Security features that inspect user passwords require a separate threat model and must not be inferred from marketing language.
