#!/usr/bin/env python3
"""Check the source and safety contract of the live cPanel config harness."""

from __future__ import annotations

import importlib.util
import subprocess
from pathlib import Path
from types import SimpleNamespace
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
check(SMOKE.running_action_accepted("Current state: starting"),
      "allow a starting response to settle through fresh page status")
check(SMOKE.running_action_accepted("Current state: running"),
      "accept a completed running action response")
check(not SMOKE.running_action_accepted("The requested action was not accepted; Current state: running"),
      "reject an action response that includes a denial")

jailed_account = SimpleNamespace(
    pw_uid=12345,
    pw_dir="/home/fixtureuser",
    pw_shell="/usr/local/cpanel/bin/jailshell",
)
with patch.object(
    SMOKE.HELPERS,
    "pwd",
    SimpleNamespace(getpwnam=lambda username: jailed_account),
), patch.object(SMOKE.HELPERS.shutil, "which", return_value="/usr/sbin/runuser"), patch.object(
    SMOKE.HELPERS.Path, "exists", return_value=False
), patch.object(SMOKE.HELPERS.Path, "is_symlink", return_value=False), patch.object(
    SMOKE.HELPERS.Path, "is_file", return_value=True
), patch.object(
    SMOKE.HELPERS.subprocess,
    "run",
    return_value=subprocess.CompletedProcess([], 0, "{}\n", ""),
) as podman_list:
    check(SMOKE.HELPERS.verify_fresh_account("fixtureuser") is jailed_account,
          "accept an empty EA Podman inventory for a fresh default jailed account")
    check(podman_list.call_args.args[0][-1] == "list",
          "use the EA Podman inventory command permitted in jailshell/CageFS")

with patch.object(
    SMOKE.HELPERS,
    "pwd",
    SimpleNamespace(getpwnam=lambda username: jailed_account),
), patch.object(SMOKE.HELPERS.shutil, "which", return_value="/usr/sbin/runuser"), patch.object(
    SMOKE.HELPERS.Path, "exists", return_value=False
), patch.object(SMOKE.HELPERS.Path, "is_symlink", return_value=False), patch.object(
    SMOKE.HELPERS.Path, "is_file", return_value=True
), patch.object(
    SMOKE.HELPERS.subprocess,
    "run",
    return_value=subprocess.CompletedProcess([], 0, '{"ea-redis62.fixtureuser.01":{}}', ""),
):
    try:
        SMOKE.HELPERS.verify_fresh_account("fixtureuser")
        check(False, "reject a non-empty EA Podman inventory before provisioning")
    except SMOKE.LiveCheckError as error:
        check(error.code == "account-has-podman-cache",
              "reject existing EA Podman containers from the supported list output")


def page_markup(state: str, form: str = "") -> str:
    return (
        '<p>Verified cPanel account: <code>fixtureuser</code></p>'
        f'<p class="orm-state">{state}</p>{form}'
    )


page_url = "https://cpanel.invalid/session/page?orm_setup=native"
with patch.object(
    SMOKE.HELPERS,
    "request_page",
    return_value=(200, "Action accepted. Current state: starting", page_url, "Cache-Control: no-store"),
) as start_post, patch.object(
    SMOKE,
    "read_configuration_page",
    return_value=(page_markup("Running", body), expected),
) as stable_read:
    SMOKE.start_test_instance(object(), object(), page_url, "fixtureuser", expected)
    posted_url = start_post.call_args.args[1]
    posted_fields = start_post.call_args.args[2]
    check(posted_url == page_url and posted_fields == {"orm_action": "start"},
          "submit only the fixed start action to the authenticated native route")
    check(stable_read.call_count == 1 and stable_read.call_args.args[1:] == (page_url, "fixtureuser"),
          "verify start by polling the same account page and systemd state")

