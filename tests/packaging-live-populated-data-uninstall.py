#!/usr/bin/env python3
"""Guarded live cPanel check for data-preserving uninstall and reinstall.

Run as root on a disposable cPanel & WHM host from an exact ORM source tree:
  python3 tests/packaging-live-populated-data-uninstall.py --preflight
  python3 tests/packaging-live-populated-data-uninstall.py --confirm-live-operation

The check requires one stopped ORM-managed test instance and an already-correct
account-create hook. It creates one small, uniquely named sentinel, checks
idempotent install, uninstalls the ORM control plane, verifies the instance
metadata and data remain byte-for-byte unchanged, then reinstalls the exact
source package and restores the captured broker/timer states. It removes only
that exact sentinel. Pass --leave-uninstalled only when that is the explicit
test objective. Run only on a disposable host with a recoverable snapshot; the
check does not start or stop an instance service or alter EA Podman containers.
The successful uninstaller may remove its root-only Podman continuity baseline
and lock; this check does not claim to validate their preservation.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import secrets
import signal
import stat
import subprocess
import sys
from pathlib import Path
from typing import Any

if sys.platform.startswith("linux"):
    import pwd

REPO_ROOT = Path(__file__).resolve().parents[1]
LIBRARY = REPO_ROOT / "packaging" / "lib.sh"
INSTALL = REPO_ROOT / "packaging" / "install.sh"
UNINSTALL = REPO_ROOT / "packaging" / "uninstall.sh"
INSTANCE_ROOT = Path("/etc/orm-instances")
INSTANCE_DATA_ROOT = Path("/var/lib/orm-instances")
CPANEL_ORM_ROOT = Path("/usr/local/cpanel/3rdparty/orm")
CPANEL_USERS_ROOT = Path("/var/cpanel/users")
MAX_TREE_ENTRIES = 10_000
MAX_TREE_BYTES = 512 * 1024 * 1024
MAX_COMMAND_OUTPUT = 32 * 1024
SENTINEL_PREFIX = ".orm-live-uninstall-guard."
SENTINEL_CONTENT = b"ORM live data-preservation check; synthetic data only.\n"
IDEMPOTENT_INSTALL_MARKER = "already matches this package; account-create hook registration is verified."
RESTORABLE_ACTIVE_STATES = {"active", "inactive"}
RESTORABLE_ENABLED_STATES = {"enabled", "enabled-runtime", "disabled"}
INSTALL_MANAGED_UNITS = (
    "orm-broker.service",
    "orm-provider-events.timer",
    "orm-podman-metrics.timer",
)


class LiveCheckError(RuntimeError):
    """A sanitized precondition, command, or state assertion failed."""


class LifecycleCommandTimeout(LiveCheckError):
    """An install or uninstall exceeded its deadline and was interrupted."""


def run_command(argv: list[str], timeout: int = 30) -> subprocess.CompletedProcess[str]:
    try:
        result = subprocess.run(
            argv,
            check=False,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=timeout,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        raise LiveCheckError("a required local command was unavailable or timed out") from error
    if len(result.stdout.encode("utf-8", "replace")) > MAX_COMMAND_OUTPUT \
            or len(result.stderr.encode("utf-8", "replace")) > MAX_COMMAND_OUTPUT:
        raise LiveCheckError("a local command exceeded its bounded output limit")
    return result


def run_lifecycle_command(argv: list[str], timeout: int) -> subprocess.CompletedProcess[str]:
    """Run package lifecycle commands in a process group with bounded shutdown."""
    if os.name != "posix":
        raise LiveCheckError("lifecycle commands require a POSIX process group")
    try:
        process = subprocess.Popen(
            argv,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            errors="replace",
            start_new_session=True,
        )
    except OSError as error:
        raise LiveCheckError("a required lifecycle command was unavailable") from error

    try:
        stdout, stderr = process.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        for timeout_signal, grace in ((signal.SIGINT, 15), (signal.SIGTERM, 10), (signal.SIGKILL, 5)):
            try:
                os.killpg(process.pid, timeout_signal)
            except ProcessLookupError:
                pass
            except OSError:
                process.kill()
            try:
                stdout, stderr = process.communicate(timeout=grace)
                break
            except subprocess.TimeoutExpired:
                continue
        else:
            process.kill()
            stdout, stderr = process.communicate()
        if len(stdout.encode("utf-8", "replace")) > MAX_COMMAND_OUTPUT \
                or len(stderr.encode("utf-8", "replace")) > MAX_COMMAND_OUTPUT:
            raise LiveCheckError("a lifecycle command exceeded its bounded output limit")
        raise LifecycleCommandTimeout(
            "a lifecycle command timed out; its process group received graceful interrupt and bounded termination"
        )
    if len(stdout.encode("utf-8", "replace")) > MAX_COMMAND_OUTPUT \
            or len(stderr.encode("utf-8", "replace")) > MAX_COMMAND_OUTPUT:
        raise LiveCheckError("a lifecycle command exceeded its bounded output limit")
    return subprocess.CompletedProcess(argv, process.returncode, stdout, stderr)


def require_real_directory(path: Path, owner_uid: int, *, private: bool = False) -> os.stat_result:
    try:
        info = path.lstat()
        resolved = path.resolve(strict=True)
    except OSError as error:
        raise LiveCheckError("a required instance directory could not be verified") from error
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != owner_uid or resolved != path:
        raise LiveCheckError("an instance directory has an unexpected type, owner, or path")
    if private and (stat.S_IMODE(info.st_mode) & 0o022):
        raise LiveCheckError("an instance data directory is writable by group or other users")
    return info


def source_integrity_and_hook_preflight() -> None:
    script = r"""
