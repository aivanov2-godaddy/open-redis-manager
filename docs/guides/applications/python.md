# Python

ORM connection details provide an account-private Unix socket for direct and EA Podman Redis/Valkey instances. Copy the socket path shown in your cPanel account into the application's protected `ORM_REDIS_SOCKET` environment setting. The application must run with permission to access that socket. This integration has no TCP endpoint.

Install `redis-py` in the application's isolated Python environment:

```python
import os
import redis

options = {
    "unix_socket_path": os.environ["ORM_REDIS_SOCKET"],
    "db": int(os.environ.get("ORM_REDIS_DATABASE", "0")),
    "decode_responses": True,
    "socket_connect_timeout": 1.5,
}
if os.environ.get("ORM_REDIS_PASSWORD"):
    options["password"] = os.environ["ORM_REDIS_PASSWORD"]

client = redis.Redis(**options)
client.ping()
```

For an ORM-managed direct instance, set `ORM_REDIS_PASSWORD` only if its cPanel connection details report AUTH configured. For a cPanel-owned EA Podman container, ORM does not determine the container's AUTH state; verify its configuration separately and set the password if required. Keep any password in protected application settings. Catch `redis.exceptions.RedisError` at an application boundary and emit redacted diagnostics; do not print environment variables or connection URLs.

See the [redis-py client documentation](https://redis.readthedocs.io/) for connection and retry options. The official [Redis client source](https://github.com/redis/redis-py/blob/master/redis/client.py) defines `unix_socket_path`. This example has not yet been validated across cPanel Python application environments.
