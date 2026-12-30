#!/usr/bin/env python3
"""Run source checks that are safe on a developer machine.

This command deliberately excludes packaging, systemd, live backend, and
installed cPanel tests. Those require a disposable Linux environment.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]


def check_environment() -> dict[str, str]:
    # Codex can inject per-command Git settings that break pre-commit's nested
    # Git calls. Repository and user Git config files are left untouched.
    return {key: value for key, value in os.environ.items() if not key.startswith("GIT_CONFIG_")}

# Explicit allowlist from the former deterministic PHP compatibility job.
# Never discover and execute arbitrary tests: some scripts target live hosts.
PHP_CASES = (
    ("tests/application-transport-evidence.php",),
    ("tests/account-create-hook.php",),
    ("tests/account-remove-hook.php",),
    ("tests/hook-delivery-unconfirmed.php",),
    ("tests/backend-discovery.php",),
    ("tests/backend-policy-store.php",),
    ("tests/cpanel-account-context.php",),
    ("tests/cpanel-application-discovery.php",),
    ("tests/cpanel-broker-client.php",),
    ("tests/fleet-backup-job-client.php",),
    ("tests/cpanel-connection-details.php",),
    ("-n", "tests/cpanel-symfony-factory.php"),
    ("tests/cpanel-diagnostic-report.php",),
    ("tests/cpanel-first-run-setup-policy.php",),
    ("tests/cpanel-health-guidance.php",),
    ("tests/whm-health-guidance.php",),
    ("tests/cpanel-podman-cache-discovery.php",),
    ("tests/cpanel-podman-lifecycle.php",),
    ("tests/cpanel-podman-install-worker-launch.php",),
    ("tests/cpanel-podman-metrics.php",),
    ("tests/fleet-ui.php",),
    ("tests/fleet-page-render.php",),
    ("tests/provider-policy-store.php",),
    ("tests/php-socket-probe.php",),
    ("tests/provider-policy-ui.php",),
    ("tests/release-apply-job.php",),
    ("tests/release-preview.php",),
    ("tests/whm-release-candidate-preview.php",),
    ("tests/release-candidate-promotion.php",),
    ("tests/local-release-discovery.php",),
    ("tests/remote-release-feed.php",),
    ("tests/remote-release-transport.php",),
    ("tests/remote-release-metadata.php",),
    ("tests/remote-release-staging.php",),
    ("tests/signed-release-index.php",),
    ("tests/release-index-publisher.php",),
    ("tests/session-request-guard.php",),
    ("tests/whm-acl.php",),
    ("tests/whm-audit-log.php",),
    ("tests/whm-fleet-maintenance.php",),
    ("tests/whmcs-adapter.php",),
    ("tests/whmcs-adapter-module.php",),
    ("tests/whm-security-report.php",),
    ("tests/whm-support-report.php",),
    ("tests/whm-support-response.php",),
    ("tests/whm-security-report-cutoff.php",),
    ("tests/whm-security-report-policy.php",),
    ("scripts/live-cpanel-backup-restore-smoke.php", "--self-test"),
)


def command(label: str, args: list[str], timeout: int = 120) -> None:
    try:
        result = subprocess.run(
            args,
            cwd=ROOT,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            errors="replace",
            timeout=timeout,
            check=False,
            env=check_environment(),
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise RuntimeError(f"{label}: {exc}") from exc
    if result.returncode:
        raise RuntimeError(
            f"{label}: exit {result.returncode}\n{result.stdout[-4000:]}"
        )
    print(f"PASS {label}", flush=True)


def git_bytes(*args: str) -> bytes:
    try:
        return subprocess.run(
            ["git", *args],
            cwd=ROOT,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=True,
            env=check_environment(),
        ).stdout
    except (OSError, subprocess.CalledProcessError) as exc:
        raise RuntimeError(f"git {args[0]} failed") from exc


def source_identity() -> tuple[str, str]:
    if git_bytes("status", "--porcelain=v1", "-z", "--untracked-files=all"):
        raise RuntimeError("worktree has tracked changes or untracked files")
    head = git_bytes("rev-parse", "HEAD").decode("ascii").strip()
    tree = git_bytes("rev-parse", "HEAD^{tree}").decode("ascii").strip()
    return head, tree


def tracked_files(*patterns: str) -> list[str]:
    result = git_bytes("ls-files", "-z", "--", *patterns)
    return [path.decode("utf-8") for path in result.split(b"\0") if path]


def bash_executable() -> str:
    if sys.platform == "win32":
        git = shutil.which("git")
        candidates = []
        if git:
            candidates.append(Path(git).parent.parent / "bin" / "bash.exe")
        candidates.append(Path(r"C:\Program Files\Git\bin\bash.exe"))
        for candidate in candidates:
            if candidate.is_file():
                return str(candidate)

    found = shutil.which("bash")
    if found and not (
        sys.platform == "win32" and Path(found).parent.name.casefold() == "windowsapps"
    ):
        return found
    raise RuntimeError("Git Bash or another compatible bash is required for shell syntax checks")


def main() -> int:
    try:
        head, tree = source_identity()
        command("pre-commit (all tracked files)", ["pre-commit", "run", "--all-files"], 900)
        command("release line endings", [sys.executable, "tests/release-line-endings.py"])
        command("closed release target allowlists", [sys.executable, "tests/release-target-allowlists.py"])
        command("approved cPanel icon assets", [sys.executable, "tests/cpanel-icon-assets.py"])
        command("fleet backup timer packaging policy", [sys.executable, "tests/fleet-backup-timer-contract.py"])
        command("isolated Linux fixture inventory", [sys.executable, "tests/isolated-linux-quality-contract.py"])
        command("staging chroot path checks", [sys.executable, "tests/staging-chroot-e2e.py", "--self-test"])
        command("detached no-hardlink source clone", [sys.executable,
                                                      "tests/isolated-linux-quality-clone-contract.py"])
        shell_files = tracked_files("*.sh")
        if not shell_files:
            raise RuntimeError("no tracked shell files found")
        command(f"shell syntax ({len(shell_files)} files)", [bash_executable(), "-n", *shell_files])
        perl_files = tracked_files("*.pl", "*.pm")
        if not perl_files:
            raise RuntimeError("no tracked Perl files found")
        for path in perl_files:
            command(f"Perl syntax {path}", ["perl", "-I", "src", "-c", path])
        for case in PHP_CASES:
            command(f"PHP contract {' '.join(case)}", ["php", *case])
        command("git diff --check HEAD", ["git", "diff", "--check", "HEAD"])
        if source_identity() != (head, tree):
            raise RuntimeError("source identity changed during checks")
    except RuntimeError as exc:
        print(f"FAIL {exc}", file=sys.stderr)
        return 1
    print(
        f"SOURCE CHECKS PASSED: HEAD {head}, tree {tree}; "
        f"{len(shell_files)} shell files, "
        f"{len(perl_files)} Perl files, {len(PHP_CASES)} PHP contracts. "
        "Linux packaging, permissions, systemd, and live backends remain unverified."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
