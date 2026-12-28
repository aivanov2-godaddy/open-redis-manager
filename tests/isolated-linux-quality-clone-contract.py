#!/usr/bin/env python3
"""Prove Git can clone a detached source HEAD without sharing local objects."""

from __future__ import annotations

import os
import runpy
import stat
import subprocess
import tempfile
from pathlib import Path
from types import SimpleNamespace
from unittest import mock


ENV = {key: value for key, value in os.environ.items() if not key.startswith("GIT_CONFIG_")}


def git(*args: str, cwd: Path) -> str:
    result = subprocess.run(
        ["git", *args], cwd=cwd, env=ENV, check=True,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=30,
    )
    return result.stdout.strip()


def main() -> None:
    with tempfile.TemporaryDirectory(prefix="orm-quality-clone-contract.") as temporary:
        root = Path(temporary).resolve()
        if root.parent != Path(tempfile.gettempdir()).resolve():
            raise SystemExit("clone contract escaped the temporary directory")
        source = root / "source"
        source.mkdir()
        git("init", "-q", cwd=source)
        (source / "fixture.txt").write_text("exact detached source\n", encoding="utf-8")
        git("add", "fixture.txt", cwd=source)
        git("-c", "user.name=ORM QA", "-c", "user.email=qa@invalid.example",
            "commit", "-qm", "detached fixture", cwd=source)
        head = git("rev-parse", "HEAD", cwd=source)
        tree = git("rev-parse", "HEAD^{tree}", cwd=source)
        git("checkout", "-q", "--detach", head, cwd=source)
        state = runpy.run_path(str(Path(__file__).resolve().parents[1] /
                                   "scripts/check-isolated-linux.py"))
        config = root / "gitconfig"
        state["configure_private_git_trust"](config, source)
        trusted = git("config", "--file", str(config), "--get-all", "safe.directory",
                      cwd=root).splitlines()
        if trusted != [str(source), str(source / ".git")]:
            raise SystemExit("private Git trust is not limited to both exact source paths")

        clone = root / "clone"
        git("clone", "-q", "--no-local", "--no-hardlinks", "--no-checkout", "--",
            str(source), str(clone), cwd=root)
        git("checkout", "-q", "--detach", head, cwd=clone)
        if (git("rev-parse", "HEAD", cwd=clone),
                git("rev-parse", "HEAD^{tree}", cwd=clone)) != (head, tree):
            raise SystemExit("detached source clone identity differs")
        if git("status", "--porcelain=v1", "--untracked-files=all", cwd=clone):
            raise SystemExit("detached source clone is dirty")
        if (clone / ".git/objects/info/alternates").exists():
            raise SystemExit("detached source clone borrows objects")
        verify_objects = state["verify_unprivileged_objects"]
        git_dir = clone / ".git"
        objects = git_dir / "objects"
        object_uid = objects.lstat().st_uid
        verify_objects(git_dir, object_uid)
        real_lstat = Path.lstat
        for unsafe in (objects, objects / "info"):
            def substituted_lstat(path: Path) -> object:
                if path == unsafe:
                    return SimpleNamespace(st_mode=stat.S_IFLNK | 0o777, st_uid=object_uid)
                return real_lstat(path)

            with mock.patch.object(Path, "lstat", substituted_lstat):
                try:
                    verify_objects(git_dir, object_uid)
                except state["GateError"]:
                    pass
                else:
                    raise SystemExit("linked Git object directory was accepted")
        for path in (clone / ".git/objects").rglob("*"):
            if path.is_file() and path.stat().st_nlink != 1:
                raise SystemExit("detached source clone has hardlinked objects")
        original = (source / "fixture.txt").stat()
        copied = (clone / "fixture.txt").stat()
        if copied.st_nlink != 1 or (original.st_dev, original.st_ino) == (copied.st_dev, copied.st_ino):
            raise SystemExit("detached source clone has a hardlinked worktree file")
    print("PASS detached no-hardlink source clone")


if __name__ == "__main__":
    main()
