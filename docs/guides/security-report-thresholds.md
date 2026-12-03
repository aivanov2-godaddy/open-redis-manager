# WHM security report thresholds

## Scope

The WHM security and abuse review is an advisory report. Root can configure thresholds for measured evictions, average operations per second, and backend authentication-failure counter deltas. A threshold changes the finding severity to **warning** when the observed maximum is equal to or greater than the configured value.

ORM-managed counter findings are split into Redis and Valkey aggregates based on each validated root-owned instance manifest. They contain counts and maximum counter deltas only; account names, socket paths, and endpoints are not sent to the report. A threshold is evaluated for one backend only when bounded samples cover every managed instance assigned to that backend. If any sample is missing or the backend bucket does not reconcile with the fleet summary, that backend finding is **unknown** and its threshold is not evaluated. Older brokers without this breakdown report backend attribution as unknown; other findings depend on their available evidence. Small backend cohorts can still make their aggregate values inferable to a WHM root user.

These counters do not identify a client or justify automatic lockout. See the [AUTH control threat model](../design/auth-controls-threat-model.md) for the deliberate report-only decision.

Rate and authentication-counter evidence includes the earliest and latest sample endpoints for the fleet and each backend. The report checks the earliest endpoint against its 26-hour cutoff, so a newer sample cannot conceal an expired one. The versioned v3 broker request carries these timestamps; older v1 and v2 response shapes remain unchanged. When an older broker cannot provide the v3 evidence, the report marks affected counter findings unknown rather than assuming freshness.

The report verifies the oldest and newest fresh fleet metric timestamps against its 15-minute window. Metric findings show that full sample range; their sampled-at timestamp is the newest sample, not the timestamp of every account. An older broker that does not supply the oldest timestamp remains usable for supported counter findings, but its memory, client and hit-ratio metrics are shown as unknown until the broker is upgraded. The separately displayed fleet dashboard can still use the legacy summary.

All thresholds default to zero, which disables threshold classification. Thresholds are stored separately from provider capacity policy in a root-owned, mode-0600 policy file. They do not change Redis/Valkey configuration, account access, provider enforcement mode, or service state. ORM does not apply automated enforcement or remediation for these abuse signals.

## Evidence and interpretation

- **Evictions:** the threshold is a counter delta per sampled interval. The interval is based on the actual compatible samples and can range from 1 second to 26 hours. Each report includes its observed interval bounds.
- **Operations:** the threshold is the maximum observed average number of processed commands per second over the measured interval.
- **Authentication failures:** the threshold is a counter delta per sampled interval when the backend exposes the optional authentication-failure INFO field. Unsupported fields, missing baselines, resets, and incomplete intervals stay unknown.

The report includes a fleet-wide finding for compatibility and backend-specific findings for Redis and Valkey. EA Podman samples are reported separately and are never merged with ORM-managed account totals.

## EA Podman coverage

The WHM report includes separate EA Podman Redis/Valkey coverage and counter findings. It shows discovered, sampled, unmeasured, and skipped counts without combining these containers with ORM-managed account totals. The snapshot reader and WHM report enforce the collector's 10,000-account and 256-probe-per-run bounds; counts outside those bounds make the snapshot invalid and the report unknown. The collector stores a root-owned, mode-0600 baseline at `/var/lib/orm-podman/counter-baseline.json` containing SHA-256 digests of Redis/Valkey `run_id` values and only the allowlisted counters. Digests are linkable pseudonymous state, not anonymous data. Raw run IDs, account names, container names, socket paths, and INFO bodies are never persisted or returned to WHM. The baseline is limited to 256 process entries and 256 KiB; it is protected by a root-owned mode-0600 lock, and stale windows over 26 hours are not measured.

Counter findings are measured only when both scans are complete, the exact same unique server-ID set appears, timestamps advance within 26 hours, and every required counter is monotonic. The snapshot reader and WHM report independently verify that partial/scan-complete flags agree with the coverage counts, that sampled and unverified-account counts respect their collection bounds, and that a measured counter window is never attached to partial coverage. Process-set changes, resets, invalid state, missing identity, or incomplete scans produce an explicit unknown finding; partial scans never replace the baseline. Eviction deltas and operations per second are maximum per-process values; operations per second are rounded down to a whole number, matching ORM-managed metrics and avoiding upward threshold rounding. Optional authentication-failure deltas remain unknown if any matched process lacks that INFO field. Thresholds are report-only and default to disabled. These aggregates do not identify an account, container, or client.
The collector, snapshot reader, and WHM report also reject a measured window when its matched-process count differs from the number of containers reached in that snapshot.

These measurements are anonymous fleet aggregates. They do not identify which account or client produced the maximum, distinguish mistakes from attacks, or prove abuse. A threshold warning is a review prompt, not an incident finding. Do not treat missing or stale evidence as zero.

The report remains rate-limited to one generation per minute. Changing the threshold policy requires an authenticated root WHM POST and is recorded as a fixed metadata-only audit event. The report and audit record do not contain secrets, cache keys, values, or client identities.

## Validation

Automated tests cover default-disabled thresholds, exact and below-threshold comparisons, malformed/unavailable policy handling, process continuity, privacy boundaries, normalized audit records, and concurrent report requests racing the shared one-minute limiter (only one request may be admitted). One Redis 6.2.24 cPanel Podman cache exposed eviction and processed-command counters but not the optional authentication-failure counter; this is a single-host observation, not a compatibility guarantee. See the [compatibility matrix](../validation/compatibility-matrix.md).
