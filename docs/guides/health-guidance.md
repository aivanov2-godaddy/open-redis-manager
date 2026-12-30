# Health guidance in cPanel and WHM

The cPanel page presents advisory findings from the authenticated account status and metrics already returned by the ORM broker. Findings do not change configuration or service state. They do not test an application's connection to Redis/Valkey and are not a performance guarantee.

## Current checks

| Check | Advisory condition | Suggested review |
|---|---|---|
| Service state | The service is stopped or failed, or status cannot be verified. | Start a deliberately stopped service; for a failed or unavailable service, verify status and contact the provider. |
| Memory | Current Redis `used_memory` is at least 85% of the configured memory ceiling. | Review cache growth and eviction behavior. A larger limit may require provider approval. `used_memory` is a Redis counter and is not a measurement of total process RSS. |
| Connected clients | Current connected clients are at least 85% of the configured `maxclients`. | Review application connection pooling and provider limits before raising the ceiling. |
| Cumulative hit ratio | `keyspace_hits / (keyspace_hits + keyspace_misses)` is below 50% after at least 100 lookups. | Review whether the application stores and reuses the expected cache entries. A service restart or statistics reset can clear the counters. One reading cannot establish the last reset time. |

The 85% and 50% values are ORM heuristics, not Redis/Valkey limits or vendor recommendations. They are deliberately described as review thresholds. The page suppresses metric findings when metrics are unavailable or marked stale; saved values remain visible in the metrics area with their sample timestamp. Too few lookups produce no hit-ratio finding.

The page reports the service state and metric sample independently. It does not infer a successful application connection from an initialized/running cache, helper text, or a detected application marker. The setup preflight separately reports whether PhpRedis is loaded in the PHP runtime serving the cPanel ORM page. That check does not identify domain PHP handlers or confirm extensions for an application, and it does not score extension availability or trends from hourly history.

## How recent is the evidence?

In cPanel, open **Check results** under **Cache health** to see the sample age
when the page was generated and the result of each evaluated check. A current
reading must be explicitly marked live and captured within the last 900 seconds,
including the boundary. Refresh the page to request a new reading.

A saved fallback never counts toward a score, even if it is only a few seconds
old. Older readings marked live are treated as stale when a saved copy exists.
The usage display and downloaded diagnostics apply the same rule. They omit
future timestamps, invalid capture times, samples older than 30 days and
expired readings that were never saved.

If the broker observes a changed service invocation or configuration file
during the INFO and PING probes, it discards that reading before updating the
latest sample, hourly history or security counters. It can still return a saved
sample as historical evidence. Hosts without invocation metadata can supply
live cPanel readings. WHM needs matching generation evidence to score a stored
sample. A recent reading alone cannot verify the settings an application is
currently using.

## Advisory health score

For a running instance with a fresh broker sample, the page shows an advisory score from four equally weighted checks:

1. The account-scoped broker verifies that the service is running.
2. Current Redis `used_memory` is below 85% of the configured memory ceiling.
3. Current connected clients are below 85% of the configured client ceiling.
4. The cumulative keyspace hit ratio is at least 50%, after at least 100 lookups.

The score is the percentage of passed checks among the checks that could be evaluated. The page also shows evidence coverage (the number of evaluated checks out of four). An insufficient hit sample, invalid/missing setting, or missing metric is unknown and is excluded from both the result and coverage; it is never silently treated as a pass. A number is shown only when at least three checks are verifiable. A stopped, changing, unconfigured, stale, or unavailable service state has no numeric score.

`Strong signals` means 90–100, `Review suggested` means 70–89, and `Needs attention` means below 70. These labels describe only the listed checks. Uptime is shown as context and is not scored because a long process lifetime does not prove good cache behavior. AUTH remains optional for ORM's account-private Unix socket and is not treated as a health failure when disabled. ORM displays local socket PING time when a bounded probe succeeds, but it does not verify application connectivity, domain PHP extension state, end-to-end latency, or performance. Latency and trends are not scored. The score is a transparent heuristic, not a vendor health guarantee.

### cPanel preview

[View the rendered examples](../../screenshots/previews/cpanel-health-guidance.html)
to compare a Redis instance under pressure, a Valkey instance with three
passing checks and too few lookups, and a saved reading with no score.
The examples use the production PHP section and synthetic values. From the
repository root, run `php tests/cpanel-health-guidance.php --health-preview`
to print the HTML. Installed validation requires a separate authenticated
capture.

## WHM account rows

The root-only WHM account table uses this same four-check calculation for ORM-managed **direct** Redis and Valkey instances. It adapts the already validated row state and root-owned usage snapshot; opening the table does not probe each cache. A snapshot marked fresh must also be no more than 15 minutes old when the page renders. A future-dated, older, missing, or invalid sample cannot produce a score. A stopped, changing, or unverifiable service also has no number.

The current fleet row combines verified service state and configured limits with a retained snapshot of used memory and connected clients. The root-owned snapshot now stores a private fingerprint of the validated configuration file generation and the [systemd invocation ID](https://www.freedesktop.org/software/systemd/man/latest/systemd.exec.html#%24INVOCATION_ID). The collector reads both before and after the Redis/Valkey sample and records them only when they remain stable. WHM rechecks the current file generation and service invocation with a bounded read-only systemd query, without probing Redis/Valkey for each row. Neither the file contents, AUTH value, fingerprint, path, nor invocation ID is included in the WHM response.

A number appears only when the sample is recent, the service is running, and both generations match. Changed, missing, malformed, or unsupported generation evidence leaves memory and client checks unknown and withholds the number. Older snapshots remain readable as historical metrics but need a new sample before they can be scored. The value is still a **recent-sample advisory**: an application can change Redis runtime settings through its own socket after the sample, and this calculation does not verify its connection. The row gives the sample age and generation status. WHM does not show the cPanel `Strong signals` label. Current brokers also return the bounded cumulative hit and miss counters from the same protected snapshot. With sufficient lookups, all four checks can be evaluated. Older brokers or reset/insufficient counters leave the hit-ratio check unknown. The row lists each check as pass, fail, or unknown. Service state, Redis/Valkey metrics, and application connectivity are labelled separately.

EA Podman containers are outside this ORM-managed direct-instance table and receive no WHM advisory. The cPanel Podman view has separate ephemeral live metrics. The WHM page scans at most four verified account directories per request, so row advisories say nothing about unscanned accounts or whole-fleet health. Older brokers without generation evidence can still provide validated historical values but no number. Source-matched installed WHM validation, mixed backend coverage, and runtime-drift review remain open under issue #454.

Expand a row's evidence details to see the individual checks, findings and
recommended reviews. Recommendations are advisory and do not change services
or settings.

## Implementation and verification

The shared rules and score are implemented in [`HealthGuidance.php`](../../src/Orm/Cpanel/HealthGuidance.php) and rendered by the cPanel and WHM entry points. The cPanel tests are in [`cpanel-health-guidance.php`](../../tests/cpanel-health-guidance.php); the WHM adapter tests are in [`whm-health-guidance.php`](../../tests/whm-health-guidance.php), with page-render coverage in [`fleet-page-render.php`](../../tests/fleet-page-render.php). They exercise boundaries, coverage, reset or insufficient hit counters, stale/missing metrics, non-running state, Redis/Valkey, and older row shapes. An installed authenticated WHM capture on a source-matched disposable cPanel host remains open under [issue #454](https://github.com/aivanov2-godaddy/open-redis-manager/issues/454); local synthetic previews do not establish deployment support.
