#!/usr/bin/env python3
"""Exercise the WHM report preflight's broker module inventory on fixtures."""

from pathlib import Path
import subprocess
import tempfile

helper = Path(__file__).with_name("whm-live-report-source-map.php").resolve()


def accepts(root: Path) -> bool:
    code = "require $argv[1]; exit(ormReportBrokerSourceMap($argv[2]) === null ? 1 : 0);"
    return subprocess.run(["php", "-r", code, str(helper), str(root)], check=False).returncode == 0


with tempfile.TemporaryDirectory() as temporary:
    root = Path(temporary)
    (root / "packaging").mkdir()
    modules = root / "src" / "Orm" / "Broker"
    modules.mkdir(parents=True)
    manifest = root / "packaging" / "release-install-map.txt"
    first = "broker_a|src/Orm/Broker/Alpha.pm|/usr/local/cpanel/3rdparty/orm/lib/Orm/Broker/Alpha.pm|644\n"
    second = "broker_b|src/Orm/Broker/Beta.pm|/usr/local/cpanel/3rdparty/orm/lib/Orm/Broker/Beta.pm|644\n"
    manifest.write_text(first + second, encoding="utf-8")
    (modules / "Alpha.pm").write_text("alpha", encoding="utf-8")
    (modules / "Beta.pm").write_text("beta", encoding="utf-8")
    assert accepts(root), "a complete checkout should pass"
    (modules / "Beta.pm").unlink()
    assert not accepts(root), "a missing module must fail"
    (modules / "Beta.pm").write_text("beta", encoding="utf-8")
    (modules / "Extra.pm").write_text("extra", encoding="utf-8")
    assert not accepts(root), "an unmanifested module must fail"
    (modules / "Extra.pm").unlink()
    manifest.write_text(first + second + second, encoding="utf-8")
    assert not accepts(root), "duplicate records must fail"
    manifest.write_text(first + second.replace("/lib/Orm/", "/src/Orm/"), encoding="utf-8")
    assert not accepts(root), "an unexpected installed target must fail"
    manifest.write_text(first + second.rstrip() + "|extra\n", encoding="utf-8")
    assert not accepts(root), "a malformed broker row must fail"

print("WHM report broker source map fixtures passed.")
