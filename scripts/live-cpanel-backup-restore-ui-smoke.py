#!/usr/bin/env python3
"""Exercise ORM backup and restore through an authenticated cPanel page.

Run as root on a disposable cPanel & WHM test host. This test starts a stopped,
isolated ORM-managed instance, writes two random synthetic keys, and submits the
same backup and restore forms used by the cPanel page. Restore replaces the
instance's complete dataset. Existing backups, running services, AUTH-enabled
instances, or incomplete source parity cause a fail-closed exit.
"""

from __future__ import annotations

import argparse
import hashlib
import http.cookiejar
import json
import os
import re
import shlex
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from contextlib import closing
from pathlib import Path

try:
    import pwd
except ModuleNotFoundError:  # --self-test also runs on Windows developers' machines.
    pwd = None

CPANEL_ROOT = "/usr/local/cpanel"
WHMAPI1 = f"{CPANEL_ROOT}/bin/whmapi1"
PLUGIN_PATH = "/frontend/jupiter/orm/index.live.php"
MAX_HTML_BYTES = 4 * 1024 * 1024
MAX_BACKUP_BYTES = 134_217_728
TIMEOUT_SECONDS = 360
USERNAME = re.compile(r"\A[a-zA-Z0-9_-]{1,16}\Z")
CPSESS = re.compile(r"\A/cpsess[0-9]{10}/")
SNAPSHOT_ID = re.compile(r"\Asnapshot-[0-9]{10}-[a-f0-9]{8}[.]rdb\Z")
SNAPSHOT_RECEIPT = re.compile(
    r"Backup created:\s*(snapshot-[0-9]{10}-[a-f0-9]{8}[.]rdb)[.]"
)
RESTORE_RECEIPT = re.compile(
    r"Restored snapshot\s+(snapshot-[0-9]{10}-[a-f0-9]{8}[.]rdb)[.]\s*"
    r"Safety snapshot\s+(snapshot-[0-9]{10}-[a-f0-9]{8}[.]rdb)"
    r"\s+was created first; cache state:\s*running[.]"
)
PHP_CANDIDATES = (
    "/opt/cpanel/ea-php85/root/usr/bin/php",
    "/usr/bin/php",
)
CLI_BY_BACKEND = {
    "redis": ("/usr/bin/redis-cli", "/usr/local/bin/redis-cli"),
    "valkey": ("/usr/bin/valkey-cli", "/usr/local/bin/valkey-cli"),
}
PHP_BROKER_STATUS = r'''require_once "/usr/local/cpanel/3rdparty/orm/src/Orm/Cpanel/BrokerClient.php";
$c = new \Orm\Cpanel\BrokerClient();
$s = $c->request("instance.status");
$a = $c->request("instance.auth.status");
$b = $c->request("backup.list");
if (!is_array($s) || !is_array($a) || !is_array($b)) { exit(2); }
echo json_encode([
  "state" => $s["state"] ?? null,
  "status_success" => $s["success"] ?? false,
  "auth_success" => $a["success"] ?? false,
  "auth_configured" => $a["auth_configured"] ?? null,
  "backup_success" => $b["success"] ?? false,
  "backups" => array_map(static fn ($x) => $x["id"] ?? null, $b["backups"] ?? []),
], JSON_UNESCAPED_SLASHES), PHP_EOL;
'''


class SmokeFailure(RuntimeError):
    pass


def require(condition: bool, reason: str) -> None:
    if not condition:
        raise SmokeFailure(reason)


def valid_snapshot_id(value: object) -> bool:
    return isinstance(value, str) and SNAPSHOT_ID.fullmatch(value) is not None


def parse_create_receipt(html: str) -> str | None:
    match = SNAPSHOT_RECEIPT.search(html)
    return match.group(1) if match else None


def parse_restore_receipt(html: str, selected: str) -> str | None:
    match = RESTORE_RECEIPT.search(html)
    if match is None or match.group(1) != selected:
        return None
    return match.group(2)


