# Python

ORM connection details provide an account-private Unix socket for direct and EA Podman Redis/Valkey instances. Copy the socket path shown in your cPanel account into the application's protected `ORM_REDIS_SOCKET` environment setting. The application must run with permission to access that socket. This integration has no TCP endpoint.

The following example targets `redis-py` 6.4.0 in the application's isolated Python environment:

```python
import os
import redis
from redis.backoff import NoBackoff
from redis.retry import Retry

options = {
    "unix_socket_path": os.environ["ORM_REDIS_SOCKET"],
    "db": int(os.environ.get("ORM_REDIS_DATABASE", "0")),
    "decode_responses": True,
    "socket_timeout": 1.5,
    "retry": Retry(NoBackoff(), 0),
}
if os.environ.get("ORM_REDIS_PASSWORD"):
    options["password"] = os.environ["ORM_REDIS_PASSWORD"]

client = redis.Redis(**options)
try:
    client.ping()
except redis.exceptions.RedisError:
    raise RuntimeError("Cache connection or authentication failed.") from None
```

The socket timeout limits how long the client waits for a reply. In redis-py
6.4.0 the Unix client leaves its initial connect timeout unset. Use an
application deadline for the whole request. This example disables automatic
retries, including retries of later writes when you reuse this client.
See the [Unix socket implementation](https://redis.readthedocs.io/en/v6.4.0/_modules/redis/connection.html#UnixDomainSocketConnection)
and [retry options](https://redis.readthedocs.io/en/v6.4.0/retry.html).

For an ORM-managed direct instance, set `ORM_REDIS_PASSWORD` only if its cPanel connection details report AUTH configured. For a cPanel-owned EA Podman container, ORM does not determine the container's AUTH state; verify its configuration separately and set the password if required. Keep any password in protected application settings. Catch `redis.exceptions.RedisError` at an application boundary and emit redacted diagnostics; do not print environment variables or connection URLs.

[Isolated client checks](../../validation/records/2026-12-30-python-cache-socket.md) exercised this guide and the generated examples against Redis and Valkey using temporary Unix sockets. Verify socket access in your actual cPanel Python application environment.
