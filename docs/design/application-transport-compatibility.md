# Application transport compatibility

ORM supplies Unix socket connection templates for direct Redis and Valkey instances and discovered EA Podman instances. The direct service disables TCP. For Podman, ORM does not establish the container's listener or AUTH policy. A socket template does not prove that the application can connect.

## Integration inventory

The table describes the templates in `ConnectionDetails.php`. The [evidence matrix](../validation/application-transport-evidence.json) maps every application helper to its guide and lists the limited recorded fixtures. Installed application and client versions must be checked on the target system. A template alone carries no version-specific compatibility claim.

| Integration | Template transport | Verification needed |
| --- | --- | --- |
| PHP, Symfony, Drupal | PhpRedis socket path | Confirm extension and framework adapter support in the site's PHP runtime. |
| Laravel | PhpRedis host path, port 0 | Confirm installed connector interprets the path as a socket. |
| WordPress | Redis object cache Unix scheme and path | Confirm the installed object cache drop-in supports these settings. |
| LiteSpeed Cache | Redis host path, port 0 | Confirm plugin version and PHP socket access. Plugin detection alone cannot verify connectivity. |
| Joomla | Redis host path, form port 6379 | Confirm the installed handler treats the path as a socket. |
| Magento | Socket path, port 0 | Confirm the installed cache backend accepts the socket for each configured cache. |
| Node.js | redis client socket path | Confirm installed client API and account permissions. |
| Python | redis-py unix_socket_path | Check the installed runtime, request deadline and socket permissions. |
| Other applications | No universal template | Check the client's documented transport before configuring it. |

## Recorded evidence

| Integration | Backend and scope | Limits |
| --- | --- | --- |
| PHP / PhpRedis | Redis in EA Podman, EasyApache PHP 8.5 CLI PING | Owner-supplied result only. [Record](../validation/records/2026-11-17-ea-podman-phpredis-smoke.md). |
| Joomla | Redis and Valkey, temporary Unix sockets, Joomla 5.4 development handler and PHP 8.5 CLI | Synthetic application stubs, exact commit and hashes in the [record](../validation/records/2026-12-01-joomla-cache-fixture.md). |
| Symfony | Redis, temporary Unix socket, FrameworkBundle 6.4.51 and Cache 6.4.52 with PHP 8.5 | Isolated named-pool fixture, including wrong-password and timeout cases. [Record](../validation/records/2026-12-01-symfony-cache-socket.md). |
| Python CLI | Redis and Valkey, temporary Unix sockets, CPython 3.12.16 and redis-py 6.4.0 | [30 client checks](../validation/records/2026-12-30-python-cache-socket.md) including incorrect and missing AUTH, a denied UID and a silent peer. Installed application runtime validation remains open. |
| Node.js CLI | Redis and Valkey, temporary Unix sockets with Node.js 22.24.0 and redis 5.10.0 | [45 client checks](../validation/records/2026-12-30-node-cache-socket.md) including both AUTH modes, a different Unix user and a silent socket. Installed cPanel application tests are pending. |

All other integration, backend and execution-mode combinations remain unverified by this matrix. Temporary sockets do not establish the behavior of an installed direct service or EA Podman container. Historical records apply only to their stated source and runtime. Revalidate changed helpers and the installed application, client, backend, handler and account identity before claiming support.

The local `php tests/application-transport-evidence.php` check verifies helper and guide coverage, socket rendering for both endpoint types and all AUTH states, and evidence references. It makes no connections and does not prove application compatibility.

These templates apply to Redis and Valkey where the client supports the backend's commands. Direct instances use account-private sockets with optional ORM-generated AUTH. For EA Podman, confirm the container's credentials with its owner. ORM does not assess them. A successful broker probe cannot establish application connectivity. Record the exact application, client, PHP runtime if applicable, backend version, and execution identity when validating a deployment. Test both a permitted connection and a denied connection from another disposable account.

## TCP decision

Keep direct TCP disabled. Loopback alone does not isolate hosting accounts. An optional TCP design would need authenticated per-account access, collision-safe port allocation, visibility into listeners and firewall rules, credential rotation and recovery, and lifecycle and backup tests. Remote exposure requires a separate design. ORM does not advertise a TCP endpoint or change listeners or firewall rules through these guides.

See the [application guides](../guides/applications/README.md) and [WHM transport status](../guides/whm-transport-status.md) for the limits of current observations. Installed client and backend version combinations remain to be validated under issue #475.
