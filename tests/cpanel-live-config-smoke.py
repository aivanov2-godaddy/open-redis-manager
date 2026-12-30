#!/usr/bin/env python3
"""Run a source-matched configuration and lifecycle smoke on a fresh cPanel account.

Run as root on a disposable cPanel host. The account must have no ORM instance
or EA Podman cache. The confirmed mode provisions one native instance, changes
only its eviction policy, restores the exact initial configuration, then tests
stop/start/stop through the authenticated page while preserving an empty
keyspace and leaving the instance stopped.
Private session, account, host, and response data are never printed or written.
"""

from __future__ import annotations

import argparse
import http.cookiejar
import importlib.util
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import time
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any

try:
    import pwd
except ImportError:  # Keep --help and source checks usable off Linux.
    pwd = None

HELPERS_PATH = Path(__file__).with_name("cpanel-live-auth-smoke.py")
HELPERS_SPEC = importlib.util.spec_from_file_location("orm_live_cpanel_helpers", HELPERS_PATH)
if HELPERS_SPEC is None or HELPERS_SPEC.loader is None:
    raise RuntimeError("live cPanel helpers unavailable")
HELPERS = importlib.util.module_from_spec(HELPERS_SPEC)
HELPERS_SPEC.loader.exec_module(HELPERS)

LiveCheckError = HELPERS.LiveCheckError
NoRedirect = HELPERS.NoRedirect
SOURCE_FILES = (
    (HELPERS.CPANEL_PAGE, "cpanel_page_sha256"),
    (HELPERS.BROKER_MANAGER, "broker_manager_sha256"),
    (HELPERS.BROKER_CLIENT, "broker_client_sha256"),
    (HELPERS.SESSION_GUARD, "guard_sha256"),
    (f"{HELPERS.CPANEL_ROOT}/3rdparty/orm/src/Orm/Backend/BackendPolicyStore.php",
     "backend_policy_store_sha256"),
)
BACKEND_POLICY_PATH = Path("/etc/orm-backend-policy.json")
MAX_BACKEND_POLICY_BYTES = 4096
FIELD_IDS = {
    "memory_mib": "orm-memory-mib",
    "maxclients": "orm-maxclients",
    "timeout": "orm-timeout",
}
FIELD_NAMES = {
    "memory_mib": "orm_memory_mib",
    "maxclients": "orm_maxclients",
    "timeout": "orm_timeout",
    "maxmemory_policy": "orm_maxmemory_policy",
}
POLICIES = {
    "allkeys-lru", "allkeys-lfu", "allkeys-random", "volatile-lru",
    "volatile-lfu", "volatile-random", "volatile-ttl", "noeviction",
}
TIMEOUT_SECONDS = 30
BROKER_EXPOSURE_PROBE = """
import json, socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5)
try:
    s.connect('/run/orm/broker.sock')
    s.sendall(b'{\"operation\":\"provider.exposure\",\"version\":1}\\n')
    # The broker reads through EOF before dispatching a framed request.
    s.shutdown(socket.SHUT_WR)
    data = bytearray()
    while b'\\n' not in data and len(data) <= 4096:
        chunk = s.recv(4097 - len(data))
        if not chunk:
            break
        data.extend(chunk)
    if len(data) > 4096 or data.count(b'\\n') != 1 or not data.endswith(b'\\n'):
        raise SystemExit(2)
    reply = json.loads(data[:-1])
    if (type(reply) is not dict or set(reply) != {'exposure', 'success', 'version'}
            or reply['success'] is not True or type(reply['version']) is not int
            or reply['version'] != 1 or reply['exposure'] not in {'simple', 'developer', 'advanced'}):
        raise SystemExit(2)
    print(reply['exposure'])
except Exception:
    raise SystemExit(2)
finally:
    s.close()
"""


