#!/usr/bin/env python3
"""Read-only repeated-GET check for an authenticated cPanel EA Podman page.

Run as root on a disposable cPanel host. This creates one cPanel SSO session,
then performs a bounded number of ordinary GETs to the ORM page using the same
cookie jar. It sends no form data and no container lifecycle action. The page
itself performs only its existing read-only inventory and health checks.

Session URLs, cookies, account identifiers, container identifiers, and page
content remain in memory and are never printed or written to disk.
"""

from __future__ import annotations

import argparse
import http.cookiejar
import importlib.util
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
from contextlib import closing
from pathlib import Path

SPEC = importlib.util.spec_from_file_location(
    "cpanel_live_podman_lifecycle_smoke",
    Path(__file__).with_name("cpanel-live-podman-lifecycle-smoke.py"),
)
assert SPEC is not None and SPEC.loader is not None
LIFECYCLE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(LIFECYCLE)


class SmokeFailure(RuntimeError):
    """An expected probe failure with a non-sensitive diagnostic code."""

    def __init__(self, code: str) -> None:
        super().__init__(code)
        self.code = code


def read_page(
    opener: urllib.request.OpenerDirector,
    url: str,
) -> tuple[int, str, str, dict[str, str]]:
    request = urllib.request.Request(url, headers={"Accept": "text/html"})
    try:
        response = opener.open(request, timeout=LIFECYCLE.TIMEOUT_SECONDS)
    except urllib.error.HTTPError as error:
        response = error
    with closing(response):
        body = response.read(LIFECYCLE.MAX_PAGE_BYTES + 1)
        if len(body) > LIFECYCLE.MAX_PAGE_BYTES:
            raise SmokeFailure("page-too-large")
        return (
            response.status,
            body.decode("utf-8", "replace"),
            response.geturl(),
            {name.lower(): value for name, value in response.headers.items()},
        )


def cache_control_directives(headers: dict[str, str]) -> set[str]:
    return {
        part.split("=", 1)[0].strip().lower()
        for part in headers.get("cache-control", "").split(",")
        if part.strip()
    }


def run(user: str, request_count: int, confirmed: bool) -> int:
    if not confirmed:
        print("Pass --confirm-read-only to run authenticated repeated page GETs.")
        return 2
    if not 2 <= request_count <= 10:
        print("Choose between 2 and 10 requests.")
        return 2
    if os.geteuid() != 0 or not os.path.isfile(LIFECYCLE.WHMAPI1):
        print("Run this check as root on a cPanel host.")
        return 2

    phase = "account-selection"
    try:
        account = LIFECYCLE.select_account(user)
        opener = urllib.request.build_opener(
            LIFECYCLE.CpanelSessionRedirectHandler(),
            urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()),
        )
        phase = "sso-session"
        _, _, landing = LIFECYCLE.request_page(opener, LIFECYCLE.create_session_url(account))
        target = LIFECYCLE.plugin_url(landing)
        expected = urllib.parse.urlsplit(target)

        for attempt in range(request_count):
            phase = f"get-{attempt + 1}"
            status, body, final_url, headers = read_page(opener, target)
            final = urllib.parse.urlsplit(final_url)
            same_page = (expected.scheme, expected.netloc, expected.path) == (
                final.scheme, final.netloc, final.path
            )
            if (
                status != 200
                or not same_page
                or not LIFECYCLE.page_has_verified_account(body, account)
            ):
                raise SmokeFailure("authenticated-page-verification-failed")
            if LIFECYCLE.PODMAN_SECTION.search(body) is None:
                raise SmokeFailure("podman-section-missing")
            if not {"no-store", "private"}.issubset(cache_control_directives(headers)):
                raise SmokeFailure("private-no-store-cache-policy-missing")

        print(
            f"PASS: repeated_gets={request_count}; account_identity=verified; "
            "podman_section=present; cache_policy=private,no-store; container_actions=none"
        )
        return 0
    except SmokeFailure as error:
        print(f"FAIL: phase={phase}; reason={error.code}")
        return 1
    except Exception as error:
        print(f"FAIL: phase={phase}; reason={type(error).__name__}")
        return 1


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--user", required=True, help="cPanel account to verify")
    parser.add_argument(
        "--requests", type=int, default=5,
        help="number of same-session GETs (2–10)",
    )
    parser.add_argument(
        "--confirm-read-only", action="store_true",
        help="confirm this bounded read-only page check",
    )
    args = parser.parse_args()
    return run(args.user, args.requests, args.confirm_read_only)


if __name__ == "__main__":
    sys.exit(main())
