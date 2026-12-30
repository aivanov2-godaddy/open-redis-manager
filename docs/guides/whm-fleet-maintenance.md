# WHM fleet maintenance scan

![Synthetic WHM fleet maintenance scan preview](../../screenshots/whm-fleet-maintenance.png)

Root WHM administrators can start a read-only maintenance scan of ORM-managed direct Redis and Valkey instances. The scan does not include cPanel EA Podman containers or unmanaged services. It never opens a Redis socket, reads keys or values, opens `redis.conf` or AUTH material, or runs a repair. It checks the current cPanel account identity and ORM manifest for each candidate, then uses one bounded `systemctl is-active` batch and protected scheduled metrics snapshots.

## Use the scan

1. In **Managed ORM instances**, select **Start maintenance scan**.
2. Read the coverage label and cumulative fixed finding counts. Start enumerates at most 10,000 protected inventory entries; each page checks at most 16 valid candidate names. Malformed names count toward coverage without being disclosed. Select **Scan next page** until none remain; **Cancel scan** discards the in-memory job.
3. Use **Download counts-only JSON** for a portable aggregate. It contains coverage, progress, and fixed counts. It excludes account names, job IDs, paths, credentials, and raw service output.
4. For a displayed account finding, select **Scan this account**. That opens the existing one-account recovery scan, which independently reads fresh evidence. An applicable repair requires a separate explicit administrator confirmation and repeats its own safety checks. A fleet finding does not authorize or trigger repair.

The WHM page requires a root session, a valid session token, and a POST request. The broker independently requires a kernel-verified UID 0 peer and throttles requests. Scan responses use private no-store headers. The broker records only fixed `maintenance.scan` outcomes with a global account marker; it does not log the account rows or exported data.

### Resume an interrupted page

If the broker is busy, throttles **Scan next page**, or WHM cannot verify the reply, wait and select **Retry next page**. WHM resubmits the same scan ID and cursor only when you click. If the broker already processed that page and still holds it, it returns the same findings and counts. Until WHM verifies a reply, the page offers no findings or download for that request.

Starting a new scan can replace the active job. Using **Scan next page** or **Cancel scan** in an older tab with a replaced job ID leaves the current scan intact. If a tab falls more than one page behind, continue from the latest verified page. Start again if the job expired or the inventory changed.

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

The broker caps the inventory at 10,000 directory entries and processes at most 16 candidates per request. It uses a ten-second soft selection budget and a five-second limit on the one service-state query. An accepted root scan page runs in a separate worker process. The parent starts its 12-second monotonic budget before spawning or dispatching that worker; the worker acquires shared update admission before reading inventory, retains it while scanning, and releases it only after the parent handles and acknowledges the validated reply. If admission, scanning, or response validation hangs or fails, the broker terminates the worker group, reports the page unavailable, and discards the in-memory job.

While a page is pending, the broker returns a fixed `operation_in_progress` reply to other parsed requests, including unrelated cPanel requests, so their handlers cannot stall the page deadline. Outside that busy state, non-root maintenance requests receive `not_authorized` when admitted by the rate bucket, and exhausted root or non-root maintenance requests receive `rate_limited`. The parent answers those rejections without taking update admission or calling syslog or inventory. A pre-spawned private audit worker accepts only a fixed denial kind and kernel-verified UID; it takes admission and writes fixed `global` / `maintenance.scan` metadata. The parent allows one audit at a time, at most one attempt per UID per 60 seconds and one globally per five seconds, and terminates the confirmed worker group after 12 seconds. A single expiring root rate-limit audit takes priority at the next free slot so a non-root flood cannot continuously consume it. Failed startup, a dead worker, an unavailable admission lock, syslog failure, or a flood can leave individual rejections without a log entry; rejected-request auditing is best effort. A worker restart is attempted only on an event-loop timer after a 60-second cooldown, and its inherited listener and client descriptors are closed before the child is released to process an audit. The restart's descriptor-closure readiness wait can pause the parent event loop for up to 0.5 seconds; the `fork` kernel call itself is not timer-preempted. Accepted scan-page audits remain fail closed. The WHM HTTP request and other broker operations are outside this worker deadline. There is one active in-memory job per broker process. Its ID expires one hour after start; a broker restart loses it. A changed protected inventory directory invalidates the job, including on a replay, and an account is rechecked when its page is processed. Start a new scan after an expiry or inventory change.

A broker ACK means only that it handled the socket reply; it does not prove the WHM page received it. Each **Next** request now includes the `after_scanned` count shown by its preceding page. Retrying the same request replays the last validated page without advancing or repeating its audit. A repeated **Start** replays the first page only while an unfinished scan still has that page current. Once the scan has completed or another page has advanced, **Start** begins a fresh job at the beginning instead of omitting earlier rows; a lost completed single-page Start response therefore causes a fresh scan and audit, not an exact replay. This replaces the one global in-memory job, so another administrator holding the prior job ID receives `job_unavailable` and must restart their scan. Old cursorless **Next** requests fail closed. A stale cursor, expired job, changed protected inventory, or worker restart makes the page unavailable and requires a fresh scan. This replay contract does not establish that the administrator rendered every page.

This feature has deterministic fixture and protocol tests. Linux process isolation, timeout, and installed-package behavior require validation on an isolated disposable host; do not treat it as a completed release gate.
