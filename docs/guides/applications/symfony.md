# Symfony cache connection

The cPanel connection panel supplies a Symfony example for the selected account's Unix socket. It defines a named `cache.orm` pool; applications must explicitly use that pool. It does not change Symfony's default application cache, sessions, queues, or any application files. The example targets Symfony's FrameworkBundle Redis cache adapter and requires PHP 8.2 or newer and the PhpRedis extension in the PHP runtime serving the site.

1. Enable PhpRedis for the site's selected PHP version and ensure the web and worker processes run with permission to access the account's socket. The extension status shown by ORM describes its own cPanel page runtime, which can differ from the site's runtime.
2. Set `ORM_REDIS_SOCKET_BASE64` to the value shown in ORM's Symfony example in the application's environment. Symfony decodes it into the Unix socket path for PhpRedis. Base64 preserves special path characters; it is not encryption. The helper uses database 0.
3. If AUTH is enabled, supply `ORM_REDIS_PASSWORD` separately as a protected environment variable. The ORM-managed instance example includes the password argument when AUTH is known to be enabled. For an EA Podman cache whose AUTH state is not known to ORM, add the following second entry under the provider's `arguments` when the container requires a password:

   ```yaml
   - '%env(ORM_REDIS_PASSWORD)%'
   ```

   The factory accepts non-empty passwords up to 512 bytes. Do not commit the password to application source. Rotating the ORM password requires updating the application's protected environment.
4. Save the supplied factory as `src/Cache/OrmRedisFactory.php` using the application's `App\` namespace, and merge the `framework` and `services` portions of the example into the application's existing `config/packages/cache.yaml`, avoiding duplicate top-level keys. Adjust the namespace or path if the application uses a different PSR-4 mapping. The factory checks connection, optional AUTH and PING, and uses two-second connect and read timeouts. Configure application code or the relevant bundle to use `cache.orm`; a named pool is not automatically used by every cache consumer.
5. Test the pool in a staging environment and verify a cache write and read, application behavior, and recovery after a restart. ORM does not test the Symfony connection or verify the site's PHP extensions.

For supported configuration and client versions, see Symfony's [Redis adapter](https://symfony.com/doc/current/cache/adapters/redis_adapter.html), [custom cache provider](https://symfony.com/doc/current/cache.html#custom-provider-options), and [environment variable processors](https://symfony.com/doc/current/configuration/env_var_processors.html) documentation. Symfony's cache adapter can connect to a compatible Valkey service using its Redis protocol; confirm the combination used by the application.
