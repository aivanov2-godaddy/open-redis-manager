# WHM `INFO commandstats` live validation

**Issue:** [#256](https://github.com/aivanov2-godaddy/open-redis-manager/issues/256)
**Date:** 2026-11-29 UTC
**Platform:** cPanel & WHM 138.0 build 29 on AlmaLinux 10.3
**Installed ORM runtime:** `0.1.0-rc.14`

## Source binding

The live broker sources matched repository commit `454d0a159d09bffcd3c535709f11e9d064884f12` by SHA-256:

| File | SHA-256 |
| --- | --- |
| `src/Orm/Broker/Handler.pm` | `0b77836c83cc7af409f9be8d8393b000e9b9033bd7eb623fdef7daa36f603fbe` |
| `src/Orm/Broker/FleetInventory.pm` | `f65322c2db5c741df9b8fc82fc6bc5588ea165261ae26f034a7852afae0d2b0e` |
| `src/Orm/Broker/InstanceManager.pm` | `b69ff49f1c79ab2940db6e6b51f0d67b924c51917a4db7ed350a7889bfcd550a` |
| `src/Orm/Cpanel/BrokerClient.php` | `bd3f87216540bc362406a3d2605036ab7801eda9a41e10ebb5cd69621551ff95` |
| `src/Orm/Security/WhmAuditLog.php` | `66354b0f00d9b718fb1871826ce506c60c5b36b34b9b84718dcd87b9d8fa21f1` |

The installed WHM CGI hash was `51c0bd474c36dcfb4c93fdd2886724fa8b29518a267933bc06f7f1f0cc3c0fc9`, matching repository commit `59ab076b772078d128ad7bd3fe54c8921aeed503`. Comparing that CGI with the tested repository revision showed only the separate signed-update maintenance-preflight changes; the diagnostics form and rendering logic were unchanged.

## Procedure

The opt-in root-only harness `tests/whm-live-diagnostics-form.php` ran against one ORM-managed instance per backend. Redis 7.2.17 was built from the [upstream release tarball](https://download.redis.io/releases/redis-7.2.17.tar.gz) after verifying SHA-256 `07c679c013fd82513299733bddf91999bbbc830351ec9ea985a533b09a595d76` against the [Redis release hash list](https://github.com/redis/redis-hashes); the server and CLI were installed at the standard `/usr/local/bin` discovery paths without creating or starting a shared Redis service. Valkey used the host's installed Valkey 8.1.10 server and CLI.

For each instance, temporary canary key and value strings were written and deleted before the diagnostic window. The harness received those markers and confirmed they did not appear in the rendered commandstats response. It then exercised the eight fixed diagnostic classes, checked each success audit event, checked the rapid-repeat rate-limit audit event, and verified that the unsupported `flushall` class was rejected. The commandstats table had the `Command`, `Calls`, and cumulative CPU microseconds headings and a `PING` row with positive calls and numeric CPU time.

Read-only snapshots taken immediately before and after each harness run compared database size and `INFO keyspace`, a digest of `CONFIG GET *`, digests of the instance manifest and configuration, systemd active state, and service main PID. Raw Redis/Valkey output and canary contents were not recorded.

## Results

| Check | Redis | Valkey |
| --- | --- | --- |
| Eight fixed diagnostic probes and root WHM form | PASS | PASS |
| Command name, positive call count, numeric CPU microseconds | PASS | PASS |
| Temporary key/value markers absent from response | PASS | PASS |
| Per-class success audits and rate-limit audit | PASS | PASS |
| Unsupported class rejected | PASS | PASS |
| Database/keyspace unchanged during probes | PASS | PASS |
| Configuration and instance files unchanged | PASS | PASS |
| Service state and main PID unchanged | PASS | PASS |

The run recorded only platform, version, source-hash, and pass/fail evidence. Hostnames, IP addresses, cPanel account names, domains, credentials, session data, raw command output, and canary contents are intentionally omitted.
