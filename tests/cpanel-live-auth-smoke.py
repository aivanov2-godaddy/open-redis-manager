#!/usr/bin/env python3
"""Exercise cPanel AUTH rotation/disable on a fresh, empty ORM instance.

Run as root on a disposable cPanel host. The named account must already exist
and must not have an ORM instance or an EA Podman cache. This harness may
provision one native ORM instance, rotate AUTH once, disable it, and leave that
new instance stopped. It never prints or writes session URLs, cookies, response
bodies, generated credentials, account names, or host details.
"""

from __future__ import annotations

import argparse
import hashlib
import http.cookiejar
import html
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from contextlib import closing
from pathlib import Path
from typing import Any

try:
    import pwd
except ImportError:  # Keep --help and source checks usable on non-Linux development hosts.
    pwd = None

CPANEL_ROOT = "/usr/local/cpanel"
WHMAPI1 = f"{CPANEL_ROOT}/bin/whmapi1"
CPANEL_PAGE = f"{CPANEL_ROOT}/base/frontend/jupiter/orm/index.live.php"
BROKER_MANAGER = f"{CPANEL_ROOT}/3rdparty/orm/lib/Orm/Broker/InstanceManager.pm"
BROKER_CLIENT = f"{CPANEL_ROOT}/3rdparty/orm/src/Orm/Cpanel/BrokerClient.php"
SESSION_GUARD = f"{CPANEL_ROOT}/3rdparty/orm/src/Orm/Security/SessionRequestGuard.php"
PODMAN = f"{CPANEL_ROOT}/scripts/ea-podman"
CONFIG_ROOT = Path("/etc/orm-instances")
DATA_ROOT = Path("/var/lib/orm-instances")
USERNAME = re.compile(r"\A[a-zA-Z][a-zA-Z0-9_-]{0,15}\Z")
SHA256 = re.compile(r"\A[a-f0-9]{64}\Z")
CPSESS = re.compile(r"\A/cpsess[0-9]{10}/")
SECRET = re.compile(r"\A[A-Za-z0-9_-]{43}\Z")
MAX_BODY_BYTES = 512 * 1024
TIMEOUT_SECONDS = 30


class LiveCheckError(RuntimeError):
    """An error with a deliberately sanitized diagnostic code."""

    def __init__(self, code: str):
        super().__init__(code)
        self.code = code if re.fullmatch(r"[a-z0-9-]{1,64}", code) else "check-failed"


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, request, response, code, message, headers, new_url):
        return None


def verify_source(path: str, expected_hash: str) -> None:
    if SHA256.fullmatch(expected_hash) is None:
        raise LiveCheckError("expected-hash-invalid")
    try:
        with open(path, "rb") as source:
            digest = hashlib.sha256(source.read()).hexdigest()
    except OSError as error:
        raise LiveCheckError("installed-source-unavailable") from error
    if digest != expected_hash:
        raise LiveCheckError("installed-source-mismatch")


def create_session_url(username: str) -> str:
    result = subprocess.run(
        [WHMAPI1, "--output=json", "create_user_session", f"user={username}", "service=cpaneld"],
        capture_output=True,
        text=True,
        timeout=TIMEOUT_SECONDS,
        check=False,
    )
    if result.returncode != 0:
        raise LiveCheckError("session-create-failed")
    try:
        payload = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise LiveCheckError("session-response-invalid") from error
    url = payload.get("data", {}).get("url")
    if not isinstance(url, str):
        raise LiveCheckError("session-url-missing")
    parts = urllib.parse.urlsplit(url)
    if (parts.scheme != "https" or not parts.hostname or parts.port != 2083
            or parts.username is not None or parts.password is not None or parts.fragment):
        raise LiveCheckError("session-url-invalid")
    return url


def request_page(
    opener: urllib.request.OpenerDirector,
    url: str,
    form: dict[str, str] | None = None,
    referer: str | None = None,
    timeout: float = TIMEOUT_SECONDS,
) -> tuple[int, str, str, str]:
    data = None
    headers = {"Accept": "text/html,application/xhtml+xml"}
    method = "GET"
    if form is not None:
        data = urllib.parse.urlencode(form).encode("ascii")
        headers.update({
            "Content-Type": "application/x-www-form-urlencoded",
            "Origin": urllib.parse.urlunsplit((*urllib.parse.urlsplit(url)[:2], "", "", "")),
        })
        if referer is not None:
            headers["Referer"] = referer
        method = "POST"
    request = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        response = opener.open(request, timeout=timeout)
    except urllib.error.HTTPError as error:
        response = error
    with closing(response):
        body = response.read(MAX_BODY_BYTES + 1)
        if len(body) > MAX_BODY_BYTES:
            raise LiveCheckError("page-too-large")
        return (
            response.code,
            body.decode("utf-8", "replace"),
            response.geturl(),
            response.headers.get("Cache-Control", ""),
        )


