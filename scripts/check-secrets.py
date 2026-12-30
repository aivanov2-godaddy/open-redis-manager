#!/usr/bin/env python3
"""Run Gitleaks locally without printing findings or writing reports."""

from __future__ import annotations

import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[1]


def scan_commands(executable: str, history: bool) -> list[list[str]]:
    flags = ["--config", str(ROOT / ".gitleaks.toml"), "--redact=100", "--no-banner",
             "--no-color", "--log-level", "error", "--exit-code", "10"]
    base = [executable, "git", str(ROOT), *flags]
    if history:
        return [[*base, "--log-opts=HEAD"]]
    return [[*base, "--staged"], [*base, "--pre-commit"]]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--history", action="store_true", help="scan commits reachable from HEAD instead of local tracked changes")
    args = parser.parse_args()
    executable = shutil.which("gitleaks")
    if executable is None:
        print("Secret scan unavailable. Install Gitleaks (tested with 8.30.1).", file=sys.stderr)
        return 2
    environment = {key: value for key, value in os.environ.items()
                   if not key.startswith("GIT_CONFIG_") and key not in {"GITLEAKS_CONFIG", "GITLEAKS_CONFIG_TOML"}}
    findings = False
    for command in scan_commands(executable, args.history):
        try:
            result = subprocess.run(command, cwd=ROOT, env=environment, stdin=subprocess.DEVNULL,
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=300, check=False)
        except (OSError, subprocess.TimeoutExpired):
            print("Secret scan could not complete. Check the local Gitleaks installation.", file=sys.stderr)
            return 2
        if result.returncode == 10:
            findings = True
        elif result.returncode != 0:
            print("Secret scan failed. Check the local Gitleaks installation and repository.", file=sys.stderr)
            return 2
    if findings:
        print("Secret scan found potential credentials. Review privately before publishing.", file=sys.stderr)
        return 1
    print("Secret scan passed. No findings were reported in the selected scope.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
