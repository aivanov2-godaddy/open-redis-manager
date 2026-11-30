#!/usr/bin/env python3
"""Offline safety assertions for the repeated-GET live smoke."""

from __future__ import annotations

import ast
from pathlib import Path

SMOKE_PATH = Path(__file__).with_name("cpanel-live-podman-repeat-get-smoke.py")
SOURCE = SMOKE_PATH.read_text(encoding="utf-8")
TREE = ast.parse(SOURCE, filename=str(SMOKE_PATH))
FUNCTIONS = {node.name: node for node in TREE.body if isinstance(node, ast.FunctionDef)}

assert "--confirm-read-only" in SOURCE
assert "request_count <= 10" in SOURCE
assert "LIFECYCLE.PODMAN_SECTION.search(body)" in SOURCE
assert "LIFECYCLE.page_has_verified_account(body, account)" in SOURCE
assert "no-store" in SOURCE and "private" in SOURCE
assert "orm_podman_action" not in SOURCE

read_page = FUNCTIONS["read_page"]
request_calls = [
    node for node in ast.walk(read_page)
    if isinstance(node, ast.Call)
    and isinstance(node.func, ast.Attribute)
    and node.func.attr == "Request"
]
assert len(request_calls) == 1, "the smoke must create exactly one page request"
assert all(keyword.arg != "data" for keyword in request_calls[0].keywords), (
    "page requests must not submit form data"
)

print("cPanel live Podman repeated-GET smoke assertions passed")
