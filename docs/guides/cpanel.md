# cPanel user guide

> The standalone prototype renders sample data. The installed cPanel entry point has account-scoped initialization, status, start, stop, live and stale metrics, bounded configuration actions, hourly metric history with 24-hour and 7-day charts, explicit account-scoped RDB snapshot creation/list/download/restore with three-snapshot retention, optional Redis AUTH enable/disable/rotation, and a previewable credential-redacted diagnostics report. Restore creates a validated safety snapshot and verifies the resulting service state, with an automatic rollback attempt if the restored data fails to start. Initialization offers five fixed workload presets. Root WHM offers per-account snapshot listing, creation, and restore, plus AUTH enable/rotation for one verified running ORM-managed instance at a time; it does not offer AUTH disable. WHM batch snapshot create/restore actions are limited to the visible page and at most two running accounts per request; an all-fleet batch action remains unimplemented. Disposable-host validation is still required.

## Overview

The account page shows service state, current or retained memory, connection count, hit ratio, and sample time. The latest successful sample is retained for up to 30 days, labeled stale when the service is stopped or live sampling fails, and removed after expiry. A separate per-account timer collects one hourly sample while the cache is running; newly provisioned instances use the provider-configured 7–90 day history retention, capped at 2,160 samples and 1 MiB, and charted over 24 hours or 7 days. Existing and legacy instances keep their recorded retention behavior.

## Lifecycle and connection details

- Initialize/start and stop only the authenticated cPanel account's instance. See the [instance lifecycle guide](instance-lifecycle.md).
- Show the current private Unix socket endpoint, database, and whether AUTH is configured. TCP remains disabled.
- AUTH is off by default. An explicit POST generates a password or rotates the current one for a running instance. The generated value is shown once after verification; advise the account owner to update application settings immediately. If the value is lost, rotate it again.
- Explain that a compatible application client and application configuration are still required.

## Redis AUTH

AUTH is optional and disabled by default. Enable, disable, or rotate it only while the instance is running. ORM briefly restarts the cache and verifies the resulting AUTH state with `PING`. A generated password appears in the successful enable/rotation response only. Copy it immediately into the application's protected configuration; refreshing or resubmitting the action does not reveal an old password. If the value is lost, rotate again. A successful rotation revokes the prior password; disabling AUTH means applications must remove their configured password before reconnecting. AUTH does not isolate code running as the same cPanel account. TCP access remains disabled.

## Configuration and apps

Use the [configuration and presets guide](configuration-presets.md). The page offers initial workload presets, controls for memory, eviction policy, clients and timeout, and copyable account-socket settings for PhpRedis, WordPress/WooCommerce, LiteSpeed Cache, Laravel, Magento/Adobe Commerce, node-redis and redis-py. Helpers copy settings only; they do not edit application files or enable application features. Version-specific Commerce instructions remain a guided step.

## Backups and diagnostics

Create account-scoped snapshots within provider retention. Before restore, explain impact and capture a safety snapshot. Diagnostics must be previewable and omit credentials, sessions and unrelated account content.

The installed **Support diagnostics** section previews the exact JSON that the account can download. The report includes bounded state, configuration and latest metrics, and omits account names, hostnames, filesystem paths, credentials, keys, values, application payloads, sessions, logs and raw command output. It is generated in memory and not retained by ORM. See the [monitoring and diagnostics guide](monitoring-diagnostics.md) for its schema and limits.

## Account boundary

The cPanel entry point derives the account identity from cPanel's `Variables::get_user_information` UAPI response and validates it before rendering. It then compares that name with the identity returned by the local ORM broker, which maps the kernel-reported peer UID to a system account and a trusted cPanel account record. It does not accept an account name from query parameters or form fields. Never expose WHM-only controls in the cPanel route. The UAPI request asks only for the `user` value; either identity check failing leaves the page unavailable.

The live smoke test confirmed the LiveAPI username and broker identity match on one test host, but the new service lifecycle has not been validated there. Forms submit through cPanel's session-tokenized interface; broker calls reject submitted identity and derive the target from `SO_PEERCRED`. See the [cPanel LiveAPI guide](https://api.docs.cpanel.net/guides/guide-to-the-liveapi-system/guide-to-the-liveapi-system-php-class) and [cPanel variables reference](https://api.docs.cpanel.net/guides/guide-to-cpanel-variables), which recommends the UAPI Variables functions over deprecated `cpanelprint()` calls.
