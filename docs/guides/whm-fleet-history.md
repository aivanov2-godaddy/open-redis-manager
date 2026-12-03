# WHM fleet usage history

Root WHM can request 24 hours or 7 days of hourly memory and connected-client history for ORM-managed direct Redis and Valkey instances. The charts use stored per-account samples. They do not connect to a live cache, inspect Redis keys or values, or include cPanel EA Podman containers and unmanaged services.

## Use the view

Open **Open Redis Manager → Managed ORM instances → Fleet usage history**, choose a range, and select **Load history**. The two charts show observed memory in MiB and connected clients. Open **View hourly values and coverage** for the exact UTC bucket values, sample time, measured count, missing count, and coverage. The chart leaves a gap when an hour has no verified measurements. Older or unavailable brokers show an error instead of invented values.

The view is separate from **Load fleet summary**. That summary uses the latest root-owned scheduled snapshots no older than 15 minutes; historical buckets use retained hourly history. Neither response is a capacity reservation or a guarantee of application performance.

## Interpret coverage

- **Complete** means every scanned, verified ORM-managed direct instance contributed a valid stored sample to that hour and the bounded scan did not omit candidates.
- **Partial** means the charted value is only an observed subtotal. Some verified accounts lack a sample, some entries could not be verified, or the work cap left candidates unscanned. It must not be read as a full-fleet total.
- **Unavailable** means no verified measurement supports the hour. Memory and clients are `null`, shown as **Unknown**, rather than zero.

Each response reports how many verified histories were checked, how many entries failed identity verification, and how many candidates were beyond the work cap. The broker reads at most 64 verified account histories after checking at most 256 identities in one request. It also bounds candidate enumeration, stored file size, samples per file, response size, and elapsed work. Large fleets therefore show partial coverage instead of triggering an unbounded synchronous scan. The response has fixed 24 or 168 hourly UTC buckets and contains no account names, paths, credentials, command output, or raw histories.

## Access and validation

Only authenticated WHM root may request the aggregate. The route is read-only and rate-limited; the page requires its normal session request guard and marks the result private and non-cacheable. Per-account history stays in protected root-owned storage. The UI displays only broker-validated, bounded values.

Repository fixtures cover authorization, malformed and unsafe history files, time bounds, missing samples, response caps, and older broker behavior. Installed-package browser validation on a verified disposable cPanel host remains required before this feature is claimed as broadly host-supported.
