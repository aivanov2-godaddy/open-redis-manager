# Drupal Redis connection

The cPanel connection panel supplies settings for the authenticated account's Unix socket and database 0. The snippet configures the connection only: it does not edit Drupal files, enable caching, change Drupal locks or queues, or verify connectivity.

1. Check that the [Drupal Redis module](https://www.drupal.org/project/redis) version supports your Drupal version, and install it using the module's instructions. Enable the PhpRedis extension in the PHP runtime serving the site.
2. Back up the site's configuration. Place the ORM connection snippet in the site's protected `settings.php` or an included settings file. The socket path must be accessible to the site runtime, including any CageFS or container boundary.
3. If ORM AUTH is enabled, supply `ORM_REDIS_PASSWORD` through the application's protected environment; the snippet refuses a missing or empty value. For an EA Podman cache, check that container's authentication separately and, if needed, configure its password using the module's documented `redis.connection.password` setting. Do not put a password in a publicly readable file.
4. Choose which cache bins and services should use Redis. Follow the module's [configuration guide](https://project.pages.drupalcode.org/redis/), including its service-container guidance. Its example services file also changes lock and flood services; review those effects before including it. The module's [PhpRedis guide](https://project.pages.drupalcode.org/redis/README.PhpRedis/#connect-via-unix-socket) specifies the socket path as the host and port `0`.
5. Test on a staging site first. Verify Drupal's Redis report and a cache write/read using the site's runtime, and confirm the application can recover if the cache is unavailable. ORM does not test the Drupal module or the site's PHP extensions.

The module supports multiple clients and Drupal versions; this helper targets PhpRedis and does not establish compatibility with every version or deployment. ORM-managed instances and account-owned cPanel Podman containers have separate lifecycle and backup controls.
