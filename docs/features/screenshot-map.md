# Reference screenshot map

The reference site uses these product surfaces to explain its cPanel and WHM scope. The descriptions below are paraphrased from public accessible text; images and logos remain with their owner and are not redistributed here.

The public gallery has three cPanel and nine WHM screenshots. Its cards open an accessible lightbox with previous, next, and close controls. The cPanel dashboard is also reused as a hero image. See the [REA evidence ledger](../rea-evidence.md) for capture identity and limitations.

| Surface | Information shown or workflow conveyed |
|---|---|
| cPanel overview | Service state, endpoint, AUTH controls, memory/database details and lifecycle shortcuts. |
| cPanel monitoring | Latency, memory, connections, uptime, command activity and trend range. |
| cPanel configuration and backups | Workload presets, settings, backup creation and restore. |
| WHM dashboard | Fleet counts, total connections, available memory, backend version and history. |
| WHM account management | Search/filter, per-account status, port, resource use and action links. |
| WHM command console | Select an account, issue a Redis CLI command and read output. |
| WHM backups | Account-specific and fleet snapshot workflows. |
| WHM recovery | Scan results, health actions, restart/config reset and rebuild, bounded managed-data ownership repair, credential rotation and permission repair. ORM implements these selected-account recovery actions and metadata-only auditing. The reference site's separate PHP session-storage scan and repair is still open while its exact target and permission policy remain unverified. |
| WHM global settings | Defaults, update checks, user CLI visibility and history retention. |
| WHM security | Firewall guidance, local binding and credential rotation. |
| WHM package and reseller policy | Root-only package service availability, memory/retention ceilings, report/warn/enforce mode, exposure tier, reseller usage and quota controls. |
| cPanel exposure tiers | Side-by-side Simple, Developer and Advanced visibility previews; broker authorization remains unchanged. |
| [ORM application preflight](../../screenshots/cpanel-application-discovery.png) | Sample-data cPanel view of service setup checks, current-page PhpRedis availability, and possible application matches; domain runtime and connection state remain unverified. |
| [cPanel EA Podman live metrics](../../screenshots/cpanel-podman-live-metrics.png) | Synthetic account-owned Redis container view with ephemeral allowlisted memory, client, uptime, operation-rate, and cache-hit values. |
| [cPanel local PING latency](../../screenshots/cpanel-local-ping-latency.png) | Synthetic direct-instance view of a bounded broker-to-cache Unix-socket PING time, 24-hour trend with an unavailable gap, and a UTC table; [HTML preview](../../screenshots/previews/cpanel-local-ping-latency.html). This does not establish installed cPanel behavior or application latency. |
| [WHM branding](../../screenshots/whm-provider-branding.png) | Provider identity, four honestly labelled theme colors, brand palettes, and a synthetic cPanel preview. |
| [ORM fleet inventory](../../screenshots/whm-fleet.png) | Synthetic root-only account table with service controls and per-account snapshot/restore UI. |
| [WHM account settings editor](../../screenshots/whm-account-settings.png) | Synthetic render of the actual root-only selected-account form with current direct-instance values, effective package ceilings, and live-change confirmation; [HTML preview](../../screenshots/previews/whm-account-settings.html). It is not an installed-package capture. |
| [WHM fleet usage history](../../screenshots/whm-fleet-history.png) | Local browser render of the actual WHM history component with synthetic 24-hour memory and client measurements, explicit partial coverage, and an hourly table; [HTML preview](../../screenshots/previews/whm-fleet-history.html). It is not an installed-package capture. |
| [WHM transport and AUTH status](../../screenshots/whm-transport-status.png) | Synthetic browser render of the actual root WHM direct-instance inspection component, showing saved versus live Redis/Valkey socket, plaintext and TLS observations, UTC inspection time, and separate EA Podman scope; [HTML preview](../../screenshots/previews/whm-transport-status.html). It is not an installed-package capture or host firewall scan. |
| [WHM fleet maintenance scan](../../screenshots/whm-fleet-maintenance.png) | Local browser render of the actual WHM maintenance component with a synthetic stopped account, partial coverage, fixed finding counts, and a one-account follow-up; [HTML preview](../../screenshots/previews/whm-fleet-maintenance.html). It is not an installed-package capture. |
| [ORM fleet filtered empty page](../../screenshots/whm-fleet-filtered-empty-page.png) | Synthetic Running-state search where one bounded page has no matching rows; scan coverage and both navigation directions remain visible. [HTML source](../../screenshots/previews/whm-fleet-filtered-empty-page.html). |
| [WHM support report preview](../../screenshots/whm-support-report.png) | Local browser render of a synthetic composite showing the actual root WHM account form and preview component, with `ormfixture` data and explicit unavailable/unknown coverage. The JSON omits the selected account identifier; [HTML preview](../../screenshots/previews/whm-support-report.html). It is not an installed-package or authenticated WHM capture. |
| [WHM account action preview](../../screenshots/previews/whm-fleet.html) | Synthetic account table with service controls, snapshot states, restore confirmation and per-account result messaging. |
| [ORM stale metrics preview](../../screenshots/cpanel-monitoring-stale.png) | Synthetic stopped-service view with last-known values, a neutral stopped state, stale marker and sample-age guidance; [HTML source](../../screenshots/previews/cpanel-monitoring-stale.html). |
| [cPanel connection helpers](../../screenshots/cpanel-connection-details.png) | Synthetic account page with socket-based client and application settings, per-example copy controls, and security/runtime notes. |
| [Symfony cache helper](../../screenshots/cpanel-symfony-cache.png) | Synthetic expanded view of the named pool example and separate AUTH guidance; the sample does not connect to a live account. |
| [ORM health guidance](../../screenshots/cpanel-health-guidance.png) | Synthetic account-scoped 25/100 advisory score with 4/4 evidence coverage and actionable memory/client/hit-ratio findings; unknown checks are not passes. |
| [WHM account health guidance](../../screenshots/whm-health-guidance.png) | Local browser render of two synthetic direct-instance WHM row cards with recent-sample advisories, 4/4 evidence coverage with synthetic hit ratios, sample age, matched service/configuration generation status, and explicit application-connectivity limit; [HTML preview](../../screenshots/previews/whm-health-guidance.html). It is not an authenticated installed-package capture. |
| [ORM diagnostics preview](../../screenshots/orm-diagnostics.png) | Synthetic cPanel support panel with a credential-redacted JSON preview and explicit download action. |
| [WHM audit log](../../screenshots/whm-audit-log.png) | Root-only UTC filters, cPanel lifecycle/configuration events, source coverage, normalized records, and JSON export using synthetic sample data. |
| [WHM security report](../../screenshots/whm-security-report.png) | Synthetic report-only findings with configurable thresholds, partial coverage, continuity-matched EA Podman eviction and operation rates, and unknown optional authentication evidence. The preview crosses sample thresholds to show advisory warnings only. |
| [cPanel Jupiter v4 icon preview](../../screenshots/previews/cpanel-icons-v4-preview.png) | Local preview of the exact 48×48 PNGs registered directly for the group and launcher, using the approved brand mark. This is an asset preview, not a live authenticated cPanel capture. |
| [cPanel Jupiter generated-sprite preview](../../screenshots/previews/cpanel-jupiter-live-sprite-preview.png) | Local render of the group and launcher entries from the test server's generated Jupiter sprite after its CSS cache key was synchronized. The artwork is sourced from the live sprite; this is not a browser screenshot. |

ORM prototype captures are original implementations in [`/screenshots`](../../screenshots/README.md). The connection-details capture demonstrates the private Unix-socket path and PhpRedis example with synthetic data; it does not connect to a live cPanel account or cache service. Other prototype screens also use demonstration data.
