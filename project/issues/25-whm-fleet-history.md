# Add bounded WHM fleet history charts with explicit coverage

## Goal

Give root WHM a 24-hour and 7-day view of aggregate ORM-managed memory and client usage. The public reference gallery shows historical WHM dashboard charts, while ORM currently exposes only a latest-snapshot fleet summary and account-scoped history. See the [reference screenshot inventory](../../docs/reference-site/screenshots.md) and [feature catalog](../../docs/features/catalog.md).

## Acceptance criteria

- Authorize the new route for root only and use verified ORM-managed identities. Keep the existing fleet summary compatible.
- Aggregate only validated, root-owned per-account history or a protected derived rollup. Bound filesystem reads, account count, time, response size, and retained samples. A large fleet must not trigger an unbounded synchronous scan.
- Return fixed 24-hour and 7-day UTC buckets with memory and connected-client totals, measured account count, missing/unverified coverage, and explicit partial or unavailable status. Never present missing samples as zero usage or claim a full-fleet total from a subset.
- Exclude account names, paths, credentials, Redis keys and values, command output, and raw history from aggregate responses and audit events. Do not query live Redis/Valkey or cPanel EA Podman containers for this history view.
- Render an accessible WHM chart and equivalent table with ranges, units, gaps, sample time, and coverage. State clearly which backend and accounts the aggregate includes.
- Exercise root denial, malformed/symlink/oversized/future histories, incomplete coverage, time-window boundaries, response caps, and older broker compatibility in fixtures. Record source-matched disposable-host UI validation before declaring host support.

## Scope note

This issue tracks ORM-managed direct instances. EA Podman fleet history needs its own validated source and coverage model. The first implementation may report partial coverage when a verified work cap is reached, but must make that limit visible instead of silently omitting accounts.
