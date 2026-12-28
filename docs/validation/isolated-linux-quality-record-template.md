# Isolated Linux quality result template

**Status:** not run. Copy this template only after an exact-source disposable
guest run; do not treat the template itself as validation evidence.

| Field | Redacted value |
|---|---|
| Current-main parent SHA (`HEAD^1`) | `TBD` |
| PR-head parent SHA (`HEAD^2`) | `TBD` |
| Reviewed integration commit (`HEAD`) | `TBD` |
| Reviewed integration tree (`HEAD^{tree}`) | `TBD` |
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
fixtures. Explain every failure or skip without including raw output.

| Group | Passed | Failed | Skipped | Reviewed result |
|---|---:|---:|---:|---|
| Preflight | TBD | TBD | TBD | Not run |
| Local source suite | TBD | TBD | TBD | Not run |
| PHP 8.1/8.4/8.5 compatibility | TBD | TBD | TBD | Not run |
| Perl broker and permission fixtures | TBD | TBD | TBD | Not run |
| Packaging and hook shell fixtures | TBD | TBD | TBD | Not run |
| Supplemental PHP/Python fixtures | TBD | TBD | TBD | Not run |
| systemd unit verification | TBD | TBD | TBD | Not run |
| Pinned Redis and Valkey live probes | TBD | TBD | TBD | Not run |

**Remaining unverified scope:** authenticated installed cPanel and WHM flows,
host/OS compatibility matrix, and any source changes after the recorded tree.
Link exact follow-up issues and records here. Never paste account names,
domains, IP addresses, socket paths, credentials, private host identifiers,
or raw logs into the repository.
