# Current-source cPanel EA Podman live report integration

**Observed:** 2026-12-01
**Source revision:** `6da396443688ada258c3edf34f84202ebc1e3f26` (`main`)
**Staged source archive SHA-256:** `13439eeba31c5f8dc9f2a8cb0c720fa37e07ed115c90d01a65df40bcb673bd03`
**Environment:** Owner-designated cPanel test host; cPanel & WHM 138.0 build 29; EA PHP 8.5.13; existing EA Podman Redis 6.2.24. Host, account, container, and socket identifiers omitted.

## Result

The production collector integration test passed all 17 TAP assertions against the existing account-owned Redis Unix socket. The first complete snapshot correctly left its counter window unknown. The second complete snapshot matched the same service process, measured a bounded nonzero operation rate, and was passed to the actual `WhmSecurityReport::build` implementation.

Between samples, the harness issued 20 fixed PING requests. It did not issue key-read or key-write commands. The report builder produced complete, report-only coverage with the expected backend attribution, advisory operation-rate finding, and optional authentication-counter state. The test confirmed the serialized snapshot passed to the report builder had no account, container, home-directory, or socket identifiers; the PHP helper also checked that the final report exposed no account/container instance identifiers. Raw metric values were not retained.

The exact harness is [`tests/podman-metrics-live.t`](../../../tests/podman-metrics-live.t), with the production report-builder assertion in [`tests/whm-security-report-podman-live.php`](../../../tests/whm-security-report-podman-live.php). The staged archive contained only those tests and their three production source files; its digest is recorded above.

## State and limits

No Redis keys or values were read or changed. PING and INFO requests advanced service command counters as expected. No account, Redis service, or configuration setting was changed. Temporary source staging and test fixtures were removed, and the service socket remained available afterward.

This is one-host live Redis collector/report-engine evidence. It does not exercise the authenticated WHM HTTP form or render its UI. It does not establish cPanel EA Podman Valkey behavior, host-wide account coverage, load performance, a broader cPanel/OS matrix, or production support.

## Sanitization

This record contains no hostname, address, domain, account name, container name, filesystem path, socket path, credential, session URL, Redis key/value, INFO payload, or metric value.
