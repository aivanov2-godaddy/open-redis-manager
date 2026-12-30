# Application connection guides

See the [transport compatibility inventory](../../design/application-transport-compatibility.md) for template coverage and validation limits.
The [evidence matrix](../../validation/application-transport-evidence.json) identifies the scope of recorded checks. A generated template does not establish a working application connection.

These guides show how an application can use a Redis-compatible instance shown in ORM after its cPanel owner has configured the connection. ORM displays connection values and available service controls; the application still needs a compatible client and its own Redis integration.

For a direct ORM-managed instance, use the Unix socket path (and port `0` where the client requires one), database, and AUTH state shown in the account's ORM screen. Direct-instance AUTH is optional and off by default; when enabled, use the one-time password from a successful cPanel rotation response through the application's protected configuration.

For an existing cPanel EA Podman Redis or Valkey container, ORM provides socket and database templates but does not assess the container's AUTH setting or display its password. Verify AUTH with the account or container owner and configure a required password in the application's protected settings. An ORM PING result does not verify the application's connection configuration. Examples use placeholders only. Keep credentials out of source control, URLs, browser storage, and support logs. Confirm the exact keys supported by the application's installed version before deploying.

## Guides

- [WordPress](wordpress.md) — object-cache setup.
- [LiteSpeed Cache](litespeed-cache.md) — WordPress object-cache connection.
- [Laravel](laravel.md) — cache, sessions, and queues.
- [Drupal](drupal.md) — Redis module connection over the account socket.
- [Joomla](joomla.md) — Redis cache connection and database isolation.
- [Symfony](symfony.md) — a named application cache pool.
- [Magento](magento.md) — cache backend configuration.
- [PHP with phpredis](php.md) — a direct connection example.
- [Node.js](nodejs.md) — the `redis` client.
- [Python](python.md) — `redis-py`.
- [Other applications and APIs](generic-apps.md) — integration checklist.

## Read-only application discovery

The installed cPanel page offers an on-demand marker scan based on the authenticated account's document roots from cPanel LiveAPI. The scan is capped at 32 roots, 32 path components per root, and a 150 ms cooperative deadline; it checks only a small allowlist of marker paths for WordPress, Laravel, Drupal, Joomla, Magento / Adobe Commerce, and Symfony. It uses filesystem metadata only; it does not open application files, read configuration or secrets, return domain names or paths, execute application code, write into document roots, or change application settings. It rejects observed symbolic-link components, but PHP path-based metadata calls cannot eliminate a concurrent rename or symlink race. The scan runs only when the cPanel PHP process matches the authenticated account's OS identity, limiting the filesystem view to that account's permissions. A detected marker is advisory and does not prove that the application is active or connected to Redis.

The LiveAPI page calls the account-scoped `DomainInfo::domains_data` UAPI operation documented in the [cPanel LiveAPI PHP guide](https://api.docs.cpanel.net/guides/guide-to-the-liveapi-system/guide-to-the-liveapi-system-php-class) and [domain data operation](https://api.docs.cpanel.net/specifications/cpanel.openapi/domain-information/domaininfo-domains_data). The account home comes from the current PHP process's passwd record, whose UID and account name must match the authenticated cPanel identity. Discovery fails closed when the account home, domain metadata, or execution identity cannot be verified. The candidate class passed an authenticated isolated cPanel runtime probe on one host; the complete installed page, other cPanel versions, CageFS, and alternate PHP execution models remain to be validated. See the [sanitized probe record](../../validation/records/2026-12-01-application-discovery-home.md).

Within a verified WordPress root, ORM also checks the fixed LiteSpeed Cache for WordPress plugin entry file. An absent marker is meaningful only after at least one WordPress root was checked with complete coverage; a root set with no WordPress match is not applicable, and skipped or unsafe roots leave absence unknown. This is a separate marker result, not a claim about activation, LiteSpeed Web Server, WooCommerce, or a working Redis connection. The owner can mark the plugin self-reported or dismiss the suggestion through a private ORM display preference; neither action edits the site or changes the raw scan result. See the [LiteSpeed Cache guide](litespeed-cache.md) for the precise evidence and limits.

The setup preflight reports whether the cache is initialized and running and whether ORM can supply connection details. It deliberately reports application connectivity as unverified; it does not inspect app configuration, test a domain's PHP extension, or guarantee service health.

For a running ORM-managed instance with AUTH disabled, **Test cPanel PHP
connection** performs a bounded PhpRedis connection and PING from the PHP
process serving the cPanel page. It first verifies that the process belongs to
the authenticated account. The check never accepts a password or reads keys.
When AUTH is enabled, use the application's protected configuration and test
there. A successful cPanel PHP check does not establish that a domain's PHP
runtime, CageFS view, or application configuration works.
