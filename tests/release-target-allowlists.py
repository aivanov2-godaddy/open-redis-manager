#!/usr/bin/env python3
"""Keep the independent signed-release target allowlists aligned to the package map."""

from __future__ import annotations

import re
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
PACKAGE = ROOT / "packaging"
MAP_ROWS = (PACKAGE / "release-install-map.txt").read_text(encoding="utf-8").splitlines()
TARGETS = [row.split("|")[2] for row in MAP_ROWS if len(row.split("|")) == 4]
if len(TARGETS) < 100 or len(TARGETS) != len(MAP_ROWS) or len(TARGETS) != len(set(TARGETS)):
    raise SystemExit("signed release install map is malformed or has duplicate targets")


def fixed_targets(path: str, declaration: str) -> set[str]:
    source = (PACKAGE / path).read_text(encoding="utf-8")
    match = re.search(re.escape(declaration) + r"\s*qw\((.*?)\);", source, re.S)
    if match is None:
        raise SystemExit(f"fixed target allowlist is missing: {path}")
    targets = match.group(1).split()
    if not targets or any(not re.fullmatch(r"/(?:[A-Za-z0-9._@-]+/)*[A-Za-z0-9._@-]+", target)
                          for target in targets):
        raise SystemExit(f"fixed target allowlist contains a nonliteral path: {path}")
    return set(targets)


signed_targets = set(TARGETS)
for path, declaration in (
    ("inspect-release-archive.pl", "my %allowed_install_targets = map { $_ => 1 }"),
    ("compare-release-preview.pl", "my %allowed = map { $_ => 1 }"),
):
    allowed = fixed_targets(path, declaration)
    missing, extra = signed_targets - allowed, allowed - signed_targets
    if missing or extra:
        raise SystemExit(f"{path} target drift: missing={sorted(missing)}, extra={sorted(extra)}")

lib = (PACKAGE / "lib.sh").read_text(encoding="utf-8")
compat = re.search(r"approved_additions=\(\)(.*?)\n    \)", lib, re.S)
if compat is None:
    raise SystemExit("release apply compatibility additions are missing")
approved_rows = set(re.findall(r"(?m)^        '([^']+)'$", compat.group(1)))
if not approved_rows or approved_rows - set(MAP_ROWS):
    raise SystemExit("release apply compatibility additions include an unsigned target")
for name in ("recover-uninstall-timer.sh", "recover-uninstall.sh"):
    target = f"/usr/local/cpanel/3rdparty/orm/packaging/{name}"
    if target not in signed_targets or target + ".bak" in signed_targets:
        raise SystemExit(f"signed recovery target is missing or has an unapproved neighbor: {name}")

print(f"closed release target allowlists match {len(signed_targets)} signed destinations")