def download_contract(status: int, content_type: str, disposition: str,
                      size: int, magic: bytes, expected_id: str,
                      content_length: str | None) -> bool:
    filename = re.search(r'(?:^|;)\s*filename="?([^";]+)', disposition, re.IGNORECASE)
    return (
        status == 200
        and content_type.split(";", 1)[0].strip().lower() == "application/octet-stream"
        and disposition.lower().startswith("attachment;")
        and filename is not None and filename.group(1) == expected_id
        and 5 <= size <= MAX_BACKUP_BYTES
        and magic == b"REDIS"
        and content_length is not None and content_length.isdecimal()
        and int(content_length) == size
    )


def self_test() -> None:
    selected = "snapshot-0000000001-a1b2c3d4.rdb"
    safety = "snapshot-0000000002-b2c3d4e5.rdb"
    create = f"<p role=\"status\">Backup created: {selected}.</p>"
    restore = (
        f"<p role=\"status\">Restored snapshot {selected}. Safety snapshot {safety} "
        "was created first; cache state: running.</p>"
    )
    require(valid_snapshot_id(selected), "self-test-valid-id")
    require(not valid_snapshot_id("../dump.rdb"), "self-test-path-traversal")
    require(parse_create_receipt(create) == selected, "self-test-create-receipt")
    require(parse_restore_receipt(restore, selected) == safety, "self-test-restore-receipt")
    require(parse_restore_receipt(restore, safety) is None, "self-test-selected-id-binding")
    require(download_contract(200, "application/octet-stream", f'attachment; filename="{selected}"',
                              9, b"REDIS", selected, "9"),
            "self-test-download-success")
    require(not download_contract(404, "text/html", "", 0, b"", selected, "0"),
            "self-test-download-failure")
    print("PASS: authenticated backup/restore UI contract assertions")


def installed_source_parity(repo_root: Path) -> None:
    helper = repo_root / "packaging" / "lib.sh"
    require(helper.is_file(), "source-helper-missing")
    command = f"source {shlex.quote(str(helper))}; orm_installation_matches_current_package"
    result = subprocess.run(
        ["/bin/bash", "-c", command], capture_output=True, text=True,
        timeout=60, check=False,
    )
    require(result.returncode == 0, "installed-source-mismatch")


def create_session_url(username: str) -> str:
    result = subprocess.run(
        [WHMAPI1, "--output=json", "create_user_session", f"user={username}", "service=cpaneld"],
        capture_output=True, text=True, timeout=TIMEOUT_SECONDS, check=False,
    )
    require(result.returncode == 0, "sso-session-create-failed")
    try:
        payload = json.loads(result.stdout)
        url = payload.get("data", {}).get("url")
    except (json.JSONDecodeError, AttributeError):
        url = None
    require(isinstance(url, str), "sso-session-response-invalid")
    parts = urllib.parse.urlsplit(url)
    require(
        parts.scheme == "https" and bool(parts.hostname) and parts.port == 2083
        and parts.username is None and parts.password is None and not parts.fragment,
        "sso-session-url-invalid",
    )
    return url


