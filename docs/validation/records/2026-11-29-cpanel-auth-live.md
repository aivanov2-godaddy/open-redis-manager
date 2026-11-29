# cPanel AUTH lifecycle smoke

## Result

PASS for the current ORM AUTH behavior on one disposable AlmaLinux 10.3 / cPanel & WHM 138.0 build 29 host. This is one-host evidence, not a supported-host declaration.

The run used a newly created, empty cPanel account and a native Valkey instance. It verified:

- The instance began with AUTH disabled and an empty keyspace.
- cPanel rotated AUTH and returned one generated password in the no-store response.
- The password authenticated a Unix-socket PING and was absent from a subsequent page response.
- After the broker's shared 60-second AUTH change limit elapsed, cPanel disabled AUTH successfully.
- A passwordless PING worked, the configuration returned to its original hash, and the keyspace remained empty.
- cPanel stopped the service; both the final page state and systemd reported it stopped.

The test used current cPanel page, broker client, and session-guard files. The broker manager was temporarily updated to the source under test, then restored to its pre-test installed file and the broker service was restarted. The test selected Valkey through authenticated WHM only for the smoke; the host's previously unset default backend policy was restored to absent. Test services were left stopped with AUTH disabled. Existing EA Podman state and other accounts were not changed.

## Fixes found during validation

The first live attempt showed that systemd can report `active` before the Redis-compatible Unix socket exists. AUTH restart verification now retries its credential-safe PING probe for a bounded period, including rollback verification. A transient socket readiness failure no longer triggers an unnecessary restart and start-limit exhaustion.

The broker intentionally shares a 60-second rate-limit bucket between AUTH rotation and disable. The live harness waits for that window before testing the paired disable. It also polls the asynchronous stop request until both the cPanel page and systemd report the stopped state.

The first attempts used only empty test instances. Their generated AUTH password was never printed or written to the repository. One instance required recovery after the pre-fix restart race; its AUTH configuration was verified and disabled, its empty keyspace was preserved, and its service was stopped before cleanup.

## Automated checks

- `tests/broker.t`: 574 assertions passed on the cPanel host using the updated manager source.
- `pre-commit run --all-files`: passed.
- The live AUTH smoke itself passed from preflight through AUTH disable, config restoration, and service stop.

The source change and harness do not establish behavior on other cPanel builds, operating systems, Redis versions, or Valkey versions.
