#!/usr/bin/env python3
# Recover a crash-interrupted ORM legacy bridge upgrade.

from __future__ import annotations

import argparse
import fcntl
import hashlib
import os
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
HEADER = "orm-legacy-upgrade-transaction-v1"
DEFAULT_STATE = Path("/var/cpanel/orm/updates")
ID = re.compile(r"legacy-upgrade\.[A-Za-z0-9]{8}\Z")
CLEANUP_ID = re.compile(r"\.cleanup-legacy-upgrade\.[A-Za-z0-9]{8}-[1-9][0-9]*-(?:[0-9]{1,10}|[a-f0-9]{16})\Z")
DIGEST = re.compile(r"[a-f0-9]{64}\Z")
META_KEYS = {
    "phase", "baseline", "appconfig_before", "appconfig_candidate",
    "appconfig_registration_before", "cpanel_before_archive", "cpanel_candidate_archive",
    "manifest_before_present", "manifest_before_digest", "manifest_candidate_digest",
    "broker_socket_before_identity", "broker_socket_quarantine_path",
    "broker_enabled_before", "broker_active_before",
    "events_timer_enabled_before", "events_timer_active_before",
    "events_service_enabled_before", "events_service_active_before",
    "podman_timer_enabled_before", "podman_timer_active_before",
    "podman_service_enabled_before", "podman_service_active_before",
}
RUNTIME_ALLOWLIST = {
    "/etc/orm-instances", "/var/lib/orm-instances", "/var/lib/orm-events",
    "/var/lib/orm-events/outbox", "/etc/orm-provider-events.json",
}


def fail(message):
    raise RuntimeError(message)


def run(argv, capture=True):
    result = subprocess.run(argv, text=True, stdout=subprocess.PIPE if capture else None,
                            stderr=subprocess.PIPE if capture else None, check=False)
    if result.returncode:
        detail = (result.stderr or "").strip() if capture else ""
        fail(detail or f"command failed: {Path(argv[0]).name}")
    return result.stdout.strip() if capture else ""


def digest(path):
    h = hashlib.sha256()
    with Path(path).open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def require_file(path, mode):
    info = Path(path).lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_nlink != 1 \
            or stat.S_IMODE(info.st_mode) != mode:
        fail(f"unsafe recovery file: {Path(path).name}")


def require_dir(path, mode):
    info = Path(path).lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0 or stat.S_IMODE(info.st_mode) != mode:
        fail("recovery directory is unsafe")


def require_root_owned_parent_chain(path):
    current = Path(path).parent
    while True:
        info = current.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0:
            fail("package target parent is unsafe")
        permissions = stat.S_IMODE(info.st_mode)
        if permissions & 0o022 and not permissions & stat.S_ISVTX:
            fail("package target parent is writable by non-root users")
        if current == current.parent:
            return
        current = current.parent


def require_root_owned_existing_parent_chain(path):
    current = Path(path).parent
    while True:
        try:
            info = current.lstat()
        except FileNotFoundError:
            if current == current.parent:
                fail("package target parent is unsafe")
            current = current.parent
            continue
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0:
            fail("package target parent is unsafe")
        permissions = stat.S_IMODE(info.st_mode)
        if permissions & 0o022 and not permissions & stat.S_ISVTX:
            fail("package target parent is writable by non-root users")
        if current == current.parent:
            return
        current = current.parent