source "$1" || exit 20
orm_installation_matches_current_package || exit 21
orm_account_create_hook_state || exit 22
orm_registration_state || exit 23
orm_appconfig_matches_package "$ORM_APPCONFIG" || exit 24
"""
    result = run_command(["bash", "-c", script, "orm-live-package-guard", str(LIBRARY)])
    if result.returncode != 0:
        raise LiveCheckError("installed ORM files, WHM registration, or hook state did not match this source")


def locate_stopped_instance() -> tuple[str, pwd.struct_passwd, Path]:
    if not INSTANCE_ROOT.is_dir() or INSTANCE_ROOT.is_symlink():
        raise LiveCheckError("the ORM metadata root is unavailable or unsafe")
    manifests: list[tuple[str, Path]] = []
    try:
        for item in INSTANCE_ROOT.iterdir():
            if item.name.startswith("."):
                continue
            if item.is_symlink() or not item.is_dir():
                continue
            manifest = item / "manifest.json"
            if manifest.is_file() and not manifest.is_symlink():
                manifests.append((item.name, manifest))
    except OSError as error:
        raise LiveCheckError("the ORM instance inventory could not be read safely") from error
    if len(manifests) != 1:
        raise LiveCheckError("the live check requires exactly one registered ORM test instance")

    account, manifest = manifests[0]
    if not account.isascii() or not account.replace("_", "a").replace("-", "a").isalnum() or len(account) > 16:
        raise LiveCheckError("the test instance identity is outside the supported account-name format")
    try:
        identity = pwd.getpwnam(account)
        manifest_data = json.loads(manifest.read_text(encoding="utf-8"))
    except (KeyError, OSError, UnicodeDecodeError, json.JSONDecodeError) as error:
        raise LiveCheckError("the managed test instance identity or manifest could not be verified") from error
    if not isinstance(manifest_data, dict):
        raise LiveCheckError("the managed test instance manifest has an unexpected format")

    data_directory = INSTANCE_DATA_ROOT / account
    require_real_directory(INSTANCE_DATA_ROOT, 0)
    require_real_directory(data_directory, identity.pw_uid, private=True)
    manifest_stat = manifest.lstat()
    if not stat.S_ISREG(manifest_stat.st_mode) or manifest_stat.st_uid != 0:
        raise LiveCheckError("the managed test instance manifest has an unexpected type or owner")

    state = run_command(["systemctl", "is-active", f"orm-instance@{account}.service"])
    if state.returncode != 3 or state.stdout.strip() != "inactive":
        raise LiveCheckError("the managed test instance service must be verifiably stopped")
    return account, identity, data_directory


def tree_digest(root: Path) -> tuple[str, int, int]:
    """Hash a bounded lstat-only tree; never follow links or print paths."""
    digest = hashlib.sha256()
    entries = 0
    total_bytes = 0
    pending = [root]
    while pending:
        directory = pending.pop()
        try:
            children = sorted(directory.iterdir(), key=lambda item: os.fsencode(item.name))
        except OSError as error:
            raise LiveCheckError("an ORM state directory could not be read") from error
        for child in children:
            try:
                info = child.lstat()
                relative = os.fsencode(child.relative_to(root).as_posix())
            except OSError as error:
                raise LiveCheckError("an ORM state entry changed during inspection") from error
            entries += 1
            if entries > MAX_TREE_ENTRIES:
                raise LiveCheckError("an ORM state tree exceeded the entry safety limit")
            kind = stat.S_IFMT(info.st_mode)
            digest.update(relative + b"\0")
            digest.update(f"{kind:o}:{stat.S_IMODE(info.st_mode):o}:{info.st_uid}:{info.st_gid}:{info.st_size}\0".encode())
            if stat.S_ISDIR(info.st_mode):
                pending.append(child)
            elif stat.S_ISREG(info.st_mode):
                total_bytes += info.st_size
                if total_bytes > MAX_TREE_BYTES:
                    raise LiveCheckError("an ORM state tree exceeded the byte safety limit")
                file_digest = hashlib.sha256()
                try:
                    with child.open("rb") as stream:
                        opened = os.fstat(stream.fileno())
                        if (opened.st_dev, opened.st_ino) != (info.st_dev, info.st_ino):
                            raise LiveCheckError("an ORM state file changed during inspection")
                        for block in iter(lambda: stream.read(1024 * 1024), b""):
                            file_digest.update(block)
                except OSError as error:
                    raise LiveCheckError("an ORM state file could not be read") from error
                digest.update(file_digest.digest())
            elif stat.S_ISLNK(info.st_mode):
                try:
                    digest.update(os.fsencode(os.readlink(child)))
                except OSError as error:
                    raise LiveCheckError("an ORM state link could not be read safely") from error
    return digest.hexdigest(), entries, total_bytes


def command_state(argv: list[str], allowed: set[str], runner=run_command) -> str:
    result = runner(argv)
    value = result.stdout.strip()
    if result.returncode not in (0, 1, 3, 4) or value not in allowed:
        raise LiveCheckError("a service state could not be verified")
    return value


def restore_unit_state(unit: str, active_before: str, enabled_before: str, runner=run_command) -> None:
    if active_before not in RESTORABLE_ACTIVE_STATES or enabled_before not in RESTORABLE_ENABLED_STATES:
        raise LiveCheckError("the captured service state is not safe to restore automatically")

    current_enabled = command_state(
        ["systemctl", "is-enabled", unit],
        {"enabled", "enabled-runtime", "disabled", "static", "indirect", "masked", "generated", "transient", "not-found"},
        runner,
    )
    if current_enabled != enabled_before:
        if enabled_before == "enabled":
            command = ["systemctl", "enable", unit]
        elif enabled_before == "enabled-runtime":
            command = ["systemctl", "enable", "--runtime", unit]
        else:
            command = ["systemctl", "disable", unit]
        if runner(command).returncode != 0:
            raise LiveCheckError("the prior unit enablement could not be restored")

    current_active = command_state(
        ["systemctl", "is-active", unit], {"active", "inactive", "failed", "unknown"}, runner
    )
    if current_active != active_before:
        command = ["systemctl", "start" if active_before == "active" else "stop", unit]
        if runner(command).returncode != 0:
            raise LiveCheckError("the prior unit activity could not be restored")

    final_enabled = command_state(
        ["systemctl", "is-enabled", unit],
        {"enabled", "enabled-runtime", "disabled", "static", "indirect", "masked", "generated", "transient", "not-found"},
        runner,
    )
    final_active = command_state(
        ["systemctl", "is-active", unit], {"active", "inactive", "failed", "unknown"}, runner
    )
    if final_enabled != enabled_before or final_active != active_before:
        raise LiveCheckError("the exact prior unit state could not be verified")


def restore_install_service_states(previous: dict[str, str], runner=run_command) -> None:
    for unit in INSTALL_MANAGED_UNITS:
        restore_unit_state(
            unit,
            previous[f"active:{unit}"],
            previous[f"enabled:{unit}"],
            runner,
        )

    # These oneshot services are not started by install.sh. Restore their
    # captured idle state in case a timer fired during the transaction.
    for unit in ("orm-provider-events.service", "orm-podman-metrics.service"):
        if previous[f"active:{unit}"] != "inactive":
            raise LiveCheckError("an ORM one-shot service was active before the test")
        current = command_state(
            ["systemctl", "is-active", unit], {"active", "inactive", "failed", "unknown"}, runner
        )
        if current == "active":
            if runner(["systemctl", "stop", unit]).returncode != 0:
                raise LiveCheckError("an ORM one-shot service could not be returned to its prior idle state")
            current = command_state(
                ["systemctl", "is-active", unit], {"active", "inactive", "failed", "unknown"}, runner
            )
        if current != "inactive":
            raise LiveCheckError("an ORM one-shot service did not return to its prior inactive state")


def validate_restorable_service_states(services: dict[str, str]) -> None:
    for unit in INSTALL_MANAGED_UNITS:
        if services.get(f"active:{unit}") not in RESTORABLE_ACTIVE_STATES \
                or services.get(f"enabled:{unit}") not in RESTORABLE_ENABLED_STATES:
            raise LiveCheckError("an ORM broker or timer has an unsupported state for safe reinstall")
    instance_units = [key for key in services if key.startswith("active:orm-instance@")]
    if len(instance_units) != 1 or services[instance_units[0]] != "inactive":
        raise LiveCheckError("the ORM instance must remain stopped during the uninstall test")
    for unit in ("orm-provider-events.service", "orm-podman-metrics.service"):
        if services.get(f"active:{unit}") != "inactive":
            raise LiveCheckError("an ORM one-shot service must be inactive during the uninstall test")


def self_test() -> None:
    checks = 0

    def assert_check(condition: bool, reason: str) -> None:
        nonlocal checks
        checks += 1
        if not condition:
            raise RuntimeError(reason)

    class FakeSystemd:
        def __init__(self) -> None:
            self.active = "active"
            self.enabled = "enabled"
            self.commands: list[list[str]] = []

        def __call__(self, argv: list[str], timeout: int = 30) -> subprocess.CompletedProcess[str]:
            self.commands.append(argv)
            if argv[:2] == ["systemctl", "is-active"]:
                value = self.active
            elif argv[:2] == ["systemctl", "is-enabled"]:
                value = self.enabled
            elif argv[1:3] == ["enable", "--runtime"]:
                self.enabled = "enabled-runtime"
                return subprocess.CompletedProcess(argv, 0, "", "")
            elif argv[1] == "enable":
                self.enabled = "enabled"
                return subprocess.CompletedProcess(argv, 0, "", "")
            elif argv[1] == "disable":
                self.enabled = "disabled"
                return subprocess.CompletedProcess(argv, 0, "", "")
            elif argv[1] == "start":
                self.active = "active"
                return subprocess.CompletedProcess(argv, 0, "", "")
            elif argv[1] == "stop":
                self.active = "inactive"
                return subprocess.CompletedProcess(argv, 0, "", "")
            else:
                raise AssertionError("unexpected fake systemd command")
            status = 0 if value in {"active", "enabled", "enabled-runtime"} else 3
            return subprocess.CompletedProcess(argv, status, value + "\n", "")

    for enabled in sorted(RESTORABLE_ENABLED_STATES):
        for active in sorted(RESTORABLE_ACTIVE_STATES):
            fake = FakeSystemd()
            restore_unit_state("orm-test.service", active, enabled, fake)
            assert_check(fake.active == active and fake.enabled == enabled,
                         "restore exact unit state combination")

    unchanged = FakeSystemd()
    restore_unit_state("orm-test.service", "active", "enabled", unchanged)
    assert_check(not any(command[1] in {"enable", "disable", "start", "stop"}
                         for command in unchanged.commands), "avoid changing already-correct unit state")

    unsupported = FakeSystemd()
    try:
        restore_unit_state("orm-test.service", "failed", "enabled", unsupported)
    except LiveCheckError:
        rejected = True
    else:
        rejected = False
    assert_check(rejected and not unsupported.commands, "reject unsupported prior state before systemd I/O")

    if os.name == "posix":
        try:
            run_lifecycle_command(
                ["bash", "-c", "trap 'exit 130' INT TERM; while :; do sleep 0.1; done"],
                timeout=0.1,
            )
        except LifecycleCommandTimeout:
            interrupted = True
        else:
            interrupted = False
        assert_check(interrupted, "interrupt and reap a timed-out lifecycle process group")

    print(f"PASS: live populated-data uninstall state-restoration checks ({checks} assertions)")


def system_state(instance_account: str) -> dict[str, str]:
    units = (
        "orm-broker.service",
        "orm-provider-events.timer",
        "orm-podman-metrics.timer",
        f"orm-instance@{instance_account}.service",
    )
    state: dict[str, str] = {}
    for unit in units:
        state[f"active:{unit}"] = command_state(
            ["systemctl", "is-active", unit], {"active", "inactive", "failed", "unknown"}
        )
        state[f"enabled:{unit}"] = command_state(
            ["systemctl", "is-enabled", unit],
            {"enabled", "enabled-runtime", "disabled", "static", "indirect", "masked", "generated", "transient", "not-found"},
        )
    for unit in ("orm-provider-events.service", "orm-podman-metrics.service"):
        state[f"active:{unit}"] = command_state(
            ["systemctl", "is-active", unit], {"active", "inactive", "failed", "unknown"}
        )
    return state


def snapshot(instance_account: str) -> dict[str, Any]:
    source_version = (REPO_ROOT / "VERSION").read_text(encoding="utf-8").strip()
    try:
        installed_version = (CPANEL_ORM_ROOT / "VERSION").read_text(encoding="utf-8").strip()
    except OSError as error:
        raise LiveCheckError("the installed ORM version could not be read") from error
    if source_version != installed_version:
        raise LiveCheckError("the installed ORM version differs from this source tree")

    source_integrity_and_hook_preflight()
    return {
        "version": source_version,
        **instance_data_snapshot(),
        "services": system_state(instance_account),
    }


def instance_data_snapshot() -> dict[str, tuple[str, int, int]]:
    etc_digest, etc_entries, etc_bytes = tree_digest(INSTANCE_ROOT)
    data_digest, data_entries, data_bytes = tree_digest(INSTANCE_DATA_ROOT)
    return {
        "etc_tree": (etc_digest, etc_entries, etc_bytes),
        "data_tree": (data_digest, data_entries, data_bytes),
    }


def require_package_absent() -> None:
    script = r"""
