#!/usr/bin/env python3
"""Run ORM's privileged Linux fixtures only inside a verified disposable guest.

This is an Actions-free runner. It deliberately refuses cPanel/WHM hosts, host
mounts, non-local Docker daemons, and a dirty checkout. It is not an installed
cPanel validation harness.
"""

from __future__ import annotations

import argparse
import json
import os
import platform
import re
import secrets
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
from collections.abc import Callable
from pathlib import Path
from runpy import run_path


ROOT = Path(__file__).resolve().parents[1]
ATTESTATION = Path("/run/orm-qa-disposable.json")
# Bound a single disposable boot's authorization window even on slow emulators.
ATTESTATION_MAX_AGE_SECONDS = 24 * 3600
PURPOSE = "open-redis-manager-disposable-linux-quality"
ACK = "I-VERIFIED-THIS-EMPTY-DISPOSABLE-ORM-QA-GUEST"
GROUPS = {
    name: {"pass": 0, "fail": 0, "skip": 0}
    for name in ("preflight", "source", "php", "perl", "shell", "supplemental", "systemd", "live")
}
CURRENT_GROUP = "preflight"
IMAGE_ROWS = (
    (
        "redis",
        "redis:6.2.24@sha256:3ca11d45e3d9521690938b1d708ff1ab2caaeffe0bef5f7848a9f20ad0f166e5",
        "redis-server",
        "redis-cli",
        "ea-redis62.ormtest.01",
    ),
    (
        "valkey",
        "valkey/valkey:7.2.16@sha256:ccf99b64e9913e1624f89e7103b46fb2a0e68adcfd309d4b0f15517b64e14360",
        "valkey-server",
        "valkey-cli",
        "ea-valkey72.ormtest.01",
    ),
)

# Audited former Quality-job Perl fixtures. The live probe is deliberately
# separate and runs only after this runner starts its own pinned container.
# Review new tests before extending this list; never execute tests/*.t here.
PERL_FIXTURES = (
    "tests/account-removal.t",
    "tests/broker.t",
    "tests/fleet-history.t",
    "tests/fleet-inventory.t",
    "tests/fleet-metrics-window.t",
    "tests/instance-manifest.t",
    "tests/latency-probe.t",
    "tests/podman-metrics-collector.t",
    "tests/podman-metrics-snapshot-validation.t",
    "tests/provider-event-admin.t",
    "tests/provider-event-config.t",
    "tests/provider-event-emitter.t",
    "tests/provider-event-endpoint.t",
    "tests/provider-event-handler.t",
    "tests/provider-event-queue.t",
    "tests/provider-event-transport.t",
    "tests/provider-events.t",
    "tests/reseller-policy.t",
    "tests/slowlog-reader.t",
    "tests/whm-support-export.t",
    # Current-feature synthetic fixtures, reviewed for isolated temporary roots.
    "tests/auto-backend-policy.t",
    "tests/backup-rate-ledger.t",
    "tests/backup-recovery.t",
    "tests/fleet-backup-broker.t",
    "tests/fleet-backup-claims.t",
    "tests/fleet-backup-job-history.t",
    "tests/fleet-backup-job-store.t",
    "tests/fleet-backup-name-worker.t",
    "tests/fleet-backup-preflight.t",
    "tests/fleet-backup-step.t",
    "tests/fleet-backup-submit-idempotency.t",
    "tests/fleet-backup-target-worker.t",
    "tests/fleet-guarded-backup.t",
    "tests/fleet-maintenance-denial-audit.t",
    "tests/fleet-maintenance-replay.t",
    "tests/fleet-maintenance-worker.t",
    "tests/fleet-maintenance.t",
    "tests/fleet-retained-proof.t",
    "tests/persistence-status.t",
    "tests/provision-identity.t",
)
# These fork the real broker and intentionally stall a worker. The disposable
# guest preflight runs first; each fixture also requires its own opt-in marker.
PERL_REAL_BROKER_FIXTURES = (
    ("tests/fleet-maintenance-server.t", "ORM_ISOLATED_LINUX_QA"),
    ("tests/fleet-maintenance-denial-server.t", "ORM_ISOLATED_LINUX_QA"),
    ("tests/persistence-broker-loop.t", "ORM_ISOLATED_LINUX_TEST"),
)

# Each script uses a synthetic fixture on an isolated guest. Some require root
# and can create fake /usr/local/cpanel paths, so the preflight is mandatory.
SHELL_FIXTURES = (
    "tests/packaging-upgrade-journal-digest.sh",
    "tests/packaging-install.sh",
    "tests/packaging-guards.sh",
    "tests/packaging-lifecycle-lock.sh",
    "tests/packaging-maintenance-idle.sh",
    "tests/packaging-maintenance-coordinator.sh",
    "tests/packaging-manifest.sh",
    "tests/packaging-release-verification.sh",
    "tests/packaging-release-build.sh",
    "tests/packaging-release-archive.sh",
    "tests/packaging-release-apply-job.sh",
    "tests/packaging-stale-updates.sh",
    "tests/account-create-hook-registration.sh",
    "tests/account-remove-hook-registration.sh",
    "tests/native-job-lifecycle-interlock.sh",
    "tests/packaging-direct-maintenance-admission.sh",
    "tests/packaging-fleet-mutation-guard.sh",
    "tests/packaging-fleet-retained-recovery.sh",
    "tests/packaging-fleet-timer-drain.sh",
)
# Run expensive private-root fault suites in bounded groups so a stalled case
# has a named result. Together the groups exercise every fixture case; this
# does not claim that their no-argument aggregate path ran.
GROUPED_SHELL_FIXTURES = (
    # The upgrade aggregate exceeded its 2700s deadline under CPU emulation.
    # These groups cover the same scenarios with fresh private fixture roots.
    ("tests/packaging-upgrade.sh",
     ("basic", "retire", "complete", "rolledback", "data", "lifecycle", "uninstall",
      "rollback", "recovery", "appconfig", "drift", "managed", "managed-faults"), 2700),
    # The full release-apply aggregate exceeded 1200s under QEMU TCG before
    # it finished the pre-hook cases. These five independent groups cover its
    # entire scenario body and report the exact stage that stalls.
    ("tests/packaging-release-apply.sh",
     ("compatibility", "normal", "signals", "recovery", "appconfig"), 1800),
    ("tests/packaging-fleet-uninstall-fault.sh",
     ("readiness", "rollback", "interruption", "completion"), 900),
    ("tests/packaging-uninstall-durable-fault.sh",
     ("gates", "legacy", "interruptions", "drift", "absent-units", "external", "admission", "terminal"), 1200),
)
# These require an installed cPanel tree and are incompatible with this empty
# guest. They belong to the separate installed-host validation matrix.
EXCLUDED_SHELL_FIXTURES = (
    "tests/fleet-live-broker-fixture.sh",
    "tests/fleet-live-broker-guards.sh",
)
LIVE_PERL_FIXTURE = "tests/podman-metrics-live.t"
SUPPLEMENTAL_CASES = (
    ("php", "tests/remote-release-tls.php"),
    ("python", "tests/packaging-fixture-identity.py", "--self-test"),
    ("python", "tests/cpanel-live-smoke.py", "--help"),
    ("python", "tests/cpanel-live-session-token-smoke.py", "--help"),
    ("python", "tests/cpanel-live-auth-smoke.py", "--help"),
    ("python", "tests/cpanel-live-auth-smoke-checks.py"),
    ("python", "tests/cpanel-live-config-smoke.py", "--help"),
    ("python", "tests/cpanel-live-config-smoke-checks.py"),
    ("python", "tests/cpanel-live-smoke-checks.py"),
    ("python", "tests/cpanel-live-isolation-smoke.py", "--help"),
    ("python", "tests/cpanel-live-isolation-smoke-checks.py"),
    ("python", "tests/cpanel-live-podman-lifecycle-smoke.py", "--help"),
    ("python", "tests/cpanel-live-podman-lifecycle-smoke-checks.py"),
    ("python", "tests/cpanel-live-podman-web-isolation-smoke.py", "--help"),
    ("python", "tests/cpanel-live-podman-web-isolation-smoke-checks.py"),
    ("php", "tests/whm-live-security-report-form.php", "--help"),
    ("python", "tests/whm-live-partial-podman-coverage.py", "--help"),
    ("php", "tests/whm-live-diagnostics-form.php", "--help"),
    ("php", "tests/whm-live-recovery-form.php", "--help"),
    ("php", "tests/whm-live-update-reconciliation.php", "--help"),
    ("php", "tests/whm-live-update-reconciliation.php", "--self-test"),
    ("python", "tests/whm-live-update-reconciliation-checks.py"),
    ("python", "tests/whm-live-diagnostics-form-checks.py"),
    ("python", "tests/packaging-live-populated-data-uninstall.py", "--help"),
    ("python", "tests/packaging-live-populated-data-uninstall.py", "--self-test"),
)
# Root-only filesystem fixtures run only after the disposable-guest preflight.
SUPPLEMENTAL_ROOT_CASES = (
    ("php", "tests/remote-release-staging.php", "--root-fixture", "ORM_ISOLATED_LINUX_QA"),
    ("python", "tests/staging-chroot-e2e.py", "--root-fixture", "ORM_ISOLATED_LINUX_QA"),
    ("python", "tests/maintenance-journal-retention.py", "--root-fixture", "ORM_ISOLATED_LINUX_QA"),
)
SYSTEMD_UNITS = (
    "packaging/systemd/orm-broker.service",
    "packaging/systemd/orm-fleet-backup-step.service",
    "packaging/systemd/orm-fleet-backup-step.timer",
    "packaging/systemd/orm-instance@.service",
    "packaging/systemd/orm-metrics-collect@.service",
    "packaging/systemd/orm-metrics-collect@.timer",
    "packaging/systemd/orm-provider-events.service",
    "packaging/systemd/orm-provider-events.timer",
    "packaging/systemd/orm-podman-metrics.service",
    "packaging/systemd/orm-podman-metrics.timer",
)
STAGED_BINARIES = (
    ("bin/orm-broker.pl", "orm-broker.pl"),
    ("bin/orm-instance-launcher.pl", "orm-instance-launcher"),
    ("bin/orm-fleet-backup-step.pl", "orm-fleet-backup-step.pl"),
    ("bin/orm-metrics-collect.pl", "orm-metrics-collect.pl"),
    ("bin/orm-provider-events-worker.pl", "orm-provider-events-worker.pl"),
    ("bin/orm-podman-metrics-collect.pl", "orm-podman-metrics-collect.pl"),
)
FOOTPRINTS = (
    "/usr/local/cpanel",
    "/var/cpanel",
    "/etc/cpupdate.conf",
    "/etc/wwwacct.conf",
    "/etc/trueuserdomains",
    "/etc/trueuserowners",
    "/etc/orm-instances",
    "/var/lib/orm-instances",
    "/var/lib/orm-events",
    "/run/orm",
    "/etc/systemd/system/orm-broker.service",
)
CUSTOMER_DATA_ROOTS = ("/home", "/srv", "/var/www", "/var/lib/mysql", "/var/lib/pgsql", "/var/lib/redis", "/data")


