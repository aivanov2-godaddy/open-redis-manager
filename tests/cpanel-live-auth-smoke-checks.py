#!/usr/bin/env python3
"""Check the safety contracts of the live cPanel AUTH harness."""

from __future__ import annotations

import importlib.util
import subprocess
import tempfile
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location(
    "cpanel_live_auth_smoke", ROOT / "tests" / "cpanel-live-auth-smoke.py"
)
if SPEC is None or SPEC.loader is None:
    raise RuntimeError("Could not load live AUTH smoke harness")
SMOKE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(SMOKE)
checks = 0


def check(condition: bool, message: str) -> None:
    global checks
    checks += 1
    if not condition:
        raise SystemExit(f"FAIL: {message}")


field = '<input type="hidden" name="orm_expected_backend" value="redis">'
check(SMOKE.native_backend(field) == "redis", "read the displayed provider mode")
check(SMOKE.native_backend(field.replace("redis", "valkey")) == "valkey", "allow Valkey previews")
for malformed in ("", field * 2, field.replace("redis", "auto")):
    try:
        SMOKE.native_backend(malformed)
    except SMOKE.LiveCheckError as error:
        check(error.code == "native-backend-preview-unavailable", "reject a missing or ambiguous preview")
    else:
        check(False, "do not submit an unverified preview")

secret = "A" * 43
rotate_body = (
    '<section aria-labelledby="orm-auth-title"><p><strong>Status:</strong> Enabled</p></section>'
    f'<pre><code id="orm-rotated-secret">{secret}</code></pre>'
)
check(SMOKE.page_auth_state(rotate_body) is True, "read enabled AUTH state from its UI section")
check(SMOKE.one_time_secret(rotate_body) == secret, "accept one valid generated AUTH secret")
check(SMOKE.page_auth_state(rotate_body.replace("Enabled", "Disabled")) is False,
      "read disabled AUTH state from its UI section")
check(SMOKE.page_instance_state('<p class="orm-state is-idle">Stopped</p>') == "stopped",
      "read the final stopped state after the asynchronous systemd request")
try:
    SMOKE.one_time_secret(rotate_body + secret)
except SMOKE.LiveCheckError as error:
    check(error.code == "one-time-secret-invalid", "reject duplicate secret rendering")
else:
    check(False, "reject duplicate secret rendering")

cli_result = subprocess.CompletedProcess(["redis-cli"], 0, "PONG\n", "")
with patch.object(SMOKE.subprocess, "run", return_value=cli_result) as run:
    check(SMOKE.run_redis_cli("/usr/bin/redis-cli", "/var/lib/orm-instances/tester/redis.sock",
                              ["PING"], secret) == "PONG\n", "return only the bounded CLI response")
    called_args = run.call_args.args[0]
    called_kwargs = run.call_args.kwargs
    check(secret not in called_args and called_kwargs["env"].get("REDISCLI_AUTH") == secret,
          "pass AUTH through the child environment, never argv")

with patch.object(SMOKE, "run_redis_cli", side_effect=[
        SMOKE.LiveCheckError("redis-cli-failed"), "PONG\n", "# Keyspace\n"]
), patch.object(SMOKE.time, "sleep") as sleep:
    SMOKE.verify_empty_keyspace("/usr/bin/valkey-cli", "/tmp/orm-test.sock")
    check(sleep.call_count == 1, "retry transient socket-not-ready errors after service start")

with patch.object(SMOKE.time, "monotonic", return_value=110), patch.object(SMOKE.time, "sleep") as sleep:
    SMOKE.wait_for_auth_rate_limit_window(100)
    check(sleep.call_args.args == (51,), "respect the broker's shared 60-second AUTH change rate limit")

