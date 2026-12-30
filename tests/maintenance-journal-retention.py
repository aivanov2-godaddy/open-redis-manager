#!/usr/bin/env python3
"""Root-only synthetic maintenance journal retention and interruption fixtures."""

import fcntl
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


TOOL = Path(__file__).resolve().parents[1] / "bin/orm-maintenance-journal.pl"


def journal(job_id, phase="complete"):
    return {
        "schema": "orm-maintenance-journal-v1",
        "job_id": job_id,
        "phase": phase,
        "created_at": "2026-01-01T00:00:00Z",
        "updated_at": "2026-01-01T00:00:00Z",
        "installed_version": "1.0.0",
        "candidate_version": "2.0.0",
        "artifact_sha256": "a" * 64,
        "preview_plan_sha256": "b" * 64,
        "timer_enablement_sha256": "c" * 64,
        "broker_enabled": "disabled",
        "broker_active": "inactive",
        "active_timers": [],
        "updater_outcome": "success",
        "coordinator_pid": "123",
        "coordinator_start_ticks": "456",
        "lifecycle_fd": "3",
        "admission_fd": "4",
        "hook_ticket_count_after": "0",
    }


def encoded(value):
    return (json.dumps(value, sort_keys=True, separators=(",", ":")) + "\n").encode()


def private_file(path, data):
    path.write_bytes(data)
    path.chmod(0o600)


def run_init(state, next_id, expected):
    env = {"PATH": "/usr/bin:/bin", "LC_ALL": "C", "ORM_MAINTENANCE_TESTING": "1",
           "ORM_MAINTENANCE_STATE_ROOT": str(state)}
    result = subprocess.run(["/usr/bin/perl", str(TOOL), "init"], input=encoded(journal(next_id)),
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, timeout=30)
    if expected is not None and (result.returncode == 0) != expected:
        raise AssertionError(f"unexpected init status {result.returncode}: {result.stderr.decode()}")
    return result.returncode == 0


def fixture(base):
    state = base / "state"
    state.mkdir(mode=0o700)
    old = journal("1" * 32)
    private_file(state / "maintenance.journal.json", encoded(old))
    return state, old


def main():
    if (sys.argv[1:] != ["--root-fixture"] or sys.platform != "linux" or os.geteuid() != 0
            or os.environ.get("ORM_ISOLATED_LINUX_QA") != "1"):
        raise SystemExit("This synthetic fixture requires an isolated Linux QA guest and root.")
    with tempfile.TemporaryDirectory(prefix="orm-journal-retention-") as tmp:
        root = Path(tmp)
        root.chmod(0o700)

        def case(name):
            folder = root / name
            folder.mkdir(mode=0o700)
            return fixture(folder)

        first = root / "first"
        first.mkdir(mode=0o700)
        fd = os.open(first, os.O_RDONLY | os.O_DIRECTORY)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            run_init(first, "2" * 32, False)
            assert not (first / "maintenance.journal.json").exists()
            fcntl.flock(fd, fcntl.LOCK_UN)
        finally:
            os.close(fd)
        with ThreadPoolExecutor(max_workers=2) as pool:
            results = list(pool.map(lambda ident: run_init(first, ident * 32, None), ("2", "3")))
        assert sorted(results) == [False, True]
        assert json.loads((first / "maintenance.journal.json").read_bytes())["phase"] == "prepared"

        state, old = case("normal")
        run_init(state, "2" * 32, True)
        history = state / "maintenance-history"
        archived = history / (old["job_id"] + ".json")
        assert archived.read_bytes() == encoded(old)
        assert archived.stat().st_mode & 0o777 == 0o600
        assert history.stat().st_mode & 0o777 == 0o700
        assert json.loads((state / "maintenance.journal.json").read_bytes())["job_id"] == "2" * 32

        for mode in ("partial", "linked", "published"):
            state, old = case(mode)
            history = state / "maintenance-history"
            history.mkdir(mode=0o700)
            pending = history / (".pending-" + old["job_id"])
            final = history / (old["job_id"] + ".json")
            private_file(pending, encoded(old)[:41] if mode == "partial" else encoded(old))
            if mode == "linked":
                os.link(pending, final)
            elif mode == "published":
                pending.rename(final)
            run_init(state, "2" * 32, True)
            assert final.read_bytes() == encoded(old) and not pending.exists()
            assert final.stat().st_nlink == 1

        for mode in ("collision", "tampered-pending", "symlink", "reused-id", "locked", "full"):
            state, old = case(mode)
            history = state / "maintenance-history"
            history.mkdir(mode=0o700)
            final = history / (old["job_id"] + ".json")
            if mode == "collision":
                conflicting = dict(old, candidate_version="3.0.0")
                private_file(final, encoded(conflicting))
            elif mode == "tampered-pending":
                private_file(history / (".pending-" + old["job_id"]), b"unexpected")
            elif mode == "symlink":
                final.symlink_to(state / "maintenance.journal.json")
            elif mode == "reused-id":
                private_file(history / (("2" * 32) + ".json"), encoded(journal("2" * 32)))
            elif mode == "full":
                for n in range(256):
                    ident = f"{n + 10:032x}"
                    private_file(history / (ident + ".json"), encoded(journal(ident)))
            fd = os.open(history, os.O_RDONLY | os.O_DIRECTORY)
            try:
                if mode == "locked":
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                run_init(state, "2" * 32, False)
            finally:
                os.close(fd)
            assert (state / "maintenance.journal.json").read_bytes() == encoded(old)
            if mode == "collision":
                assert final.read_bytes() == encoded(conflicting)
    print("Maintenance journal retention fixtures passed.")


if __name__ == "__main__":
    main()
