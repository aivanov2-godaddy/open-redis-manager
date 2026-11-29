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


def check(condition: bool, message: str) -> None:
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

print("cPanel and WHM session-token smoke helper checks passed: 10")