with tempfile.TemporaryDirectory() as temporary:
    temporary_root = Path(temporary)
    config_root = temporary_root / "etc" / "orm-instances"
    data_root = temporary_root / "var" / "lib" / "orm-instances"
    config_root.mkdir(parents=True)
    data_root.mkdir(parents=True)
    healthy_unit_states = [
        "loaded\ninactive\ndisabled\n",
        "loaded\ninactive\nstatic\n",
        "loaded\ninactive\nstatic\n",
    ]
    healthy_results = [subprocess.CompletedProcess([], 0, state, "")
                       for state in healthy_unit_states]
    with patch.object(SMOKE, "CONFIG_ROOT", config_root), \
            patch.object(SMOKE, "DATA_ROOT", data_root), \
            patch.object(SMOKE.os.path, "isfile", return_value=True), \
            patch.object(SMOKE.subprocess, "run", side_effect=healthy_results) as run:
        SMOKE.verify_fresh_orm_state("fixture")
        check(run.call_count == 3,
              "check the instance service, metrics timer, and metrics collector unit")

    (config_root / "fixture").mkdir()
    with patch.object(SMOKE, "CONFIG_ROOT", config_root), \
            patch.object(SMOKE, "DATA_ROOT", data_root), \
            patch.object(SMOKE.subprocess, "run") as run:
        try:
            SMOKE.verify_fresh_orm_state("fixture")
        except SMOKE.LiveCheckError as error:
            check(error.code == "account-not-fresh" and not run.called,
                  "reject an existing empty ORM config directory before systemd probes")
        else:
            check(False, "reject an existing empty ORM config directory")

    (config_root / "fixture").rmdir()
    for state, label in (("loaded\nactive\ndisabled\n", "active"),
                         ("loaded\ninactive\nenabled\n", "enabled")):
        with patch.object(SMOKE, "CONFIG_ROOT", config_root), \
                patch.object(SMOKE, "DATA_ROOT", data_root), \
                patch.object(SMOKE.os.path, "isfile", return_value=True), \
                patch.object(SMOKE.subprocess, "run", return_value=subprocess.CompletedProcess(
                    [], 0, state, "")):
            try:
                SMOKE.verify_fresh_orm_state("fixture")
            except SMOKE.LiveCheckError as error:
                check(error.code == "account-not-fresh",
                      f"reject an {label} per-account service before SSO")
            else:
                check(False, f"reject an {label} per-account service")

    with patch.object(SMOKE, "CONFIG_ROOT", config_root), \
            patch.object(SMOKE, "DATA_ROOT", data_root), \
            patch.object(SMOKE.os.path, "isfile", return_value=False), \
            patch.object(SMOKE.subprocess, "run") as run:
        try:
            SMOKE.verify_fresh_orm_state("fixture")
        except SMOKE.LiveCheckError as error:
            check(error.code == "systemd-state-unavailable" and not run.called,
                  "fail closed when systemctl is unavailable")
        else:
            check(False, "fail closed when systemctl is unavailable")

source = (ROOT / "tests" / "cpanel-live-auth-smoke.py").read_text(encoding="utf-8")
run_source = source.split("def run(args:", 1)[1].split("\ndef main()", 1)[0]
check(run_source.index("verify_source(path, expected)") < run_source.index("verify_fresh_account(args.user)"),
      "verify installed source before account/session actions")
check("if path.exists() or path.is_symlink()" in source
      and '[runuser, "-u", username, "--", PODMAN, "list"]' in source
      and "if not isinstance(containers, dict) or containers:" in source,
      "refuse pre-existing ORM data and inspect jailed EA Podman state as the account owner")
check("verify_fresh_orm_state(username)" in source
      and "CONFIG_ROOT / username, DATA_ROOT / username" in source
      and 'state[1] != "inactive"' in source
      and "allowed_file_states" in source,
      "reject pre-existing ORM directories and active or enabled per-account units before provisioning")
check('mode.add_argument("--execute"' in source and 'mode.add_argument("--preflight-only"' in source,
      "require an explicit execution mode and support a read-only preflight")
check("secret in refreshed_body" in run_source and "secret in disable_body" in run_source,
      "verify later cPanel responses do not repeat the one-time secret")
check(run_source.index("auth_may_be_enabled = True") < run_source.index("secret = one_time_secret(rotate_body)"),
      "attempt cleanup even if the rotation response cannot be parsed")
check(run_source.index("wait_for_auth_rate_limit_window(auth_change_started)")
      < run_source.index('post_opener, native_url, {"orm_action": "auth.disable"}'),
      "wait for the shared AUTH rate-limit window before the paired disable")
stop_checks = run_source.split("stop_deadline = time.monotonic()", 1)[1].split("provisioned = False", 1)[0]
check('page_instance_state(stopped_body) == "stopped"' in stop_checks
      and 'systemd_state(args.user) == "inactive"' in stop_checks
      and "time.sleep(0.25)" in stop_checks,
      "poll the asynchronous stop action until both UI and systemd agree")
check("deadline = time.monotonic() + 15" in source and "time.sleep(0.25)" in source,
      "bound readiness retries while the service creates its socket")
check("final_config_hash != initial_config_hash" in run_source and "systemd_state(args.user) == \"inactive\"" in run_source,
      "verify config restoration and stop the newly provisioned test instance")

print(f"Live cPanel AUTH smoke assertions passed: {checks} checks.")
