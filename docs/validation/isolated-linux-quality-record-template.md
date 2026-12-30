# Isolated Linux quality result template

**Status:** not run. Copy this template only after an exact-source disposable
guest run; do not treat the template itself as validation evidence.

| Field | Redacted value |
|---|---|
| Source mode | `exact main` / `PR integration` |
| Exact tested commit (`HEAD`) | `TBD` |
| Exact tested tree (`HEAD^{tree}`) | `TBD` |
| Reviewed main SHA | `TBD` |
| PR-head SHA (`HEAD^2` for a PR integration) | `N/A for exact main` / `TBD` |
| Main parent SHA (`HEAD^1` for a PR integration) | `N/A for exact main` / `TBD` |
| Guest class | `disposable WSL2 rootfs` / `disposable VM` |
| Guest disposal and empty-inventory review | `TBD` |
| Host-sharing mount and Docker-socket guard | `TBD` |
| Linux distribution and kernel version | `TBD` |
| Python / pre-commit versions | `TBD` |
| PHP 8.1 / 8.4 / 8.5 versions | `TBD` |
| Perl / systemd-analyze / local Docker versions | `TBD` |
| Redis image digest | `TBD` |
| Valkey image digest | `TBD` |

Copy the `QA_RESULT` lines into this table after review. Passed and failed
counts are command-step results; the Perl/live skip field counts detected TAP
skips. These counters do not enumerate internal assertions in shell/PHP
fixtures. The two uninstall fault suites run every named group separately;
this record does not claim their no-argument aggregate invocations passed.
Explain every failure or skip without including raw output.

| Group | Passed | Failed | Skipped | Reviewed result |
|---|---:|---:|---:|---|
| Preflight | TBD | TBD | TBD | Not run |
| Local source suite | TBD | TBD | TBD | Not run |
| PHP 8.1/8.4/8.5 compatibility | TBD | TBD | TBD | Not run |
| Perl broker and permission fixtures | TBD | TBD | TBD | Not run |
| Packaging and hook shell fixtures | TBD | TBD | TBD | Not run |
| Supplemental PHP/Python fixtures | TBD | TBD | TBD | Not run |
| systemd unit verification, manual admission and transient timer retries | TBD | TBD | TBD | Not run |
| Pinned Redis and Valkey live probes including plaintext and TLS port reply format | TBD | TBD | TBD | Not run |

**Remaining unverified scope:** authenticated installed cPanel and WHM flows,
host/OS compatibility matrix, and any source changes after the recorded tree.
Link exact follow-up issues and records here. Never paste account names,
domains, IP addresses, socket paths, credentials, private host identifiers,
or raw logs into the repository.