class GateError(RuntimeError):
    """A preflight, fixture, or verification gate failed."""


def timeout_checkpoint(output: str | bytes) -> str:
    """Expose only a fixture-authored stage label, never its raw output."""
    if isinstance(output, bytes):
        output = output.decode("utf-8", errors="replace")
    matches = re.findall(
        r"(?m)^release apply fixture \[(?:all|compatibility|normal|signals|recovery|appconfig)\] "
        r"(?:checkpoint:|terminated at checkpoint:) ([A-Za-z0-9 -]{1,100})$",
        output,
    )
    return f" at checkpoint '{matches[-1]}'" if matches else ""


def staging_failure_checkpoint(args: list[str], output: str) -> str:
    """Only allow the staging fixture to publish a phase and a coarse elapsed-time bucket."""
    if args != [sys.executable, "tests/staging-chroot-e2e.py", "--root-fixture"]:
        return ""
    lines = [line for line in output.splitlines() if line.startswith("STAGING_CHECKPOINT ")]
    if len(lines) != 1:
        return ""
    match = re.fullmatch(
        r"STAGING_CHECKPOINT (missing-conflict|(?:initial|recovery|conflict)-preview (?:under-10s|at-least-10s))",
        lines[0],
    )
    return f" at {match[1]}" if match else ""


def safe_environment(extra: dict[str, str] | None = None) -> dict[str, str]:
    # Avoid inherited Git repository/config overrides in nested Git calls.
    # Removing environment values changes no repository or user config file.
    env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
    if extra:
        env.update(extra)
    return env