def fsync(path):
    fd = os.open(path, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def atomic_restore(snapshot, target, mode):
    target = Path(target)
    fd, name = tempfile.mkstemp(prefix=".orm-legacy-recovery.", dir=target.parent)
    os.close(fd)
    temporary = Path(name)
    try:
        shutil.copyfile(snapshot, temporary)
        os.chown(temporary, 0, 0)
        os.chmod(temporary, mode)
        fsync(temporary)
        os.replace(temporary, target)
        fsync(target.parent)
    finally:
        temporary.unlink(missing_ok=True)


def write_recovery_checkpoint(workspace, state):
    journal = workspace / "journal"
    temporary = workspace / ".journal-next"
    require_file(journal, 0o600)
    if temporary.exists() or temporary.is_symlink():
        require_file(temporary, 0o600)
        if temporary.stat().st_size > 131072:
            fail("interrupted journal write exceeds its size limit")
        temporary.unlink()
    lines = journal.read_text(encoding="utf-8").splitlines()
    lines = [line for line in lines if not line.startswith("recovery_appconfig|")]
    payload = ("\n".join(lines) + f"\nrecovery_appconfig|{state}\n").encode("utf-8")
    if len(payload) > 131072:
        fail("recovery journal exceeds its size limit")
    fd = os.open(temporary, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    try:
        os.fchown(fd, 0, 0)
        with os.fdopen(fd, "wb", closefd=False) as stream:
            stream.write(payload)
            stream.flush()
            os.fsync(stream.fileno())
    finally:
        os.close(fd)
    os.replace(temporary, journal)
    fsync(workspace)


def parse_journal(workspace):
    require_dir(workspace, 0o700)
    allowed = {"backup", "candidate", "journal", ".journal-next", ".appconfig-source-next",
               "recovery-appconfig-source", "runtime-paths",
               "runtime-before", "cpanel-current.tar.gz", "cpanel-identity-v1.tar.gz",
               "cpanel-managed-v1.tar.gz"}
    for entry in workspace.iterdir():
        if entry.is_symlink() or entry.name not in allowed:
            fail("transaction contains an unknown or unsafe entry")
        if entry.is_file():
            require_file(entry, 0o600)
        elif not entry.is_dir() or entry.name not in {"backup", "candidate"}:
            fail("transaction contains an unexpected directory")
    journal = workspace / "journal"
    require_file(journal, 0o600)
    if journal.stat().st_size > 131072:
        fail("journal exceeds its size limit")
    lines = journal.read_text(encoding="utf-8").splitlines()
    if not lines or lines[0] != HEADER:
        fail("journal format is unsupported")
    if lines[1:] == ["phase|snapshotting"]:
        for directory in (workspace / "backup", workspace / "candidate"):
            if not directory.exists():
                continue
            require_dir(directory, 0o700)
            for entry in directory.iterdir():
                if entry.is_symlink() or entry.is_dir() or not re.fullmatch(r"[a-z][a-z0-9_-]{0,63}", entry.name):
                    fail("snapshot workspace contains an unknown entry")
                require_file(entry, 0o600)
        return {"phase": "snapshotting"}, {}, {
            "before_runtime": {}, "runtime_created": {}, "prior_dirs": set(), "created_dirs": {}
        }
    require_dir(workspace / "backup", 0o700)
    require_dir(workspace / "candidate", 0o700)
    meta, files = {}, {}
    extra = {"before_runtime": {}, "runtime_created": {}, "prior_dirs": set(), "created_dirs": {}}
    for line in lines[1:]:
        fields = line.split("|")
        tag = fields[0]
        if tag in META_KEYS:
            if len(fields) != 2 or tag in meta:
                fail(f"malformed journal field: {tag}")
            meta[tag] = fields[1]
        elif tag == "file":
            if len(fields) != 8:
                fail("malformed file record")
            _, key, target, present, old_mode, old_hash, new_mode, new_hash = fields
            if key in files or not re.fullmatch(r"[a-z_]+", key):
                fail("duplicate or invalid package file key")
            files[key] = dict(target=target, present=present, old_mode=old_mode,
                              old_hash=old_hash, new_mode=new_mode, new_hash=new_hash)
        elif tag == "runtime_before" and len(fields) == 3:
            _, path, state = fields
            if path in extra["before_runtime"] or state not in {"present", "absent"}:
                fail("malformed runtime baseline")
            extra["before_runtime"][path] = state
        elif tag == "runtime_created" and len(fields) == 4:
            _, kind, path, identity = fields
            if path in extra["runtime_created"]:
                fail("duplicate runtime created path")
            extra["runtime_created"][path] = (kind, identity)
        elif tag == "package_dir_before" and len(fields) == 2:
            extra["prior_dirs"].add(fields[1])
        elif tag == "package_dir_created" and len(fields) == 3:
            extra["created_dirs"][fields[1]] = fields[2]
        elif tag == "recovery_appconfig" and len(fields) == 2 and "recovery_appconfig" not in extra:
            extra["recovery_appconfig"] = fields[1]
        else:
            fail("unknown journal record")
    if set(meta) != META_KEYS:
        fail("journal fields are incomplete")
    for sidecar in (workspace / "runtime-paths", workspace / "runtime-before",
                    workspace / "backup" / "managed-directory-inventory-v1",
                    workspace / "backup" / "managed-directory-created-v1"):
        require_file(sidecar, 0o600)
    sidecar_runtime = {}
    for line in (workspace / "runtime-paths").read_text(encoding="utf-8").splitlines():
        fields = line.split("|")
        if len(fields) != 3 or fields[1] in sidecar_runtime:
            fail("runtime identity sidecar is malformed")
        sidecar_runtime[fields[1]] = (fields[0], fields[2])
    if extra["runtime_created"] and any(sidecar_runtime.get(path) != value
                                        for path, value in extra["runtime_created"].items()):
        fail("runtime identity journal differs from its sidecar")
    extra["runtime_created"].update(sidecar_runtime)
    sidecar_before = {}
    for line in (workspace / "runtime-before").read_text(encoding="utf-8").splitlines():
        fields = line.split("|")
        if len(fields) != 2 or fields[0] in sidecar_before or fields[1] not in {"present", "absent"}:
            fail("runtime baseline sidecar is malformed")
        sidecar_before[fields[0]] = fields[1]
    if extra["before_runtime"] and extra["before_runtime"] != sidecar_before:
        fail("runtime baseline journal differs from its sidecar")
    extra["before_runtime"] = sidecar_before
    sidecar_prior_dirs = set((workspace / "backup" / "managed-directory-inventory-v1")
                             .read_text(encoding="utf-8").splitlines())
    sidecar_created_dirs = {}
    for line in (workspace / "backup" / "managed-directory-created-v1").read_text(encoding="utf-8").splitlines():
        fields = line.split("|")
        if len(fields) != 2 or fields[0] in sidecar_created_dirs:
            fail("package directory identity sidecar is malformed")
        sidecar_created_dirs[fields[0]] = fields[1]
    if extra["prior_dirs"] and extra["prior_dirs"] != sidecar_prior_dirs:
        fail("package directory baseline differs from its sidecar")
    if extra["created_dirs"] and any(sidecar_created_dirs.get(path) != identity
                                      for path, identity in extra["created_dirs"].items()):
        fail("created package directory journal differs from its sidecar")
    extra["prior_dirs"] = sidecar_prior_dirs
    extra["created_dirs"].update(sidecar_created_dirs)
    if meta["baseline"] not in {"identity", "managed"}:
        fail("journal baseline is invalid")
    if extra.get("recovery_appconfig", "not_started") not in {"not_started", "restart_pending", "done"}:
        fail("AppConfig recovery checkpoint is invalid")
    if meta["phase"] not in {
        "prepared", "runtime_preparing", "runtime_prepared", "broker_draining",
        "broker_socket_quarantining", "broker_stopped", "installing_cpanel_candidate",
        "cpanel_candidate_installed", "installing_package_files", "package_files_installed",
        "manifest_writing", "manifest_written", "systemd_reloaded", "broker_starting",
        "broker_started", "appconfig_preserved", "enabling_provider_events_timer",
        "provider_events_timer_enabled", "enabling_podman_metrics_timer",
        "podman_metrics_timer_enabled", "validated", "complete", "rolled_back",
        "rolling_back", "recovery_required",
    }:
        fail("journal phase is unsupported")
    for field in ("appconfig_before", "appconfig_candidate", "cpanel_before_archive",
                  "cpanel_candidate_archive", "manifest_candidate_digest"):
        if not DIGEST.fullmatch(meta[field]):
            fail("journal digest is malformed")
    if meta["appconfig_registration_before"] != "registered":
        fail("unknown AppConfig baseline registration")
    if meta["broker_socket_quarantine_path"] == "absent":
        if meta["broker_socket_before_identity"] != "absent":
            fail("broker socket baseline is inconsistent")
    elif not re.fullmatch(r"[0-9]+:[0-9]+:0:666", meta["broker_socket_before_identity"]):
        fail("broker socket identity is malformed")
    elif meta["broker_active_before"] != "active":
        fail("inactive broker has a socket quarantine record")
    if meta["manifest_before_present"] not in {"0", "1"} \
            or (meta["manifest_before_present"] == "0" and meta["manifest_before_digest"] != "absent") \
            or (meta["manifest_before_present"] == "1" and not DIGEST.fullmatch(meta["manifest_before_digest"])):
        fail("manifest baseline is inconsistent")
    for field in ("broker_enabled_before", "events_timer_enabled_before", "events_service_enabled_before",
                  "podman_timer_enabled_before", "podman_service_enabled_before"):
        if meta[field] not in {"enabled", "enabled-runtime", "disabled", "static", "indirect",
                               "masked", "masked-runtime", "linked", "linked-runtime", "alias", "not-found"}:
            fail("unknown service enabled-state")
    for field in ("broker_active_before", "events_timer_active_before", "events_service_active_before",
                  "podman_timer_active_before", "podman_service_active_before"):
        allowed = {"active", "inactive"} if field == "broker_active_before" else {
            "active", "inactive", "failed", "unknown", "not-found"}
        if meta[field] not in allowed:
            fail("unknown service active-state")
    for kind, identity in extra["runtime_created"].values():
        valid_identity = (re.fullmatch(r"[0-9]+:[0-9]+:0:711", identity) if kind == "instance"
                          else re.fullmatch(r"[0-9]+:[0-9]+", identity)
                          if kind in {"provider_directory", "provider_config", "provider_temporary", "package_temporary"} else None)
        if not valid_identity:
            fail("created runtime path kind or identity is malformed")
    return meta, files, extra


def package_map(test_root):
    command = f"source {shlex.quote(str(REPO / 'packaging' / 'lib.sh'))}"
    if test_root:
        cpanel = test_root / "cpanel"
        overrides = {
            "ORM_CPANEL_ROOT": cpanel,
            "ORM_CPanel_THEME": "jupiter",
            "ORM_CPanel_LIVE": cpanel / "base/frontend/jupiter/orm",
            "ORM_WHM_CGI": cpanel / "whostmgr/docroot/cgi",
            "ORM_WHM_ICONS": cpanel / "whostmgr/docroot/addon_plugins",
            "ORM_3RDPARTY": cpanel / "3rdparty/orm",
            "ORM_INSTALL_MANIFEST": cpanel / "3rdparty/orm/install-manifest",
            "ORM_BROKER_BIN": cpanel / "3rdparty/orm/bin/orm-broker.pl",
            "ORM_BROKER_LIB": cpanel / "3rdparty/orm/lib/Orm/Broker",
            "ORM_BROKER_UNIT": test_root / "etc/systemd/system/orm-broker.service",
            "ORM_INSTANCE_ROOT": test_root / "etc/orm-instances",
            "ORM_INSTANCE_DATA": test_root / "var/lib/orm-instances",
            "ORM_INSTANCE_UNIT": test_root / "etc/systemd/system/orm-instance@.service",
            "ORM_INSTANCE_LAUNCHER": cpanel / "3rdparty/orm/bin/orm-instance-launcher",
            "ORM_METRICS_COLLECTOR": cpanel / "3rdparty/orm/bin/orm-metrics-collect.pl",
            "ORM_METRICS_SERVICE": test_root / "etc/systemd/system/orm-metrics-collect@.service",
            "ORM_METRICS_TIMER": test_root / "etc/systemd/system/orm-metrics-collect@.timer",
            "ORM_PROVIDER_EVENTS_CONFIG": test_root / "etc/orm-provider-events.json",
            "ORM_PROVIDER_EVENTS_ROOT": test_root / "var/lib/orm-events",
            "ORM_PROVIDER_EVENTS_OUTBOX": test_root / "var/lib/orm-events/outbox",
            "ORM_PROVIDER_EVENTS_SERVICE": test_root / "etc/systemd/system/orm-provider-events.service",
            "ORM_PROVIDER_EVENTS_TIMER": test_root / "etc/systemd/system/orm-provider-events.timer",
            "ORM_PODMAN_METRICS_SERVICE": test_root / "etc/systemd/system/orm-podman-metrics.service",
            "ORM_PODMAN_METRICS_TIMER": test_root / "etc/systemd/system/orm-podman-metrics.timer",
            "ORM_APPCONFIG": test_root / "var/cpanel/apps/open_redis_manager.conf",
        }
        command += "\n" + "\n".join(f"{key}={shlex.quote(str(value))}" for key, value in overrides.items())
    command += "\norm_package_file_map"
    output = run(["/bin/bash", "-c", command])
    result = {}
    for line in output.splitlines():
        key, source, target, mode = line.split("|")
        target_path = Path(target)
        if test_root:
            try:
                target_path.relative_to(test_root)
            except ValueError:
                target_path = test_root / target_path.relative_to("/")
        result[key] = (Path(source), target_path, int(mode, 8))
    return result


def mapped(test_root, path):
    path = Path(path)
    if not test_root:
        return path
    try:
        path.relative_to(test_root)
        return path
    except ValueError:
        return test_root / str(path).lstrip("/")


def logical_path(path, test_root):
    path = Path(path)
    if test_root:
        try:
            return "/" + str(path.relative_to(test_root))
        except ValueError:
            pass
    return str(path)


def command(test_root, real, mock=None):
    if test_root and mock:
        return str(test_root / mock)
    return str(mapped(test_root, real))


def verify_jupiter_registration(test_root):
    dynamicui = (test_root / "cpanel/base/frontend/jupiter/dynamicui" if test_root else
                 Path("/usr/local/cpanel/base/frontend/jupiter/dynamicui"))
    expected = {
        "dynamicui_open_redis_manager.conf": {
            "description": "$LANG{'Open Redis Manager'}", "feature": "open_redis_manager",
            "file": "open_redis_manager", "group": "orm_cache_control", "height": "48",
            "imgtype": "icon", "itemdesc": "$LANG{'Open Redis Manager'}", "itemorder": "1",
            "subtype": "img", "type": "image", "url": "orm/index.live.php", "width": "48",
        },
        "dynamicui_group_orm_cache_control.conf": {
            "description": "$LANG{'Open Redis Manager'}", "file": "group_orm_cache_control",
            "group": "orm_cache_control", "groupdesc": "$LANG{'Open Redis Manager'}",
            "grouporder": "75", "height": "32", "imgtype": "icon", "subtype": "img",
            "type": "image", "width": "32",
        },
    }
    for filename, values in expected.items():
        path = dynamicui / filename
        require_root_owned_parent_chain(path)
        try:
            info = path.lstat()
        except OSError:
            fail("Jupiter plugin registration is missing")
        if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_nlink != 1 \
                or stat.S_IMODE(info.st_mode) != 0o644 or info.st_size > 16384:
            fail("Jupiter plugin registration has unsafe metadata")
        try:
            content = path.read_text(encoding="utf-8")
        except (OSError, UnicodeError):
            fail("Jupiter plugin registration is unreadable")
        parsed = {}
        for field in content.strip().split(","):
            if field.count("=>") != 1:
                fail("Jupiter plugin registration has a malformed field")
            key, value = (part.strip() for part in field.split("=>", 1))
            if not key or not value or key in parsed:
                fail("Jupiter plugin registration has an empty or duplicate field")
            parsed[key] = value
        if parsed != values:
            fail("Jupiter plugin registration does not exactly match ORM's fixed feature records")


def sync_jupiter_registration(test_root):
    dynamicui = (test_root / "cpanel/base/frontend/jupiter/dynamicui" if test_root else
                 Path("/usr/local/cpanel/base/frontend/jupiter/dynamicui"))
    for filename in ("dynamicui_open_redis_manager.conf", "dynamicui_group_orm_cache_control.conf"):
        fsync(dynamicui / filename)
    fsync(dynamicui)


def retire_workspace(workspace, state_root, test_root=None):
    workspace = Path(workspace)
    state_root = Path(state_root)
    if workspace.parent != state_root or not ID.fullmatch(workspace.name):
        fail("transaction retirement path is invalid")
    require_dir(workspace, 0o700)
    tombstone = state_root / f".cleanup-{workspace.name}-{os.getpid()}-{os.urandom(8).hex()}"
    if tombstone.exists() or tombstone.is_symlink():
        fail("transaction cleanup tombstone already exists")
    os.rename(workspace, tombstone)
    fsync(state_root)
    if test_root is not None and os.environ.get("ORM_TEST_UPGRADE_RETIRE_INTERRUPT_AFTER_RENAME") == "1":
        os._exit(86)
    require_dir(tombstone, 0o700)
    try:
        shutil.rmtree(tombstone)
    except OSError as error:
        print(f"ORM legacy recovery: transaction was retired; hidden cleanup is pending ({error.__class__.__name__}).",
              file=sys.stderr)
        return False
    fsync(state_root)
    return True


def cleanup_retired_tombstones(state_root):
    state_root = Path(state_root)
    removed = 0
    for entry in os.scandir(state_root):
        if not CLEANUP_ID.fullmatch(entry.name):
            continue
        path = Path(entry.path)
        try:
            root_info = path.lstat()
        except OSError:
            continue
        if not stat.S_ISDIR(root_info.st_mode) or root_info.st_uid != 0 \
                or stat.S_IMODE(root_info.st_mode) != 0o700:
            print("ORM legacy recovery: ignored an unsafe retired cleanup tombstone.", file=sys.stderr)
            continue
        device = root_info.st_dev

        def safe_tree(current):
            info = current.lstat()
            if info.st_dev != device or info.st_uid != 0:
                return False
            permissions = stat.S_IMODE(info.st_mode)
            if permissions & 0o022 or permissions & 0o7000:
                return False
            if stat.S_ISDIR(info.st_mode):
                if permissions & 0o700 != 0o700:
                    return False
                return all(safe_tree(Path(child.path)) for child in os.scandir(current))
            return stat.S_ISREG(info.st_mode) and info.st_nlink == 1

        try:
            if not safe_tree(path):
                print("ORM legacy recovery: ignored an unsafe retired cleanup tombstone.", file=sys.stderr)
                continue
            shutil.rmtree(path)
            removed += 1
        except OSError:
            print("ORM legacy recovery: a retired cleanup tombstone remains for later cleanup.", file=sys.stderr)
    if removed:
        fsync(state_root)
        print(f"Removed {removed} verified retired upgrade cleanup tombstone(s).")
    return removed


def unit_state(systemctl, verb, unit):
    value = run([systemctl, verb, unit])
    if not value:
        fail(f"cannot determine {verb} state for {unit}")
    return value


def stop_unit(systemctl, unit):
    active = unit_state(systemctl, "is-active", unit)
    if active == "active":
        run([systemctl, "stop", unit])
        if unit_state(systemctl, "is-active", unit) not in {"inactive", "failed", "not-found"}:
            fail(f"could not confirm {unit} stopped")
    elif active not in {"inactive", "failed", "not-found"}:
        fail(f"unknown active state for {unit}")


def restore_unit(systemctl, unit, want_enabled, want_active):
    enabled = unit_state(systemctl, "is-enabled", unit)
    if want_enabled == "enabled":
        if enabled == "enabled-runtime":
            run([systemctl, "enable", unit])
        elif enabled == "disabled":
            run([systemctl, "enable", unit])
        elif enabled != "enabled":
            fail(f"unknown enabled state for {unit}")
    elif want_enabled == "enabled-runtime":
        if enabled == "enabled":
            run([systemctl, "disable", unit])
            enabled = unit_state(systemctl, "is-enabled", unit)
        if enabled == "disabled":
            run([systemctl, "enable", "--runtime", unit])
        elif enabled != "enabled-runtime":
            fail(f"unknown enabled state for {unit}")
    elif want_enabled == "disabled":
        if enabled == "enabled":
            run([systemctl, "disable", unit])
            enabled = unit_state(systemctl, "is-enabled", unit)
        if enabled == "enabled-runtime":
            run([systemctl, "disable", "--runtime", unit])
        elif enabled != "disabled":
            fail(f"unknown enabled state for {unit}")
    elif enabled != want_enabled:
        fail(f"unknown enabled state for {unit}")
    if unit_state(systemctl, "is-enabled", unit) != want_enabled:
        fail(f"could not restore exact enabled state for {unit}")
    active = unit_state(systemctl, "is-active", unit)
    if want_active == "active":
        if enabled == "not-found":
            fail(f"cannot restore missing unit {unit}")
        if active != "active":
            run([systemctl, "start", unit])
        if unit_state(systemctl, "is-active", unit) != "active":
            fail(f"could not restore active state for {unit}")
    elif want_active in {"inactive", "failed"}:
        if active == "active":
            run([systemctl, "stop", unit])
        if unit_state(systemctl, "is-active", unit) not in {"inactive", "failed", "not-found"}:
            fail(f"could not restore inactive state for {unit}")
    elif active != want_active:
        fail(f"unknown active state for {unit}")


def recover(workspace, state_root, meta, files, extra, test_root, preview=False):
    if meta["phase"] == "snapshotting":
        if preview:
            print(f"Validated pre-mutation snapshot workspace {workspace.name}; no files changed.")
        else:
            retired = retire_workspace(workspace, state_root, test_root)
            if retired:
                print(f"Removed the pre-mutation snapshot workspace {workspace.name}.")
            else:
                print(f"Retired the pre-mutation snapshot workspace {workspace.name}; cleanup is pending.")
        return
    mapping = package_map(test_root)
    if set(mapping) != set(files):
        fail("journal inventory differs from the fixed package allowlist")
    for key, (source, target, mode) in mapping.items():
        row = files[key]
        if row["target"] != str(target) or row["new_mode"] != f"{mode:o}":
            fail("journal target differs from the package allowlist")
        require_root_owned_existing_parent_chain(target)
        require_file(workspace / "candidate" / key, 0o600)
        if digest(workspace / "candidate" / key) != row["new_hash"]:
            fail("candidate snapshot digest is unknown")
        backup = workspace / "backup" / key
        if row["present"] == "1":
            require_file(backup, 0o600)
            if digest(backup) != row["old_hash"] or not DIGEST.fullmatch(row["old_hash"]):
                fail("legacy file snapshot digest is unknown")
        elif row["present"] != "0" or row["old_mode"] != "absent" or row["old_hash"] != "absent":
            fail("legacy file absence record is malformed")
    package_root = mapping["broker_bin"][1].parent.parent
    package_root_logical = logical_path(package_root, test_root)
    manifest = package_root / "install-manifest"
    appconfig = mapped(test_root, "/var/cpanel/apps/open_redis_manager.conf")
    old_manifest = workspace / "backup" / "install-manifest-v1"
    if meta["manifest_before_present"] == "1":
        require_file(old_manifest, 0o600)
        if digest(old_manifest) != meta["manifest_before_digest"]:
            fail("legacy manifest snapshot digest is unknown")
    candidate_manifest = workspace / "candidate" / "install-manifest"
    require_file(candidate_manifest, 0o600)
    if digest(candidate_manifest) != meta["manifest_candidate_digest"]:
        fail("candidate manifest digest is unknown")
    old_app = workspace / "backup" / "whm_appconfig"
    candidate_app = workspace / "candidate" / "whm_appconfig"
    require_file(old_app, 0o600)
    require_file(candidate_app, 0o600)
    if digest(old_app) != meta["appconfig_before"] or digest(candidate_app) != meta["appconfig_candidate"]:
        fail("AppConfig snapshot digest is unknown")
    recovery_source = workspace / "recovery-appconfig-source"
    if recovery_source.exists():
        require_file(recovery_source, 0o600)
        old_bytes = old_app.read_bytes()
        source_suffix = b"\nname=open_redis_manager\n"
        if not old_bytes.endswith(source_suffix) or recovery_source.read_bytes() != old_bytes[:-len(source_suffix)]:
            fail("retained AppConfig recovery source does not match the baseline")
    is_registered = command(test_root, "/usr/local/cpanel/bin/is_registered_with_appconfig", "bin/is_registered_with_appconfig")
    register = command(test_root, "/usr/local/cpanel/bin/register_appconfig", "bin/register_appconfig")
    unregister = command(test_root, "/usr/local/cpanel/bin/unregister_appconfig", "bin/unregister_appconfig")
    restart = command(test_root, "/usr/local/cpanel/scripts/restartsrv_cpsrvd", "bin/restartsrv_cpsrvd")
    plugin = command(test_root, "/usr/local/cpanel/scripts/install_plugin", "bin/install_plugin")
    systemctl = command(test_root, "/usr/bin/systemctl", "bin/systemctl")
    verify_jupiter_registration(test_root)
    registration_result = subprocess.run([is_registered, "whostmgr", "open_redis_manager"],
                                         text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    if registration_result.returncode:
        fail("WHM registration state is unknown")
    registration = registration_result.stdout.strip()
    app_hash = None
    if registration == "1":
        info = appconfig.lstat()
        if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_nlink != 1 \
                or stat.S_IMODE(info.st_mode) != 0o600:
            fail("registered AppConfig is unsafe")
        app_hash = digest(appconfig)
        if app_hash not in {meta["appconfig_before"], meta["appconfig_candidate"]}:
            fail("registered AppConfig has an unknown digest")
    elif registration == "0":
        if appconfig.exists() or appconfig.is_symlink():
            fail("unregistered AppConfig has an unexpected file")
    else:
        fail("WHM registration state is unknown")
    manifest_candidate_hash = meta["manifest_candidate_digest"]
    if manifest.exists():
        info = manifest.lstat()
        if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_nlink != 1 \
                or stat.S_IMODE(info.st_mode) != 0o600:
            fail("installed manifest is unsafe")
        allowed = {manifest_candidate_hash}
        if meta["manifest_before_present"] == "1":
            allowed.add(meta["manifest_before_digest"])
        if digest(manifest) not in allowed:
            fail("installed manifest has an unknown digest")
    elif meta["manifest_before_present"] == "1":
        fail("legacy install manifest is missing")
    for key, row in files.items():
        if key == "whm_appconfig":
            continue
        target = Path(row["target"])
        if test_root:
            target = mapped(test_root, target)
        if row["present"] == "1":
            info = target.lstat()
            if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_nlink != 1:
                fail(f"managed target {key} is missing or unsafe")
            actual = digest(target)
            expected_mode = int(row["old_mode"], 8) if actual == row["old_hash"] else int(row["new_mode"], 8)
            if actual not in {row["old_hash"], row["new_hash"]} or stat.S_IMODE(info.st_mode) != expected_mode:
                fail(f"managed target {key} has an unknown digest or mode")
        elif target.exists() or target.is_symlink():
            info = target.lstat()
            if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or digest(target) != row["new_hash"] \
                    or stat.S_IMODE(info.st_mode) != int(row["new_mode"], 8):
                fail(f"new target {key} has an unknown state")
    package_dirs_observed = set()
    package_files_allowed = {
        mapped(test_root, row["target"]) if test_root else Path(row["target"])
        for key, row in files.items() if key != "whm_appconfig"
    }
    package_files_allowed.add(manifest)
    recorded_package_temps = {
        mapped(test_root, path): identity for path, (kind, identity) in extra["runtime_created"].items()
        if kind == "package_temporary"
    }
    for raw_path in extra["runtime_created"]:
        kind, identity = extra["runtime_created"][raw_path]
        if kind != "package_temporary":
            continue
        path = mapped(test_root, raw_path)
        logical = logical_path(raw_path, test_root)
        if not re.fullmatch(r".*/\.orm-upgrade\.[A-Za-z0-9]{8}", logical) \
                or path.parent not in {target.parent for target in package_files_allowed}:
            fail("package staging path is outside a fixed target directory")
        if path.exists() or path.is_symlink():
            info = path.lstat()
            if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_nlink != 1 \
                    or f"{info.st_dev}:{info.st_ino}" != identity:
                fail("package staging file identity is unknown")
            valid_empty = stat.S_IMODE(info.st_mode) == 0o600 and info.st_size == 0
            valid_candidate = any(
                Path(row["target"]).parent == path.parent
                and stat.S_IMODE(info.st_mode) == int(row["new_mode"], 8)
                and digest(path) == row["new_hash"]
                for key, row in files.items() if key != "whm_appconfig"
            )
            if not valid_empty and not valid_candidate:
                fail("package staging file does not match an empty or complete candidate")
    for current in package_root.rglob("*"):
        info = current.lstat()
        if stat.S_ISDIR(info.st_mode):
            if info.st_uid != 0 or stat.S_IMODE(info.st_mode) & 0o022:
                fail("package directory ownership or mode is unsafe")
            package_dirs_observed.add(str(current))
        elif stat.S_ISREG(info.st_mode):
            if current not in package_files_allowed and current not in recorded_package_temps:
                fail("an unrecognized file exists under the ORM package root")
        else:
            fail("a link or special file exists under the ORM package root")
    expected_package_dirs = {
        str(mapped(test_root, path)) for path in extra["prior_dirs"] | set(extra["created_dirs"])
    }
    baseline_package_dirs = {str(mapped(test_root, path)) for path in extra["prior_dirs"]}
    if baseline_package_dirs - package_dirs_observed:
        fail("a pre-existing package directory is missing")
    if package_dirs_observed - expected_package_dirs:
        fail("a package directory was created without a durable identity record")
    for path, state in extra["before_runtime"].items():
        logical = logical_path(path, test_root)
        if ".." in Path(logical).parts or "." in Path(logical).parts:
            fail("runtime baseline path is not normalized")
        if logical not in RUNTIME_ALLOWLIST:
            fail("journal runtime path is not allowlisted")
        target = Path(path)
        if state == "present" and not (target.exists() or target.is_symlink()):
            fail("a pre-existing ORM runtime path is missing")
        if state == "absent" and (target.exists() or target.is_symlink()):
            expected_kind = {
                "/etc/orm-instances": "instance",
                "/var/lib/orm-instances": "instance",
                "/var/lib/orm-events": "provider_directory",
                "/var/lib/orm-events/outbox": "provider_directory",
                "/etc/orm-provider-events.json": "provider_config",
            }[logical]
            recorded = extra["runtime_created"].get(path)
            if not recorded or recorded[0] != expected_kind:
                fail("a new runtime path has no matching durable identity record")
    for path, (kind, identity) in extra["runtime_created"].items():
        logical = logical_path(path, test_root)
        if ".." in Path(logical).parts or "." in Path(logical).parts:
            fail("created runtime path is not normalized")
        if kind == "instance":
            valid = logical in {"/etc/orm-instances", "/var/lib/orm-instances"}
        elif kind == "provider_directory":
            valid = logical in {"/var/lib/orm-events", "/var/lib/orm-events/outbox"}
        elif kind == "provider_config":
            valid = logical == "/etc/orm-provider-events.json"
        elif kind == "provider_temporary":
            valid = bool(re.fullmatch(r"/etc/\.orm-provider-events\.[A-Za-z0-9]{8}", logical))
        elif kind == "package_temporary":
            valid = bool(re.fullmatch(r".*/\.orm-upgrade\.[A-Za-z0-9]{8}", logical))
        else:
            valid = False
        if not valid:
            fail("created runtime path is outside the fixed runtime allowlist")
        require_root_owned_existing_parent_chain(mapped(test_root, path))
    for raw_path in extra["created_dirs"]:
        logical = logical_path(raw_path, test_root)
        if ".." in Path(logical).parts or "." in Path(logical).parts:
            fail("created package directory path is not normalized")
        if not logical.startswith(package_root_logical + "/"):
            fail("created package directory is outside the package root")
        require_root_owned_parent_chain(mapped(test_root, raw_path))
    for raw_path in extra["prior_dirs"]:
        logical = logical_path(raw_path, test_root)
        if ".." in Path(logical).parts or "." in Path(logical).parts:
            fail("baseline package directory path is not normalized")
        if not logical.startswith(package_root_logical + "/"):
            fail("baseline package directory is outside the package root")
    for archive_name, expected_hash in (
        ("cpanel-current.tar.gz", meta["cpanel_candidate_archive"]),
        (("cpanel-managed-v1.tar.gz" if meta["baseline"] == "managed" else "cpanel-identity-v1.tar.gz"),
         meta["cpanel_before_archive"]),
    ):
        archive = workspace / archive_name
        require_file(archive, 0o600)
        if digest(archive) != expected_hash:
            fail("cPanel archive digest is unknown")
    quarantine = meta["broker_socket_quarantine_path"]
    if quarantine != "absent":
        logical_quarantine = logical_path(quarantine, test_root)
        if not re.fullmatch(r"/run/orm/broker\.sock\.orm-upgrade-[1-9][0-9]*", logical_quarantine):
            fail("broker socket quarantine path is malformed")
        q = mapped(test_root, quarantine)
        if q.exists():
            info = q.lstat()
            before = meta["broker_socket_before_identity"].rsplit(":", 1)[0]
            actual_identity = f"{info.st_dev}:{info.st_ino}:{info.st_uid}"
            if not stat.S_ISSOCK(info.st_mode) or info.st_uid != 0 \
                    or actual_identity != before or stat.S_IMODE(info.st_mode) not in {0o600, 0o666}:
                fail("quarantined broker socket identity is unknown")
    if meta["phase"] == "complete":
        for key, row in files.items():
            if key in {"whm_appconfig", "install_manifest"}:
                continue
            target = Path(row["target"])
            if test_root:
                target = mapped(test_root, target)
            try:
                info = target.lstat()
            except OSError:
                fail(f"complete transaction file {key} is missing")
            if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_nlink != 1 \
                    or digest(target) != row["new_hash"] \
                    or stat.S_IMODE(info.st_mode) != int(row["new_mode"], 8):
                fail(f"complete transaction file {key} no longer matches the candidate")
        expected_manifest_lines = candidate_manifest.read_text(encoding="utf-8").splitlines()
        appconfig_manifest_rows = 0
        for index, line in enumerate(expected_manifest_lines):
            fields = line.split("|")
            if fields[0] != "whm_appconfig":
                continue
            if len(fields) != 4 or fields[2] != files["whm_appconfig"]["new_hash"]:
                fail("candidate manifest AppConfig record is malformed")
            fields[2] = meta["appconfig_before"]
            expected_manifest_lines[index] = "|".join(fields)
            appconfig_manifest_rows += 1
        expected_manifest = ("\n".join(expected_manifest_lines) + "\n").encode("utf-8")
        try:
            manifest_info = manifest.lstat()
        except OSError:
            fail("complete transaction manifest is missing")
        if appconfig_manifest_rows != 1 or not stat.S_ISREG(manifest_info.st_mode) \
                or manifest_info.st_uid != 0 or manifest_info.st_nlink != 1 \
                or stat.S_IMODE(manifest_info.st_mode) != 0o600 \
                or manifest.read_bytes() != expected_manifest:
            fail("complete transaction manifest does not match the preserved AppConfig baseline")
        if registration != "1" or app_hash != meta["appconfig_before"]:
            fail("complete transaction did not preserve the registered AppConfig baseline")
        if preview:
            print(f"Validated completed transaction {workspace.name}; no files changed.")
            return
        retired = retire_workspace(workspace, state_root, test_root)
        if retired:
            print(f"Removed the verified completed transaction {workspace.name}.")
        else:
            print(f"Retired the verified completed transaction {workspace.name}; cleanup is pending.")
        return
    if not workspace.name or not ID.fullmatch(workspace.name):
        fail("transaction path identity is invalid")

    if preview:
        print(f"Validated recovery preconditions for {workspace.name}; no files changed.")
        return

    # Quiesce first. Any later failure leaves the broker stopped.
    for unit in ("orm-broker.service", "orm-provider-events.timer", "orm-provider-events.service",
                 "orm-podman-metrics.timer", "orm-podman-metrics.service"):
        stop_unit(systemctl, unit)
    socket_path = mapped(test_root, "/run/orm/broker.sock")
    if quarantine != "absent":
        q = mapped(test_root, quarantine)
        if q.exists():
            q.unlink()
    for raw_path, (kind, identity) in extra["runtime_created"].items():
        if kind != "package_temporary":
            continue
        path = mapped(test_root, raw_path)
        if not (path.exists() or path.is_symlink()):
            continue
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_nlink != 1 \
                or f"{info.st_dev}:{info.st_ino}" != identity:
            fail("package staging file changed after recovery preflight")
        path.unlink()

    # Restore package files and manifest before cPanel registration or AppConfig.
    for key, row in files.items():
        if key == "whm_appconfig":
            continue
        target = Path(row["target"])
        if test_root:
            target = mapped(test_root, target)
        if row["present"] == "1":
            if digest(target) != row["old_hash"]:
                atomic_restore(workspace / "backup" / key, target, int(row["old_mode"], 8))
            if digest(target) != row["old_hash"] or stat.S_IMODE(target.stat().st_mode) != int(row["old_mode"], 8):
                fail(f"restored file {key} did not verify")
        elif target.exists() or target.is_symlink():
            target.unlink()
    if meta["manifest_before_present"] == "1":
        if digest(manifest) != meta["manifest_before_digest"]:
            atomic_restore(old_manifest, manifest, 0o600)
    elif manifest.exists() or manifest.is_symlink():
        manifest.unlink()
    run([systemctl, "daemon-reload"], capture=False)

    old_archive = workspace / ("cpanel-managed-v1.tar.gz" if meta["baseline"] == "managed"
                               else "cpanel-identity-v1.tar.gz")
    run([plugin, str(old_archive), "--theme", "jupiter"], capture=False)
    verify_jupiter_registration(test_root)
    sync_jupiter_registration(test_root)
    for key, row in files.items():
        # AppConfig is deliberately restored last, after cPanel registration.
        if key == "whm_appconfig" or row["present"] != "1":
            continue
        target = Path(row["target"])
        if test_root:
            target = mapped(test_root, target)
        if not target.is_file() or digest(target) != row["old_hash"] \
                or stat.S_IMODE(target.stat().st_mode) != int(row["old_mode"], 8):
            fail(f"legacy package file {key} failed post-restore validation")

    # Restore exact AppConfig bytes last. A byte-identical config needs no cpsrvd restart.
    appconfig_restart_pending = extra.get("recovery_appconfig") == "restart_pending"
    if registration == "1" and app_hash == meta["appconfig_before"] and not appconfig_restart_pending:
        pass
    else:
        if not appconfig_restart_pending:
            write_recovery_checkpoint(workspace, "restart_pending")
        raw = old_app.read_bytes()
        suffix = b"\nname=open_redis_manager\n"
        if not raw.endswith(suffix):
            fail("old AppConfig snapshot has an unknown format")
        source = workspace / "recovery-appconfig-source"
        source_next = workspace / ".appconfig-source-next"
        if source.exists() and (not source.is_file() or source.is_symlink()):
            fail("AppConfig recovery source path is unsafe")
        if source_next.exists() or source_next.is_symlink():
            require_file(source_next, 0o600)
            source_next.unlink()
        source_bytes = raw[:-len(suffix)]
        if not source.exists():
            fd = os.open(source_next, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
            try:
                os.fchown(fd, 0, 0)
                with os.fdopen(fd, "wb", closefd=False) as stream:
                    stream.write(source_bytes)
                    stream.flush()
                    os.fsync(stream.fileno())
            finally:
                os.close(fd)
            os.replace(source_next, source)
            fsync(workspace)
        require_file(source, 0o600)
        if source.read_bytes() != source_bytes:
            fail("AppConfig recovery source changed")
        if registration == "1" and app_hash != meta["appconfig_before"]:
            run([unregister, "open_redis_manager"], capture=False)
            fsync(appconfig.parent)
            registration = "0"
        if registration != "1":
            run([register, str(source)], capture=False)
            fsync(appconfig)
            fsync(appconfig.parent)
        registered = run([is_registered, "whostmgr", "open_redis_manager"])
        if registered != "1" or digest(appconfig) != meta["appconfig_before"]:
            fail("old AppConfig registration or bytes failed verification")
        run([restart, "--restart"], capture=False)
        write_recovery_checkpoint(workspace, "done")
        source.unlink()
        fsync(workspace)
    # Verify cPanel registration and every allowlisted byte again before starting services.
    registered = run([is_registered, "whostmgr", "open_redis_manager"])
    if registered != "1" or digest(appconfig) != meta["appconfig_before"]:
        fail("legacy AppConfig did not verify after recovery")
    if meta["baseline"] == "identity":
        baseline_manifest = REPO / "packaging/legacy/identity-v1/install.manifest"
        if not baseline_manifest.is_file():
            fail("identity baseline is unavailable")
        for key, row in files.items():
            if row["present"] == "1":
                target = Path(row["target"])
                if test_root:
                    target = mapped(test_root, target)
                if not target.is_file() or digest(target) != row["old_hash"]:
                    fail(f"identity baseline validation failed for {key}")
    else:
        if not manifest.is_file() or digest(manifest) != meta["manifest_before_digest"]:
            fail("managed v1 manifest did not verify")
        for key, row in files.items():
            if row["present"] == "1":
                target = Path(row["target"])
                if test_root:
                    target = mapped(test_root, target)
                if not target.is_file() or digest(target) != row["old_hash"]:
                    fail(f"managed v1 baseline validation failed for {key}")

    # Remove only empty paths recorded absent before the transaction.
    for raw_path, state in sorted(extra["before_runtime"].items(), key=lambda item: len(item[0]), reverse=True):
        if state != "absent":
            continue
        path = mapped(test_root, raw_path)
        logical = logical_path(raw_path, test_root)
        if not (path.exists() or path.is_symlink()):
            continue
        if logical == "/etc/orm-provider-events.json":
            expected = b'{"destination":"","enabled":false,"signing_key":"","version":1}\n'
            info = path.lstat()
            recorded = extra["runtime_created"].get(str(path))
            if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or stat.S_IMODE(info.st_mode) != 0o600 \
                    or info.st_gid != 0 \
                    or path.read_bytes() != expected or not recorded \
                    or f"{info.st_dev}:{info.st_ino}" != recorded[1]:
                fail("new provider-event configuration is not the known empty default")
            path.unlink()
        else:
            info = path.lstat()
            recorded = extra["runtime_created"].get(str(path))
            expected_mode = 0o711 if logical in {"/etc/orm-instances", "/var/lib/orm-instances"} else 0o700
            if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0 or info.st_gid != 0 \
                    or stat.S_IMODE(info.st_mode) != expected_mode:
                fail("new runtime directory identity or mode is unknown")
            if not recorded:
                fail("new runtime directory has no durable identity record")
            if recorded[0] == "instance":
                actual_identity = f"{info.st_dev}:{info.st_ino}:{info.st_uid}:{stat.S_IMODE(info.st_mode):o}"
            else:
                actual_identity = f"{info.st_dev}:{info.st_ino}"
            if actual_identity != recorded[1]:
                fail("new runtime directory identity changed")
            path.rmdir()
    for raw_path, (kind, expected) in extra["runtime_created"].items():
        if kind != "provider_temporary":
            continue
        path = mapped(test_root, raw_path)
        if not (path.exists() or path.is_symlink()):
            continue
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_nlink != 1 \
                or stat.S_IMODE(info.st_mode) != 0o600 \
                or f"{info.st_dev}:{info.st_ino}" != expected:
            fail("provider-event temporary file identity changed")
        path.unlink()
    # Remove empty package directories only when their original identity was recorded.
    for raw_path, expected in sorted(extra["created_dirs"].items(), key=lambda item: len(item[0]), reverse=True):
        path = mapped(test_root, raw_path)
        if not path.exists():
            continue
        info = path.lstat()
        actual = f"{info.st_dev}:{info.st_ino}:{info.st_uid}:{info.st_gid}:{stat.S_IMODE(info.st_mode):o}"
        if not stat.S_ISDIR(info.st_mode) or actual != expected:
            fail("created package directory identity changed")
        path.rmdir()
    for raw_path in extra["prior_dirs"]:
        path = mapped(test_root, raw_path)
        if not path.is_dir() or path.is_symlink() or path.stat().st_uid != 0:
            fail("a pre-existing package directory did not restore")

    # Restore timer states before the broker; the broker starts only after all rollback checks.
    for unit, ename, aname in (
        ("orm-provider-events.service", "events_service_enabled_before", "events_service_active_before"),
        ("orm-provider-events.timer", "events_timer_enabled_before", "events_timer_active_before"),
        ("orm-podman-metrics.service", "podman_service_enabled_before", "podman_service_active_before"),
        ("orm-podman-metrics.timer", "podman_timer_enabled_before", "podman_timer_active_before"),
        ("orm-broker.service", "broker_enabled_before", "broker_active_before"),
    ):
        restore_unit(systemctl, unit, meta[ename], meta[aname])
        if unit == "orm-broker.service" and meta[aname] == "active":
            ready = False
            for _ in range(100):
                info = socket_path.stat() if socket_path.exists() else None
                if info and stat.S_ISSOCK(info.st_mode) and info.st_uid == 0 \
                        and stat.S_IMODE(info.st_mode) == 0o666:
                    ready = True
                    break
                time.sleep(0.1)
            if not ready:
                stop_unit(systemctl, unit)
                fail("restored broker did not become ready; broker was stopped")
    retired = retire_workspace(workspace, state_root, test_root)
    if retired:
        print(f"Recovered {workspace.name} to the verified {meta['baseline']} legacy baseline.")
    else:
        print(f"Recovered {workspace.name} to the verified {meta['baseline']} legacy baseline; cleanup is pending.")


def main():
    parser = argparse.ArgumentParser(description="Recover a retained ORM legacy upgrade", add_help=True)
    operations = parser.add_mutually_exclusive_group(required=True)
    operations.add_argument("--list", action="store_true", help="list retained transactions")
    operations.add_argument("--preview", metavar="ID", help="validate a transaction without changes")
    operations.add_argument("--confirm", metavar="ID", help="restore and validate the legacy baseline")
    operations.add_argument("--verify-jupiter-registration", action="store_true",
                            help="verify the exact generated ORM Jupiter registration")
    operations.add_argument("--cleanup-tombstones", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--test-root", metavar="PATH", help=argparse.SUPPRESS)
    args = parser.parse_args()
    if os.geteuid() != 0:
        fail("run legacy upgrade recovery as root")
    test_root = Path(args.test_root) if args.test_root else None
    if test_root and not test_root.is_absolute():
        fail("test root must be an absolute path")
    if test_root:
        require_dir(test_root, 0o700)
    if args.verify_jupiter_registration:
        verify_jupiter_registration(test_root)
        print("Jupiter registration matches the exact ORM feature and group records.")
        return 0
    state_root = test_root / "var/cpanel/orm/updates" if test_root else DEFAULT_STATE
    if args.cleanup_tombstones and not state_root.exists():
        return 0
    require_root_owned_parent_chain(state_root / "transaction")
    require_dir(state_root, 0o700)
    if args.cleanup_tombstones:
        cleanup_retired_tombstones(state_root)
        return 0
    if args.list:
        for entry in sorted(state_root.glob("legacy-upgrade.*")):
            if entry.is_dir() and not entry.is_symlink() and ID.fullmatch(entry.name):
                print(entry.name)
        return 0
    transaction_id = args.preview or args.confirm
    if not ID.fullmatch(transaction_id):
        fail("a valid transaction ID is required")
    workspace = state_root / transaction_id
    require_dir(workspace, 0o700)
    if args.confirm or args.preview:
        lock_path = test_root / "run/lock/orm-lifecycle.lock" if test_root else Path("/run/lock/orm-lifecycle.lock")
        require_root_owned_parent_chain(lock_path)
        flags = os.O_RDWR | getattr(os, "O_NOFOLLOW", 0)
        if args.confirm:
            flags |= os.O_CREAT
        else:
            flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
        fd = os.open(lock_path, flags, 0o600)
        lock_info = os.fstat(fd)
        if not stat.S_ISREG(lock_info.st_mode) or lock_info.st_uid != 0 \
                or lock_info.st_nlink != 1 or stat.S_IMODE(lock_info.st_mode) != 0o600:
            fail("lifecycle lock is unsafe")
        fcntl.flock(fd, fcntl.LOCK_EX if args.confirm else fcntl.LOCK_SH | fcntl.LOCK_NB)
        if args.confirm:
            cleanup_retired_tombstones(state_root)
    if not (workspace / "journal").exists():
        if list(workspace.iterdir()):
            fail("journal is missing from a non-empty transaction; preserve it for review")
        if args.preview:
            print(f"Validated empty pre-mutation workspace {transaction_id}; no files changed.")
            return 0
        workspace.rmdir()
        fsync(state_root)
        print(f"Removed empty pre-mutation workspace {transaction_id}.")
        return 0
    meta, files, extra = parse_journal(workspace)
    recover(workspace, state_root, meta, files, extra, test_root, preview=args.preview)
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, RuntimeError, subprocess.CalledProcessError, ValueError) as error:
        print(f"ORM legacy recovery: {error}", file=sys.stderr)
        raise SystemExit(1)
