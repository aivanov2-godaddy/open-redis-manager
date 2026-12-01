# Drupal connection helper fixture — 2026-12-01

On a Linux cPanel test system, the generated connection settings were evaluated and passed to the actual `PhpRedis` client class from Drupal Redis module 8.x-1.11. The cPanel PHP 8.5 CLI with PhpRedis connected over a temporary Unix socket to isolated Redis processes and received a PING response with AUTH disabled and with a fixture-only password enabled. The temporary server processes and fixture directory were removed. The test did not change the installed ORM plugin or system services.

The official module archive `redis-8.x-1.11.tar.gz` had SHA-256 `490f5d78e69ecfa73f3a297dbbf6f8b9b166532d74b26d738f7f781f06f7962c`. The tested `ConnectionDetails.php` had SHA-256 `6b33aae6d5766a1f6490544dca666d7be46dc68d10b7b6813264309745e0dbea`.

This verifies the selected module client and settings against one PHP and Redis runtime only. It does not test a Drupal bootstrap, service container, browser page, account filesystem isolation, EA Podman authentication, or other module/client versions. The guide requires application-side staging validation.