def plugin_url(landing_url: str) -> str:
    parts = urllib.parse.urlsplit(landing_url)
    match = re.search(r"/(cpsess[0-9]{10})(?:/|$)", parts.path)
    if parts.scheme != "https" or not parts.netloc or match is None:
        raise LiveCheckError("session-redirect-invalid")
    path = f"/{match.group(1)}/frontend/jupiter/orm/index.live.php"
    return urllib.parse.urlunsplit((parts.scheme, parts.netloc, path, "", ""))


def native_backend(body: str) -> str:
    fields = re.findall(r'name="orm_expected_backend" value="(redis|valkey)"', body)
    if len(fields) != 1:
        raise LiveCheckError("native-backend-preview-unavailable")
    return fields[0]


def page_has_account(body: str, username: str) -> bool:
    match = re.search(
        r"<p\b[^>]*>\s*Verified cPanel account:\s*<code\b[^>]*>([^<]*)</code>\s*</p>",
        body,
        re.IGNORECASE,
    )
    return match is not None and html.unescape(match.group(1)) == username


def page_auth_state(body: str) -> bool | None:
    section = re.search(
        r'<section\b[^>]*aria-labelledby=["\']orm-auth-title["\'][^>]*>.*?</section>',
        body,
        re.IGNORECASE | re.DOTALL,
    )
    if section is None:
        return None
    match = re.search(r"<strong>\s*Status:\s*</strong>\s*(Enabled|Disabled)", section.group(0), re.I)
    if match is None:
        return None
    return match.group(1).lower() == "enabled"


def page_instance_state(body: str) -> str | None:
    match = re.search(
        r'<p\b[^>]*class=["\'][^"\']*\borm-state\b[^"\']*["\'][^>]*>\s*([^<]+)</p>',
        body,
        re.IGNORECASE,
    )
    return html.unescape(match.group(1)).strip().lower().replace(" ", "_") if match else None


def one_time_secret(body: str) -> str:
    matches = re.findall(
        r'<code\b[^>]*id=["\']orm-rotated-secret["\'][^>]*>([^<]+)</code>',
        body,
        re.IGNORECASE,
    )
    if len(matches) != 1:
        raise LiveCheckError("one-time-secret-missing")
    secret = html.unescape(matches[0])
    if SECRET.fullmatch(secret) is None or body.count(secret) != 1:
        raise LiveCheckError("one-time-secret-invalid")
    return secret


def source_safe_file(path: Path, expected_uid: int, expected_gid: int, expected_mode: int) -> bytes:
    try:
        fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
        try:
            info = os.fstat(fd)
            if (not stat.S_ISREG(info.st_mode) or info.st_uid != expected_uid or info.st_gid != expected_gid
                    or stat.S_IMODE(info.st_mode) != expected_mode):
                raise LiveCheckError("instance-file-unsafe")
            chunks: list[bytes] = []
            while True:
                chunk = os.read(fd, 65536)
                if not chunk:
                    break
                chunks.append(chunk)
                if sum(map(len, chunks)) > 1024 * 1024:
                    raise LiveCheckError("instance-file-too-large")
            return b"".join(chunks)
        finally:
            os.close(fd)
    except LiveCheckError:
        raise
    except OSError as error:
        raise LiveCheckError("instance-file-unavailable") from error


def verify_fresh_account(username: str) -> Any:
    if pwd is None:
        raise LiveCheckError("root-linux-required")
    try:
        account = pwd.getpwnam(username)
    except KeyError as error:
        raise LiveCheckError("cpanel-account-unavailable") from error
    if account.pw_uid == 0 or not Path("/var/cpanel/users", username).is_file():
        raise LiveCheckError("cpanel-account-unavailable")
    verify_fresh_orm_state(username)
    runuser = shutil.which("runuser", path="/usr/sbin:/sbin:/usr/bin:/bin")
    if runuser is None:
        raise LiveCheckError("podman-inventory-unavailable")
    podman_result = subprocess.run(
        # `containers` is unavailable under cPanel's default jailshell/CageFS;
        # `list` is the account-scoped read-only inventory command available there.
        [runuser, "-u", username, "--", PODMAN, "list"],
        capture_output=True,
        text=True,
        timeout=TIMEOUT_SECONDS,
        env={"PATH": "/usr/bin:/bin", "HOME": account.pw_dir, "LANG": "C", "LC_ALL": "C"},
        check=False,
    )
    if podman_result.returncode != 0:
        raise LiveCheckError("podman-inventory-unavailable")
    try:
        containers = json.loads(podman_result.stdout)
    except json.JSONDecodeError as error:
        raise LiveCheckError("podman-inventory-invalid") from error
    if not isinstance(containers, dict) or containers:
        raise LiveCheckError("account-has-podman-cache")
    return account


