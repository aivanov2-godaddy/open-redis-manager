# Health guidance in cPanel and WHM

The cPanel page presents advisory findings from the authenticated account status and metrics already returned by the ORM broker. Findings do not change configuration or service state. They do not test an application's connection to Redis/Valkey and are not a performance guarantee.

## Current checks

| Check | Advisory condition | Suggested review |
|---|---|---|
| Service state | The service is stopped or failed, or status cannot be verified. | Start a deliberately stopped service; for a failed or unavailable service, verify status and contact the provider. |
| Memory | Current Redis `used_memory` is at least 85% of the configured memory ceiling. | Review cache growth and eviction behavior. A larger limit may require provider approval. `used_memory` is a Redis counter and is not a measurement of total process RSS. |
| Connected clients | Current connected clients are at least 85% of the configured `maxclients`. | Review application connection pooling and provider limits before raising the ceiling. |
| Cumulative hit ratio | `keyspace_hits / (keyspace_hits + keyspace_misses)` is below 50% after at least 100 lookups. | Review whether the application stores and reuses the expected cache entries. The counters are cumulative since the current process started and reset when it restarts. |

The 85% and 50% values are ORM heuristics, not Redis/Valkey limits or vendor recommendations. They are deliberately described as review thresholds. The page suppresses metric findings when metrics are unavailable or marked stale; saved values remain visible in the metrics area with their sample timestamp. Too few lookups produce no hit-ratio finding.

The page reports the service state and metric sample independently. It does not infer a successful application connection from an initialized/running cache, helper text, or a detected application marker. The setup preflight separately reports whether PhpRedis is loaded in the PHP runtime serving the cPanel ORM page. That check does not identify domain PHP handlers or confirm extensions for an application, and it does not score extension availability or trends from hourly history.

## Advisory health score

For a running instance with a fresh broker sample, the page shows an advisory score from four equally weighted checks:

1. The account-scoped broker verifies that the service is running.
2. Current Redis `used_memory` is below 85% of the configured memory ceiling.
3. Current connected clients are below 85% of the configured client ceiling.
4. The cumulative keyspace hit ratio is at least 50%, after at least 100 lookups.

The score is the percentage of passed checks among the checks that could be evaluated. The page also shows evidence coverage (the number of evaluated checks out of four). An insufficient hit sample, invalid/missing setting, or missing metric is unknown and is excluded from both the result and coverage; it is never silently treated as a pass. A number is shown only when at least three checks are verifiable. A stopped, changing, unconfigured, stale, or unavailable service state has no numeric score.

`Strong signals` means 90–100, `Review suggested` means 70–89, and `Needs attention` means below 70. These labels describe only the listed checks. Uptime is shown as context and is not scored because a long process lifetime does not prove good cache behavior. AUTH remains optional for ORM's account-private Unix socket and is not treated as a health failure when disabled. ORM displays local socket PING time when a bounded probe succeeds, but it does not verify application connectivity, domain PHP extension state, end-to-end latency, or performance. Latency and trends are not scored. The score is a transparent heuristic, not a vendor health guarantee.

## WHM account rows

The root-only WHM account table uses this same four-check calculation for ORM-managed **direct** Redis and Valkey instances. It adapts the already validated row state and root-owned usage snapshot; opening the table does not probe each cache. A snapshot marked fresh must also be no more than 15 minutes old when the page renders. A future-dated, older, missing, or invalid sample cannot produce a score. A stopped, changing, or unverifiable service also has no number.

The current fleet row combines verified service state and configured limits with a retained snapshot of used memory and connected clients. The snapshot is ownership-, schema-, and age-validated, but it has no process-generation or settings-revision binding. It can predate a recent restart or setting change, so the WHM value is explicitly labelled a **recent-sample advisory**, not a fully verified current health score. The row states this limit beside the value and gives the sample age. WHM does not show the cPanel `Strong signals` label. The snapshot does **not** carry hit/miss counters, so the hit-ratio check stays unknown in WHM. With all available fields present, the WHM advisory covers three of four checks (75% evidence coverage); a low value reflects only those three. The row lists each check as pass, fail, or unknown. Service state, Redis/Valkey metrics, and application connectivity are labelled separately. Neither a running service nor a favorable sample advisory demonstrates that an application can connect or use its cache.

EA Podman containers are outside this ORM-managed direct-instance table and receive no WHM advisory. The cPanel Podman view has separate ephemeral live metrics. The WHM page scans at most four verified account directories per request, so row advisories say nothing about unscanned accounts or whole-fleet health. Older brokers that cannot supply the validated row schema leave the table or advisory unavailable instead of receiving an inferred pass. Binding a snapshot to its process generation and settings revision remains open under issue #454.

## Implementation and verification

The shared rules and score are implemented in [`HealthGuidance.php`](../../src/Orm/Cpanel/HealthGuidance.php) and rendered by the cPanel and WHM entry points. The cPanel tests are in [`cpanel-health-guidance.php`](../../tests/cpanel-health-guidance.php); the WHM adapter tests are in [`whm-health-guidance.php`](../../tests/whm-health-guidance.php), with page-render coverage in [`fleet-page-render.php`](../../tests/fleet-page-render.php). They exercise boundaries, coverage, reset or insufficient hit counters, stale/missing metrics, non-running state, Redis/Valkey, and older row shapes. An installed authenticated WHM capture on a source-matched disposable cPanel host remains open under [issue #454](https://github.com/aivanov2-godaddy/open-redis-manager/issues/454); local synthetic previews do not establish deployment support.
