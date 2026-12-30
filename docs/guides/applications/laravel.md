# Laravel

Enable PhpRedis in the PHP runtime serving your application and in the runtime
used by its workers. In cPanel, open ORM's connection details and copy the
Laravel helper for your instance into the application's protected `.env` file.
Use the exact socket path from that helper. It escapes spaces, `#`, quotes,
backslashes and interpolation markers for phpdotenv.

```dotenv
REDIS_CLIENT=phpredis
REDIS_HOST="/var/lib/orm-instances/<your-cpanel-account>/redis.sock"
REDIS_PORT=0
REDIS_DB=0
# Cache flush clears DB 0, including sessions and jobs. Use a separate cache DB when available.
REDIS_CACHE_DB=0
```

[Laravel's Unix socket settings](https://laravel.com/docs/13.x/redis#unix-socket-connections)
use port `0`. Check the application's `config/database.php` and remove any
conflicting `REDIS_URL` override before switching to the socket.

Laravel's [default Redis configuration](https://github.com/laravel/laravel/blob/13.x/config/database.php)
uses database 0 for the default connection and database 1 for the cache.
An ORM instance with one database accepts only database 0. The helper selects
it for both connections. **Flushing the cache can delete every key in the
selected database**, including sessions and queued jobs. Use a dedicated
cache database when the instance has one available, or isolate cache data
in its own instance. A key prefix cannot protect other data from a flush.

## Authentication

- **AUTH off** — Remove stale Redis credentials from the application's settings.
- **AUTH required** — Supply a nonempty `ORM_REDIS_PASSWORD` through the protected
  deployment environment before Laravel reads `.env`. If you define it in `.env`,
  place it above `REDIS_PASSWORD=${ORM_REDIS_PASSWORD}`. A missing value can leave
  the literal placeholder as the password. Alternatively, inject `REDIS_PASSWORD`
  directly and omit the interpolation line.
- **EA Podman** — Verify AUTH with the container owner. Set `REDIS_PASSWORD`
  through protected configuration only when required.

Check that the password is available before rebuilding the
[configuration cache](https://laravel.com/docs/13.x/configuration#configuration-caching).
Keep credentials, `.env` files and cached configuration out of support logs.
After a configuration change or password rotation, rebuild cached configuration
and restart long-running workers through the normal deployment process. Verify
cache reads and writes, session continuity and queues separately for the
features your application uses.
