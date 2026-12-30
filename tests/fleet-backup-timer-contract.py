#!/usr/bin/env python3
"""Keep the fleet timer packaged but inert until lifecycle gates are complete."""

from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]


def read(path: str) -> str:
    return (ROOT / path).read_text(encoding="utf-8")


service = read("packaging/systemd/orm-fleet-backup-step.service")
timer = read("packaging/systemd/orm-fleet-backup-step.timer")
assert "Type=oneshot\n" in service
assert "User=root\n" in service and "Group=root\n" in service
assert re.search(r"^ExecStart=/usr/bin/perl /usr/local/cpanel/3rdparty/orm/bin/orm-fleet-backup-step\.pl$", service, re.M)
assert "ConditionPathExists=/var/cpanel/orm/fleet-backup-jobs/queue.lock\n" in service
assert "TimeoutStartSec=300s\n" in service and "RuntimeMaxSec=300s\n" in service
assert "PrivateNetwork=true\n" in service and "ProtectSystem=strict\n" in service
# Keep the maintenance lock, updater journals and all sibling state read-only.
# systemd appends repeated ReadWritePaths directives, so check the whole list.
assert re.findall(r"^\s*ReadOnlyPaths\s*=(.*)$", service, re.M) == ["/var/cpanel/orm"]
writable = re.findall(r"^\s*ReadWritePaths\s*=(.*)$", service, re.M)
assert writable == ["/var/cpanel/orm/fleet-backup-jobs /var/lib/orm-instances /var/lib/orm-backup-rate"]
assert not re.search(r"^\s*(?:BindPaths|TemporaryFileSystem|StateDirectory)\s*=", service, re.M)
assert re.findall(r"^\s*ProtectSystem\s*=(.*)$", service, re.M) == ["strict"]
assert "Unit=orm-fleet-backup-step.service\n" in timer
assert "Persistent=false\n" in timer

install_map = read("packaging/release-install-map.txt")
required = read("packaging/release-required-files.txt")
for kind in ("service", "timer"):
    name = f"orm-fleet-backup-step.{kind}"
    assert f"packaging/systemd/{name}|/etc/systemd/system/{name}|644" in install_map
    assert f"packaging/systemd/{name}\n" in required
    assert f"/etc/systemd/system/{name}" in read("packaging/compare-release-preview.pl")
    assert f"/etc/systemd/system/{name}" in read("packaging/inspect-release-archive.pl")

for path in ("packaging/install.sh", "packaging/upgrade.sh"):
    source = read(path)
    assert not re.search(r"(?:enable|start|preset)\b[^\n]*orm-fleet-backup-step", source), path

for path in (
    "bin/orm-maintenance-coordinator.pl",
    "bin/orm-maintenance-recovery.pl",
    "bin/orm-maintenance-journal.pl",
):
    assert "fleet-backup-step" in read(path), path
assert "orm-fleet-backup-step.service" in read("bin/orm-maintenance-coordinator.pl")
print("fleet backup timer contract passed: packaged, bounded, and disabled by default")