def verify_fresh_orm_state(username: str) -> None:
    """Reject any prior ORM paths or per-account service state before SSO."""
    for path in (CONFIG_ROOT / username, DATA_ROOT / username):
        if path.exists() or path.is_symlink():
            raise LiveCheckError("account-not-fresh")

    systemctl = "/usr/bin/systemctl"
    if not os.path.isfile(systemctl):
        raise LiveCheckError("systemd-state-unavailable")
    environment = {"PATH": "/usr/bin:/bin", "LANG": "C", "LC_ALL": "C"}
    units = (
        (f"orm-instance@{username}.service", {"disabled"}),
        (f"orm-metrics-collect@{username}.timer", {"static"}),
        (f"orm-metrics-collect@{username}.service", {"static"}),
    )
    for unit, allowed_file_states in units:
        try:
            result = subprocess.run(
                [systemctl, "show", "--property=LoadState", "--property=ActiveState",
                 "--property=UnitFileState", "--value", unit],
                capture_output=True,
                text=True,
                timeout=TIMEOUT_SECONDS,
                env=environment,
                check=False,
            )
        except (OSError, subprocess.TimeoutExpired) as error:
            raise LiveCheckError("systemd-state-unavailable") from error
        state = result.stdout.splitlines()
        if result.returncode != 0 or len(state) != 3 or state[0] != "loaded":
            raise LiveCheckError("systemd-state-unavailable")
        if state[1] != "inactive" or state[2] not in allowed_file_states:
            raise LiveCheckError("account-not-fresh")


def verify_instance(username: str, account: Any) -> tuple[str, str, str]:
    config_dir = CONFIG_ROOT / username
    data_dir = DATA_ROOT / username
    manifest_path = config_dir / "manifest.json"
    try:
        directory_info = os.lstat(config_dir)
        data_info = os.lstat(data_dir)
    except OSError as error:
        raise LiveCheckError("instance-directories-unavailable") from error
    if (not stat.S_ISDIR(directory_info.st_mode) or directory_info.st_uid != 0
            or directory_info.st_gid != account.pw_gid or stat.S_IMODE(directory_info.st_mode) != 0o750
            or not stat.S_ISDIR(data_info.st_mode) or data_info.st_uid != account.pw_uid
            or data_info.st_gid != account.pw_gid or stat.S_IMODE(data_info.st_mode) != 0o700):
        raise LiveCheckError("instance-directories-unsafe")
    manifest_bytes = source_safe_file(manifest_path, 0, account.pw_gid, 0o640)
    try:
        manifest = json.loads(manifest_bytes)
    except (json.JSONDecodeError, UnicodeDecodeError) as error:
        raise LiveCheckError("instance-manifest-invalid") from error
    config_path = config_dir / "redis.conf"
    socket_path = data_dir / "redis.sock"
    if (not isinstance(manifest, dict) or manifest.get("uid") != account.pw_uid
            or manifest.get("gid") != account.pw_gid or manifest.get("backend") not in {"redis", "valkey"}
            or manifest.get("config") != str(config_path) or manifest.get("data") != str(data_dir)
            or manifest.get("socket") != str(socket_path)):
        raise LiveCheckError("instance-manifest-mismatch")
    config_bytes = source_safe_file(config_path, 0, account.pw_gid, 0o640)
    config_text = config_bytes.decode("utf-8", "strict")
    if re.search(r"^\s*(?:requirepass|user\s+default\s+on)\b", config_text, re.MULTILINE):
        raise LiveCheckError("auth-not-disabled")
    return manifest["backend"], str(socket_path), hashlib.sha256(config_bytes).hexdigest()


