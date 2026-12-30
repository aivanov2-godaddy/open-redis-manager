# Python Unix socket checks with Redis and Valkey

The source from commit `f190773a2f8cb9cb8c20d03c872c577cf8900e43` (tree `f290dd11f58c9d7ee98084a886968f571a584577`) passed 30 application client checks
in a disposable Debian 12 QEMU guest. The rendered cPanel helper used PHP 8.1
CLI. The consumer was CPython 3.12.16 with redis-py 6.4.0 running without
privileges. PHP 8.1, 8.4 and 8.5 each passed the 159 connection-details checks
and the application transport inventory contract.

## Reproduction scope

Use the [empty disposable guest prerequisites](../isolated-linux-quality.md#required-disposable-guest).
The test ran separately from the release gate, with an empty Docker inventory,
a VM-local daemon and the Redis and Valkey digests in the tested revision of
`scripts/check-isolated-linux.py`. Four fresh containers ran sequentially
under the unprivileged fixture identity with networking disabled, port zero,
a read-only root filesystem and a private writable socket directory. Two used
a temporary per-run password. All used private mode 0700 socket directories
and socket entries. Fixtures supplied only synthetic settings to the clients.

To repeat the client checks, render `ConnectionDetails::forSocket` with
`authConfigured` set to false, true and null. Substitute only the temporary
socket path for the managed path in the first two outputs. Use the actual
temporary path under the synthetic container directory for the unknown
mode. Run each generated snippet and the guide's Python block in a clean
client process. Supply only the matching socket and synthetic AUTH setting.
Bound each process separately. Confirm `PING` success and the client pool's
Unix connection type and exact socket. Keep exception text private.

| Per engine | Succeeded | Expected refusals |
| --- | ---: | ---: |
| AUTH disabled, managed example, unknown AUTH template and guide | 3 | 0 |
| AUTH enabled, same clients with the correct credential | 3 | 0 |
| AUTH enabled, wrong and absent credential for each client | 0 | 6 |
| Missing socket and second unprivileged identity denied access | 0 | 2 |

Both Redis and Valkey produced those 14 outcomes. Each failure surfaced a
fixed application exception without the fixture path or supplied secret.
A separate synthetic socket accepted a connection and withheld the reply.
Both the generated managed example and the guide raised the same redacted
error, each with a single accepted connection. The test process also had a
60-second outer deadline. Inspecting the client connection showed a 1.5-second
reply timeout and no initial connect timeout.

The request used only disposable Unix sockets. No installed ORM data,
application keyspace, web handler, cPanel login or EA Podman service was
involved. The second UID rejection verifies ordinary Linux permissions in
this fixture. Installed ACL, CageFS, cPanel application manager, framework
behavior and other client versions still require their own checks.