class CpanelSession:
    def __init__(self, username: str) -> None:
        jar = http.cookiejar.CookieJar()
        self.opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))
        landing_status, _, landing_url, _ = self._open(create_session_url(username), MAX_HTML_BYTES)
        landing = urllib.parse.urlsplit(landing_url)
        require(landing_status == 200 and landing.scheme == "https" and bool(landing.netloc),
                "sso-landing-failed")
        token_match = re.search(r"/(cpsess[0-9]{10})(?:/|$)", landing.path)
        require(token_match is not None, "sso-session-token-missing")
        self.origin = f"{landing.scheme}://{landing.netloc}"
        self.token = token_match.group(1)
        self.path = f"/{self.token}{PLUGIN_PATH}"
        self.url = urllib.parse.urlunsplit((landing.scheme, landing.netloc, self.path, "", ""))

    def _open(self, url: str, limit: int, data: bytes | None = None):
        request = urllib.request.Request(
            url,
            data=data,
            headers={"Content-Type": "application/x-www-form-urlencoded"} if data is not None else {},
            method="POST" if data is not None else "GET",
        )
        try:
            response = self.opener.open(request, timeout=TIMEOUT_SECONDS)
        except urllib.error.HTTPError as error:
            response = error
        with closing(response):
            body = response.read(limit + 1)
            require(len(body) <= limit, "http-response-too-large")
            return response.code, response.headers, response.geturl(), body

    def page(self, fields: dict[str, str] | None = None):
        data = urllib.parse.urlencode(fields).encode("ascii") if fields is not None else None
        status, headers, final_url, body = self._open(self.url, MAX_HTML_BYTES, data)
        final = urllib.parse.urlsplit(final_url)
        require(final.netloc == urllib.parse.urlsplit(self.origin).netloc
                and CPSESS.match(final.path) is not None, "plugin-session-route-invalid")
        return status, headers, body.decode("utf-8", "replace")

    def download(self, backup_id: str) -> bool:
        require(valid_snapshot_id(backup_id), "download-id-invalid")
        url = self.url + "?orm_backup=" + urllib.parse.quote(backup_id, safe="")
        for attempt in range(5):
            status, headers, final_url, body = self._open(url, MAX_BACKUP_BYTES)
            final = urllib.parse.urlsplit(final_url)
            require(final.netloc == urllib.parse.urlsplit(self.origin).netloc
                    and final.path == self.path and CPSESS.match(final.path) is not None,
                    "download-session-route-invalid")
            if download_contract(
                status,
                headers.get("Content-Type", ""),
                headers.get("Content-Disposition", ""),
                len(body),
                body[:5],
                backup_id,
                headers.get("Content-Length"),
            ):
                return True
            if attempt < 4:
                time.sleep(1)
        return False


def php_binary() -> str:
    for candidate in PHP_CANDIDATES:
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    raise SmokeFailure("cpanel-php-unavailable")


def broker_state(username: str) -> dict:
    require(pwd is not None, "account-identity-unavailable")
    account = pwd.getpwnam(username)
    for attempt in range(30):
        result = subprocess.run(
            ["/usr/sbin/runuser", "-u", username, "--", php_binary(), "-r", PHP_BROKER_STATUS],
            capture_output=True, text=True, timeout=TIMEOUT_SECONDS, check=False,
            env={**os.environ, "HOME": account.pw_dir},
        )
        require(result.returncode == 0, "account-broker-query-failed")
        try:
            value = json.loads(result.stdout)
        except json.JSONDecodeError as error:
            raise SmokeFailure("account-broker-response-invalid") from error
        require(isinstance(value, dict), "account-broker-response-invalid")
        backups = value.get("backups")
        require(not isinstance(backups, list) or all(valid_snapshot_id(item) for item in backups),
                "account-broker-response-invalid")
        if (value.get("status_success") is True and value.get("auth_success") is True
                and value.get("auth_configured") is False and value.get("backup_success") is True
                and value.get("state") in {"stopped", "running"} and isinstance(backups, list)):
            return value
        if attempt < 29:
            time.sleep(1)
    raise SmokeFailure("account-preflight-failed")