def redis_cli_path(backend: str) -> str:
    client = "valkey-cli" if backend == "valkey" else "redis-cli"
    for base in ("/usr/bin", "/usr/sbin", "/usr/local/bin", "/usr/local/sbin"):
        candidate = os.path.join(base, client)
        try:
            info = os.lstat(candidate)
        except OSError:
            continue
        if (stat.S_ISREG(info.st_mode) and info.st_uid == 0 and (info.st_mode & 0o022) == 0
                and os.access(candidate, os.X_OK)):
            return candidate
    raise LiveCheckError("native-client-unavailable")


def run_redis_cli(client: str, socket_path: str, arguments: list[str], secret: str | None = None) -> str:
    environment = {"PATH": "/usr/bin:/bin", "HOME": "/", "LANG": "C", "LC_ALL": "C"}
    if secret is not None:
        environment["REDISCLI_AUTH"] = secret
    try:
        result = subprocess.run(
            [client, "-s", socket_path, "--raw", *arguments],
            capture_output=True,
            text=True,
            timeout=10,
            env=environment,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        raise LiveCheckError("redis-cli-failed") from error
    if result.returncode != 0 or len(result.stdout) > 32768:
        raise LiveCheckError("redis-cli-failed")
    return result.stdout


def verify_empty_keyspace(client: str, socket_path: str, secret: str | None = None) -> None:
    deadline = time.monotonic() + 15
    last_error: LiveCheckError | None = None
    while True:
        try:
            if run_redis_cli(client, socket_path, ["PING"], secret).strip() == "PONG":
                break
            last_error = LiveCheckError("ping-failed")
        except LiveCheckError as error:
            last_error = error
        if time.monotonic() >= deadline:
            raise last_error or LiveCheckError("ping-failed")
        time.sleep(0.25)
    keyspace = run_redis_cli(client, socket_path, ["INFO", "keyspace"], secret)
    if any(re.match(r"^db[0-9]+:keys=[1-9][0-9]*", line) for line in keyspace.splitlines()):
        raise LiveCheckError("test-keyspace-not-empty")


def wait_for_auth_rate_limit_window(started_at: float | None) -> None:
    if started_at is None:
        return
    remaining = 61 - (time.monotonic() - started_at)
    if remaining > 0:
        time.sleep(remaining)


def systemd_state(username: str) -> str:
    result = subprocess.run(
        ["/usr/bin/systemctl", "is-active", f"orm-instance@{username}.service"],
        capture_output=True,
        text=True,
        timeout=10,
        check=False,
    )
    return result.stdout.strip() if result.returncode in {0, 3} else "unavailable"


def run(args: argparse.Namespace) -> int:
    if sys.platform != "linux" or os.geteuid() != 0:
        raise LiveCheckError("root-linux-required")
    if USERNAME.fullmatch(args.user) is None:
        raise LiveCheckError("account-invalid")
    for path, expected in (
        (CPANEL_PAGE, args.cpanel_page_sha256),
        (BROKER_MANAGER, args.broker_manager_sha256),
        (BROKER_CLIENT, args.broker_client_sha256),
        (SESSION_GUARD, args.guard_sha256),
    ):
        verify_source(path, expected)

    account = verify_fresh_account(args.user)
    secret: str | None = None
    provisioned = False
    auth_may_be_enabled = False
    auth_change_started: float | None = None
    target_url: str | None = None
    try:
        cookie_jar = http.cookiejar.CookieJar()
        get_opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(cookie_jar))
        post_opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(cookie_jar), NoRedirect())
        landing_url = create_session_url(args.user)
        status, _, landing_final, _ = request_page(get_opener, landing_url)
        if status != 200:
            raise LiveCheckError("sso-landing-failed")
        target_url = plugin_url(landing_final)
        native_url = target_url + "?orm_setup=native"
        status, body, final_url, _ = request_page(get_opener, native_url)
        if (status != 200 or not page_has_account(body, args.user)
                or "Initialize native cache" not in body or urllib.parse.urlsplit(final_url).netloc != urllib.parse.urlsplit(target_url).netloc):
            raise LiveCheckError("native-setup-unavailable")
        expected_backend = native_backend(body)
        if args.preflight_only:
            print("AUTH live-test preflight passed: source matched; account has no ORM/EA Podman state; native setup is available. No instance was provisioned.")
            return 0

        provisioned = True
        status, provision_body, _, no_cache = request_page(
            post_opener,
            native_url,
            {"orm_action": "provision", "orm_preset": "generic", "orm_expected_backend": expected_backend},
            native_url,
        )
        if status != 200:
            raise LiveCheckError(f"native-provision-http-{status}")
        if "could not be verified by the local ORM broker" in provision_body:
            raise LiveCheckError("native-provision-identity-failed")
        if "The requested action was not accepted" in provision_body:
            raise LiveCheckError("native-provision-action-rejected")
        if "The action could not be completed" in provision_body:
            raise LiveCheckError("native-provision-operation-failed")
        if "Current state: running" not in provision_body:
            raise LiveCheckError("native-provision-state-missing")
        if "no-store" not in no_cache.lower():
            raise LiveCheckError("native-provision-failed")
        if systemd_state(args.user) != "active":
            raise LiveCheckError("instance-not-active")

        backend, socket_path, initial_config_hash = verify_instance(args.user, account)
        client = redis_cli_path(backend)
        verify_empty_keyspace(client, socket_path)
        if page_auth_state(provision_body) is not False:
            raise LiveCheckError("initial-auth-state-invalid")

        auth_change_started = time.monotonic()
        status, rotate_body, _, no_cache = request_page(
            post_opener, native_url, {"orm_action": "auth.rotate"}, native_url
        )
        if status != 200 or "no-store" not in no_cache.lower():
            raise LiveCheckError("auth-rotate-failed")
        auth_may_be_enabled = True
        secret = one_time_secret(rotate_body)
        if page_auth_state(rotate_body) is not True:
            raise LiveCheckError("rotated-auth-state-invalid")
        verify_empty_keyspace(client, socket_path, secret)

        status, refreshed_body, _, no_cache = request_page(get_opener, native_url)
        if (status != 200 or "no-store" not in no_cache.lower()
                or secret in refreshed_body or page_auth_state(refreshed_body) is not True):
            raise LiveCheckError("refreshed-auth-page-invalid")

        # Rotate and disable intentionally share the broker's 60-second AUTH bucket.
        wait_for_auth_rate_limit_window(auth_change_started)
        status, disable_body, _, no_cache = request_page(
            post_opener, native_url, {"orm_action": "auth.disable"}, native_url
        )
        if (status != 200 or "no-store" not in no_cache.lower() or secret in disable_body
                or page_auth_state(disable_body) is not False):
            raise LiveCheckError("auth-disable-failed")
        auth_may_be_enabled = False
        secret = None
        verify_empty_keyspace(client, socket_path)
        _, _, final_config_hash = verify_instance(args.user, account)
        if final_config_hash != initial_config_hash:
            raise LiveCheckError("config-not-restored")

        status, _, _, _ = request_page(
            post_opener, native_url, {"orm_action": "stop"}, native_url
        )
        if status != 200:
            raise LiveCheckError("test-instance-stop-failed")
        stop_deadline = time.monotonic() + TIMEOUT_SECONDS
        stopped = False
        while time.monotonic() < stop_deadline:
            if systemd_state(args.user) == "inactive":
                status, stopped_body, _, _ = request_page(get_opener, native_url)
                if status == 200 and page_instance_state(stopped_body) == "stopped":
                    stopped = True
                    break
            time.sleep(0.25)
        if not stopped:
            raise LiveCheckError("test-instance-stop-failed")
        provisioned = False
    finally:
        if provisioned and target_url is not None:
            try:
                if auth_may_be_enabled:
                    wait_for_auth_rate_limit_window(auth_change_started)
                    request_page(post_opener, native_url, {"orm_action": "auth.disable"}, native_url)
                request_page(post_opener, native_url, {"orm_action": "stop"}, native_url)
            except Exception:
                print("Cleanup was incomplete; inspect only the disposable test account before further use.", file=sys.stderr)
        secret = None

    print("Current-source cPanel AUTH smoke passed: fresh native instance, empty keyspace, one-time secret redacted after rotation, AUTH disabled, config restored, and test service stopped.")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--user", required=True, help="explicit fresh disposable cPanel account")
    parser.add_argument("--cpanel-page-sha256", required=True)
    parser.add_argument("--broker-manager-sha256", required=True)
    parser.add_argument("--broker-client-sha256", required=True)
    parser.add_argument("--guard-sha256", required=True)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--preflight-only", action="store_true", help="verify safe preconditions without provisioning or changing AUTH")
    mode.add_argument("--execute", action="store_true", help="provision a fresh native instance, rotate/disable AUTH, and leave it stopped")
    args = parser.parse_args()
    try:
        return run(args)
    except LiveCheckError as error:
        print(f"Live cPanel AUTH smoke failed ({error.code}).", file=sys.stderr)
        return 1
    except Exception as error:  # Never print URLs, cookies, account data, secrets, or response bodies.
        print(f"Live cPanel AUTH smoke failed ({type(error).__name__}).", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
