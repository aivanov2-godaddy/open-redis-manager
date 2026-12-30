#!/usr/bin/env python3
"""Exercise the unmodified staging worker in an attested, mount-free Linux chroot."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path, PurePosixPath
import platform
import re
import runpy
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile


ROOT = Path(__file__).resolve().parents[1]
TOOLS = ("bash", "dirname", "basename", "id", "stat", "openssl", "sha256sum", "date", "sed", "awk",
         "grep", "sort", "tr", "wc", "head", "tail", "cut", "cmp", "readlink", "realpath", "gzip",
         "tar", "perl", "php", "timeout", "fallocate", "env", "cat", "find", "mktemp", "rm", "cp", "chmod", "sh")
PERL_PATH = re.compile(r"^/(?:etc/perl|usr/(?:local/)?(?:lib(?:64)?|share)/.*perl.*)$")


def checked(args: list[str], **kwargs) -> subprocess.CompletedProcess:
    return subprocess.run(args, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          timeout=120, **kwargs)


def logical_path(root: Path, name: str) -> Path:
    path = PurePosixPath(name)
    if not path.is_absolute() or ".." in path.parts or path.anchor != "/":
        raise ValueError("unsafe fixture path")
    return root.joinpath(*path.parts[1:])


def copy_file(root: Path, source: Path, destination: str | None = None) -> None:
    target = logical_path(root, destination or str(source))
    target.parent.mkdir(parents=True, exist_ok=True)
    if not target.exists():
        shutil.copy2(source, target, follow_symlinks=True)


def copy_dependencies(root: Path, executable: Path) -> None:
    result = subprocess.run(["/usr/bin/ldd", str(executable)], capture_output=True, text=True, timeout=30)
    if result.returncode and not any(message in result.stdout + result.stderr
                                     for message in ("not a dynamic executable", "statically linked")):
        raise RuntimeError("could not inspect a runtime library")
    for line in result.stdout.splitlines():
        if "not found" in line:
            raise RuntimeError("a runtime library is missing")
        match = re.search(r"(?:=>\s*|^\s*)(/[^\s()]+)", line)
        if match:
            source = Path(match.group(1))
            if not source.is_file() or not str(source).startswith(("/lib/", "/lib64/", "/usr/lib/", "/usr/lib64/")):
                raise RuntimeError("unexpected runtime library location")
            copy_file(root, source)


def copy_runtime(root: Path) -> None:
    binaries = {}
    for tool in TOOLS:
        found = shutil.which(tool, path="/usr/bin:/bin")
        if not found or not Path(found).is_file():
            raise RuntimeError(f"required local runtime missing: {tool}")
        source = Path(found)
        binaries[tool] = source
        copy_file(root, source, "/usr/bin/" + tool)
        copy_dependencies(root, source)
    copy_file(root, binaries["bash"], "/bin/bash")
    copy_file(root, binaries["sh"], "/bin/sh")
    inc = checked([str(binaries["perl"]), "-e", r'print join("\n", @INC)']).stdout.decode().splitlines()
    for name in inc:
        source = Path(name)
        if not PERL_PATH.fullmatch(name) or not source.is_dir():
            continue
        target = logical_path(root, name)
        shutil.copytree(source, target, dirs_exist_ok=True, symlinks=False,
                        ignore=shutil.ignore_patterns("*.pod", ".packlist", "perllocal.pod"))
        for library in source.rglob("*.so"):
            copy_dependencies(root, library)
    php = str(binaries["php"])
    loaded = json.loads(checked([php, "-n", "-r", 'echo json_encode([ini_get("extension_dir"), get_loaded_extensions()]);']).stdout)
    ext_dir, built_in = loaded
    extensions = []
    for extension in ("curl", "posix", "openssl"):
        if extension in built_in:
            continue
        source = Path(ext_dir) / (extension + ".so")
        if not source.is_file():
            raise RuntimeError(f"required PHP extension missing: {extension}")
        copy_file(root, source)
        copy_dependencies(root, source)
        extensions.append(str(source))
    # Save the exact extension flags for the isolated process. No host ini is loaded.
    (root / "fixture").mkdir(mode=0o700, exist_ok=True)
    (root / "fixture/php-extensions.json").write_text(json.dumps(extensions), encoding="utf-8")
    for name in ("/etc/ssl/openssl.cnf", "/usr/lib/ssl/openssl.cnf"):
        if Path(name).is_file():
            copy_file(root, Path(name), name)
    (root / "dev").mkdir(exist_ok=True)
    (root / "dev/null").touch(mode=0o666)
    (root / "dev/null").chmod(0o666)


def populate_fixture(root: Path) -> None:
    package = logical_path(root, "/usr/local/cpanel/3rdparty/orm")
    rows = (ROOT / "packaging/release-install-map.txt").read_text(encoding="utf-8").splitlines()
    manifest = ["orm-install-manifest-v3", "version|0.1.0"]
    import hashlib
    for row in rows:
        key, source, target, mode = row.split("|")
        if not re.fullmatch(r"[a-z_]+", key) or mode not in {"600", "644", "755"}:
            raise ValueError("invalid install map")
        dest = logical_path(root, target)
        dest.parent.mkdir(parents=True, exist_ok=True)
        if source == "VERSION":
            dest.write_bytes(b"0.1.0\n")
        else:
            src = ROOT / source
            if not src.is_file() or src.is_symlink() or ".." in Path(source).parts:
                raise ValueError("invalid install source")
            shutil.copyfile(src, dest)
        dest.chmod(int(mode, 8))
        digest = hashlib.sha256(dest.read_bytes()).hexdigest()
        manifest.append(f"{key}|{mode}|{digest}|{target}")
    package.mkdir(parents=True, exist_ok=True)
    (package / "install-manifest").write_text("\n".join(manifest) + "\n", encoding="utf-8")
    (package / "install-manifest").chmod(0o600)
    for name, mode in (("/etc/orm/release-keys", 0o700), ("/var/cpanel/orm/updates/discovery", 0o700),
                       ("/var/cpanel/orm/updates/candidates", 0o700), ("/run/lock", 0o755)):
        directory = logical_path(root, name)
        directory.mkdir(parents=True, exist_ok=True)
        directory.chmod(mode)
    (root / "run/lock/orm-lifecycle.lock").touch(mode=0o600)
    (root / "var/cpanel/orm/updates/discovery/lock").touch(mode=0o600)
    config = root / "etc/orm/release-feed.json"
    config.write_text('{"schema":"orm-release-feed-v1","host":"releases.example.org","ipv4":"8.8.8.8"}\n', encoding="utf-8")
    config.chmod(0o600)
    stage = root / "fixture/orm-0.2.0"
    for relative in (ROOT / "packaging/release-required-files.txt").read_text(encoding="utf-8").splitlines():
        if not relative or Path(relative).is_absolute() or ".." in Path(relative).parts:
            raise ValueError("invalid required file")
        dest = stage / relative
        dest.parent.mkdir(parents=True, exist_ok=True)
        if relative == "VERSION":
            dest.write_bytes(b"0.2.0\n")
        else:
            shutil.copyfile(ROOT / relative, dest)
        dest.chmod(0o644)
    for directory, _, _ in os.walk(stage):
        Path(directory).chmod(0o755)
    with tarfile.open(root / "fixture/release.tar.gz", "w:gz", format=tarfile.GNU_FORMAT) as archive:
        archive.add(stage, arcname="orm-0.2.0")
    shutil.copyfile(ROOT / "tests/staging-chroot-driver.php", root / "fixture/driver.php")
    (root / "fixture/chroot-only").write_text("orm-staging-fixture-v1", encoding="utf-8")


def staging_checkpoint(stderr: bytes) -> str:
    """Map one complete fixture marker to fixed text. No raw child text crosses this boundary."""
    markers = [line for line in stderr.splitlines() if line.startswith(b"ORM_STAGE_FAILURE ")]
    if len(markers) != 1:
        return ""
    if markers[0] == b"ORM_STAGE_FAILURE missing-conflict":
        return "missing-conflict"
    match = re.fullmatch(rb"ORM_STAGE_FAILURE (initial|recovery|conflict)-preview (under-10s|at-least-10s)", markers[0])
    return f"{match[1].decode()}-preview {match[2].decode()}" if match else ""


def self_test() -> None:
    # Pure checks are safe on Windows and never invoke chroot or privileged operations.
    if str(logical_path(Path("/fixture"), "/etc/orm")) != str(Path("/fixture/etc/orm")):
        raise AssertionError("path mapping failed")
    for bad in ("relative", "/../etc", "/a/../../etc"):
        try:
            logical_path(Path("/fixture"), bad)
        except ValueError:
            continue
        raise AssertionError("unsafe path accepted")
    for step in (b"initial", b"recovery", b"conflict"):
        for bucket in (b"under-10s", b"at-least-10s"):
            marker = step + b"-preview " + bucket
            if staging_checkpoint(b"ORM_STAGE_FAILURE " + marker + b"\n") != marker.decode():
                raise AssertionError("bounded preview checkpoint missing")
    if staging_checkpoint(b"ORM_STAGE_FAILURE missing-conflict\n") != "missing-conflict":
        raise AssertionError("conflict marker missing")
    for bad in (b"", b"ORM_STAGE_FAILURE missing-conflict other", b"ORM_STAGE_FAILURE raw details",
                b"ORM_STAGE_FAILURE missing-conflict\n" * 2, b"ORM_STAGE_FAILURE initial-preview under-10s\xff"):
        if staging_checkpoint(bad):
            raise AssertionError("unapproved fixture text accepted")
    required = set((ROOT / "packaging/release-required-files.txt").read_text(encoding="utf-8").splitlines())
    keys, targets = set(), set()
    for row in (ROOT / "packaging/release-install-map.txt").read_text(encoding="utf-8").splitlines():
        key, source, target, mode = row.split("|")
        logical_path(Path("/fixture"), target)
        if (key in keys or target in targets or source not in required or mode not in {"600", "644", "755"}
                or not (ROOT / source).is_file()):
            raise AssertionError("invalid fixture install map")
        keys.add(key)
        targets.add(target)
    if len(keys) < 70:
        raise AssertionError("fixture install map is incomplete")
    print("Staging chroot path checks passed.")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--self-test", action="store_true")
    group.add_argument("--root-fixture", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        self_test()
        return 0
    if (platform.system() != "Linux" or os.geteuid() != 0 or os.getegid() != 0
            or os.environ.get("ORM_ISOLATED_LINUX_QA") != "1"):
        raise SystemExit("Attested disposable Linux guest required; no fixture created.")
    gate = runpy.run_path(str(ROOT / "scripts/check-isolated-linux.py"))
    guest, head, tree = gate["check_guest"]()
    gate["verify_attestation"](guest, head, tree)
    base = Path("/root")
    info = base.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022:
        raise SystemExit("Unsafe private fixture parent.")
    if shutil.disk_usage(base).free < 2 * 1073741824:
        raise SystemExit("At least 2 GiB free is required for the isolated staging fixture.")
    chroot = shutil.which("chroot", path="/usr/sbin:/usr/bin:/sbin:/bin")
    if not chroot:
        raise SystemExit("chroot is required.")
    os.umask(0o077)
    root = Path(tempfile.mkdtemp(prefix="orm-staging-chroot-", dir=base))
    identity = root.lstat()
    try:
        copy_runtime(root)
        populate_fixture(root)
        extensions = json.loads((root / "fixture/php-extensions.json").read_text(encoding="utf-8"))
        command = [chroot, str(root), "/usr/bin/php", "-n"]
        for extension in extensions:
            command.extend(["-d", "extension=" + extension])
        command.append("/fixture/driver.php")
        result = subprocess.run(command, env={"PATH": "/usr/bin:/bin", "LC_ALL": "C"},
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=480)
        if result.returncode != 0:
            checkpoint = staging_checkpoint(result.stderr)
            if checkpoint:
                print(f"STAGING_CHECKPOINT {checkpoint}", file=sys.stderr, flush=True)
            raise RuntimeError("isolated staging driver failed; inspect the disposable guest privately")
        print("Isolated signed staging workflow passed.")
    finally:
        current = root.lstat()
        if (root.parent != base or not root.name.startswith("orm-staging-chroot-") or not stat.S_ISDIR(current.st_mode)
                or current.st_uid != 0 or (current.st_dev, current.st_ino) != (identity.st_dev, identity.st_ino)):
            raise RuntimeError("fixture ownership changed; manual inspection required")
        shutil.rmtree(root)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        print(f"Staging chroot fixture failed: {error}", file=sys.stderr)
        sys.exit(1)
