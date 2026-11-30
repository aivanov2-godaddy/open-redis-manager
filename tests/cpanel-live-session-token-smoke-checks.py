#!/usr/bin/env python3
"""Unit checks for the live cPanel/WHM session-token smoke helpers."""

from __future__ import annotations

import importlib.util
import re
from pathlib import Path

HARNESS = Path(__file__).with_name("cpanel-live-session-token-smoke.py")
SPEC = importlib.util.spec_from_file_location("orm_session_token_smoke", HARNESS)
if SPEC is None or SPEC.loader is None:
    raise RuntimeError("cannot load live session-token smoke harness")
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)

checks = 0


def check(condition: bool, message: str) -> None:
    global checks
    checks += 1
    if not condition:
        raise AssertionError(message)


actual = "cpsess0123456789"
for page in (
    "/frontend/jupiter/orm/index.live.php",
    "/cgi/addon_open_redis_manager.php",
):
    mismatched_path = MODULE.mismatched_session_path(actual, page)
    match = re.fullmatch(r"/cpsess([0-9]{10})(/.+)", mismatched_path)
    check(match is not None, "mismatched path keeps the cPanel token format")
    check(match.group(1) != actual[6:], "mismatched path token differs from the SSO token")
    check(match.group(2) == page, "mismatched path preserves the plugin route")

for invalid in ("", "cpsess123456789", "cpsess12345678901", "token1234567890"):
    try:
        MODULE.mismatched_session_path(invalid, "/cgi/addon_open_redis_manager.php")
    except RuntimeError as error:
        check(error.args == ("sso-session-token-invalid",), "invalid SSO token fails closed")
    else:
        raise AssertionError("invalid SSO token must not produce a mismatch route")


class FakeResponse:
    def __init__(self, code: int, body: bytes, url: str) -> None:
        self.code = code
        self.body = body
        self.url = url
        self.headers: dict[str, str] = {}

    def read(self, limit: int) -> bytes:
        return self.body[:limit]

    def geturl(self) -> str:
        return self.url

    def close(self) -> None:
        pass


class FakeOpener:
    def __init__(self, response: FakeResponse) -> None:
        self.response = response
        self.request = None
        self.timeout = None

    def open(self, request, timeout: int) -> FakeResponse:
        self.request = request
        self.timeout = timeout
        return self.response


origin = "cpanel.example.invalid"
valid_path = "/cpsess0123456789/frontend/jupiter/orm/index.live.php"
valid_url = f"https://{origin}{valid_path}"
plugin_body = b'<h1 id="orm-title">Open Redis Manager</h1>'
accepted_opener = FakeOpener(FakeResponse(200, plugin_body, valid_url))
check(
    MODULE.session_post_accepted(accepted_opener, origin, valid_path) == "http-200-orm-page",
    "accept only the expected ORM page as a valid-token POST positive control",
)
check(
    accepted_opener.request is not None
    and accepted_opener.request.method == "POST"
    and accepted_opener.request.full_url == valid_url
    and accepted_opener.request.data == b"orm_action=orm-csrf-probe-unsupported"
    and accepted_opener.timeout == MODULE.TIMEOUT_SECONDS,
    "send only the fixed unsupported no-op action through the supplied session route",
)
for response in (
    FakeResponse(403, plugin_body, valid_url),
    FakeResponse(200, b"<html>login</html>", valid_url),
    FakeResponse(200, plugin_body, f"https://other.example.invalid{valid_path}"),
    FakeResponse(200, plugin_body, f"https://{origin}/cpsess9999999999/frontend/jupiter/orm/index.live.php"),
):
    check(
        MODULE.session_post_accepted(FakeOpener(response), origin, valid_path) is None,
        "reject a denied, non-ORM, cross-origin, or redirected valid-token response",
    )

print(f"cPanel and WHM session-token smoke helper checks passed: {checks}")
