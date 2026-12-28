#!/usr/bin/env python3
"""Keep the release-apply test's account paths explicitly synthetic."""

import re
import sys
from pathlib import Path


ACCOUNT_PATH = re.compile(
    r"(?P<tree>etc|var/lib)/orm-instances/(?P<leaf>[^/\"'\s]+)"
)
EXPECTED_LEAF = {"etc": "ormfixture.json", "var/lib": "ormfixture"}


def uses_only_synthetic_account(source: str) -> bool:
    matches = list(ACCOUNT_PATH.finditer(source))
    if len(matches) != source.count("orm-instances/"):
        return False
    seen = set()
    for match in matches:
        tree = match.group("tree")
        if match.group("leaf") != EXPECTED_LEAF[tree]:
            return False
        seen.add(tree)
    return seen == set(EXPECTED_LEAF)


def self_test() -> None:
    valid = (
        '"$root/etc/orm-instances/ormfixture.json"\n'
        '"$root/var/lib/orm-instances/ormfixture/dump.rdb"\n'
    )
    invalid = (
        valid.replace("ormfixture.json", "anotherfixture.json"),
        valid.replace("ormfixture/dump.rdb", "anotherfixture/dump.rdb"),
        valid.replace("ormfixture.json", "$fixture_account.json"),
        valid.replace("ormfixture/dump.rdb", "ormfixture2/dump.rdb"),
        valid.replace("ormfixture.json", ""),
        '"$root/etc/orm-instances/ormfixture.json"\n',
    )
    if not uses_only_synthetic_account(valid) or any(
        uses_only_synthetic_account(candidate) for candidate in invalid
    ):
        raise SystemExit("Synthetic fixture identity guard self-test failed.")


def main() -> None:
    if sys.argv[1:] not in ([], ["--self-test"]):
        raise SystemExit("Usage: python tests/packaging-fixture-identity.py [--self-test]")
    if sys.argv[1:]:
        self_test()
    source = Path(__file__).with_name("packaging-release-apply.sh").read_text(
        encoding="utf-8"
    )
    if not uses_only_synthetic_account(source):
        raise SystemExit("Release-apply test contains an unapproved account fixture path.")
    print("Release-apply account fixture identity check passed.")


if __name__ == "__main__":
    main()