def command(label: str, args: list[str], *, timeout: int = 180, env: dict[str, str] | None = None,
            announce: bool = True, forbid_tap_skip: bool = False,
            uid: int | None = None, gid: int | None = None,
            cwd: Path | None = None, term_grace: int = 0, expected_exit: int = 0) -> str:
    """Run a fixed argv in a new process group; never interpolate shell input."""
    try:
        process = subprocess.Popen(
            args,
            cwd=ROOT if cwd is None else cwd,
            env=env or safe_environment(),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            errors="replace",
            start_new_session=True,
            user=uid,
            group=gid,
            extra_groups=() if uid is not None else None,
        )
        try:
            output, _ = process.communicate(timeout=timeout)
        except subprocess.TimeoutExpired as exc:
            # The release-apply fixture needs a bounded TERM window to finish
            # rollback before its parent removes the disposable fixture tree.
            # All other commands retain immediate group KILL on timeout.
            timeout_output = exc.output or ""
            if term_grace:
                try:
                    os.killpg(process.pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
                try:
                    timeout_output, _ = process.communicate(timeout=term_grace)
                    raise GateError(
                        f"{label}: timed out after {timeout}s{timeout_checkpoint(timeout_output)}; "
                        "discard the disposable guest"
                    ) from exc
                except subprocess.TimeoutExpired as term_exc:
                    timeout_output = term_exc.output or timeout_output
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            try:
                timeout_output, _ = process.communicate(timeout=5)
            except subprocess.TimeoutExpired:
                raise GateError(
                    f"{label}: timed out{timeout_checkpoint(timeout_output)} and group did not drain; "
                    "discard the disposable guest"
                ) from exc
            raise GateError(
                f"{label}: timed out{timeout_checkpoint(timeout_output)}; discard the disposable guest"
            ) from exc
    except OSError as exc:
        raise GateError(f"{label}: command unavailable") from exc
    if process.returncode != expected_exit:
        # Raw fixture output stays on the disposable guest. Do not accidentally
        # publish account names, paths, or raw logs in a PR or issue.
        phase = staging_failure_checkpoint(args, output)
        raise GateError(f"{label}: exit {process.returncode}{phase}; output withheld, rerun only inside the disposable guest")
    if forbid_tap_skip:
        skipped = len(re.findall(r"(?im)^\s*ok\s+\d+\b[^\n]*#\s*skip\b", output))
        if re.search(r"(?im)^\s*1\.\.0\s*#\s*skip\b", output):
            skipped += 1
        GROUPS[CURRENT_GROUP]["skip"] += skipped
        if skipped:
            raise GateError(f"{label}: {skipped} required TAP checks skipped")
    GROUPS[CURRENT_GROUP]["pass"] += 1
    if announce:
        print(f"PASS {label}", flush=True)
    return output


def git_bytes(*args: str) -> bytes:
    try:
        return subprocess.run(
            ["git", *args], cwd=ROOT, check=True, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, env=safe_environment(), timeout=30,
        ).stdout
    except (OSError, subprocess.CalledProcessError, subprocess.TimeoutExpired) as exc:
        raise GateError("git source identity unavailable") from exc


def source_identity() -> tuple[str, str]:
    if git_bytes("status", "--porcelain=v1", "-z", "--untracked-files=all"):
        raise GateError("source checkout has tracked changes or untracked files")
    head = git_bytes("rev-parse", "HEAD").decode("ascii").strip()
    tree = git_bytes("rev-parse", "HEAD^{tree}").decode("ascii").strip()
    return head, tree


def mount_rows() -> list[tuple[str, str]]:
    rows = []
    for line in Path("/proc/self/mountinfo").read_text().splitlines():
        before, sep, after = line.partition(" - ")
        if not sep:
            raise GateError("cannot parse guest mount inventory")
        fields = before.split()
        details = after.split()
        if len(fields) < 5 or not details:
            raise GateError("cannot parse guest mount inventory")
        point = re.sub(r"\\([0-7]{3})", lambda m: chr(int(m.group(1), 8)), fields[4])
        rows.append((point, details[0]))
    return rows


def check_mounts() -> list[tuple[str, str]]:
    rows = mount_rows()
    for point, filesystem in rows:
        if filesystem.lower() in {"drvfs", "9p", "virtiofs", "fuse.wslfs"}:
            raise GateError("host-shared filesystem is mounted in guest")
        if point in {"/mnt", "/run/desktop", "/run/host"} or point.startswith(
            ("/mnt/", "/run/desktop/", "/run/host/")
        ):
            raise GateError("host or shared mount path is visible in guest")
    if not any(point == "/" for point, _ in rows):
        raise GateError("guest root mount is not identifiable")
    return rows


def guest_type() -> str:
    os_release = Path("/proc/sys/kernel/osrelease").read_text().lower()
    container = subprocess.run(
        ["systemd-detect-virt", "--container"], capture_output=True, text=True,
        check=False, timeout=10,
    )
    container_name = container.stdout.strip().lower() if container.returncode == 0 else ""
    wsl2 = "microsoft-standard-wsl2" in os_release
    if wsl2 and container_name in {"", "wsl"}:
        return "wsl2"
    if container_name:
        raise GateError("nested/container execution may expose a host Docker socket")
    vm = subprocess.run(
        ["systemd-detect-virt", "--vm"], capture_output=True, text=True,
        check=False, timeout=10,
    )
    if vm.returncode != 0 or vm.stdout.strip().lower() in {"", "none"}:
        raise GateError("a separate disposable Linux VM or clean WSL2 distro is required")
    return "vm"


def check_footprints() -> None:
    for name in FOOTPRINTS:
        path = Path(name)
        if path.exists() or path.is_symlink():
            raise GateError("cPanel, ORM, or customer data footprint detected")
    for name in CUSTOMER_DATA_ROOTS:
        path = Path(name)
        if path.is_symlink() or (path.is_dir() and any(path.iterdir())) or (path.exists() and not path.is_dir()):
            raise GateError("guest has an existing account or customer-data directory")
    import pwd  # POSIX-only; Linux platform guard runs before this function.

    if any(entry.pw_uid >= 1000 and entry.pw_uid != 65534 for entry in pwd.getpwall()):
        raise GateError("guest has a non-system account; use an empty disposable rootfs")
    processes = command("process inventory", ["ps", "-eo", "comm="], announce=False)
    forbidden = {"cpsrvd", "cpaneld", "whostmgrd", "orm-broker", "redis-server", "valkey-server"}
    if any(name.strip() in forbidden for name in processes.splitlines()):
        raise GateError("cPanel/ORM/backend service process detected")


def check_guest() -> tuple[str, str, str]:
    if platform.system() != "Linux":
        raise GateError("Linux guest required; no privileged test was run")
    if os.geteuid() != 0:
        raise GateError("root inside a disposable guest is required")
    if sys.version_info[:2] != (3, 12):
        raise GateError("Python 3.12 is required for former Quality-job parity")
    guest = guest_type()
    check_mounts()
    if guest == "wsl2" and (os.environ.get("WSL_INTEROP") or Path("/proc/sys/fs/binfmt_misc/WSLInterop").exists()):
        raise GateError("WSL Windows executable interop is enabled; disable it in the disposable distro")
    check_footprints()
    head, tree = source_identity()
    return guest, head, tree


def attest(guest: str, head: str, tree: str) -> None:
    if ATTESTATION.exists() or ATTESTATION.is_symlink():
        raise GateError("disposable guest attestation already exists; use a fresh guest")
    run = Path("/run")
    info = run.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0 or stat.S_IMODE(info.st_mode) & 0o022:
        raise GateError("/run must be a root-owned guest directory")
    issued = int(time.time())
    data = {
        "purpose": PURPOSE,
        "guest": guest,
        "boot_id": Path("/proc/sys/kernel/random/boot_id").read_text().strip(),
        "head": head,
        "tree": tree,
        "issued_at": issued,
        "expires_at": issued + ATTESTATION_MAX_AGE_SECONDS,
    }
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(ATTESTATION, flags, 0o600)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(data, handle, sort_keys=True)
            handle.write("\n")
    except BaseException:
        ATTESTATION.unlink(missing_ok=True)
        raise
    print(f"ATTESTED disposable {guest} guest for HEAD {head}; no fixture ran")


def attestation_time_valid(data: dict, now: int) -> bool:
    issued, expires = data.get("issued_at"), data.get("expires_at")
    return (type(issued) is int and type(expires) is int
            and now - ATTESTATION_MAX_AGE_SECONDS <= issued <= now < expires
            and expires <= issued + ATTESTATION_MAX_AGE_SECONDS)


def verify_attestation(guest: str, head: str, tree: str) -> None:
    try:
        info = ATTESTATION.lstat()
    except FileNotFoundError as exc:
        raise GateError("fresh root-owned guest attestation is missing") from exc
    if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_nlink != 1 or info.st_mode & 0o077:
        raise GateError("guest attestation has unsafe ownership or mode")
    try:
        data = json.loads(ATTESTATION.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        raise GateError("guest attestation is unreadable") from exc
    expected = {"purpose", "guest", "boot_id", "head", "tree", "issued_at", "expires_at"}
    if not isinstance(data, dict) or set(data) != expected:
        raise GateError("guest attestation fields differ from reviewed schema")
    now = int(time.time())
    if (data["purpose"] != PURPOSE or data["guest"] != guest or data["head"] != head
            or data["tree"] != tree or data["boot_id"] != Path("/proc/sys/kernel/random/boot_id").read_text().strip()
            or not attestation_time_valid(data, now)):
        raise GateError("guest attestation is stale or does not bind this boot and source")


def require_commands() -> dict[str, str]:
    for name in ("bash", "perl", "prove", "git", "php", "pre-commit", "systemd-analyze", "systemd-run", "systemctl", "busctl", "docker", "ps", "pgrep", "mountpoint", "flock", "timeout", "fallocate"):
        if not shutil.which(name):
            raise GateError(f"required disposable-guest tool missing: {name}")
    pre_commit_version = command("pre-commit identity", ["pre-commit", "--version"], announce=False).strip()
    if pre_commit_version != "pre-commit 4.7.0":
        raise GateError("pre-commit 4.7.0 is required for former Quality-job parity")
    command("Perl TLS dependency", ["perl", "-MIO::Socket::SSL", "-e", "1"], announce=False)
    php_bins = {}
    for version in ("8.1", "8.4", "8.5"):
        binary = shutil.which(f"php{version}")
        if not binary:
            raise GateError(f"PHP {version} interpreter missing")
        reported = command(
            f"PHP {version} identity", [binary, "-r", "echo PHP_MAJOR_VERSION, '.', PHP_MINOR_VERSION;"],
            announce=False,
        ).strip()
        if reported != version:
            raise GateError(f"PHP {version} interpreter reports a different version")
        php_bins[version] = binary
    default = command(
        "default PHP identity", ["php", "-r", "echo PHP_MAJOR_VERSION, '.', PHP_MINOR_VERSION;"],
        announce=False,
    ).strip()
    if default != "8.1":
        raise GateError("default php must be PHP 8.1 for former Quality-job parity")
    command(
        "PHP TLS fixture capabilities",
        ["php", "-r", "exit(extension_loaded('curl') && extension_loaded('openssl') && function_exists('proc_open') && defined('CURLOPT_CONNECT_TO') ? 0 : 1);"],
        announce=False,
    )
    return php_bins


def check_local_docker(mounts: list[tuple[str, str]]) -> None:
    if os.environ.get("DOCKER_HOST") or os.environ.get("DOCKER_CONTEXT"):
        raise GateError("remote or overridden Docker context is forbidden")
    socket = Path("/var/run/docker.sock")
    try:
        resolved = socket.resolve(strict=True)
        info = resolved.stat()
    except OSError as exc:
        raise GateError("local guest Docker socket is missing") from exc
    if resolved != Path("/run/docker.sock") or not stat.S_ISSOCK(info.st_mode) or info.st_uid != 0:
        raise GateError("Docker socket is not the local root-owned guest socket")
    if any(point in {"/run/docker.sock", "/var/run/docker.sock"} for point, _ in mounts):
        raise GateError("Docker socket is bind-mounted from outside the guest")
    endpoint = command(
        "Docker endpoint", ["docker", "context", "inspect", "--format", "{{.Endpoints.docker.Host}}"],
        announce=False,
    ).strip()
    if endpoint not in {"unix:///var/run/docker.sock", "unix:///run/docker.sock"}:
        raise GateError("Docker endpoint is not the local guest socket")
    command("local Docker daemon", ["docker", "info", "--format", "{{.Name}}"], announce=False)
    daemon = command("guest dockerd process", ["pgrep", "-x", "dockerd"], announce=False).strip()
    if not daemon:
        raise GateError("no dockerd process lives inside this guest")
    current_mount_ns = os.readlink("/proc/self/ns/mnt")
    if not any(
        os.readlink(f"/proc/{pid}/ns/mnt") == current_mount_ns
        for pid in daemon.splitlines() if pid.isdecimal() and Path(f"/proc/{pid}/ns/mnt").exists()
    ):
        raise GateError("dockerd is outside the guest mount namespace")
    if command("existing Docker containers", ["docker", "ps", "-aq"], announce=False).strip():
        raise GateError("Docker has pre-existing containers; use an empty disposable guest")
    for backend, image, *_ in IMAGE_ROWS:
        command(f"pinned {backend} image available", ["docker", "image", "inspect", image], announce=False)


def tracked_php() -> list[str]:
    paths = git_bytes("ls-files", "-z", "--", "*.php")
    files = [part.decode("utf-8") for part in paths.split(b"\0") if part]
    if not files:
        raise GateError("tracked PHP source list is empty")
    return files


def require_unprivileged_source() -> tuple[int, int]:
    import pwd  # POSIX-only; Linux platform guard runs before this function.

    try:
        account = pwd.getpwnam("nobody")
    except KeyError as exc:
        raise GateError("guest-only nobody user is required for source and PHP checks") from exc
    if account.pw_uid == 0 or account.pw_gid == 0:
        raise GateError("guest-only test user unexpectedly has root identity")
    for directory in (ROOT, *ROOT.parents):
        info = directory.lstat()
        if (not stat.S_ISDIR(info.st_mode) or info.st_uid != 0
                or stat.S_IMODE(info.st_mode) & 0o022 or not stat.S_IMODE(info.st_mode) & 0o001):
            raise GateError("source directory is not root-owned, read-only, and searchable by guest test user")
    git_dir = (ROOT / ".git").lstat()
    if (not stat.S_ISDIR(git_dir.st_mode) or git_dir.st_uid != 0
            or stat.S_IMODE(git_dir.st_mode) & 0o022 or not stat.S_IMODE(git_dir.st_mode) & 0o001):
        raise GateError("an in-tree root-owned read-only Git directory is required")
    checked_directories = {ROOT}
    for relative in (part for part in git_bytes("ls-files", "-z").split(b"\0") if part):
        path = ROOT / os.fsdecode(relative)
        for directory in path.parents:
            if directory == ROOT:
                break
            if directory in checked_directories:
                continue
            info = directory.lstat()
            if (not stat.S_ISDIR(info.st_mode) or info.st_uid != 0
                    or stat.S_IMODE(info.st_mode) & 0o022 or not stat.S_IMODE(info.st_mode) & 0o001):
                raise GateError("tracked source directory is writable by guest test user")
            checked_directories.add(directory)
        info = path.lstat()
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != 0
                or stat.S_IMODE(info.st_mode) & 0o022 or not stat.S_IMODE(info.st_mode) & 0o004):
            raise GateError("tracked source is not root-owned and read-only to guest test user")
    return account.pw_uid, account.pw_gid


def set_fixture_ownership(path: Path, uid: int, gid: int) -> None:
    os.chown(path, uid, gid)


def require_executable_guest_tmp() -> Path:
    cache_parent = Path("/tmp")
    try:
        info = cache_parent.lstat()
    except OSError as exc:
        raise GateError("/tmp guest directory is unavailable") from exc
    if (not stat.S_ISDIR(info.st_mode) or info.st_uid != 0
            or stat.S_IMODE(info.st_mode) != 0o1777):
        raise GateError("/tmp must be a root-owned sticky guest directory")
    mounts = check_mounts()
    covering = max(
        ((point, filesystem) for point, filesystem in mounts
         if cache_parent.is_relative_to(Path(point))),
        key=lambda row: len(row[0]), default=None,
    )
    if covering is None or covering[1].lower() not in {
        "ext2", "ext3", "ext4", "xfs", "btrfs", "f2fs", "zfs", "tmpfs",
    }:
        raise GateError("/tmp is not on a reviewed local guest filesystem")
    noexec = getattr(os, "ST_NOEXEC", None)
    if noexec is None:
        raise GateError("/tmp execution mount flag is unavailable")
    try:
        flags = os.statvfs(cache_parent).f_flag
    except OSError as exc:
        raise GateError("/tmp execution mount cannot be inspected") from exc
    if flags & noexec:
        raise GateError("/tmp must allow execution for private pre-commit hooks")
    return cache_parent


def remove_unprivileged_fixture(root: Path, parent: Path, prefix: str, uid: int) -> None:
    if root.parent != parent or not root.name.startswith(prefix):
        raise GateError("unprivileged fixture escaped reviewed guest scope")
    info = root.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid not in (0, uid):
        raise GateError("unprivileged fixture changed type or owner")
    shutil.rmtree(root)


def verify_unprivileged_objects(git_dir: Path, uid: int) -> None:
    objects = git_dir / "objects"
    info = objects / "info"
    for path, parent in ((objects, git_dir), (info, objects)):
        details = path.lstat()
        if (not stat.S_ISDIR(details.st_mode) or details.st_uid != uid
                or path.resolve(strict=True).parent != parent.resolve(strict=True)):
            raise GateError("private source clone has an unsafe Git object directory")
    alternates = info / "alternates"
    if alternates.exists() or alternates.is_symlink():
        raise GateError("private source clone borrows Git objects")
    for path in objects.rglob("*"):
        details = path.lstat()
        if ((not stat.S_ISDIR(details.st_mode) and not stat.S_ISREG(details.st_mode))
                or details.st_uid != uid
                or (stat.S_ISREG(details.st_mode) and details.st_nlink != 1)):
            raise GateError("private source clone has linked or unsafe Git objects")


def verify_unprivileged_clone(checkout: Path, head: str, tree: str,
                              uid: int, gid: int, env: dict[str, str]) -> None:
    info = checkout.lstat()
    git_dir = checkout / ".git"
    git_info = git_dir.lstat()
    if (not stat.S_ISDIR(info.st_mode) or info.st_uid != uid
            or not stat.S_IMODE(info.st_mode) & 0o200
            or not stat.S_ISDIR(git_info.st_mode) or git_info.st_uid != uid):
        raise GateError("private source clone is not an owned writable full checkout")
    verify_unprivileged_objects(git_dir, uid)
    for relative in (part for part in git_bytes("ls-files", "-z").split(b"\0") if part):
        source = (ROOT / os.fsdecode(relative)).lstat()
        copy = (checkout / os.fsdecode(relative)).lstat()
        if (not stat.S_ISREG(copy.st_mode) or copy.st_uid != uid or copy.st_nlink != 1
                or not stat.S_IMODE(copy.st_mode) & 0o200
                or (source.st_dev, source.st_ino) == (copy.st_dev, copy.st_ino)):
            raise GateError("private source clone has an unwritable or linked tracked file")
    if command("private source clone cleanliness", ["git", "status", "--porcelain=v1",
                                                     "--untracked-files=all"], cwd=checkout,
               uid=uid, gid=gid, env=env, announce=False).strip():
        raise GateError("private source clone is dirty")
    actual_head = command("private source clone HEAD", ["git", "rev-parse", "HEAD"],
                          cwd=checkout, uid=uid, gid=gid, env=env, announce=False).strip()
    actual_tree = command("private source clone tree", ["git", "rev-parse", "HEAD^{tree}"],
                          cwd=checkout, uid=uid, gid=gid, env=env, announce=False).strip()
    if (actual_head, actual_tree) != (head, tree):
        raise GateError("private source clone differs from attested source")


def configure_private_git_trust(config: Path, source: Path) -> None:
    # Local upload-pack opens the in-tree Git directory directly, while other
    # read-only Git commands enter through the worktree. Trust exactly both
    # verified source paths, never a parent directory or wildcard.
    try:
        for trusted in (source, source / ".git"):
            subprocess.run(
                ["git", "config", "--file", str(config), "--add", "safe.directory", str(trusted)],
                cwd=source, env=safe_environment(), check=True,
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30,
            )
    except (OSError, subprocess.CalledProcessError, subprocess.TimeoutExpired) as exc:
        raise GateError("guest-local Git source trust setup failed") from exc


def source_suite_unprivileged(head: str, tree: str) -> None:
    uid, gid = require_unprivileged_source()
    fixture = Path(tempfile.mkdtemp(prefix="orm-quality-source.", dir="/run"))
    cache_fixture = None
    try:
        # Git refuses a root-owned checkout when called by nobody. Trust only
        # the verified checkout and its in-tree Git directory in a guest-local
        # HOME. No system or persistent user Git configuration is changed.
        config = fixture / ".gitconfig"
        configure_private_git_trust(config, ROOT)
        set_fixture_ownership(config, uid, gid)
        config.chmod(0o600)
        set_fixture_ownership(fixture, uid, gid)
        fixture.chmod(0o700)
        cache_parent = require_executable_guest_tmp()
        cache_fixture = Path(tempfile.mkdtemp(prefix="orm-quality-precommit.", dir=cache_parent))
        set_fixture_ownership(cache_fixture, uid, gid)
        cache_fixture.chmod(0o700)
        env = safe_environment({
            "HOME": str(fixture),
            "TMPDIR": str(fixture),
            "XDG_CACHE_HOME": str(cache_fixture / "cache"),
            "PRE_COMMIT_HOME": str(cache_fixture / "pre-commit"),
            "PYTHONDONTWRITEBYTECODE": "1",
        })
        checkout = cache_fixture / "checkout"
        command("private source clone", ["git", "clone", "--no-local", "--no-hardlinks",
                                         "--no-checkout", "--", str(ROOT), str(checkout)],
                timeout=600, uid=uid, gid=gid, env=env, cwd=cache_fixture)
        command("private source checkout", ["git", "checkout", "--detach", head],
                timeout=180, uid=uid, gid=gid, env=env, cwd=checkout)
        verify_unprivileged_clone(checkout, head, tree, uid, gid, env)
        command("local source suite", [sys.executable, str(checkout / "scripts/check-source.py")],
                timeout=1200, uid=uid, gid=gid, env=env, cwd=checkout)
        verify_unprivileged_clone(checkout, head, tree, uid, gid, env)
        if source_identity() != (head, tree):
            raise GateError("attested primary source changed during source checks")
    finally:
        try:
            if cache_fixture is not None:
                remove_unprivileged_fixture(cache_fixture, Path("/tmp"), "orm-quality-precommit.", uid)
        finally:
            remove_unprivileged_fixture(fixture, Path("/run"), "orm-quality-source.", uid)


def php_compatibility(php_bins: dict[str, str]) -> None:
    uid, gid = require_unprivileged_source()
    cases = run_path(str(ROOT / "scripts/check-source.py"))["PHP_CASES"]
    files = tracked_php()
    fixture = Path(tempfile.mkdtemp(prefix="orm-quality-user.", dir="/run"))
    try:
        set_fixture_ownership(fixture, uid, gid)
        fixture.chmod(0o700)
        env = safe_environment({"HOME": str(fixture), "TMPDIR": str(fixture)})
        for version, binary in php_bins.items():
            for path in files:
                command(f"PHP {version} syntax {path}", [binary, "-l", path], timeout=30,
                        announce=False, uid=uid, gid=gid, env=env)
            for case in cases:
                command(f"PHP {version} contract {' '.join(case)}", [binary, *case], timeout=180,
                        announce=False, uid=uid, gid=gid, env=env)
            print(f"PASS unprivileged PHP {version}: {len(files)} syntax checks, {len(cases)} deterministic contracts")
    finally:
        if fixture.parent != Path("/run") or not fixture.name.startswith("orm-quality-user."):
            raise GateError("unprivileged PHP fixture escaped reviewed /run scope")
        info = fixture.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != uid:
            raise GateError("unprivileged PHP fixture changed type or owner")
        shutil.rmtree(fixture)


def perl_fixtures() -> None:
    for path in PERL_FIXTURES:
        if not (ROOT / path).is_file():
            raise GateError(f"reviewed Perl fixture missing: {path}")
        command(f"Perl fixture {path}", ["prove", "-v", "-I", "src", path], timeout=420,
                forbid_tap_skip=True)
    for path, marker in PERL_REAL_BROKER_FIXTURES:
        if not (ROOT / path).is_file():
            raise GateError(f"reviewed real-broker fixture missing: {path}")
        command(f"isolated real-broker fixture {path}", ["prove", "-v", "-I", "src", path],
                timeout=900, env=safe_environment({marker: "1"}), forbid_tap_skip=True)


def shell_fixtures() -> None:
    # Mock system binaries must live on an executable guest filesystem. Keep
    # even TMPDIR-based fixtures away from the guest's noexec /run mount.
    env = safe_environment({"TMPDIR": str(require_executable_guest_tmp())})
    for path in SHELL_FIXTURES:
        if not (ROOT / path).is_file():
            raise GateError(f"reviewed shell fixture missing: {path}")
        timeout = 2700 if path == "tests/packaging-upgrade.sh" else 900
        command(f"shell fixture {path}", ["bash", path], timeout=timeout, env=env)
    for path, groups, timeout in GROUPED_SHELL_FIXTURES:
        if not (ROOT / path).is_file():
            raise GateError(f"reviewed grouped shell fixture missing: {path}")
        for group in groups:
            command(f"shell fixture {path} group {group}",
                    ["bash", path, "--group", group], timeout=timeout, env=env,
                    term_grace=120 if path == "tests/packaging-release-apply.sh" else 0)


def supplemental_cases() -> None:
    for language, path, *arguments in SUPPLEMENTAL_CASES:
        if not (ROOT / path).is_file():
            raise GateError(f"reviewed supplemental fixture missing: {path}")
        binary = sys.executable if language == "python" else "php"
        command(f"supplemental {path} {' '.join(arguments)}", [binary, path, *arguments], timeout=180)
    for language, path, argument, marker in SUPPLEMENTAL_ROOT_CASES:
        if language not in {"php", "python"} or not (ROOT / path).is_file():
            raise GateError(f"reviewed root supplemental fixture missing: {path}")
        binary = sys.executable if language == "python" else "php"
        timeout = 900 if language == "python" else 180
        command(f"isolated root supplemental {path}", [binary, path, argument], timeout=timeout,
                env=safe_environment({marker: "1"}))


def fleet_worker_mount_check() -> None:
    """Probe the packaged mount policy on private guest paths, with no installed services."""
    unit = (ROOT / "packaging/systemd/orm-fleet-backup-step.service").read_text(encoding="utf-8")
    # Only copy the fixed, reviewed settings below into a transient service.
    # Never forward an executable, path override or other unit-defined argument.
    settings = {
        "ProtectSystem": "strict", "ProtectHome": "read-only", "PrivateNetwork": "true",
        "NoNewPrivileges": "true", "ReadOnlyPaths": "/var/cpanel/orm",
        "ReadWritePaths": "/var/cpanel/orm/fleet-backup-jobs /var/lib/orm-instances /var/lib/orm-backup-rate",
    }
    for key, value in settings.items():
        if re.findall(rf"(?m)^[ \t]*{key}[ \t]*=(.*)$", unit) != [value]:
            raise GateError("fleet worker mount policy changed; review the private fixture")
    with tempfile.TemporaryDirectory(prefix="orm-fleet-mount-", dir="/run") as temp:
        base = Path(temp)
        for directory in ("updates", "data", "ledger"):
            (base / directory).mkdir(mode=0o700)
        (base / "updates/maintenance.lock").touch(mode=0o600)
        # Reproduce the worker's nested writable exception on a separate mount.
        settings["ReadOnlyPaths"] = temp
        settings["ReadWritePaths"] = f"{temp}/fleet-backup-jobs {temp}/data {temp}/ledger"
        perl = ["/usr/bin/perl", "-I", str(ROOT / "src"), "-MOrm::Broker::FleetBackupJobStore"]
        command("private fleet queue setup", [*perl, "-e", """
            my ($ready, $state) = Orm::Broker::FleetBackupJobStore->new(
                directory => "$ARGV[0]/fleet-backup-jobs")->initialize_empty_queue();
            die "fixture unavailable" unless $ready && $state eq "ready";
        """, temp])
        command("fleet worker mount isolation", [
            "systemd-run", "--quiet", "--collect", "--wait", "--pipe", "--property=RuntimeMaxSec=60s",
            *(f"--property={key}={value}" for key, value in settings.items()),
            *perl, "-MOrm::Broker::Server", "-MErrno=EROFS", "-e", """
                my $base = $ARGV[0];
                my $lock = Orm::Broker::Server::_acquire_maintenance_admission(
                    "$base/updates/maintenance.lock", "$base/updates/maintenance.json", 0, 0);
                die "admission failed" unless defined($lock) && defined(fileno($lock));
                for my $dir ($base, "$base/updates") {
                    open my $probe, ">", "$dir/forbidden" and die "unexpected write";
                    die "read-only mount missing" unless $! == EROFS;
                }
                for my $dir ("$base/data", "$base/ledger") {
                    open my $probe, ">", "$dir/allowed" or die "required writable mount missing";
                    print {$probe} "fixture" or die "fixture write failed";
                    close($probe) or die "fixture close failed";
                }
                my $store = Orm::Broker::FleetBackupJobStore->new(directory => "$base/fleet-backup-jobs");
                my ($job, $state) = $store->create_job("a" x 32, time());
                die "private write failed" unless $state eq "valid";
                my ($done, $settled) = $store->mark_inventory_unknown($job->{id}, 0);
                die "fixture did not settle" unless $settled eq "valid";
                my ($recent, $audited) = $store->list_recent();
                die "audit failed" unless $audited eq "valid" && $recent->{total_jobs} == 1;
            """, temp,
        ], timeout=90)


def fleet_worker_policy(unit: str) -> list[str]:
    """Only these reviewed properties may be passed to the guest manager."""
    properties = [
        "UMask=0077", "NoNewPrivileges=true",
        "PrivateTmp=true", "PrivateNetwork=true", "ProtectSystem=strict",
        "ReadOnlyPaths=/var/cpanel/orm",
        "ReadWritePaths=/var/cpanel/orm/fleet-backup-jobs /var/lib/orm-instances /var/lib/orm-backup-rate",
        "ProtectHome=read-only", "ProtectKernelTunables=true", "ProtectKernelModules=true",
        "ProtectControlGroups=true", "ProtectClock=true", "ProtectHostname=true",
        "RestrictAddressFamilies=AF_UNIX", "RestrictNamespaces=true", "RestrictSUIDSGID=true",
        "RestrictRealtime=true", "LockPersonality=true", "MemoryDenyWriteExecute=true",
        "MemoryMax=128M", "CPUQuota=50%", "TasksMax=32", "LimitNOFILE=128",
    ]
    reviewed = [
        "[Unit]", "After=local-fs.target", "ConditionPathExists=/var/cpanel/orm/fleet-backup-jobs/queue.lock",
        "[Service]", "Type=oneshot", "User=root", "Group=root",
        "ExecStart=/usr/bin/perl /usr/local/cpanel/3rdparty/orm/bin/orm-fleet-backup-step.pl",
        "TimeoutStartSec=300s", "RuntimeMaxSec=300s", *properties,
    ]
    lines = [line.strip() for line in unit.splitlines()
             if line.strip() and not line.lstrip().startswith(("#", ";", "Description="))]
    if lines != reviewed:
        raise GateError("fleet step unit changed; review its isolated manual-start fixture")
    # systemd resolves path lists against the manager root unless the path
    # begins with +. Keep both mount exceptions inside RootDirectory.
    return ["User=root", "Group=root"] + [
        item.replace("/var/", "+/var/") if item.startswith(("ReadOnlyPaths=", "ReadWritePaths=")) else item
        for item in properties
    ]


def fleet_timer_policy(unit: str) -> list[str]:
    """Only the fixed cadence may drive the randomly named transient pair."""
    reviewed = [
        "[Unit]", "[Timer]", "OnBootSec=2min", "OnUnitInactiveSec=15s", "AccuracySec=1s",
        "Persistent=false", "Unit=orm-fleet-backup-step.service", "[Install]", "WantedBy=timers.target",
    ]
    lines = [line.strip() for line in unit.splitlines()
             if line.strip() and not line.lstrip().startswith(("#", ";", "Description="))]
    if lines != reviewed:
        raise GateError("fleet timer changed; review its isolated activation fixture")
    # Keep the actual repeat interval. Do not rely on guest uptime for the first tick.
    return ["--on-active=2s", "--on-unit-inactive=15s", "--timer-property=AccuracySec=1s",
            "--timer-property=Persistent=false"]


def fleet_timer_check(root: Path, service: list[str], lock: Path, marker: Path,
                      queue_bytes: Callable[[], dict[Path, bytes]]) -> None:
    """Observe three automatic activations of a private one-shot in the attested guest."""
    import fcntl

    schedule = fleet_timer_policy(
        (ROOT / "packaging/systemd/orm-fleet-backup-step.timer").read_text(encoding="utf-8")
    )
    name = "orm-qa-fleet-" + secrets.token_hex(16)
    timer, worker = f"{name}.timer", f"{name}.service"
    output = root / "timer-receipts"
    output.touch(mode=0o600, exist_ok=False)
    initial = queue_bytes()
    receipts = b""
    last_trigger = 0

    def wait_for_tick(phase: str, expected: dict) -> None:
        nonlocal receipts, last_trigger
        # A second denial could already have fired during a long guest stall.
        # The trigger must belong to this phase, after the lock/marker changed.
        phase_start = time.monotonic_ns() // 1000
        receipts += (json.dumps(expected, sort_keys=True, separators=(",", ":")) + "\n").encode()
        # A skipped condition, namespace error or stale failed state cannot
        # substitute for a fresh timer trigger with the exact CLI receipt.
        deadline = time.monotonic() + 90
        while time.monotonic() < deadline:
            actual = output.read_bytes()
            if not receipts.startswith(actual):
                raise GateError(f"fleet timer {phase}: unexpected worker output")
            if actual == receipts:
                status = command("fleet scheduled exit", [
                    "systemctl", "show", worker, "--property=ActiveState,Result,ExecMainStatus",
                ], timeout=10, announce=False)
                observed = dict(line.split("=", 1) for line in status.splitlines() if "=" in line)
                if observed.get("ActiveState") not in {"activating", "deactivating"}:
                    success = expected["success"]
                    if observed != {"ActiveState": "inactive" if success else "failed",
                                    "Result": "success" if success else "exit-code",
                                    "ExecMainStatus": "0" if success else "1"}:
                        raise GateError(f"fleet timer {phase}: wrong worker exit")
                    # systemctl show formats monotonic values as durations on
                    # some managers. Request the raw uint64 from the local bus.
                    object_name = timer.replace("-", "_2d").replace(".", "_2e")
                    reading = command("fleet timer activation", [
                        "busctl", "--system", "get-property", "org.freedesktop.systemd1",
                        f"/org/freedesktop/systemd1/unit/{object_name}",
                        "org.freedesktop.systemd1.Timer", "LastTriggerUSecMonotonic",
                    ], timeout=10, announce=False).strip()
                    trigger = re.fullmatch(r"t ([1-9][0-9]{0,19})", reading)
                    if not trigger or not max(phase_start, last_trigger) < int(trigger[1]) < 2**64:
                        raise GateError(f"fleet timer {phase}: no distinct manager activation")
                    last_trigger = int(trigger[1])
                    if not success and queue_bytes() != initial:
                        raise GateError(f"fleet timer {phase}: denied activation mutated the queue")
                    print(f"PASS fleet timer {phase}", flush=True)
                    return
            time.sleep(0.25)
        raise GateError(f"fleet timer {phase}: scheduled worker did not settle")

    def loaded(unit: str) -> bool:
        return bool(command("inspect private fleet unit", [
            "systemctl", "list-units", "--all", "--plain", "--no-legend", "--no-pager", unit,
        ], timeout=10, announce=False).strip())

    if loaded(timer) or loaded(worker):
        raise GateError("synthetic fleet unit name already in use")
    denied = {"success": False, "stage": "none", "outcome": "unavailable"}
    with lock.open("rb") as owner:
        fcntl.flock(owner, fcntl.LOCK_EX | fcntl.LOCK_NB)
        # systemd opens stdout before entering the private root. No unit text
        # from the candidate is interpolated into the command.
        try:
            command("launch synthetic fleet timer", [
                "systemd-run", "--quiet", f"--unit={name}", *schedule,
                # Keep interpreter diagnostics away from the exact stdout receipt.
                "--property=StandardError=journal",
                f"--property=StandardOutput=append:{output}", *service,
                "/usr/local/cpanel/3rdparty/orm/bin/orm-fleet-backup-step.pl",
            ], timeout=30)
            wait_for_tick("under exclusive admission", denied)
            marker.mkdir(mode=0o700)
            fcntl.flock(owner, fcntl.LOCK_UN)
            wait_for_tick("after interruption", denied)
            marker.rmdir()
            wait_for_tick("after retirement", {
                "success": True, "stage": "names", "outcome": "names_sealed",
            })
        finally:
            # Stop the source of new activations first, then drain the one-shot.
            # Never operate on a wildcard or a packaged unit name.
            try:
                if loaded(timer):
                    command("stop synthetic fleet timer", ["systemctl", "stop", timer], timeout=30)
            finally:
                # A failed transient unit can stay loaded until reset-failed.
                # Preserve the observed exit until admission checks finish.
                if loaded(worker):
                    command("stop synthetic fleet service", ["systemctl", "stop", worker], timeout=75)
                    failed = command("inspect synthetic fleet service", [
                        "systemctl", "list-units", "--state=failed", "--no-legend", "--no-pager", worker,
                    ], timeout=10, announce=False)
                    if failed.strip():
                        command("retire failed synthetic worker", ["systemctl", "reset-failed", worker], timeout=10)
            if loaded(timer) or loaded(worker):
                raise GateError("synthetic fleet units remain loaded after drain")
            jobs = command("verify synthetic fleet units drained", [
                "systemctl", "list-jobs", "--no-legend", "--no-pager", timer, worker,
            ], timeout=10, announce=False)
            if jobs.strip():
                raise GateError("synthetic fleet unit still has a pending job")
    if output.read_bytes() != receipts:
        raise GateError("unexpected extra fleet timer activation during drain")


def fleet_worker_admission_check() -> None:
    """Run the shipped CLI against a synthetic queue inside a transient service root."""
    import fcntl

    properties = fleet_worker_policy(
        (ROOT / "packaging/systemd/orm-fleet-backup-step.service").read_text(encoding="utf-8")
    )
    with tempfile.TemporaryDirectory(prefix="orm-fleet-race-", dir="/run") as temp:
        root = Path(temp)
        updates = root / "var/cpanel/orm/updates"
        queue = root / "var/cpanel/orm/fleet-backup-jobs"
        installed = root / "usr/local/cpanel/3rdparty/orm"
        for directory in (updates, root / "etc/orm-instances", root / "var/lib/orm-instances",
                          root / "var/lib/orm-backup-rate", installed / "bin"):
            directory.mkdir(mode=0o700, parents=True)
        stages = ("step", "names", "preflight", "target")
        for stage in stages:
            name = f"orm-fleet-backup-{stage}.pl"
            shutil.copyfile(ROOT / "bin" / name, installed / "bin" / name)
        shutil.copytree(ROOT / "src/Orm", installed / "lib/Orm")
        lock = updates / "maintenance.lock"
        lock.touch(mode=0o600)
        store = ["/usr/bin/perl", "-I", str(installed / "lib"), "-MOrm::Broker::FleetBackupJobStore", "-e"]

        def submit(request: str) -> None:
            command("synthetic fleet submission", [*store, """
                my ($job, $status) = Orm::Broker::FleetBackupJobStore->new(directory => $ARGV[0])
                    ->create_job($ARGV[1], time());
                die "queue setup failed" unless $status eq "valid" && $job->{state} eq "queued";
            """, str(queue), request])

        submit("b" * 32)
        # Unit conditions run in the manager namespace. Point the condition
        # at the same inode the worker sees through its private root.
        runtime = ["/usr/bin", "/usr/lib", "/usr/share", "/lib"]
        runtime.extend(path for path in ("/lib64", "/usr/lib64") if Path(path).is_dir())
        service = [
            "--service-type=oneshot",
            f"--property=RootDirectory={root}", "--property=PrivateDevices=yes",
            f"--property=ConditionPathExists={queue}/queue.lock",
            "--property=TimeoutStartSec=60s", "--property=RuntimeMaxSec=60s",
            *(f"--property=BindReadOnlyPaths={path}" for path in runtime),
            *(f"--property={item}" for item in properties),
            "/usr/bin/perl",
        ]

        def queue_bytes() -> dict[Path, bytes]:
            return {entry: entry.read_bytes() for entry in queue.iterdir()}

        baseline = queue_bytes()

        def invoke(stage: str, phase: str, expected: dict) -> None:
            label = f"fleet {stage} {phase}"
            executable = f"/usr/local/cpanel/3rdparty/orm/bin/orm-fleet-backup-{stage}.pl"
            output = command(label, ["systemd-run", "--quiet", "--collect", "--wait", "--pipe",
                                     *service, executable], timeout=90,
                             expected_exit=0 if expected["success"] else 1, announce=False)
            # A skipped condition, loader error or failed namespace setup is
            # never evidence of a lock rejection. Require the exact CLI reply.
            receipts = [line for line in output.splitlines() if line.startswith("{")]
            if len(receipts) != 1 or receipts[0] != json.dumps(expected, sort_keys=True, separators=(",", ":")):
                raise GateError(f"{label}: missing or unexpected worker receipt")
            if not expected["success"] and queue_bytes() != baseline:
                raise GateError(f"{label}: denied worker changed the queue")
            print(f"PASS {label}", flush=True)

        def assert_fenced(phase: str) -> None:
            for stage in stages:
                denial = {"success": False, "outcome": "unavailable"}
                if stage == "step":
                    denial["stage"] = "none"
                invoke(stage, phase, denial)

        transaction = updates / "uninstall-transaction"
        with lock.open("rb") as owner:
            fcntl.flock(owner, fcntl.LOCK_EX | fcntl.LOCK_NB)
            assert_fenced("under exclusive admission")
            transaction.mkdir(mode=0o700)
        # Losing the process lock leaves the durable transaction behind.
        assert_fenced("after interruption")
        transaction.rmdir()
        fleet_timer_check(root, service, lock, transaction, queue_bytes)
        command("verify one synthetic fleet transition", [*store, """
                my ($job, $state) = Orm::Broker::FleetBackupJobStore->new(directory => $ARGV[0])->read_active();
                die "wrong transition" unless $state eq "valid" && $job->{state} eq "inventory"
                    && $job->{counts}{discovered} == 0;
            """, str(queue),
        ])
        invoke("preflight", "empty inventory", {
            "success": True, "outcome": "inventory_sealed", "discovered": 0,
            "eligible": 0, "skipped": 0, "unknown": 0,
        })
        invoke("target", "empty inventory", {
            "success": True, "outcome": "job_finished", "state": "complete", "completed": 0, "unknown": 0,
        })
        invoke("step", "after timer drain", {"success": True, "stage": "none", "outcome": "idle"})
        submit("c" * 32)
        invoke("names", "second synthetic job", {
            "success": True, "outcome": "names_sealed", "discovered": 0, "malformed": 0,
        })


def systemd_verification() -> None:
    # This path must not exist before staging. The root-owned guest is destroyed
    # after the run; cleanup here removes only the four files this function made.
    cpanel_root = Path("/usr/local/cpanel")
    if cpanel_root.exists() or cpanel_root.is_symlink():
        raise GateError("cPanel path appeared before unit verification")
    local = Path("/usr/local")
    info = local.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0:
        raise GateError("/usr/local is not a root-owned guest directory")
    destination = cpanel_root / "3rdparty/orm/bin"
    destination.mkdir(parents=True, mode=0o700)
    staged = []
    try:
        for source, name in STAGED_BINARIES:
            target = destination / name
            with (ROOT / source).open("rb") as src, target.open("xb") as dst:
                staged.append(target)
                shutil.copyfileobj(src, dst)
            target.chmod(0o755)
        command("systemd unit verification", ["systemd-analyze", "verify", *SYSTEMD_UNITS], timeout=180)
    finally:
        for target in staged:
            target.unlink(missing_ok=True)
        for directory in (destination, destination.parent, destination.parent.parent, cpanel_root):
            try:
                directory.rmdir()
            except OSError:
                # Do not delete unexpected files even inside a disposable VM.
                break


def live_probe(root: Path, row: tuple[str, str, str, str, str]) -> None:
    backend, image, server, client, instance = row
    uid, gid = require_unprivileged_source()
    home = root / backend / "ormtest"
    socket_dir = home / "ea-podman.d" / instance
    # Keep the new outer directory under root control. Prepare each engine's
    # tree privately before granting traversal to the disposable test identity.
    parent = root / backend
    parent.mkdir(mode=0o700)
    for directory in (home, home / "ea-podman.d", socket_dir):
        directory.mkdir(mode=0o700)
        set_fixture_ownership(directory, uid, gid)
        info = directory.lstat()
        if (not stat.S_ISDIR(info.st_mode) or info.st_uid != uid or info.st_gid != gid
                or stat.S_IMODE(info.st_mode) != 0o700):
            raise GateError("live fixture directory changed type, ownership, or mode")
    parent.chmod(0o711)
    socket_name = f"{backend}.sock"
    guest_socket = f"/var/lib/orm/{socket_name}"
    name = f"orm-quality-{secrets.token_hex(5)}-{backend}"
    if subprocess.run(
        ["docker", "container", "inspect", name], cwd=ROOT,
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False, timeout=20,
    ).returncode == 0:
        raise GateError("generated live container name is already in use")
    try:
        command(f"start pinned {backend} container", [
            "docker", "run", "--detach", "--rm", "--pull=never", "--name", name,
            "--user", f"{uid}:{gid}", "--network", "none", "--read-only", "--pids-limit", "64",
            "--memory", "128m", "--cap-drop", "ALL", "--security-opt", "no-new-privileges",
            "--mount", f"type=bind,src={socket_dir},dst=/var/lib/orm", image, server,
            "--port", "0", "--unixsocket", guest_socket, "--unixsocketperm", "700",
            "--save", "", "--appendonly", "no", "--dir", "/var/lib/orm", "--logfile", "",
        ], timeout=60)
        ready = False
        for _ in range(30):
            probe = subprocess.run(
                ["docker", "exec", name, client, "-s", guest_socket, "PING"],
                cwd=ROOT, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                check=False, timeout=5,
            )
            if probe.returncode == 0:
                ready = True
                break
            time.sleep(1)
        if not ready:
            raise GateError(f"pinned {backend} container did not become ready")
        # Check the raw CLI shape consumed by direct-instance inspection only
        # on these pinned, socket-only fixtures. Never print configuration data.
        for parameter in ("port", "tls-port"):
            reply = command(
                f"pinned {backend} {parameter} observation",
                ["docker", "exec", name, client, "-s", guest_socket, "--raw", "CONFIG", "GET", parameter],
                timeout=10, announce=False,
            )
            if reply != f"{parameter}\n0\n":
                raise GateError(f"pinned {backend} returned unexpected {parameter} evidence")
        env = safe_environment({
            "ORM_LIVE_METRICS_BACKEND": backend,
            "ORM_LIVE_METRICS_HOME": str(home),
            "ORM_LIVE_METRICS_CONTAINER": instance,
            "ORM_LIVE_METRICS_ACCOUNT": "ormtest",
        })
        output = command(
            f"live {backend} metrics and report probe",
            ["perl", "-I", "src", LIVE_PERL_FIXTURE],
            timeout=180, env=env, uid=uid, gid=gid, forbid_tap_skip=True,
        )
        if not re.search(r"(?m)^1\.\.\d+\s*$", output):
            raise GateError(f"live {backend} probe did not declare a TAP plan")
    finally:
        # The random name was confirmed absent immediately before launch. A
        # timed-out docker run may still have created it, so always reap it.
        try:
            subprocess.run(
                ["docker", "rm", "--force", name], cwd=ROOT,
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False, timeout=20,
            )
        except (OSError, subprocess.TimeoutExpired):
            pass
        if command("post-probe Docker inventory", ["docker", "ps", "-aq"], announce=False).strip():
            raise GateError("Docker container remains after probe; discard guest")


def remove_owned_fixture_root(root: Path) -> None:
    if root.parent != Path("/run") or not root.name.startswith("orm-quality."):
        raise GateError("temporary fixture root is outside reviewed /run scope")
    info = root.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0:
        raise GateError("temporary fixture root changed ownership or type")
    shutil.rmtree(root)


def run_full(guest: str, head: str, tree: str) -> None:
    global CURRENT_GROUP
    verify_attestation(guest, head, tree)
    php_bins = require_commands()
    mounts = check_mounts()
    check_local_docker(mounts)
    print(f"SOURCE HEAD {head} TREE {tree} GUEST {guest}; raw logs stay private")
    CURRENT_GROUP = "source"
    source_suite_unprivileged(head, tree)
    CURRENT_GROUP = "php"
    php_compatibility(php_bins)
    CURRENT_GROUP = "perl"
    perl_fixtures()
    CURRENT_GROUP = "supplemental"
    command("root hook recovery queue", ["php", "tests/hook-recovery-queue.php"], timeout=300)
    supplemental_cases()
    CURRENT_GROUP = "shell"
    shell_fixtures()
    CURRENT_GROUP = "systemd"
    systemd_verification()
    fleet_worker_mount_check()
    fleet_worker_admission_check()
    CURRENT_GROUP = "live"
    fixture = Path(tempfile.mkdtemp(prefix="orm-quality.", dir="/run"))
    try:
        fixture.chmod(0o711)
        for row in IMAGE_ROWS:
            live_probe(fixture, row)
    finally:
        remove_owned_fixture_root(fixture)
    if command("post-run Docker inventory", ["docker", "ps", "-aq"], announce=False).strip():
        raise GateError("a Docker container remains after live probes; discard guest")
    check_footprints()
    if source_identity() != (head, tree):
        raise GateError("source changed during Linux quality run")
    verify_attestation(guest, head, tree)
    print(
        f"LINUX QUALITY PASSED HEAD {head} TREE {tree}; "
        f"{len(PERL_FIXTURES) + len(PERL_REAL_BROKER_FIXTURES)} reviewed Perl fixtures, "
        f"{len(SHELL_FIXTURES) + sum(len(groups) for _, groups, _ in GROUPED_SHELL_FIXTURES)} "
        "shell fixture invocations, "
        "PHP 8.1/8.4/8.5, systemd, pinned Redis and Valkey probes. "
        "Installed cPanel/WHM validation remains separate."
    )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    operation = parser.add_mutually_exclusive_group(required=True)
    operation.add_argument("--attest-disposable-guest", action="store_true")
    operation.add_argument("--run", action="store_true")
    parser.add_argument("--acknowledgement", default="", help="exact disposable-guest acknowledgement for attestation")
    args = parser.parse_args()
    try:
        guest, head, tree = check_guest()
        if args.attest_disposable_guest:
            if args.acknowledgement != ACK:
                raise GateError("explicit disposable-guest acknowledgement missing")
            attest(guest, head, tree)
        else:
            if args.acknowledgement:
                raise GateError("acknowledgement is only used when creating attestation")
            run_full(guest, head, tree)
    except (GateError, OSError, ValueError, subprocess.TimeoutExpired) as exc:
        GROUPS[CURRENT_GROUP]["fail"] += 1
        if isinstance(exc, subprocess.TimeoutExpired):
            print("FAIL isolated Linux quality gate: preflight command timed out; discard guest", file=sys.stderr)
        else:
            print(f"FAIL isolated Linux quality gate: {exc}", file=sys.stderr)
        return 1
    finally:
        for name, result in GROUPS.items():
            print(f"QA_RESULT {name} pass={result['pass']} fail={result['fail']} skip={result['skip']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
