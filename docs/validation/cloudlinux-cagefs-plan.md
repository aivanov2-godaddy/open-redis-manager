# CloudLinux and CageFS disposable validation plan

## Local PHP CLI probe

`scripts/probe-php-socket.php` provides a CLI-only probe for an isolated fixture account. Keep its adjacent `scripts/lib/php-socket-probe.php` dependency with it. Run it as that non-root account using the selected PHP binary and, where applicable, the account's CageFS context. Supply a JSON object on standard input with `socket` and optionally `password`. Use a protected input stream and remove any temporary secret file after use. Do not put credentials in command arguments or shell history.

The probe reports the PHP version, Redis extension availability and a fixed connection outcome. Exit 0 means PING succeeded, 1 means the probe failed, and 2 means invalid input or execution context. It performs no key operations. Run the same probe from a second disposable account with the first account's socket to verify denial where the matrix requires isolation. A CLI result does not establish website handler compatibility. Keep the probe outside document roots and do not deploy it as a web endpoint.

**Status:** planning only. No CloudLinux, CageFS, Alt-PHP, PHP Selector, or CloudLinux EA Podman combination is supported by ORM yet. This plan tracks [issue #450](https://github.com/aivanov2-godaddy/open-redis-manager/issues/450); it is not an installed test record.

Run the normal rows only on a snapshotted, dedicated CloudLinux/cPanel clone with two newly created disposable accounts. The special single-user PHP Selector row requires a separate clone with exactly one newly created disposable account. Verify exact identity and paths before every test and cleanup. The shared cPanel host and all existing accounts are outside this plan. Keep account names, domains, socket paths, credentials, and raw logs in a private test record; publish only sanitized versions and outcomes.

## Separate runtimes and transport

The ORM cPanel page runs under cPanel's internal PHP. A website runs under its **domain-selected** EasyApache PHP or CloudLinux Alt-PHP and handler. A successful ORM page or account-shell PHP CLI check does not prove that the website handler can load `redis` or see the account-private Unix socket. Check all three contexts separately. [cPanel's MultiPHP Manager](https://docs.cpanel.net/whm/software/multiphp-manager-for-whm/) identifies domain PHP and PHP-FPM settings; [CloudLinux's PHP Selector requirements](https://docs.cloudlinux.com/cloudlinuxos/cloudlinux_os_components/) identify Alt-PHP, CageFS, and compatible-handler prerequisites.

Use only ORM-managed **direct** Redis/Valkey instances for the CloudLinux socket matrix. [cPanel's EA4 container documentation](https://docs.cpanel.net/ea4/containers/easyapache-4-containers/) currently excludes CloudLinux from its supported Podman host set. A CageFS/direct-instance result cannot be reused as EA Podman evidence.

## Candidate rows

Every row is **not run**. Pin the exact CloudLinux, cPanel, CageFS, Alt-PHP, PHP extension, handler, Redis/Valkey, and ORM commit/package versions in the eventual record.

| Fixture and runtime state | Expected evidence before a support claim |
|---|---|
| CageFS enabled for both disposable accounts; compatible handler; selected Alt-PHP with Redis extension enabled; direct Redis | Exact account and domain runtime identity, extension loaded under both CageFS CLI and actual website handler, account A socket visible and PING succeeds, account B socket inaccessible from A, ORM service lifecycle unchanged by probes. |
| Same layout with direct Valkey | Same observations; independently verify the Redis-compatible PHP client can PING that Valkey instance. Do not infer this from the Redis row. |
| Extension absent or disabled for the selected Alt-PHP version | Website handler reports extension unavailable and no successful application connection; ORM service remains available to its owner. |
| Extension enabled but CageFS view stale | On the disposable clone only, capture the failed pre-refresh probe, perform a separately approved and reviewed CageFS refresh, then capture the post-refresh probe and service impact. No refresh is part of ORM's current installer. |
| CageFS disabled for the disposable account; domain uses a selected EasyApache PHP version | Test that specific PHP package/handler and direct socket independently. This is not a PHP Selector/CageFS result. |
| CloudLinux's special single-user PHP Selector mode without CageFS | Separate clone with exactly one disposable account only. Cross-account isolation testing is inapplicable in this row. CloudLinux documents changes to link traversal protection and CageFS service state for this mode; do not activate it on a shared host or treat it as normal Selector support. |
| EA Podman Redis/Valkey on CloudLinux | No ORM support row while cPanel's EA4 container support page excludes CloudLinux. Record vendor status separately from direct-instance tests. |

## Read-only inventory and probes

Replace `FIXTURE` only after confirming it names the newly created disposable account. These commands read platform state; an unavailable command or package is an explicit result, not a reason to run an installer. CloudLinux documents the `cagefsctl` and `selectorctl` query forms in its [CLI reference](https://docs.cloudlinux.com/cloudlinuxos/command-line_tools/).

```sh
cat /etc/os-release
/usr/local/cpanel/cpanel -V
rpm -q cagefs lvemanager
/usr/sbin/cagefsctl --cagefs-status
/usr/sbin/cagefsctl --user-status FIXTURE
/usr/bin/selectorctl --user-current --user=FIXTURE
/usr/bin/selectorctl --list-user-extensions --user=FIXTURE --version=8.3
```

Also record the fixture domain's selected PHP version and handler in WHM MultiPHP Manager. Confirm the extension package for **that** PHP runtime from the vendor package inventory, then test `extension_loaded('redis')` in the fixture user's selected CLI runtime **and** a private fixture-only website request. For a direct-instance socket probe, supply only that fixture's ORM-displayed socket path to `Redis::connect(socket, 0, 1.0)` and call `PING` from the selected PHP binary as the fixture user. On CageFS-enabled rows, use the CageFS account context; CloudLinux documents `/sbin/cagefs_enter_user FIXTURE command` for that context, and its `--root` option is excluded. On CageFS-disabled and special single-user rows, probe the actual selected runtime without claiming CageFS. Repeat from the actual domain handler. Return only fixed booleans/status codes, not the socket path, configuration, or credentials. On the normal two-account rows, verify the cross-account socket connection fails. The special single-user mode needs its own runtime and permission checks without a cross-account claim.

The website probe must be restricted to the disposable fixture, removed afterward, and never expose its details publicly. A CLI-only result is insufficient because the domain's handler and PHP extension selection may differ. Test lifecycle separately with a fresh cPanel session and verified fixture identity; record before/after state and account-private file ownership without Redis keys or values.

## Local live socket fixture

Before testing a hosting clone, run `python3 tests/php-socket-live.py PHP REDIS_SERVER VALKEY_SERVER` as an unprivileged user in a disposable Linux guest. Supply executable names or absolute paths. PHP needs the Redis and POSIX extensions. The test starts its own temporary, TCP-disabled, password-protected servers, checks successful authentication, incorrect credentials, missing credentials and a missing socket, then stops the processes and removes its temporary files. It accepts no existing socket or account target. Repeat for each PHP runtime. This proves CLI probe behavior for the tested versions only and cannot establish CageFS, domain-handler or cPanel support.

The local disposable Debian guest run of source commit `0078646c8d544ad5f1d4dfedd4844bda771d2edc` passed all four checks for each combination of PHP 8.1, 8.4 and 8.5 with Redis 8.0.2 and Valkey 8.1.1. This was a non-root CLI fixture run, without cPanel or CageFS. It did not test a website handler, account isolation, or the CloudLinux release rows above. Repeat against the final release package and the exact installed versions before making a hosting support claim.

## Refresh and release gate

CloudLinux says `cagefsctl --update` updates the CageFS skeleton after PHP configuration or software changes. It is a host-wide operation, so ORM must not run it automatically or present a per-account refresh as harmless. Any future administrator-controlled flow needs a clone snapshot, exact package/selector/CageFS preflight, service-impact review, bounded execution, post-refresh verification, and rollback plan before implementation. [CloudLinux's CageFS documentation](https://docs.cloudlinux.com/cloudlinuxos/cloudlinux_os_components/) and [CLI reference](https://docs.cloudlinux.com/cloudlinuxos/command-line_tools/) are the source for that operation.

For each candidate, record exact source commit and installed-file match, version tuple, read-only inventory results, CLI and HTTP handler results, socket visibility/ownership, lifecycle results, any refresh impact, and cleanup. Include the negative cross-account isolation test only for two-account rows. Use the [sanitized record template](record-template.md). Only a reviewed, source-matched record plus an explicit compatibility-matrix update can promote a row from **not run** to supported.
