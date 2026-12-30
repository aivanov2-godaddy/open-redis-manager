# Isolated Linux quality gate without GitHub Actions

**Status:** runner source only; this gate has not yet passed on Linux. Issue
[#471](https://github.com/aivanov2-godaddy/open-redis-manager/issues/471)
tracks the first exact-source execution and its review. A passing local Windows
source suite is not Linux evidence.

`scripts/check-isolated-linux.py` restores the former Quality workflow's
source, PHP compatibility, Perl broker, packaging rollback, systemd, and
digest-pinned Redis/Valkey socket probes as explicit commands. Current-feature
fleet, persistence, identity, and uninstall fixtures are also listed explicitly
after reviewing their synthetic or private-root scope. Three real broker-loop
fixtures receive their own isolated-guest opt-in environment only after the
runner's guest preflight. The two expensive uninstall fault suites run every
named case group in separate bounded invocations; this does not claim their
no-argument aggregate paths ran. The former live-smoke CLI help and non-live
assertion steps remain an audited supplemental allowlist. Two broker fixtures
that require an installed cPanel tree are excluded from this empty-guest gate.
New privileged tests require separate review and explicit addition to the
runner. It does **not**
install ORM on cPanel or prove an authenticated cPanel/WHM workflow. Those
installed gates remain separate.

## Required disposable guest

Use a newly imported, disposable WSL2 root filesystem on a development
workstation, or a dedicated disposable Linux VM. It must have no cPanel/WHM
installation, ORM state, cPanel account inventory, customer home directories,
non-system accounts, data directories, or existing Docker containers. Clone
the exact source inside the guest's Linux
filesystem, not under `/mnt/c` or another host mount. Do not run this command
on the shared cPanel host, even if that host contains disposable test accounts.

For WSL2, configure the new distro before testing:

```ini
# /etc/wsl.conf in the disposable distro
[automount]
enabled=false
mountFsTab=false

[interop]
enabled=false
appendWindowsPath=false

[boot]
systemd=true
```

Restart the disposable distro after changing its configuration. See
[Microsoft's WSL import commands](https://learn.microsoft.com/windows/wsl/basic-commands)
and [per-distro configuration](https://learn.microsoft.com/windows/wsl/wsl-config/).
WSLg may still add 9p mounts. If it does, use a separate VM or deliberately
disable WSL GUI applications in the user-level `.wslconfig` with
`[wsl2] guiApplications=false`, then restart WSL; that setting affects other
WSL2 distros for the user. If WSL still exposes a host mount or Windows
interop, use a separate VM. Do not weaken the guard to obtain a pass. WSL
features that require a Windows restart are not evidence of a working Linux
runner until the guest boots and the exact test suite completes.

The operator must independently verify that the guest is disposable. The
runner adds defense in depth: it requires Linux root, a recognizable separate
VM or clean WSL2 guest, a root-owned boot- and source-bound attestation in
`/run`, no known cPanel/ORM files, services or account inventory, an empty
`/home` and common customer-data roots, no non-system account, no known
host-sharing mounts such as DrvFs/9p, and no WSL Windows
executable interop. Mount-table checks recognize known sharing patterns; they
cannot prove the absence of every possible bind mount. The operator's VM
inventory and disposal plan are still required.

## Provision before attestation

Clone as root into a Linux-native path such as `/opt/orm-qa` with normal
root-owned, world-readable source modes. Use a full clone rather than a linked
Git worktree. The runner verifies that its directory chain and tracked files
cannot be written by the guest's unprivileged `nobody` account. The source
suite and PHP compatibility checks run as that account with private homes in
`/run`. The source suite uses a guest-local Git config that trusts only the
exact root-owned checkout and its verified in-tree `.git` directory. It runs
from a separate writable, no-hardlink clone
of the attested commit inside a checked, executable `/tmp` guest fixture. The
runner verifies the clone's exact HEAD and tree, cleanliness, ownership, Git
object directory confinement, and lack of linked tracked files and objects
before and after source checks.
Its private pre-commit and XDG caches also live in that fixture; `/run` remains
`noexec`. The runner removes only its scoped fixtures after the source suite.
The primary checkout remains root-owned and read-only to `nobody`. Packaging
and broker fixtures run as root only after the guest preflight.

For a current-`main` baseline, clone and check out the exact reviewed main
commit in the guest. Record `git rev-parse HEAD HEAD^{tree}` and compare both
values with the main commit and tree reviewed before the run. The guest clone
must be clean; another later main commit needs its own run before it can inherit
a Linux quality claim. A mainline run has no PR-head parent.

For PR review, fetch the exact PR head and current `main` into this throwaway
guest clone. Create a local integration branch from current `main`, merge the
PR head with `git merge --no-ff --no-edit <reviewed-pr-head-ref>`, and review
any conflict resolution before running
the gate. Record `git rev-parse HEAD^1 HEAD^2 HEAD^{tree}`: the first parent is
the current-main SHA, the second is the PR-head SHA, and the tree is the exact
merged source. Record `git rev-parse HEAD` as the integration commit. Run the
attestation and quality gate from that **clean integration commit**, not a
modified working tree. A later change to `main` or the PR requires a new
integration tree and a new run. These instructions create no GitHub merge.
A merged PR or an empty GitHub checks list is not Linux evidence; record only
the exact tree that actually ran.

Install Python 3.12, `pre-commit==4.7.0`, Perl with `IO::Socket::SSL`, `prove`,
Git, Bash, `systemd-detect-virt`, `systemd-analyze`, `systemd-run`, `systemctl`, `busctl`, `ps`/`pgrep`,
`mountpoint`, `flock`, `timeout`, a local Docker Engine, and PHP CLI 8.1,
8.4, and 8.5 with their test dependencies.
Install the source-suite tools on system paths executable by `nobody`; its
private pre-commit cache must fetch the pinned hook source and build its
environment on every run.
See [offline guest preparation](isolated-linux-offline.md) for an isolated VM without network access.
The guest's `/tmp` must be a root-owned sticky directory on a reviewed local
filesystem, mounted with execution permitted. The runner checks these conditions
before it creates the cache fixture.
The unversioned `php` command must be
8.1 to match the former Quality job. Confirm Docker's daemon and socket live
**inside this guest**; Docker Desktop integration or a bind-mounted/remote
Docker socket is refused. Pre-pull these exact images into that local daemon:

```text
redis:6.2.24@sha256:3ca11d45e3d9521690938b1d708ff1ab2caaeffe0bef5f7848a9f20ad0f166e5
valkey/valkey:7.2.16@sha256:ccf99b64e9913e1624f89e7103b46fb2a0e68adcfd309d4b0f15517b64e14360
```

The runner runs both the pinned server and its metrics probe under the disposable guest’s unprivileged test UID and GID. The metrics collector requires a nonzero account UID matching both the socket owner and the Unix peer. Each engine has a separate private fixture home under a root-owned, traversal-only parent. The runner checks that the CLI reports zero for both `port` and `tls-port` before exercising the metrics collector. This verifies the raw reply format for these images. Installed WHM transport evidence requires a separate authenticated inspection.

The runner uses `docker run --pull=never`, `--network none`, a read-only
container filesystem, a dedicated test-user-owned Unix-socket directory, no added
capabilities, and an exact temporary container name. It refuses pre-existing
containers and checks for leftovers after each probe. Only the runner-owned
guest fixture socket directory is mounted; no Windows, customer, or production
host path is mounted into those Redis/Valkey containers.

## Run and read back

After confirming the guest, source tree, local Docker daemon, and versions,
run as **root inside that guest** from the clean repository checkout:

```sh
python3.12 scripts/check-isolated-linux.py --attest-disposable-guest \
  --acknowledgement I-VERIFIED-THIS-EMPTY-DISPOSABLE-ORM-QA-GUEST
python3.12 scripts/check-isolated-linux.py --run
```

Attestation creates a root-only file bound to this boot, exact commit and
tree, and a maximum 24-hour window. This allows bounded fault suites to finish
on slow emulated guests. The runner refuses a dirty checkout or a stale
attestation. It prints a final `QA_RESULT` line for each group with passed and
failed command-step counts and detected TAP skips. The Perl and live groups
reject TAP skips. The counters do not replace review of individual fixture
assertions. Any failure means the gate has **not** passed. Keep raw logs private,
discard the guest after failure, and rerun from a fresh disposable guest.

The shell fixtures generally use synthetic roots in verified executable guest
`/tmp`. Retained recovery requires a private `/run` root and binds only its
executable mock from `/tmp`. For
systemd verification, stage six reviewed executables under a
fake `/usr/local/cpanel` inside the guest. The runner refuses any pre-existing
cPanel directory and removes only those six files it staged. This is why a
shared host is outside the gate.

The systemd phase also uses a transient service with the fleet worker's
reviewed mount settings mapped to a protected temporary tree in the guest.
It acquires maintenance admission, checks that the parent and update directory
reject writes with `EROFS`, verifies writes to synthetic data and rate ledger
directories, then creates, settles and audits one synthetic
receipt in the writable queue. This probe requires a running systemd manager
and private mount namespace support.

A second probe starts the packaged fleet dispatcher and all three manual stage
commands through transient systemd services. Each runs in a private root with
the guest Perl runtime mounted read-only, an empty instance directory and a
synthetic queue. The service uses the reviewed worker restrictions with a
60-second deadline. Its condition points at the private queue lock visible to
the service manager. Each start must return the expected exit status and
canonical receipt. The probe checks every queue file after each refusal, first
with the exclusive lock held, then with only an interrupted uninstall marker.
After retiring the synthetic marker, the dispatcher must seal an empty name
list. The direct commands must also advance eligible stages on synthetic jobs.

The same empty queue then runs under a randomly named transient systemd
timer. The runner checks the packaged scheduling policy before creating the
pair. The first activation is relative to fixture startup (two seconds), so a
fresh boot and a long-running guest exercise the same scenario. Subsequent
starts use the packaged 15-second interval after each exit and one-second
accuracy. The guest must support transient timers, append-mode standard
output, and the raw monotonic timer trigger from the local systemd bus.
Each activation must occur after the fixture enters its expected phase.
Allow about a minute for the three scheduled starts.

The first two starts must exit with the worker's denial receipt and leave
the queue byte-identical, once under the lock and once with the interrupted
transaction still present. After the fixture retires its marker, a third
automatic start must seal the empty name list. Each observation requires a
distinct manager trigger, the expected service result and a canonical CLI
receipt. The probe stops its private timer, checks for pending jobs and
verifies the single queue transition before the direct stages continue.

These checks cover transient scheduling and manual admission. The packaged
timer stays disabled. Real backups, installed timer state across package
changes, and the full cPanel uninstall and recovery process still require
separate lifecycle validation.

The remote-staging regression builds a separate private, mount-free chroot
inside `/root` after the guest attestation is verified. It copies only the
local PHP, Perl, and command runtimes needed by the release verifier, and
constructs synthetic install, signing-key, update-state, and candidate paths
inside that chroot. Its cURL functions are fixture mocks, so it makes no network
requests. It exercises the unmodified staging worker, installed preview
verifier, tampered-download rejection, signed archive publication, retry, and
preview-toolchain drift. It never writes to host cPanel or ORM paths, mounts
filesystems, or executes release contents. The disposable guest gate destroys
the chroot after the test. On failure it can identify a refused initial, recovery
or conflict preview and whether the operation reached ten seconds, or a verified
preview that failed to report the expected conflict. This is the elapsed time
of the whole call. It cannot identify which subprocess timed out. The runner
withholds raw errors and rejects unknown, duplicate or annotated markers.
Run `python tests/staging-chroot-e2e.py --self-test`
on Windows for path and manifest checks only. The privileged end-to-end case is
available solely through the attested Linux guest runner. Neither case validates
live origin delivery or cPanel installation.

Publish only a [redacted result record](isolated-linux-quality-record-template.md)
with the source mode, exact commit/tree, optional PR-head and current-main
parents, runtime versions, group counts, Docker image
digests, any skips, and remaining gaps. Never publish raw fixture output,
account names, private paths, host identity, or credentials. A Linux pass still
does not establish installed cPanel/WHM support; follow the
[fixture safety rules](fixture-safety.md) for a separate installed test.
