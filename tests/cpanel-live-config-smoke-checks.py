#!/usr/bin/env python3
"""Check the source and safety contract of the live cPanel config harness."""

from __future__ import annotations

import importlib.util
import subprocess
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "tests" / "cpanel-live-config-smoke.py"
SPEC = importlib.util.spec_from_file_location("cpanel_live_config_smoke", SCRIPT)
if SPEC is None or SPEC.loader is None:
    raise RuntimeError("unable to load live config smoke module")
SMOKE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(SMOKE)
checks = 0


def check(condition: bool, message: str) -> None:
    global checks
    checks += 1
    if not condition:
        raise SystemExit(f"FAIL: {message}")


body = '''
<input id="orm-memory-mib" value="32">
<input id="orm-maxclients" value="100">
<input id="orm-timeout" value="0">
<select id="orm-maxmemory-policy">
<option value="allkeys-lru">LRU</option>
<option value="allkeys-random" selected>Random</option>
</select>
'''
expected = {
    "memory_mib": 32,
    "maxclients": 100,
    "timeout": 0,
    "maxmemory_policy": "allkeys-random",
}
check(SMOKE.page_configuration(body) == expected, "parse all four bounded form values")
check(SMOKE.page_configuration(body.replace('value="32"', 'value="999"')) is None,
      "reject out-of-range settings")
check(SMOKE.page_configuration(body.replace(
      "</select>", '<option value="noeviction" selected>Extra</option></select>')) is None,
      "reject ambiguous selected eviction policies")
changed = SMOKE.changed_configuration(expected)
check(changed == {**expected, "maxmemory_policy": "allkeys-lru"},
      "change only to an alternate fixed, valid policy value")
check(SMOKE.page_configuration_from_values(expected), "accept complete bounded settings")
check(not SMOKE.page_configuration_from_values({**expected, "password": "secret"}),
      "reject unexpected fields")

with patch.object(
    SMOKE.shutil,
    "which",
    return_value="/usr/sbin/runuser",
), patch.object(
    SMOKE.subprocess,
    "run",
    return_value=subprocess.CompletedProcess([], 0, "developer\n", ""),
) as runuser:
    check(SMOKE.verified_exposure("fixtureuser") == "developer",
          "accept only the account-scoped broker exposure result")
    check(runuser.call_args.args[0][1:4] == ["-u", "fixtureuser", "--"],
          "query provider exposure as the selected cPanel account")
    check("s.shutdown(socket.SHUT_WR)" in SMOKE.BROKER_EXPOSURE_PROBE,
          "half-close the broker request before waiting for its response")

with patch.object(
    SMOKE.shutil,
    "which",
    return_value="/usr/sbin/runuser",
), patch.object(
    SMOKE.subprocess,
    "run",
    return_value=subprocess.CompletedProcess([], 0, "simple\n", ""),
):
    check(SMOKE.verified_exposure("fixtureuser") == "simple",
          "recognize Simple exposure so the caller can reject it before provisioning")

with patch.object(
    SMOKE.shutil,
    "which",
    return_value="/usr/sbin/runuser",
), patch.object(
    SMOKE.subprocess,
    "run",
    return_value=subprocess.CompletedProcess([], 0, "developer\nextra\n", ""),
):
    try:
        SMOKE.verified_exposure("fixtureuser")
        check(False, "reject ambiguous broker exposure output")
    except SMOKE.LiveCheckError as error:
        check(error.code == "provider-exposure-unavailable",
              "fail closed when the broker exposure response is not singular")

args = type("Args", (), {
    "user": "fixtureuser",
    "cpanel_page_sha256": "a" * 64,
    "broker_manager_sha256": "b" * 64,
    "broker_client_sha256": "c" * 64,
    "guard_sha256": "d" * 64,
    "preflight_only": True,
})()
with (
    patch.object(SMOKE, "pwd", object()),
    patch.object(SMOKE.HELPERS.os, "geteuid", return_value=0, create=True),
    patch.object(SMOKE.HELPERS, "verify_source"),
    patch.object(SMOKE.HELPERS, "verify_fresh_account", return_value=object()),
    patch.object(SMOKE, "verified_exposure", return_value="simple"),
    patch.object(SMOKE.HELPERS, "create_session_url") as create_session,
):
    try:
        SMOKE.run(args)
        check(False, "stop the live run before creating a session for Simple exposure")
    except SMOKE.LiveCheckError as error:
        check(error.code == "configuration-exposure-insufficient",
              "return a specific failure for Simple exposure")
        check(not create_session.called,
              "reject Simple exposure before creating a cPanel session")

captured = {}


def fake_request(opener, url, form, referer):
    captured.update({"url": url, "form": form, "referer": referer})
    return 200, "", url, "no-store"


with patch.object(SMOKE.HELPERS, "request_page", side_effect=fake_request):
    result = SMOKE.post_configuration(object(), "https://cpanel.invalid/session/page", expected)
check(result[0] == 200 and captured["referer"] == captured["url"],
      "POST only to the authenticated cPanel page with same-page referer")
check(captured["form"]["orm_action"] == "configure"
      and set(captured["form"]) == {
          "orm_action", "orm_memory_mib", "orm_maxclients", "orm_timeout", "orm_maxmemory_policy"
      }, "send only the fixed bounded configuration action and fields")

source = SCRIPT.read_text(encoding="utf-8")
run_source = source.split("def run(args:", 1)[1].split("\ndef main()", 1)[0]
check(run_source.index("HELPERS.verify_source(path") < run_source.index("HELPERS.verify_fresh_account(args.user)"),
      "verify installed source before account or session actions")
check(run_source.index("verified_exposure(args.user)") < run_source.index("HELPERS.create_session_url(args.user)"),
      "check the broker exposure before creating a cPanel session")
check(run_source.index('raise LiveCheckError("configuration-exposure-insufficient")')
      < run_source.index("HELPERS.create_session_url(args.user)"),
      "reject Simple exposure before any session or provisioning action")
check(run_source.index("configuration_may_have_changed = True")
      < run_source.index("post_configuration(post_opener, native_url, requested_settings)"),
      "mark cleanup necessary before attempting the state-changing request")
check("HELPERS.verify_empty_keyspace(client, socket_path)" in run_source
      and "final_config_hash != initial_config_hash" in run_source,
      "verify empty data and exact config-file restoration")
check("finally:" in run_source and "stop_test_instance(post_opener, native_url, args.user)" in run_source,
      "restore/stop the disposable service on successful and failed executions")
check('mode.add_argument("--execute"' in source and 'mode.add_argument("--preflight-only"' in source,
      "require explicit execution mode and support read-only preflight")
check("account, host, and response data are never printed or written" in source,
      "document private-output boundary")

print(f"Live cPanel config smoke assertions passed: {checks} checks.")