source "$1" || exit 20
orm_installation_is_absent || exit 21
status=0
orm_account_create_hook_state || status=$?
[[ "$status" -eq 1 ]] || exit 22
"""
    result = run_command(["bash", "-c", script, "orm-live-uninstall-check", str(LIBRARY)])
    if result.returncode != 0:
        raise LiveCheckError("the ORM control plane or account-create hook remained after uninstall")


def package_state() -> str:
    """Classify installed, absent, and ambiguous states without printing host data."""
    script = r"""
source "$1" || exit 20
if orm_installation_matches_current_package; then
    printf 'installed\n'
elif orm_installation_is_absent; then
    printf 'absent\n'
else
    printf 'inconsistent\n'
fi
"""
    result = run_command(["bash", "-c", script, "orm-live-package-state", str(LIBRARY)])
    if result.returncode != 0 or result.stdout.strip() not in {"installed", "absent", "inconsistent"}:
        raise LiveCheckError("the ORM package state could not be safely classified after uninstall")
    return result.stdout.strip()


def create_sentinel(directory: Path, identity: pwd.struct_passwd) -> tuple[Path, tuple[int, int], str]:
    token = secrets.token_hex(12)
    sentinel = directory / f"{SENTINEL_PREFIX}{token}"
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
    created_inode: tuple[int, int] | None = None
    try:
        descriptor = os.open(sentinel, flags, 0o600)
        try:
            created = os.fstat(descriptor)
            created_inode = (created.st_dev, created.st_ino)
            os.fchown(descriptor, identity.pw_uid, identity.pw_gid)
            os.fchmod(descriptor, 0o600)
            with os.fdopen(descriptor, "wb", closefd=False) as stream:
                stream.write(SENTINEL_CONTENT)
                stream.flush()
                os.fsync(stream.fileno())
            info = os.fstat(descriptor)
        finally:
            os.close(descriptor)
    except OSError as error:
        # The file may already exist if a later ownership/mode/write operation
        # failed. Remove it only when this process can still prove it is the
        # regular file created by the exclusive open above.
        try:
            info = sentinel.lstat()
            if created_inode == (info.st_dev, info.st_ino) and stat.S_ISREG(info.st_mode):
                sentinel.unlink()
        except OSError:
            pass
        raise LiveCheckError("the synthetic data sentinel could not be created safely") from error
    return sentinel, (info.st_dev, info.st_ino), hashlib.sha256(SENTINEL_CONTENT).hexdigest()


def verify_sentinel(
    sentinel: Path,
    identity: pwd.struct_passwd,
    inode: tuple[int, int],
    expected_digest: str,
) -> None:
    try:
        info = sentinel.lstat()
        if not stat.S_ISREG(info.st_mode) or stat.S_IMODE(info.st_mode) != 0o600 \
                or info.st_uid != identity.pw_uid or info.st_gid != identity.pw_gid \
                or (info.st_dev, info.st_ino) != inode:
            raise LiveCheckError("the synthetic sentinel identity or permissions changed")
        content_digest = hashlib.sha256(sentinel.read_bytes()).hexdigest()
    except OSError as error:
        raise LiveCheckError("the synthetic sentinel could not be verified") from error
    if content_digest != expected_digest:
        raise LiveCheckError("the synthetic sentinel contents changed")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--self-test", action="store_true", help="run offline service-state restoration checks")
    mode.add_argument("--preflight", action="store_true", help="verify source parity and stopped-instance prerequisites without mutation")
    mode.add_argument(
        "--confirm-live-operation",
        action="store_true",
        help="confirm the populated-data uninstall check on a disposable host",
    )
    parser.add_argument(
        "--leave-uninstalled",
        action="store_true",
        help="leave ORM uninstalled after the verified check (default: reinstall exact source and restore prior service states)",
    )
    args = parser.parse_args()
    if args.self_test:
        self_test()
        return 0
    if args.leave_uninstalled and not args.confirm_live_operation:
        parser.error("--leave-uninstalled requires --confirm-live-operation")
    if not args.confirm_live_operation:
        if not args.preflight:
            parser.error("pass --preflight or --confirm-live-operation")
    if os.name != "posix" or not sys.platform.startswith("linux") or os.geteuid() != 0:
        print("Live package data preservation check requires root on Linux.", file=sys.stderr)
        return 2
    if not CPANEL_USERS_ROOT.is_dir() or not Path("/usr/local/cpanel/bin/whmapi1").is_file():
        print("Live package data preservation check requires a cPanel & WHM host.", file=sys.stderr)
        return 2
    if not (LIBRARY.is_file() and INSTALL.is_file() and UNINSTALL.is_file()):
        print("Live package data preservation check requires the ORM source package.", file=sys.stderr)
        return 2

    if args.preflight:
        try:
            test_account, _, _ = locate_stopped_instance()
            before = snapshot(test_account)
            validate_restorable_service_states(before["services"])
        except LiveCheckError as error:
            print(f"Live package data preservation preflight failed: {error}.", file=sys.stderr)
            return 1
        except Exception as error:
            print(f"Live package data preservation preflight failed ({type(error).__name__}).", file=sys.stderr)
            return 1
        print("PASS: exact source parity, one stopped ORM instance, and restorable service states; no changes made")
        return 0

    sentinel: Path | None = None
    sentinel_inode: tuple[int, int] | None = None
    sentinel_digest: str | None = None
    expected_sentinel_snapshot: dict[str, Any] | None = None
    base_instance_snapshot: dict[str, tuple[str, int, int]] | None = None
    expected_instance_snapshot: dict[str, tuple[str, int, int]] | None = None
    identity: pwd.struct_passwd | None = None
    test_account = ""
    outcome = "failed"
    cleanup_ok = True
    uninstall_attempted = False
    leave_uninstalled = args.leave_uninstalled
    try:
        test_account, identity, data_directory = locate_stopped_instance()
        base_instance_snapshot = instance_data_snapshot()
        before = snapshot(test_account)
        validate_restorable_service_states(before["services"])
        sentinel, sentinel_inode, sentinel_digest = create_sentinel(data_directory, identity)
        verify_sentinel(sentinel, identity, sentinel_inode, sentinel_digest)
        expected_sentinel_snapshot = snapshot(test_account)
        validate_restorable_service_states(expected_sentinel_snapshot["services"])
        expected_instance_snapshot = instance_data_snapshot()

        install_result = run_lifecycle_command(["bash", str(INSTALL)], timeout=90)
        if install_result.returncode != 0 or IDEMPOTENT_INSTALL_MARKER not in install_result.stdout:
            raise LiveCheckError("the exact-source install did not take its idempotent path")
        if snapshot(test_account) != expected_sentinel_snapshot:
            raise LiveCheckError("idempotent install changed captured instance or service state")

        uninstall_attempted = True
        uninstall_result = run_lifecycle_command(["bash", str(UNINSTALL)], timeout=90)
        if uninstall_result.returncode != 0:
            raise LiveCheckError("data-preserving uninstall did not complete successfully")
        require_package_absent()
        verify_sentinel(sentinel, identity, sentinel_inode, sentinel_digest)
        if instance_data_snapshot() != expected_instance_snapshot:
            raise LiveCheckError("successful uninstall changed the captured instance metadata or data trees")
        outcome = "passed"
    except LiveCheckError as error:
        print(f"Live package data preservation check failed: {error}.", file=sys.stderr)
    except Exception as error:  # Never echo raw host paths, account data, or command output.
        print(f"Live package data preservation check failed ({type(error).__name__}).", file=sys.stderr)
    finally:
        should_restore_package = uninstall_attempted and expected_sentinel_snapshot is not None \
            and (not leave_uninstalled or outcome != "passed")
        if should_restore_package:
            try:
                state = package_state()
                if state == "inconsistent":
                    raise LiveCheckError("the interrupted uninstall left an ambiguous package state")
                install_result = run_lifecycle_command(["bash", str(INSTALL)], timeout=120)
                if install_result.returncode != 0:
                    raise LiveCheckError("the exact-source reinstall after uninstall failed")
                restore_install_service_states(expected_sentinel_snapshot["services"])
                if snapshot(test_account) != expected_sentinel_snapshot:
                    raise LiveCheckError("reinstall did not restore the captured package, instance, and service state")
            except Exception:
                cleanup_ok = False
                print("Automatic ORM reinstall or service-state restoration failed; manual host recovery is required.", file=sys.stderr)
        if sentinel is not None and identity is not None and sentinel_inode is not None and sentinel_digest is not None:
            try:
                verify_sentinel(sentinel, identity, sentinel_inode, sentinel_digest)
                sentinel.unlink()
            except Exception:
                cleanup_ok = False
        if base_instance_snapshot is not None:
            try:
                if instance_data_snapshot() != base_instance_snapshot:
                    cleanup_ok = False
            except Exception:
                cleanup_ok = False

    if not cleanup_ok:
        print("Live package data guard cleanup or original-state verification failed; manual review is required.", file=sys.stderr)
        return 1
    if outcome != "passed":
        return 1
    print("Live cPanel package lifecycle passed: install was idempotent; uninstall removed the ORM control plane and preserved populated instance metadata and data.")
    print("The test-owned synthetic sentinel was removed, and the original instance metadata/data trees were restored.")
    if leave_uninstalled:
        print("ORM remains uninstalled by explicit request. This validates instance filesystem preservation, not Redis keyspace or Podman-baseline preservation.")
    else:
        print("The exact source package and captured broker/timer states were restored. This validates instance filesystem preservation, not Redis keyspace or Podman-baseline preservation.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
