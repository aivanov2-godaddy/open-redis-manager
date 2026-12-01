# Live EA Podman Redis metrics probe

## Source identity

- Repository base revision: `92ea8d0213f303353b6d46816645eb9e8645e622`.
- `src/Orm/Broker/PodmanMetricsCollector.pm` SHA-256: `ab216eee3525117bdcdc347a879c411b99f097aa4f8f065c2f67144813f5fdb1b`.
- `tests/podman-metrics-live.t` SHA-256: `bb8ae24f5af8a49d2bbc95ae383cc22ba953f2fafe8d3c70316b715071c83581`.

## Result

The production collector's default Unix-socket probe passed all 10 assertions against one owner-authorized cPanel test account running EA Podman Redis 6.2.24. It discovered the configured test instance, verified socket ownership and peer identity, parsed the bounded `INFO ALL` reply, attributed the service to Redis, and left the first counter window unknown as expected.

The check queried no keys, values, credentials, or account-identifying data. It made no service or account configuration changes. The test harness used temporary files for its isolated account metadata and counter baseline; the staged source and temporary test directory were removed after the run.

## Limits

This verifies one live Redis 6.2.24 Unix-socket path only. It does not validate Valkey, native-service metrics, another cPanel/WHM build, another operating system, or production support. The new GitHub Actions matrix separately adds digest-pinned Redis 6.2.24 and Valkey 7.2.16 image probes; those workflow results remain the CI gate for this change.

No hostname, IP address, domain, account name, socket path, credential, raw `INFO` reply, metric value, Redis key, or value is recorded here.