def parse_selected_backend(content: bytes) -> str:
    """Validate the exact root backend-policy schema without exposing its contents."""
    if len(content) > MAX_BACKEND_POLICY_BYTES:
        raise LiveCheckError("backend-policy-unavailable")
    try:
        decoded = json.loads(content.decode("utf-8", "strict"))
    except (UnicodeDecodeError, json.JSONDecodeError) as error:
        raise LiveCheckError("backend-policy-unavailable") from error
    if (not isinstance(decoded, dict) or list(decoded) != ["backend", "version"]
            or type(decoded.get("version")) is not int or decoded["version"] != 1
            or not isinstance(decoded.get("backend"), str)
            or decoded["backend"] not in {"redis", "valkey"}):
        raise LiveCheckError("backend-policy-unavailable")
    return decoded["backend"]


def read_selected_backend(path: Path = BACKEND_POLICY_PATH) -> str:
    """Read the authoritative selector with root ownership and no-follow checks."""
    descriptor: int | None = None
    try:
        if not hasattr(os, "O_NOFOLLOW"):
            raise LiveCheckError("backend-policy-unavailable")
        directory_info = os.lstat(path.parent)
        if (not stat.S_ISDIR(directory_info.st_mode) or directory_info.st_uid != 0
                or directory_info.st_mode & 0o022):
            raise LiveCheckError("backend-policy-unavailable")
        path_info = os.lstat(path)
        if (not stat.S_ISREG(path_info.st_mode) or path_info.st_uid != 0
                or path_info.st_nlink != 1 or path_info.st_mode & 0o022
                or path_info.st_size > MAX_BACKEND_POLICY_BYTES):
            raise LiveCheckError("backend-policy-unavailable")
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_CLOEXEC", 0))
        opened_info = os.fstat(descriptor)
        if (not stat.S_ISREG(opened_info.st_mode) or opened_info.st_uid != 0
                or opened_info.st_nlink != 1 or opened_info.st_mode & 0o022
                or opened_info.st_size > MAX_BACKEND_POLICY_BYTES
                or (opened_info.st_dev, opened_info.st_ino) != (path_info.st_dev, path_info.st_ino)):
            raise LiveCheckError("backend-policy-unavailable")
        with os.fdopen(descriptor, "rb") as policy_file:
            descriptor = None
            content = policy_file.read(MAX_BACKEND_POLICY_BYTES + 1)
        return parse_selected_backend(content)
    except LiveCheckError:
        raise
    except (OSError, ValueError) as error:
        raise LiveCheckError("backend-policy-unavailable") from error
    finally:
        if descriptor is not None:
            os.close(descriptor)