run_source = (ROOT / "tests" / "cpanel-live-config-smoke.py").read_text(encoding="utf-8")
run_body = run_source.split("def run(args:", 1)[1].split("\ndef main()", 1)[0]
stop_position = run_body.index("stop_test_instance(post_opener, native_url, args.user)")
start_position = run_body.index("start_test_instance(", stop_position)
final_stop_position = run_body.index("stop_test_instance(post_opener, native_url, args.user)", start_position)
check(stop_position < start_position < final_stop_position,
      "exercise a verified stop/start/stop sequence after restoring configuration")
check("restarted_config_hash != initial_config_hash" in run_body
      and "HELPERS.verify_empty_keyspace(client, socket_path)" in run_body[start_position:],
      "preserve the exact config file and empty keyspace after restart")

with patch.object(
    SMOKE.HELPERS,
    "request_page",
    side_effect=[
        (200, page_markup("Starting"), page_url, ""),
        (200, page_markup("Running", body), page_url, ""),
    ],
) as page_request, patch.object(SMOKE.time, "sleep"), patch.object(
    SMOKE.HELPERS, "systemd_state", return_value="active"
):
    stable_body, stable_settings = SMOKE.read_configuration_page(
        object(), page_url, "fixtureuser"
    )
check(stable_settings == expected and SMOKE.HELPERS.page_instance_state(stable_body) == "running",
      "wait for the authenticated page status before reading configuration")
check(page_request.call_count == 2 and all(
    len(call.args) == 2 and call.args[1] == page_url for call in page_request.call_args_list
), "refresh the same authenticated setup route using GET only")
check(all(0 < call.kwargs["timeout"] <= SMOKE.TIMEOUT_SECONDS
          for call in page_request.call_args_list),
      "bound every authenticated GET by the remaining poll deadline")
with patch.object(
    SMOKE.HELPERS,
    "request_page",
    side_effect=[
        (200, page_markup("Running"), page_url, ""),
        (200, page_markup("Running", body), page_url, ""),
    ],
) as page_request, patch.object(SMOKE.time, "sleep"), patch.object(
    SMOKE.HELPERS, "systemd_state", return_value="active"
):
    _, recovered_settings = SMOKE.read_configuration_page(
        object(), page_url, "fixtureuser"
    )
check(recovered_settings == expected and page_request.call_count == 2,
      "retry transiently incomplete settings on a running page")
with patch.object(
    SMOKE.HELPERS,
    "request_page",
    return_value=(200, page_markup("Running", body), page_url, ""),
) as page_request, patch.object(
    SMOKE.HELPERS, "systemd_state", side_effect=["activating", "active"]
), patch.object(SMOKE.time, "sleep"):
    _, active_settings = SMOKE.read_configuration_page(object(), page_url, "fixtureuser")
check(active_settings == expected and page_request.call_count == 2,
      "wait for systemd activation after the page renders its configuration")
with patch.object(
    SMOKE.HELPERS,
    "request_page",
    return_value=(200, page_markup("Running"), page_url, ""),
), patch.object(SMOKE.HELPERS, "systemd_state", return_value="active"), patch.object(
    SMOKE.time, "monotonic", side_effect=[0, 0, 31]
):
    try:
        SMOKE.read_configuration_page(object(), page_url, "fixtureuser")
        check(False, "fail if a stable running page omits the settings form")
    except SMOKE.LiveCheckError as error:
        check(error.code == "configuration-form-unavailable",
              "report a missing form without exposing page content")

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
check("read_configuration_page(get_opener, native_url, args.user)" in run_source
      and "configuration-state-timeout" in source
      and "running_action_accepted(provision_body)" in run_source,
      "poll fresh authenticated GETs until the separately fetched status is running")
check("finally:" in run_source and "stop_test_instance(post_opener, native_url, args.user)" in run_source,
      "restore/stop the disposable service on successful and failed executions")
check('mode.add_argument("--execute"' in source and 'mode.add_argument("--preflight-only"' in source,
      "require explicit execution mode and support read-only preflight")
check("account, host, and response data are never printed or written" in source,
      "document private-output boundary")

print(f"Live cPanel config smoke assertions passed: {checks} checks.")
