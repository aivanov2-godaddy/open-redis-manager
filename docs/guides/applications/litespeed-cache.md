# LiteSpeed Cache for WordPress

LiteSpeed Cache can use a Redis-compatible object cache when the required WordPress plugin and PHP Redis client are available. The web server's cache features and Redis object cache are separate configuration layers.

## What ORM can detect

From the authenticated cPanel page, choose **Scan for common applications** to check account-owned domain roots. ORM first looks for its fixed WordPress markers, then checks the [LiteSpeed Cache for WordPress plugin entry file](https://github.com/litespeedtech/lscache_wp/blob/master/litespeed-cache.php) at `wp-content/plugins/litespeed-cache/litespeed-cache.php` within the same root. It uses filesystem metadata only and never opens WordPress configuration, plugin settings, cache keys, sessions, or page content. The scan is bounded to 32 roots and a 150 ms cooperative deadline. A found marker is reported as detected; an absent marker is reported only when at least one verified WordPress root was checked with complete root coverage. If no verified WordPress root exists, the result is not applicable. A domain record without a document root, or other missing, malformed, unsafe, or incomplete root coverage, leaves absence unknown. Observed symlinks and special files are rejected. Path-based metadata checks cannot eliminate a concurrent filesystem rename race.

A marker suggests that the plugin file is present. It does **not** prove the plugin is active, LiteSpeed Web Server is running, WooCommerce is installed, or the site is connected to Redis or Valkey. ORM labels the connection **unverified**. The account owner can keep the marker result, report the plugin present, or dismiss an incorrect suggestion. This choice is stored as a fixed enum in private account-owned ORM metadata; a self-report is labelled as such and does not change the raw scan result or any application file. If storage or account identity cannot be verified, the preference control fails closed.

This detection has source-level tests. The installed cPanel page and alternate account layouts, including CageFS, still require validation on an isolated disposable account before a supported-host claim.

## Setup checklist

1. Enable the Redis extension for the PHP version selected by the site. On CloudLinux, use PHP Selector; on EasyApache, install the matching PHP extension package through the server administrator.
2. Confirm that the LiteSpeed Cache plugin version exposes Redis object-cache settings.
3. In LiteSpeed Cache → Cache → Object, choose Redis and enter the socket path shown by ORM as Host, `0` as Port, and the selected database ID (normally `0`). Leave Password blank when AUTH is disabled. If you enable AUTH in ORM, enter the generated password through the plugin's protected setting.
4. Save the settings, enable object caching, and confirm the plugin reports a connected backend.
5. Test cache invalidation for content updates and WooCommerce checkout/cart flows before enabling the configuration broadly.

Confirm that your LiteSpeed Cache version supports Redis over a Unix socket and that its PHP runtime can access the cPanel account's socket, especially when CageFS or a container is enabled. The LiteSpeed documentation describes using the socket path as Host and port `0` for Unix sockets. The example does not write application configuration automatically.

See LiteSpeed's current [object-cache guide](https://docs.litespeedtech.com/lscache/lscwp/admin/) and [Object settings reference](https://docs.litespeedtech.com/lscache/lscwp/cache/).

## Troubleshooting

- Check that the selected PHP runtime has the Redis extension, not only the server-level Redis process.
- Recheck the socket path and port `0`. If ORM AUTH is enabled, verify that the plugin's password setting matches the current generated password.
- If the client is available but connections fail, ask the host administrator to review the account instance and local network namespace.
- Treat a successful object-cache connection as separate from page-cache status.
