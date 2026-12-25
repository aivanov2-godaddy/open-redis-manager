# WHM fleet maintenance scan

![Synthetic WHM fleet maintenance scan preview](../../screenshots/whm-fleet-maintenance.png)

Root WHM administrators can start a read-only maintenance scan of ORM-managed direct Redis and Valkey instances. The scan does not include cPanel EA Podman containers or unmanaged services. It never opens a Redis socket, reads keys or values, opens `redis.conf` or AUTH material, or runs a repair. It checks the current cPanel account identity and ORM manifest for each candidate, then uses one bounded `systemctl is-active` batch and protected scheduled metrics snapshots.

## Use the scan

1. In **Managed ORM instances**, select **Start or resume maintenance scan**.
2. Read the coverage label and cumulative fixed finding counts. Each request handles at most 16 candidates. Select **Scan next page** until none remain; **Cancel scan** discards the in-memory job.
3. Use **Download counts-only JSON** for a portable aggregate. It contains coverage, progress, and fixed counts. It excludes account names, job IDs, paths, credentials, and raw service output.
4. For a displayed account finding, select **Scan this account**. That opens the existing one-account recovery scan, which independently reads fresh evidence. An applicable repair requires a separate explicit administrator confirmation and repeats its own safety checks. A fleet finding does not authorize or trigger repair.

The WHM page requires a root session, a valid session token, and a POST request. The broker independently requires a kernel-verified UID 0 peer and throttles requests. Scan responses use private no-store headers. The broker records only fixed `maintenance.scan` outcomes with a global account marker; it does not log the account rows or exported data.

## Findings and coverage

| Finding | Meaning |
| --- | --- |
| `identity_unavailable` | Candidate name, local identity, or cPanel record could not be verified. No account name is returned for this finding. |
| `manifest_unavailable` | cPanel identity was verified, but the protected ORM manifest could not be validated. |
| `service_unavailable` | A verified manifest had no validated service state. |
| `service_failed` / `service_stopped` / `service_transitioning` | The batched service-state query reported the normalized state. |
| `metrics_stale` | Service reported running, but the stored sample was older than 15 minutes. |
| `metrics_unavailable` | Service reported running, but its stored sample was absent, invalid, future-dated, or beyond the retained age. |
| `service_running` | Service reported running and the stored sample was fresh. This does **not** prove Redis or Valkey health. |
| `scan_unavailable` | A bounded page could not produce a verified row. |

**Complete** means every candidate in the captured inventory was processed and no identity, manifest, state, or metrics evidence was unavailable or stale. It is metadata coverage, not a live health certification. **Partial** means more candidates remain or some evidence is unknown or stale; zero remaining can still be partial. **Unavailable** means the inventory, job, audit, broker, or response could not be verified. Do not treat unknown or stale evidence as zero or healthy.

The broker caps the inventory at 10,000 directory entries and processes at most 16 candidates per request. It uses a ten-second soft selection budget and a five-second limit on the one service-state query. The read-only scan runs in a separate worker process with a 12-second monotonic deadline for each dispatched page. If the worker hangs, exceeds the deadline, or returns an invalid response, the broker terminates it, reports the page unavailable, and discards the in-memory job. This deadline covers the scan worker after dispatch; it does not bound earlier broker admission or the WHM HTTP request itself. There is one active in-memory job per broker process. Its ID expires one hour after start; a broker restart loses it. A changed protected inventory directory invalidates the job, and an account is rechecked when its page is processed. Start a new scan after an expiry or inventory change.

This feature has deterministic fixture and protocol tests. Linux process isolation, timeout, and installed-package behavior require validation on an isolated disposable host; do not treat it as a completed release gate.