def verified_exposure(username: str) -> str:
    """Read the account-scoped broker exposure without creating a web session."""
    runuser = shutil.which("runuser", path="/usr/sbin:/sbin:/usr/bin:/bin")
    if runuser is None:
        raise LiveCheckError("provider-exposure-unavailable")
    try:
        result = subprocess.run(
            [runuser, "-u", username, "--", sys.executable, "-c", BROKER_EXPOSURE_PROBE],
            capture_output=True,
            text=True,
            timeout=TIMEOUT_SECONDS,
            env={"PATH": "/usr/bin:/bin", "HOME": "/", "LANG": "C", "LC_ALL": "C"},
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        raise LiveCheckError("provider-exposure-unavailable") from error
    exposure = result.stdout.strip()
    if result.returncode != 0 or exposure not in {"simple", "developer", "advanced"}:
        raise LiveCheckError("provider-exposure-unavailable")
    return exposure


def page_configuration(body: str) -> dict[str, Any] | None:
    """Read only the four bounded settings displayed by the config form."""
    values: dict[str, Any] = {}
    for name, element_id in FIELD_IDS.items():
        tag = re.search(
            rf"<input\b[^>]*\sid=[\"']{re.escape(element_id)}[\"'][^>]*>",
            body,
            re.IGNORECASE,
        )
        value = re.search(r"\svalue=[\"']([0-9]{1,3})[\"']", tag.group(0), re.IGNORECASE) if tag else None
        if value is None:
            return None
        values[name] = int(value.group(1))

    policy_select = re.search(
        r"<select\b[^>]*\sid=[\"']orm-maxmemory-policy[\"'][^>]*>(.*?)</select>",
        body,
        re.IGNORECASE | re.DOTALL,
    )
    if policy_select is None:
        return None
    selected = []
    for option in re.finditer(r"<option\b([^>]*)>", policy_select.group(1), re.IGNORECASE):
        attributes = option.group(1)
        if re.search(r"(?:^|\s)selected(?:\s|=|$)", attributes, re.IGNORECASE):
            value = re.search(r"\svalue=[\"']([a-z-]{1,32})[\"']", attributes, re.IGNORECASE)
            if value is None:
                return None
            selected.append(value.group(1))
    if len(selected) != 1 or selected[0] not in POLICIES:
        return None
    values["maxmemory_policy"] = selected[0]

    if not (8 <= values["memory_mib"] <= 64 and 10 <= values["maxclients"] <= 100
            and 0 <= values["timeout"] <= 300):
        return None
    return values


def changed_configuration(original: dict[str, Any]) -> dict[str, Any]:
    """Change one safe setting that cannot evict data or restart the service."""
    if page_configuration_from_values(original) is False:
        raise LiveCheckError("configuration-values-invalid")
    updated = dict(original)
    updated["maxmemory_policy"] = (
        "allkeys-lru" if original["maxmemory_policy"] == "allkeys-random" else "allkeys-random"
    )
    return updated


def page_configuration_from_values(values: dict[str, Any]) -> bool:
    return (
        set(values) == {"memory_mib", "maxclients", "timeout", "maxmemory_policy"}
        and type(values["memory_mib"]) is int and 8 <= values["memory_mib"] <= 64
        and type(values["maxclients"]) is int and 10 <= values["maxclients"] <= 100
        and type(values["timeout"]) is int and 0 <= values["timeout"] <= 300
        and isinstance(values["maxmemory_policy"], str)
        and values["maxmemory_policy"] in POLICIES
    )


def post_configuration(
    opener: urllib.request.OpenerDirector, url: str, settings: dict[str, Any]
) -> tuple[int, str, str, str]:
    if not page_configuration_from_values(settings):
        raise LiveCheckError("configuration-values-invalid")
    return HELPERS.request_page(
        opener,
        url,
        {
            "orm_action": "configure",
            FIELD_NAMES["memory_mib"]: str(settings["memory_mib"]),
            FIELD_NAMES["maxclients"]: str(settings["maxclients"]),
            FIELD_NAMES["timeout"]: str(settings["timeout"]),
            FIELD_NAMES["maxmemory_policy"]: settings["maxmemory_policy"],
        },
        url,
    )


def verify_settings_action(body: str) -> None:
    if "Configuration saved." not in body:
        raise LiveCheckError("configuration-success-message-missing")


def running_action_accepted(body: str) -> bool:
    rejected = (
        "could not be verified by the local ORM broker",
        "The requested action was not accepted",
        "The action could not be completed",
    )
    return not any(message in body for message in rejected) and bool(
        re.search(r"Current state:\s*(?:starting|running)\b", body, re.IGNORECASE)
    )


def read_configuration_page(
    opener: urllib.request.OpenerDirector, url: str, username: str
) -> tuple[str, dict[str, Any]]:
    """Poll the authenticated page until its separately fetched status is stable."""
    deadline = time.monotonic() + TIMEOUT_SECONDS
    timeout_code = "configuration-state-timeout"
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise LiveCheckError(timeout_code)
        try:
            status, body, _, _ = HELPERS.request_page(opener, url, timeout=remaining)
        except TimeoutError as error:
            raise LiveCheckError(timeout_code) from error
        except (HELPERS.urllib.error.URLError, OSError) as error:
            raise LiveCheckError("configuration-page-unavailable") from error
        if status != 200:
            raise LiveCheckError("configuration-page-unavailable")
        if not HELPERS.page_has_account(body, username):
            raise LiveCheckError("configuration-page-identity-invalid")

        state = HELPERS.page_instance_state(body)
        if state == "running":
            settings = page_configuration(body)
            if settings is None:
                timeout_code = "configuration-form-unavailable"
            elif HELPERS.systemd_state(username) == "active":
                return body, settings
            else:
                timeout_code = "configuration-systemd-timeout"
        elif state not in {"starting", "stopping"}:
            raise LiveCheckError("instance-not-running-after-configure")
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise LiveCheckError(timeout_code)
        time.sleep(min(1.1, remaining))


def stop_test_instance(opener: urllib.request.OpenerDirector, url: str, user: str) -> None:
    status, _, _, _ = HELPERS.request_page(opener, url, {"orm_action": "stop"}, url)
    if status != 200:
        raise LiveCheckError("test-instance-stop-failed")
    deadline = time.monotonic() + TIMEOUT_SECONDS
    while time.monotonic() < deadline:
        if HELPERS.systemd_state(user) == "inactive":
            status, body, _, _ = HELPERS.request_page(opener, url)
            if status == 200 and HELPERS.page_instance_state(body) == "stopped":
                return
        time.sleep(0.25)
    raise LiveCheckError("test-instance-stop-failed")


def start_test_instance(
    post_opener: urllib.request.OpenerDirector,
    get_opener: urllib.request.OpenerDirector,
    url: str,
    user: str,
    expected_settings: dict[str, Any],
) -> None:
    status, body, _, no_cache = HELPERS.request_page(
        post_opener, url, {"orm_action": "start"}, url
    )
    if status != 200 or "no-store" not in no_cache.lower():
        raise LiveCheckError("test-instance-start-failed")
    if not running_action_accepted(body):
        raise LiveCheckError("test-instance-start-rejected")
    _, settings = read_configuration_page(get_opener, url, user)
    if settings != expected_settings:
        raise LiveCheckError("test-instance-start-settings-changed")


def run(args: argparse.Namespace) -> int:
    if pwd is None or HELPERS.os.geteuid() != 0:
        raise LiveCheckError("root-linux-required")
    for path, argument in SOURCE_FILES:
        HELPERS.verify_source(path, getattr(args, argument))

    account = HELPERS.verify_fresh_account(args.user)
    selected_backend = read_selected_backend()
    if selected_backend != args.expected_backend:
        raise LiveCheckError("backend-selection-mismatch")
    exposure = verified_exposure(args.user)
    if exposure not in {"developer", "advanced"}:
        raise LiveCheckError("configuration-exposure-insufficient")

    cookie_jar = http.cookiejar.CookieJar()
    get_opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(cookie_jar))
    post_opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(cookie_jar), NoRedirect())
    landing_url = HELPERS.create_session_url(args.user)
    status, _, landing_final, _ = HELPERS.request_page(get_opener, landing_url)
    if status != 200:
        raise LiveCheckError("sso-landing-failed")
    target_url = HELPERS.plugin_url(landing_final)
    native_url = target_url + "?orm_setup=native"
    status, body, _, _ = HELPERS.request_page(get_opener, native_url)
    if (status != 200 or not HELPERS.page_has_account(body, args.user)
            or "Initialize native cache" not in body or HELPERS.native_backend(body) != selected_backend):
        raise LiveCheckError("native-setup-unavailable")
    if args.preflight_only:
        print(f"Configuration live-test preflight passed: source matched; selected native backend matches expected {selected_backend}; account has no ORM/EA Podman state; Developer or Advanced exposure and native setup are available. No instance was provisioned.")
        return 0

    provisioned = False
    configuration_may_have_changed = False
    original_settings: dict[str, Any] | None = None
    initial_config_hash: str | None = None
    backend: str | None = None
    socket_path: str | None = None
    client: str | None = None
    try:
        provisioned = True
        status, provision_body, _, no_cache = HELPERS.request_page(
            post_opener, native_url,
            {"orm_action": "provision", "orm_preset": "generic", "orm_expected_backend": selected_backend}, native_url,
        )
        if status != 200 or "no-store" not in no_cache.lower():
            raise LiveCheckError("native-provision-failed")
        if not running_action_accepted(provision_body):
            raise LiveCheckError("native-provision-state-invalid")

        _, original_settings = read_configuration_page(get_opener, native_url, args.user)
        backend, socket_path, initial_config_hash = HELPERS.verify_instance(args.user, account)
        if backend != args.expected_backend:
            raise LiveCheckError("instance-backend-mismatch")
        client = HELPERS.redis_cli_path(backend)
        HELPERS.verify_empty_keyspace(client, socket_path)
        requested_settings = changed_configuration(original_settings)

        configuration_may_have_changed = True
        status, changed_body, _, no_cache = post_configuration(post_opener, native_url, requested_settings)
        if status != 200 or "no-store" not in no_cache.lower():
            raise LiveCheckError("configuration-update-failed")
        verify_settings_action(changed_body)
        _, changed_settings = read_configuration_page(get_opener, native_url, args.user)
        if changed_settings != requested_settings:
            raise LiveCheckError("configuration-readback-mismatch")
        _, _, changed_config_hash = HELPERS.verify_instance(args.user, account)
        if changed_config_hash == initial_config_hash:
            raise LiveCheckError("configuration-file-unchanged")
        HELPERS.verify_empty_keyspace(client, socket_path)

        time.sleep(1.1)
        status, restored_body, _, no_cache = post_configuration(post_opener, native_url, original_settings)
        if status != 200 or "no-store" not in no_cache.lower():
            raise LiveCheckError("configuration-restore-failed")
        verify_settings_action(restored_body)
        _, restored_settings = read_configuration_page(get_opener, native_url, args.user)
        if restored_settings != original_settings:
            raise LiveCheckError("configuration-readback-mismatch")
        HELPERS.verify_empty_keyspace(client, socket_path)
        _, _, final_config_hash = HELPERS.verify_instance(args.user, account)
        if final_config_hash != initial_config_hash:
            raise LiveCheckError("configuration-file-not-restored")
        configuration_may_have_changed = False

        stop_test_instance(post_opener, native_url, args.user)
        start_test_instance(
            post_opener, get_opener, native_url, args.user, original_settings
        )
        restarted_backend, restarted_socket, restarted_config_hash = HELPERS.verify_instance(
            args.user, account
        )
        if (restarted_backend != args.expected_backend or restarted_backend != backend
                or restarted_socket != socket_path
                or restarted_config_hash != initial_config_hash):
            raise LiveCheckError("test-instance-start-state-changed")
        HELPERS.verify_empty_keyspace(client, socket_path)
        stop_test_instance(post_opener, native_url, args.user)
        provisioned = False
    finally:
        if provisioned:
            try:
                if configuration_may_have_changed and original_settings is not None:
                    time.sleep(1.1)
                    restore_status, restored_body, _, restore_cache = post_configuration(
                        post_opener, native_url, original_settings
                    )
                    if (restore_status != 200 or "no-store" not in restore_cache.lower()):
                        raise LiveCheckError("cleanup-restore-unverified")
                    verify_settings_action(restored_body)
                    _, restored_settings = read_configuration_page(
                        get_opener, native_url, args.user
                    )
                    if restored_settings != original_settings:
                        raise LiveCheckError("cleanup-restore-unverified")
                stop_test_instance(post_opener, native_url, args.user)
            except Exception:
                print("Cleanup was incomplete; inspect only the disposable test account before further use.", file=sys.stderr)

    print(f"Current-source cPanel smoke passed for native {args.expected_backend}: configuration change and restoration, empty keyspace, authenticated stop/start/stop, unchanged settings and config hash, and final service stopped.")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--user", required=True, help="explicit fresh disposable cPanel account")
    parser.add_argument("--cpanel-page-sha256", required=True)
    parser.add_argument("--broker-manager-sha256", required=True)
    parser.add_argument("--broker-client-sha256", required=True)
    parser.add_argument("--guard-sha256", required=True)
    parser.add_argument("--backend-policy-store-sha256", required=True)
    parser.add_argument("--expected-backend", choices=("redis", "valkey"), required=True,
                        help="native backend expected in the root-owned WHM selector and provisioned instance")
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--preflight-only", action="store_true",
                      help="verify source and account preconditions without provisioning")
    mode.add_argument("--execute", action="store_true",
                      help="provision the expected native backend, round-trip one safe setting, verify stop/start/stop, and leave the test instance stopped")
    args = parser.parse_args()
    try:
        return run(args)
    except LiveCheckError as error:
        print(f"Live cPanel configuration smoke failed ({error.code}).", file=sys.stderr)
        return 1
    except Exception as error:  # Never print URLs, cookies, account data, secrets, or response bodies.
        print(f"Live cPanel configuration smoke failed ({type(error).__name__}).", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