def instance_socket(username: str) -> tuple[str, str]:
    manifest = Path("/etc/orm-instances") / username / "manifest.json"
    try:
        stat = manifest.lstat()
        require(manifest.is_file() and not manifest.is_symlink() and stat.st_uid == 0
                and stat.st_nlink == 1, "instance-manifest-unsafe")
        content = json.loads(manifest.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise SmokeFailure("instance-manifest-unavailable") from error
    data = f"/var/lib/orm-instances/{username}"
    socket = content.get("socket")
    require(content.get("data") == data and socket == f"{data}/redis.sock", "instance-path-unexpected")
    candidates = CLI_BY_BACKEND.get(content.get("backend"))
    require(candidates is not None, "instance-backend-unsupported")
    cli = next((path for path in candidates if os.path.isfile(path) and os.access(path, os.X_OK)), None)
    require(cli is not None, "backend-cli-unavailable")
    return socket, cli


def redis_command(username: str, cli: str, socket: str, *arguments: str) -> str:
    result = subprocess.run(
        ["/usr/sbin/runuser", "-u", username, "--", cli, "-s", socket, "--raw", *arguments],
        capture_output=True, text=True, timeout=30, check=False,
    )
    require(result.returncode == 0, "redis-command-failed")
    return result.stdout.rstrip("\r\n")


def backup_directory(username: str) -> tuple[Path, int, int]:
    require(pwd is not None, "account-identity-unavailable")
    account = pwd.getpwnam(username)
    data_root = Path("/var/lib/orm-instances")
    root = data_root / ".orm-backups"
    directory = root / username
    for path, uid, gid, mode in (
        (data_root, 0, 0, 0o711), (root, 0, 0, 0o711),
        (directory, 0, account.pw_gid, 0o750),
    ):
        info = path.lstat()
        require(path.is_dir() and not path.is_symlink() and info.st_uid == uid
                and info.st_gid == gid and info.st_nlink >= 2
                and info.st_mode & 0o777 == mode, "backup-directory-unsafe")
    return directory, account.pw_uid, account.pw_gid


def cleanup_created_backups(username: str, expected_ids: set[str]) -> None:
    if not expected_ids:
        return
    state = broker_state(username)
    listed = set(state["backups"])
    require(listed.issubset(expected_ids), "unexpected-backup-preserved")
    directory, uid, gid = backup_directory(username)
    for backup_id in listed:
        require(valid_snapshot_id(backup_id) and backup_id in expected_ids, "cleanup-id-invalid")
        path = directory / backup_id
        info = path.lstat()
        require(path.is_file() and not path.is_symlink() and info.st_uid == 0
                and info.st_gid == gid and info.st_nlink == 1
                and info.st_mode & 0o777 == 0o640 and 0 < info.st_size <= MAX_BACKUP_BYTES
                and path.resolve(strict=True) == path, "cleanup-file-unsafe")
        os.unlink(path)
    require(broker_state(username)["backups"] == [], "cleanup-verification-failed")


def provider_and_podman_fingerprint() -> tuple[str, str | None, tuple[str, ...]]:
    command = "/usr/local/cpanel/scripts/ea-podman"
    result = subprocess.run(
        [command, "containers"], capture_output=True, text=True,
        timeout=TIMEOUT_SECONDS, check=False,
    )
    require(result.returncode == 0, "podman-inventory-unavailable")
    start = result.stdout.find("{")
    require(start >= 0, "podman-inventory-invalid")
    try:
        inventory = json.loads(result.stdout[start:])
    except json.JSONDecodeError as error:
        raise SmokeFailure("podman-inventory-invalid") from error
    podman_hash = hashlib.sha256(
        json.dumps(inventory, sort_keys=True, separators=(",", ":")).encode("utf-8")
    ).hexdigest()

    provider_config = Path("/etc/orm-provider-events.json")
    if provider_config.exists() or provider_config.is_symlink():
        info = provider_config.lstat()
        require(provider_config.is_file() and not provider_config.is_symlink()
                and info.st_uid == 0 and info.st_nlink == 1,
                "provider-config-unsafe")
        provider_hash = hashlib.sha256(provider_config.read_bytes()).hexdigest()
    else:
        provider_hash = None

    states: list[str] = []
    for unit in (
        "orm-provider-events.service", "orm-provider-events.timer",
        "orm-podman-metrics.service", "orm-podman-metrics.timer",
    ):
        status = subprocess.run(
            ["/usr/bin/systemctl", "is-active", unit], capture_output=True,
            text=True, timeout=30, check=False,
        )
        state = status.stdout.strip()
        require(state in {"active", "inactive", "failed", "activating", "deactivating", "unknown"},
                "provider-unit-state-invalid")
        states.append(state)
    return podman_hash, provider_hash, tuple(states)


def restore_audit_present(username: str, since: int) -> bool:
    account = json.dumps(username)
    start = max(0, int(since))
    code = (
        'require_once "/usr/local/cpanel/3rdparty/orm/src/Orm/Security/WhmAuditLog.php"; '
        '$result=(new \\Orm\\Security\\WhmAuditLog())->read(' + str(start) + ',time(),'
        '["account"=>' + account + ',"action"=>"backup.restore","result"=>"success"]); '
        'if (!is_array($result) || ($result["success"] ?? false) !== true) exit(2); '
        'foreach (($result["records"] ?? []) as $record) {'
        'if (($record["source"] ?? null)==="orm-broker" && ($record["account"] ?? null)==='
        + account + ' && ($record["action"] ?? null)==="backup.restore" '
        '&& ($record["result"] ?? null)==="success" && ($record["state"] ?? null)==="running") '
        '{ echo "1"; exit(0); }} echo "0";'
    )
    result = subprocess.run(
        [php_binary(), "-r", code], capture_output=True, text=True,
        timeout=TIMEOUT_SECONDS, check=False,
    )
    require(result.returncode == 0, "restore-audit-query-failed")
    return result.stdout.strip() == "1"


def verify_install_and_preflight(repo_root: Path, username: str):
    require(os.geteuid() == 0 and sys.platform == "linux", "root-linux-required")
    require(USERNAME.fullmatch(username) is not None, "account-invalid")
    require(os.path.isfile(WHMAPI1) and os.access(WHMAPI1, os.X_OK), "whmapi-unavailable")
    installed_source_parity(repo_root)
    state = broker_state(username)
    require(state["state"] == "stopped", "instance-must-start-stopped")
    require(state["backups"] == [], "existing-backups-present")
    socket, cli = instance_socket(username)
    session = CpanelSession(username)
    status, _, html = session.page()
    require(status == 200 and "Open Redis Manager" in html, "cpanel-page-unavailable")
    require('name="orm_action" value="backup.create"' in html,
            "backup-ui-not-visible")
    environment = provider_and_podman_fingerprint()
    return state, socket, cli, session, environment


def run_smoke(repo_root: Path, username: str, acknowledged: bool) -> None:
    require(acknowledged, "disposable-instance-ack-required")
    initial, socket, cli, session, initial_environment = verify_install_and_preflight(repo_root, username)
    require(initial["state"] == "stopped" and initial["backups"] == [], "baseline-changed")

    random_prefix = "orm:ui-smoke:" + os.urandom(12).hex()
    marker = random_prefix + ":marker"
    late = random_prefix + ":late"
    marker_value = os.urandom(16).hex()
    created_ids: set[str] = set()
    restore_verified = False
    synthetic_keys_written = False
    initial_key_count: int | None = None
    try:
        status, _, html = session.page({"orm_action": "start"})
        started = broker_state(username)["state"] == "running"
        require(status == 200 and "Current state: running" in html and started,
                "ui-start-failed")
        require(broker_state(username)["state"] == "running", "start-state-not-running")
        require(redis_command(username, cli, socket, "PING") == "PONG", "instance-ping-failed")
        raw_key_count = redis_command(username, cli, socket, "DBSIZE")
        require(raw_key_count.isdecimal(), "initial-key-count-invalid")
        initial_key_count = int(raw_key_count)
        require(redis_command(username, cli, socket, "EXISTS", marker) == "0"
                and redis_command(username, cli, socket, "EXISTS", late) == "0", "synthetic-key-collision")
        require(redis_command(username, cli, socket, "SET", marker, marker_value) == "OK",
                "baseline-marker-write-failed")
        synthetic_keys_written = True

        status, _, html = session.page({"orm_action": "backup.create"})
        created_id = parse_create_receipt(html) if status == 200 else None
        require(created_id is not None, "ui-backup-create-failed")
        created_ids.add(created_id)

        status, _, html = session.page()
        require(status == 200 and created_id in html and "Download backup" in html,
                "ui-backup-list-missing")
        require('name="orm_action" value="backup.restore"' in html
                and f'name="orm_backup_id" value="{created_id}"' in html,
                "ui-backup-restore-form-missing")
        require(session.download(created_id), "ui-backup-download-failed")

        require(redis_command(username, cli, socket, "SET", marker, "after-snapshot") == "OK"
                and redis_command(username, cli, socket, "SET", late, os.urandom(16).hex()) == "OK",
                "post-snapshot-write-failed")
        # backup.create and backup.restore share the broker's 60-second lifecycle bucket.
        print("Waiting for the backup lifecycle cooldown before restore", flush=True)
        time.sleep(61)
        restore_started = int(time.time())
        status, _, html = session.page({
            "orm_action": "backup.restore", "orm_backup_id": created_id,
        })
        safety_id = parse_restore_receipt(html, created_id) if status == 200 else None
        require(safety_id is not None, "ui-backup-restore-failed")
        created_ids.add(safety_id)
        require(restore_audit_present(username, restore_started), "restore-audit-event-missing")
        require(redis_command(username, cli, socket, "PING") == "PONG", "restore-ping-failed")
        require(redis_command(username, cli, socket, "GET", marker) == marker_value,
                "baseline-marker-not-restored")
        require(redis_command(username, cli, socket, "EXISTS", late) == "0",
                "post-snapshot-key-remained")
        require(redis_command(username, cli, socket, "DEL", marker, late) == "1",
                "synthetic-key-cleanup-failed")
        synthetic_keys_written = False
        require(redis_command(username, cli, socket, "DBSIZE") == str(initial_key_count),
                "dataset-size-not-restored")
        status, _, html = session.page()
        require(status == 200 and created_id in html and safety_id in html,
                "selected-or-safety-backup-not-listed")
        restore_verified = True
    finally:
        current = broker_state(username)
        if synthetic_keys_written and current["state"] == "running":
            require(redis_command(username, cli, socket, "DEL", marker, late) in {"0", "1", "2"},
                    "synthetic-key-cleanup-failed")
            require(redis_command(username, cli, socket, "EXISTS", marker) == "0"
                    and redis_command(username, cli, socket, "EXISTS", late) == "0",
                    "synthetic-key-cleanup-failed")
        if current["state"] == "running":
            if initial["state"] == "stopped":
                status, _, _ = session.page({"orm_action": "stop"})
                require(status == 200, "ui-stop-submit-failed")
                require(broker_state(username)["state"] == "stopped", "ui-stop-failed")
        require(broker_state(username)["state"] == initial["state"],
                "baseline-service-state-not-restored")
        if restore_verified:
            cleanup_created_backups(username, created_ids)
            require(provider_and_podman_fingerprint() == initial_environment,
                    "provider-or-podman-state-changed")

    print("PASS: source-matched authenticated cPanel backup create/list/download/restore; data and stopped service state verified; smoke keys and snapshots cleaned")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--self-test", action="store_true")
    mode.add_argument("--preflight", action="store_true")
    mode.add_argument("--run", action="store_true")
    parser.add_argument("--cpanel-user", help="test cPanel account; omitted for --self-test")
    args = parser.parse_args()
    try:
        if args.self_test:
            self_test()
            return 0
        require(args.cpanel_user is not None, "cpanel-user-required")
        username = args.cpanel_user
        repo_root = Path(__file__).resolve().parent.parent
        if args.preflight:
            verify_install_and_preflight(repo_root, username)
            print("PASS: source parity, stopped instance, empty backup inventory, and authenticated backup UI preflight; no service or data mutation")
            return 0
        run_smoke(
            repo_root, username,
            os.environ.get("ORM_DISPOSABLE_INSTANCE_ACK") == "I_UNDERSTAND_RESTORE_REPLACES_DATA",
        )
        return 0
    except Exception as error:  # Avoid printing URLs, account state, backup IDs, or values.
        reason = error.args[0] if isinstance(error, SmokeFailure) and error.args else "error"
        if not isinstance(reason, str) or re.fullmatch(r"[a-z-]{1,64}", reason) is None:
            reason = "error"
        print(f"FAIL: {reason}")
        return 1


if __name__ == "__main__":
    sys.exit(main())
