#!/usr/bin/env python3
"""Exercise the CLI probe against disposable, same-user Unix-socket servers."""

import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import sys
import tempfile
import time


ROOT = Path(__file__).resolve().parents[1]
PROBE = ROOT / "scripts" / "probe-php-socket.php"


def main():
    if sys.platform != "linux" or os.geteuid() == 0:
        sys.exit("Run this test as an unprivileged Linux user.")
    if len(sys.argv) != 4:
        sys.exit("Usage: php-socket-live.py PHP REDIS_SERVER VALKEY_SERVER")
    php, redis, valkey = (shutil.which(arg) for arg in sys.argv[1:])
    if not all((php, redis, valkey)):
        sys.exit("PHP and both server executables are required.")
    extension = subprocess.run(
        [php, "-r", "exit(extension_loaded('redis') && function_exists('posix_geteuid') ? 0 : 1);"],
        capture_output=True, timeout=10, check=False,
    )
    if extension.returncode:
        sys.exit("PHP CLI requires the redis and posix extensions.")

    def probe(socket, password, expected):
        result = subprocess.run(
            [php, str(PROBE)], input=json.dumps({"socket": str(socket), "password": password}),
            capture_output=True, text=True, timeout=8, check=False,
        )
        try:
            response = json.loads(result.stdout)
        except ValueError as exc:
            raise RuntimeError("Probe returned an invalid response") from exc
        if (response.get("status") != expected or result.returncode != (0 if expected == "connected" else 1)
                or set(response) != {"status", "php_version", "redis_extension"}
                or response["redis_extension"] is not True):
            raise RuntimeError("Probe outcome did not match the expected fixed response")

    for label, server in (("Redis", redis), ("Valkey", valkey)):
        with tempfile.TemporaryDirectory(prefix="orm-probe-") as directory:
            base = Path(directory)
            socket = base / "cache.sock"
            password = secrets.token_hex(32)
            config = base / "server.conf"
            config.write_text(
                f'port 0\nunixsocket "{socket}"\nunixsocketperm 700\n'
                f'dir "{base}"\nsave ""\nappendonly no\nrequirepass {password}\n',
                encoding="utf-8",
            )
            config.chmod(0o600)
            with (base / "server.log").open("wb") as log:
                process = subprocess.Popen([server, str(config)], stdout=log, stderr=log)
                try:
                    deadline = time.monotonic() + 15
                    while not socket.exists() and process.poll() is None and time.monotonic() < deadline:
                        time.sleep(0.05)
                    if not socket.exists() or process.poll() is not None:
                        raise RuntimeError(f"{label} fixture failed to start")
                    probe(socket, password, "connected")
                    probe(socket, "incorrect-fixture-password", "authentication_failed")
                    probe(socket, None, "ping_failed")
                    probe(base / "missing.sock", None, "connection_failed")
                finally:
                    process.terminate()
                    try:
                        process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait(timeout=5)
        print(f"{label} socket probe: 4 checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
