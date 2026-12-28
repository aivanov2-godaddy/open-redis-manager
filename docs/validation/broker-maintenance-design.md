# Broker maintenance protocol and validation

This document describes the signed-update maintenance coordinator now implemented in the repository, its isolated fixture coverage, and the live-host validation that remains. The code is not yet validated as a production update path on a disposable cPanel host.

## Maintenance protocol

For signed plans that replace broker code or ORM service units, WHM requires the five maintenance-coordinator files and wrappers to match the installed v3 manifest before it queues the job. The accepted job binds the candidate version, artifact digest, and preview-plan digest. An older installation without the exact toolchain must use the reviewed root-only bootstrap procedure while the broker is inactive; the old worker is not retroactively protected by a new candidate.

The root-only wrapper retains the lifecycle lock for the whole operation. The coordinator validates the queued job, signed preview, exact confirmed plan, installed manifest, systemd states, and persistent update directories before mutation. It creates a durable maintenance marker and journal while holding the exclusive admission lock. Broker requests and authorized WHM requests acquire a shared lock and reject work while the exclusive lock or marker is present.

After admissions close, the coordinator stops active ORM timers, waits for already-started one-shot services, acquires the exclusive lock after in-flight shared operations finish, and waits the full 60-second broker rate-limiter window. It stops the broker only if the broker was originally active. It then re-verifies the signed candidate and exact plan immediately before invoking the file transaction. Redis and Valkey instance services and their data are not stopped or modified by this protocol. On a verified success or ordinary verified rollback, the coordinator restores the recorded broker and timer enablement/activity. It removes the marker only after those checks succeed.

Unknown service state, lock or marker mismatch, changed signed plan, retained file transaction, incomplete rollback, or failed service restoration leaves the marker in place and the operation fails closed. A retained file transaction has a separate recovery admission: it requires the recovery-required marker and journal, exact signed preview and action list, matching release and timer identities, and exclusive lifecycle and maintenance locks before rollback. It leaves the marker and timers untouched. The separate maintenance recovery command never reapplies a release. It accepts only the recorded old or candidate installed package state, requires file-transaction recovery to be complete, restores the recorded service/timer state, and removes the marker only after verification.

Account-create and account-removal hooks are not paused or automatically replayed by maintenance. Their existing durable recovery tickets remain subject to the account-hook recovery procedure. The admission barrier covers only broker and WHM processes using the matching installed code and the same lock inode; it does not coordinate arbitrary root activity or older processes.

## Current fixture evidence

`tests/packaging-maintenance-coordinator.sh` exercises the coordinator and recovery tools in a root-owned temporary filesystem on Linux. It uses a mocked `systemctl` and fixture package paths. It covers successful signed-plan fixtures with originally inactive and active brokers, including the real `validate-apply` check through the `timeout` and shell process chain. Apply validation confirms that the live coordinator is an ancestor and still owns the exact lifecycle and admission locks; it does not depend on lock descriptors surviving the timeout wrapper. A delayed provider-events one-shot remains active across the timer stop; the fixture verifies the coordinator waits for it to drain before proceeding. A separate queued ORM systemd job blocks apply and recovery until it is cleared. The broker-start double checks the live `broker_starting` marker/journal phase and coordinator lock descriptors before it permits startup. An ambiguous active-broker update then leaves a file transaction workspace; recovery refuses while it remains and succeeds after it is cleared and the installed old package is verified, using the same startup fence. A `SIGKILL` at the durable `timers_stopped` phase leaves the marker in place; recovery restores the original broker and timer state without starting apply. The broker unit tests separately exercise the actual startup admission check.

This test does not run cPanel, real systemd units, a live broker process, actual broker PID/network-namespace checks, account hooks, or live WHM requests. Fixture-only broker identities are used to exercise the active control flow. It is not evidence that the maintenance operation has passed on a supported cPanel/OS combination.

## Validation required before production use

- Run a signed update on a disposable supported cPanel host with a real active broker, real ORM timers, and concurrent broker and WHM operations. Verify the admission locks drain correctly and all original unit states are restored.
- Exercise timer one-shots, delayed systemd jobs, broker restart failures, apply rollback, and forced termination at every journal transition. Confirm the marker remains fail-closed and recovery is repeatable after process restart.
- Validate the broker listener and process identity checks against the actual private network namespace and runtime directory behavior, including stop/start and socket cleanup.
- Verify account-hook tickets created during maintenance remain visible and can be reviewed or retried safely after admissions reopen.
- Validate the full signed release, package manifest, cPanel/WHM registration, audit outcome, and unchanged Redis/Valkey data before and after apply and recovery.
- Repeat across the declared cPanel/WHM and operating-system support matrix. No support matrix or production readiness claim follows from a single fixture.

Until these checks pass, treat the coordinator as implementation with isolated fixture coverage and keep production release use gated. See the [WHM update guide](../guides/update-preview.md), [update lifecycle](../guides/update-lifecycle.md), and [recovery guide](../guides/update-recovery.md).
