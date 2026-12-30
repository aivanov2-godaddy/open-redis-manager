#!/usr/bin/env python3
"""Keep the privileged guest runner's reviewed fixture inventory complete."""

from __future__ import annotations

import runpy
import re
import shlex
import stat
import sys
import subprocess
from pathlib import Path
from types import SimpleNamespace
from unittest import mock


ROOT = Path(__file__).resolve().parents[1]
RUNNER = ROOT / "scripts/check-isolated-linux.py"


def tracked(pattern: str) -> set[str]:
    result = subprocess.run(
        ["git", "ls-files", "-z", "--", pattern], cwd=ROOT, check=True,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    return {entry.decode("utf-8") for entry in result.stdout.split(b"\0") if entry}


def complete_inventory(name: str, paths: list[str], expected: set[str]) -> None:
    if len(paths) != len(set(paths)):
        raise SystemExit(f"{name} contains duplicate fixture paths")
    missing = expected - set(paths)
    extra = set(paths) - expected
    if missing or extra:
        raise SystemExit(f"{name} needs review: missing={sorted(missing)}, extra={sorted(extra)}")
    for path in paths:
        if not (ROOT / path).is_file():
            raise SystemExit(f"{name} fixture is unavailable: {path}")


def installer_destination_contract() -> None:
    package_lib = (ROOT / "packaging" / "lib.sh").read_text(encoding="utf-8")
    file_map = package_lib.split("orm_package_file_map() {", 1)[1].split("\n}", 1)[0]
    targets = re.findall(
        r'(?m)^\s*[a-z0-9_]+ "[^"\n]+" "([^"\n]+)" [0-9]{3}(?: \\)?$', file_map
    )
    if len(targets) < 70:
        raise SystemExit("installer package map was not fully parsed")
    destination_vars = {
        name for target in targets for name in re.findall(r"\$(ORM_[A-Za-z0-9_]+)", target)
    }
    fixture = (ROOT / "tests" / "packaging-install.sh").read_text(encoding="utf-8")
    configure = fixture.split("configure_case() {", 1)[1].split("\nwrite_installer_runner() {", 1)[0]
    configured = set(re.findall(r"(?m)^    (ORM_[A-Za-z0-9_]+)=", configure))
    runner = fixture.split("write_installer_runner() {", 1)[1].split("\nconfigure_case success", 1)[0]
    forwarded = set(re.findall(r"export (ORM_[A-Za-z0-9_]+)=%q", runner))
    missing = destination_vars - configured
    unforwarded = destination_vars - forwarded
    if missing or unforwarded:
        raise SystemExit(
            f"installer fixture destination remaps need review: "
            f"unconfigured={sorted(missing)}, unforwarded={sorted(unforwarded)}"
        )
    if "done < <(orm_package_file_map)" not in runner:
        raise SystemExit("installer runner lost its destination containment check")


def php_contract_inventory() -> None:
    source_cases = runpy.run_path(str(ROOT / "scripts/check-source.py"))["PHP_CASES"]
    if len(source_cases) != len(set(source_cases)):
        raise SystemExit("duplicate PHP source contract")
    hooks = (ROOT / ".pre-commit-config.yaml").read_text(encoding="utf-8")
    required = set()
    for entry in re.findall(r"(?m)^\s*entry: (php(?: -n)? tests/[\w./-]+\.php)\s*$", hooks):
        required.add(tuple(shlex.split(entry)[1:]))
    missing = required - set(source_cases)
    if not required or missing:
        raise SystemExit(f"Pre-commit PHP hooks missing source coverage: {sorted(missing)}")
    for case in source_cases:
        paths = [arg for arg in case if arg.endswith(".php")]
        if len(paths) != 1 or not (ROOT / paths[0]).is_file():
            raise SystemExit(f"PHP source contract does not exist: {case}")


def fleet_timer_contract(state: dict) -> None:
    """Exercise guest command construction and refusal paths without a service manager."""
    policy = state["fleet_timer_policy"]
    error = state["GateError"]
    timer = (ROOT / "packaging/systemd/orm-fleet-backup-step.timer").read_text(encoding="utf-8")
    schedule = policy(timer)
    if schedule != ["--on-active=2s", "--on-unit-inactive=15s", "--timer-property=AccuracySec=1s",
                    "--timer-property=Persistent=false"]:
        raise SystemExit("unreviewed transient fleet timer cadence")
    for drift in (timer + "\nUnit=other.service", timer.replace("15s", "1s"),
                  timer.replace("2min", "5min"), timer.replace("Persistent=false", "Persistent=true"),
                  timer.replace("Unit=orm-fleet-backup-step.service", "Unit=other.service")):
        try:
            policy(drift)
        except error:
            continue
        raise SystemExit("isolated fleet fixture accepted unreviewed timer changes")

    run = state["fleet_timer_check"]
    denied = b'{"outcome":"unavailable","stage":"none","success":false}\n'
    admitted = b'{"outcome":"names_sealed","stage":"names","success":true}\n'
    for fault in ("none", "wrong-reply", "stale-trigger", "wrong-phase", "stop-error", "retained-unit", "formatted-trigger", "queue-write", "wrong-exit", "pending-job"):
        launch = []
        stops = []
        ticks = iter([denied, denied * 2, denied * 2 + admitted])
        triggers = iter(["10", "10" if fault == "stale-trigger" else "20", "30"])
        boundaries = iter([1, 21 if fault == "wrong-phase" else 15, 25])
        cleared = []
        exits = iter([1, 1, 0])
        lock, marker = mock.MagicMock(), mock.Mock()
        fcntl = SimpleNamespace(flock=mock.Mock(), LOCK_EX=2, LOCK_NB=4, LOCK_UN=8)
        name = "orm-qa-fleet-" + "a" * 32

        def manager(label, argv, **kwargs):
            if argv[0] == "systemd-run":
                if "--property=StandardError=journal" not in argv:
                    raise SystemExit("fleet timer must separate stderr from JSON receipts")
                launch.append(argv)
            elif argv[:2] == ["systemctl", "list-units"]:
                if not launch:
                    return ""
                if argv[-1].endswith(".timer"):
                    return "loaded" if not stops or fault == "retained-unit" else ""
                return "" if cleared else "failed"
            elif argv[:2] == ["systemctl", "stop"]:
                stops.append(argv[-1])
                if fault == "stop-error" and argv[-1].endswith(".timer"):
                    raise error("simulated timer stop failure")
            elif argv[:2] == ["systemctl", "reset-failed"]:
                cleared.append(argv[-1])
            elif argv[0] == "busctl":
                expected = "/org/freedesktop/systemd1/unit/orm_2dqa_2dfleet_2d" + "a" * 32 + "_2etimer"
                if argv != ["busctl", "--system", "get-property", "org.freedesktop.systemd1",
                            expected, "org.freedesktop.systemd1.Timer", "LastTriggerUSecMonotonic"]:
                    raise SystemExit("timer query escaped the generated unit")
                return "5min 2s" if fault == "formatted-trigger" else f"t {next(triggers)}"
            elif argv[:3] == ["systemctl", "show", f"{name}.service"]:
                if fault != "wrong-exit" and next(exits):
                    return "Result=exit-code\nExecMainStatus=1\nActiveState=failed\n"
                return "Result=success\nExecMainStatus=0\nActiveState=inactive\n"
            elif argv[:2] == ["systemctl", "list-jobs"] and fault == "pending-job":
                return "1 synthetic-job"
            return ""

        queue = mock.Mock(side_effect=[{}, {"drift": b"1"} if fault == "queue-write" else {}, {}])
        with (mock.patch("builtins.print"),
              mock.patch.dict(sys.modules, {"fcntl": fcntl}),
              mock.patch.dict(run.__globals__, {"command": manager}),
              mock.patch.object(state["secrets"], "token_hex", return_value="a" * 32),
              mock.patch.object(state["time"], "monotonic_ns", side_effect=lambda: next(boundaries) * 1000),
              mock.patch.object(Path, "touch"),
              mock.patch.object(Path, "read_bytes", side_effect=lambda: (
                  b"incorrect" if fault == "wrong-reply" else next(ticks, denied * 2 + admitted)))):
            try:
                run(Path("/run/fixture"), ["--service-type=oneshot", "/usr/bin/perl"], lock, marker, queue)
            except error:
                if fault == "none":
                    raise
            else:
                if fault != "none":
                    raise SystemExit(f"fleet timer accepted {fault}")
        if (len(launch) != 1 or f"--unit={name}" not in launch[0]
                or any(option not in launch[0] for option in schedule)
                or launch[0][-2:] != ["/usr/bin/perl", "/usr/local/cpanel/3rdparty/orm/bin/orm-fleet-backup-step.pl"]
                or stops != [f"{name}.timer", f"{name}.service"] or cleared != [f"{name}.service"]):
            raise SystemExit("fleet timer activation or cleanup escaped the isolated pair")


def main() -> None:
    php_contract_inventory()
    state = runpy.run_path(str(RUNNER))
    checkpoint = state["staging_failure_checkpoint"]
    driver_args = [sys.executable, "tests/staging-chroot-e2e.py", "--root-fixture"]
    marker = "STAGING_CHECKPOINT recovery-preview at-least-10s\n"
    if checkpoint(driver_args, "unpublished diagnostic\n" + marker) != " at recovery-preview at-least-10s":
        raise SystemExit("signed staging failure marker missing")
    for command, output in (
        (driver_args[:-1], marker), (driver_args, marker * 2),
        (driver_args, marker.rstrip() + " internal"), (driver_args, "STAGING_CHECKPOINT private\n"),
        (driver_args, "prefix " + marker), (driver_args, "STAGING_CHECKPOINT initial-preview 1.5\n"),
    ):
        if checkpoint(command, output):
            raise SystemExit("unreviewed fixture details escaped guest")
    fleet_timer_contract(state)
    policy = state["fleet_worker_policy"]
    unit = (ROOT / "packaging/systemd/orm-fleet-backup-step.service").read_text(encoding="utf-8")
    properties = policy(unit)
    paths = [prop.split("=", 1)[1] for prop in properties if prop.startswith(("ReadOnlyPaths=", "ReadWritePaths="))]
    if len(paths) != 2 or any(not item.startswith("+/var/") for group in paths for item in group.split()):
        raise SystemExit("fleet worker path escaped the transient service root")
    for drift in (unit + "\nExecStartPost=/usr/bin/false", unit.replace("PrivateNetwork=true", "PrivateNetwork=false"),
                  unit.replace("ReadOnlyPaths=", "ReadWritePaths="), unit.replace("Type=oneshot", "Type=simple")):
        try:
            policy(drift)
        except state["GateError"]:
            continue
        raise SystemExit("isolated fleet fixture accepted unreviewed service changes")
    root_cases = state["SUPPLEMENTAL_ROOT_CASES"]
    if root_cases != (
        ("php", "tests/remote-release-staging.php", "--root-fixture", "ORM_ISOLATED_LINUX_QA"),
        ("python", "tests/staging-chroot-e2e.py", "--root-fixture", "ORM_ISOLATED_LINUX_QA"),
        ("python", "tests/maintenance-journal-retention.py", "--root-fixture", "ORM_ISOLATED_LINUX_QA"),
    ):
        raise SystemExit("root supplemental fixture inventory changed without review")
    for _, path, argument, marker in root_cases:
        source = (ROOT / path).read_text(encoding="utf-8")
        if path.endswith(".php"):
            guards = ("/run/orm-qa-disposable.json", "posix_geteuid", "reserveArchiveSpace")
        elif path == "tests/maintenance-journal-retention.py":
            guards = ("os.geteuid", "TemporaryDirectory", "ORM_MAINTENANCE_STATE_ROOT")
        else:
            guards = ("check_guest", "verify_attestation", "os.geteuid", "chroot")
        for required in (argument, marker, *guards):
            if required not in source:
                raise SystemExit(f"root supplemental fixture guard missing: {path}")
    driver = (ROOT / "tests/staging-chroot-driver.php").read_text(encoding="utf-8")
    for required in ("PHP_OS_FAMILY !== 'Linux'", "file_exists('/proc/self/status')",
                     "is_file('/fixture/chroot-only')", "orm-staging-fixture-v1"):
        if required not in driver:
            raise SystemExit("staging chroot driver is missing its chroot-only guard")
    valid_time = state["attestation_time_valid"]
    max_age = state["ATTESTATION_MAX_AGE_SECONDS"]
    now = 1_800_000_000
    for issued, expires, expected in (
        (now, now + max_age, True),
        (now - max_age + 1, now + 1, True),
        (now - max_age, now, False),
        (now + 1, now + 2, False),
        (now, now + max_age + 1, False),
        (now, now, False),
        (True, now + 1, False),
        (now, False, False),
        (None, None, False),
    ):
        if valid_time({"issued_at": issued, "expires_at": expires}, now) is not expected:
            raise SystemExit("disposable attestation time bounds failed")
    fixture_path = ROOT / "tests" / "isolated-linux-quality-contract.py"
    with mock.patch.object(state["os"], "chown", create=True) as chown:
        state["set_fixture_ownership"](fixture_path, 1234, 5678)
        chown.assert_called_once_with(fixture_path, 1234, 5678)
    cache_mount = state["require_executable_guest_tmp"]
    with (mock.patch.object(Path, "lstat", return_value=SimpleNamespace(
              st_mode=stat.S_IFDIR | 0o1777, st_uid=0)),
          mock.patch.dict(cache_mount.__globals__, {"check_mounts": lambda: [("/", "ext4")]}),
          mock.patch.object(state["os"], "ST_NOEXEC", 8, create=True),
          mock.patch.object(state["os"], "statvfs", create=True) as statvfs):
        statvfs.return_value = SimpleNamespace(f_flag=0)
        if cache_mount() != Path("/tmp"):
            raise SystemExit("executable guest cache mount was not accepted")
        statvfs.return_value = SimpleNamespace(f_flag=8)
        try:
            cache_mount()
        except state["GateError"]:
            pass
        else:
            raise SystemExit("noexec guest cache mount was accepted")
    ordinary_perl = list(state["PERL_FIXTURES"])
    broker_cases = list(state["PERL_REAL_BROKER_FIXTURES"])
    all_perl = ordinary_perl + [path for path, _ in broker_cases] + [state["LIVE_PERL_FIXTURE"]]
    complete_inventory("Perl", all_perl, tracked("tests/*.t"))
    for path, marker in broker_cases:
        source = (ROOT / path).read_text(encoding="utf-8")
        if marker not in source or "/usr/local/cpanel" not in source:
            raise SystemExit(f"real-broker opt-in or host-footprint guard is missing: {path}")

    ordinary_shell = list(state["SHELL_FIXTURES"])
    grouped_cases = list(state["GROUPED_SHELL_FIXTURES"])
    excluded_shell = list(state["EXCLUDED_SHELL_FIXTURES"])
    if set(excluded_shell) != {
        "tests/fleet-live-broker-fixture.sh", "tests/fleet-live-broker-guards.sh"
    }:
        raise SystemExit("installed-cPanel-only shell exclusions changed without review")
    all_shell = ordinary_shell + [path for path, _, _ in grouped_cases] + excluded_shell
    complete_inventory("shell", all_shell, tracked("tests/*.sh"))
    installer_destination_contract()
    for path in ordinary_shell + [path for path, _, _ in grouped_cases]:
        source = (ROOT / path).read_text(encoding="utf-8")
        runtime_temps = re.findall(r'(?m)^\s*\w+=\"?\$\(mktemp[^\n]*/run/[^\n]*', source)
        if runtime_temps:
            # Retained recovery requires a private /run target by contract.
            # Its only executable mock is bound from the executable /tmp mount.
            expected = 'root="$(mktemp -d /run/orm-retained-fixture_XXXXXXXX)"'
            if (path != "tests/packaging-fleet-retained-recovery.sh"
                    or [line.strip() for line in runtime_temps] != [expected]
                    or 'mount --bind "$mock_source" "$mock"' not in source
                    or 'umount -- "$root/.orm-test/systemctl"' not in source):
                raise SystemExit(f"executable shell fixture may use the noexec /run mount: {path}")
    shell_commands: list[dict[str, str] | None] = []
    shell_globals = state["shell_fixtures"].__globals__
    with mock.patch.dict(shell_globals, {
        "require_executable_guest_tmp": lambda: Path("/tmp"),
        "command": lambda *args, **kwargs: shell_commands.append(kwargs.get("env")),
    }):
        state["shell_fixtures"]()
    if not shell_commands or any(env is None or env.get("TMPDIR") != str(Path("/tmp"))
                                 for env in shell_commands):
        raise SystemExit("runner shell fixtures need the verified executable guest TMPDIR")
    for path, groups, timeout in grouped_cases:
        text = (ROOT / path).read_text(encoding="utf-8")
        if not groups or len(groups) != len(set(groups)) or timeout <= 0 or "--group" not in text:
            raise SystemExit(f"grouped shell fixture has unsafe dispatch metadata: {path}")
        if any(group not in text or group == "all" for group in groups):
            raise SystemExit(f"grouped shell fixture does not declare every case group: {path}")
    for path in excluded_shell:
        text = (ROOT / path).read_text(encoding="utf-8")
        if "/usr/local/cpanel" not in text and "fleet-live-broker-fixture.sh" not in text:
            raise SystemExit(f"installed-host fixture exclusion needs review: {path}")

    units = list(state["SYSTEMD_UNITS"])
    complete_inventory("systemd", units, tracked("packaging/systemd/*"))
    unit_source = "\n".join((ROOT / path).read_text(encoding="utf-8") for path in units)
    staged = list(state["STAGED_BINARIES"])
    for source, installed_name in staged:
        if not (ROOT / source).is_file() or f"/3rdparty/orm/bin/{installed_name}" not in unit_source:
            raise SystemExit(f"staged unit executable needs review: {source}")
    required = set(re.findall(
        r"(?m)^ExecStart=.*?/usr/local/cpanel/3rdparty/orm/bin/([\w.-]+)", unit_source
    ))
    unstaged = required - {installed_name for _, installed_name in staged}
    if unstaged:
        raise SystemExit(f"unit executables missing guest staging: {sorted(unstaged)}")
    print(
        f"PASS isolated Linux runner inventory: {len(all_perl)} Perl fixtures, "
        f"{len(all_shell) - len(excluded_shell)} guest shell fixtures, "
        f"{len(excluded_shell)} installed-host exclusions, {len(units)} systemd units"
    )


if __name__ == "__main__":
    main()
