<?php
declare(strict_types=1);

namespace Orm\Cpanel;

/** Builds connection details only for a verified, provisioned cPanel account. */
final class ConnectionDetails
{
    private const CONFIGURED_STATES = ['stopped', 'starting', 'running', 'stopping', 'failed'];

    /**
     * Test only the PHP process serving this page. No credentials are accepted
     * and no application data is read. Optional dependencies support fixtures.
     */
    public static function checkPhpRuntime(string $username, ?array $status, ?bool $authConfigured,
        ?callable $factory = null, ?callable $identity = null): string
    {
        $details = self::forAccount($username, $status);
        if ($details === null || ($status['state'] ?? null) !== 'running' || $authConfigured === null) {
            return 'unavailable';
        }
        try {
            $runtimeUser = $identity !== null ? $identity()
                : (function_exists('posix_geteuid') && function_exists('posix_getpwuid')
                    ? (posix_getpwuid(posix_geteuid())['name'] ?? null) : null);
            if ($runtimeUser !== $username) {
                return 'unavailable';
            }
            if ($authConfigured) {
                return 'authentication_required';
            }
            if ($factory === null && (!extension_loaded('redis') || !class_exists('Redis', false))) {
                return 'extension_unavailable';
            }
            $redis = $factory !== null ? $factory() : new \Redis();
            if (!@$redis->connect($details['socket_path'], 0, 1.0, null, 0, 1.0)) {
                return 'connection_failed';
            }
            try {
                $pong = @$redis->ping();
                return in_array($pong, [true, 'PONG', '+PONG'], true) ? 'connected' : 'ping_failed';
            } catch (\Throwable) {
                return 'ping_failed';
            } finally {
                try { @$redis->close(); } catch (\Throwable) {}
            }
        } catch (\Throwable) {
            return 'connection_failed';
        }
    }

    /**
     * @param null|array{success?:bool,state?:string} $instanceStatus
     * @return null|array{socket_path:string,database:int,authentication:string,auth_configured:?bool,php_example:string,php_check_example:string,node_example:string,python_example:string,wordpress_example:string,litespeed_example:string,joomla_example:string,laravel_example:string,drupal_example:string,symfony_example:string,symfony_factory:string,magento_values:string}
     */
    public static function forAccount(string $username, ?array $instanceStatus, bool $authConfigured = false): ?array
    {
        if (preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $username) !== 1
            || ($instanceStatus['success'] ?? false) !== true
            || !in_array($instanceStatus['state'] ?? null, self::CONFIGURED_STATES, true)) {
            return null;
        }
        return self::forSocket($username, '/var/lib/orm-instances/' . $username . '/redis.sock', $authConfigured);
    }

    /** @return null|array{socket_path:string,database:int,authentication:string,auth_configured:?bool,php_example:string,php_check_example:string,node_example:string,python_example:string,wordpress_example:string,litespeed_example:string,joomla_example:string,laravel_example:string,drupal_example:string,symfony_example:string,symfony_factory:string,magento_values:string} */
    public static function forSocket(string $username, string $socketPath, ?bool $authConfigured = null): ?array
    {
        if (preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $username) !== 1
            || strlen($socketPath) > 4096 || preg_match('/[\x00-\x1f\x7f]/', $socketPath) === 1
            || preg_match('~(?:\A|/)\.{1,2}(?:/|\z)~', $socketPath) === 1) {
            return null;
        }
        $escapedUsername = preg_quote($username, '/');
        $managedSocket = '/var/lib/orm-instances/' . $username . '/redis.sock';
        $podmanSocket = '(?:[^/]+/)*' . $escapedUsername
            . '/ea-podman\.d/ea-(?:redis|valkey)[0-9]{2,4}\.' . $escapedUsername
            . '\.[0-9]{2,3}/(?:redis|valkey)\.sock';
        if ($socketPath !== $managedSocket && preg_match('~\A/' . $podmanSocket . '\z~', $socketPath) !== 1) {
            return null;
        }
        $phpExample = "\$redis = new Redis();\n"
            . '$redis->connect(' . var_export($socketPath, true) . ");\n"
            . ($authConfigured === true ? "\$redis->auth(getenv('ORM_REDIS_PASSWORD'));\n"
                : ($authConfigured === null
                    ? "// Verify container AUTH first. Set ORM_REDIS_PASSWORD only if required.\n"
                        . "if ((\$password = getenv('ORM_REDIS_PASSWORD')) !== false && \$password !== '') {\n"
                        . "    \$redis->auth(\$password);\n}\n" : ''))
            . "\$redis->select(0);\n";
        $phpCheck = <<<'PHP'
<?php
// Run from the site's PHP CLI runtime. This does not read or write cache keys.
if (PHP_SAPI !== 'cli') {
    http_response_code(404);
    exit;
}
if (!extension_loaded('redis') || !class_exists('Redis', false)) {
    fwrite(STDERR, "PhpRedis CLI runtime unavailable.\n");
    exit(1);
}
$authMode = __AUTH_MODE__;
$password = $authMode === 'off' ? false : getenv('ORM_REDIS_PASSWORD');
if ($authMode === 'required' && (!is_string($password) || $password === '')) {
    fwrite(STDERR, "Set ORM_REDIS_PASSWORD in the protected environment first.\n");
    exit(1);
}
$redis = new Redis();
$success = false;
try {
    if (!@$redis->connect(__SOCKET_PATH__, 0, 1.0, null, 0, 1.0)) {
        throw new RuntimeException();
    }
    if (is_string($password) && $password !== '' && !@$redis->auth($password)) {
        throw new RuntimeException();
    }
    $pong = @$redis->ping();
    if (!in_array($pong, [true, 'PONG', '+PONG'], true)) {
        throw new RuntimeException();
    }
    echo "Redis connection confirmed for this PHP CLI runtime.\n";
    $success = true;
} catch (Throwable) {
    fwrite(STDERR, "Redis connection or authentication could not be verified.\n");
} finally {
    try { @$redis->close(); } catch (Throwable) {}
}
exit($success ? 0 : 1);
PHP;
        $phpCheck = strtr($phpCheck, [
            '__SOCKET_PATH__' => var_export($socketPath, true),
            '__AUTH_MODE__' => var_export($authConfigured === null ? 'unknown' : ($authConfigured ? 'required' : 'off'), true),
        ]);
        $nodeExample = <<<'JS'
// ES module for redis@5.10.0
import { createClient } from 'redis';

try {
__GUARD__  const client = createClient({
    socket: {
      path: __SOCKET_PATH__,
      connectTimeout: 1500,
      socketTimeout: 1500,
      reconnectStrategy: false,
    },
    database: 0,
__PASSWORD__    disableOfflineQueue: true,
    commandOptions: { timeout: 1500 },
  });
  // Handle error events without logging client details. Check the actual reply.
  client.on('error', () => {});
  let timer;
  try {
    const deadline = new Promise((_, reject) => {
      timer = setTimeout(reject, 3000);
    });
    const check = async () => {
      await client.connect();
      return client.ping();
    };
    if (await Promise.race([check(), deadline]) !== 'PONG') throw new Error();
  } finally {
    clearTimeout(timer);
    if (client.isOpen) client.destroy();
  }
} catch {
  console.error('Cache connection or authentication failed.');
  process.exitCode = 1;
}
JS;
        $nodeExample = strtr($nodeExample, [
            '__SOCKET_PATH__' => json_encode($socketPath, JSON_THROW_ON_ERROR | JSON_UNESCAPED_SLASHES),
            '__GUARD__' => match ($authConfigured) {
                true => "  if (!process.env.ORM_REDIS_PASSWORD) throw new Error();\n",
                null => "  // Verify container AUTH first. Supply a protected password only if required.\n",
                false => '',
            },
            '__PASSWORD__' => match ($authConfigured) {
                true => "    password: process.env.ORM_REDIS_PASSWORD,\n",
                null => "    password: process.env.ORM_REDIS_PASSWORD || undefined,\n",
                false => '',
            },
        ]);
        $pythonExample = ($authConfigured === null ? "# Verify container AUTH first. Set ORM_REDIS_PASSWORD only if required.\n" : '')
            . ($authConfigured !== false ? "import os\n" : '') . "import redis\nfrom redis.backoff import NoBackoff\nfrom redis.retry import Retry\n\n"
            . ($authConfigured === true ? "if not os.environ.get(\"ORM_REDIS_PASSWORD\"):\n"
                . "    raise RuntimeError(\"Set the required cache password in your application environment.\")\n\n" : '')
            . "client = redis.Redis(\n"
            . '    unix_socket_path=' . var_export($socketPath, true) . ",\n"
            . ($authConfigured === true ? "    password=os.environ[\"ORM_REDIS_PASSWORD\"],\n"
                : ($authConfigured === null ? "    password=os.environ.get(\"ORM_REDIS_PASSWORD\") or None,\n" : ''))
            . "    db=0, socket_timeout=1.5, retry=Retry(NoBackoff(), 0),\n)\n"
            . "try:\n    client.ping()\n"
            . "except redis.exceptions.RedisError:\n"
            . "    raise RuntimeError(\"Cache connection or authentication failed.\") from None\n";
        $wordpressExample = "define( 'WP_REDIS_SCHEME', 'unix' );\n"
            . "define( 'WP_REDIS_PATH', " . var_export($socketPath, true) . " );\n"
            . "define( 'WP_REDIS_DATABASE', 0 );\n"
            . ($authConfigured === true ? "define( 'WP_REDIS_PASSWORD', getenv('ORM_REDIS_PASSWORD') ?: 'replace_with_ORM_password' );\n"
                : ($authConfigured === null
                    ? "\$ormPassword = getenv('ORM_REDIS_PASSWORD');\n"
                        . "if (\$ormPassword !== false && \$ormPassword !== '') {\n"
                        . "    define( 'WP_REDIS_PASSWORD', \$ormPassword );\n}\n" : ''))
            . "define( 'WP_REDIS_PREFIX', 'replace_with_site_prefix:' );\n";
        $litespeedExample = "Method: Redis\n"
            . 'Host: ' . $socketPath . "\n"
            . "Port: 0\n"
            . "Redis Database ID: 0\n"
            . ($authConfigured === true ? "Password: set to the ORM_REDIS_PASSWORD environment value\n"
                : ($authConfigured === false ? "Password: leave blank (ORM uses socket permissions)\n"
                    : "Password: verify container AUTH with the account owner; enter its password only if required\n"));
        $joomlaExample = "Cache handler: Redis\n"
            . 'Redis server host: ' . $socketPath . "\n"
            . "Redis server port: 6379 (required by the form; ignored for a Unix socket)\n"
            . "Redis database: choose a database dedicated to this Joomla cache\n"
            . ($authConfigured ? "Redis authentication: supply the instance password through protected Joomla settings\n"
                : "Redis authentication: verify whether this instance requires a password\n");
        // phpdotenv interpolates ${...} and treats unquoted #/whitespace specially.
        // Quote and escape the literal path, including backslashes before dollars.
        $dotenvSocket = strtr($socketPath, ['\\' => '\\\\', '"' => '\\"', '$' => '\\$']);
        $laravelExample = "REDIS_CLIENT=phpredis\n"
            . 'REDIS_HOST="' . $dotenvSocket . "\"\n"
            . "REDIS_PORT=0\n"
            . "REDIS_DB=0\n"
            . "# Cache flush clears DB 0, including sessions and jobs. Use a separate cache DB when available.\n"
            . "REDIS_CACHE_DB=0\n"
            . ($authConfigured === true ? "# Set ORM_REDIS_PASSWORD in the protected environment before loading this file.\n"
                    . "REDIS_PASSWORD=\${ORM_REDIS_PASSWORD}\n"
                : ($authConfigured === null ? "# Verify container AUTH. Set REDIS_PASSWORD through protected configuration if required.\n" : ''));
        $drupalExample = "\$settings['redis.connection']['interface'] = 'PhpRedis';\n"
            . "\$settings['redis.connection']['host'] = " . var_export($socketPath, true) . ";\n"
            . "\$settings['redis.connection']['port'] = 0;\n"
            . "\$settings['redis.connection']['base'] = 0;\n"
            . ($authConfigured ? "\$ormRedisPassword = getenv('ORM_REDIS_PASSWORD');\n"
                . "if (\$ormRedisPassword === false || \$ormRedisPassword === '') {\n"
                . "    throw new \\RuntimeException('Redis password is not configured.');\n}\n"
                . "\$settings['redis.connection']['password'] = \$ormRedisPassword;\n"
                : ($authConfigured === null
                    ? "// Verify container AUTH. Set ORM_REDIS_PASSWORD only if required.\n"
                        . "\$ormRedisPassword = getenv('ORM_REDIS_PASSWORD');\n"
                        . "if (\$ormRedisPassword !== false && \$ormRedisPassword !== '') {\n"
                        . "    \$settings['redis.connection']['password'] = \$ormRedisPassword;\n}\n" : ''));
        // A base64 environment value keeps socket paths out of URL parsing and
        // preserves characters that Symfony's DSN host-array syntax cannot.
        $symfonyExample = "# Application environment\nORM_REDIS_SOCKET_BASE64=" . base64_encode($socketPath) . "\n\n"
            . "# config/packages/cache.yaml\nframework:\n    cache:\n"
            . "        pools:\n            cache.orm:\n                adapter: cache.adapter.redis\n"
            . "                provider: app.orm_redis_provider\n\n"
            . "services:\n    app.orm_redis_provider:\n        class: Redis\n"
            . "        factory: ['App\\Cache\\OrmRedisFactory', 'create']\n"
            . "        arguments:\n            - '%env(base64:ORM_REDIS_SOCKET_BASE64)%'\n"
            . ($authConfigured === true ? "            - '%env(ORM_REDIS_PASSWORD)%'\n"
                : ($authConfigured === null
                    ? "            # If container AUTH is required, add '%env(ORM_REDIS_PASSWORD)%' as the second argument.\n" : ''));
        $symfonyFactory = <<<'PHP'
<?php
namespace App\Cache;

final class OrmRedisFactory
{
    public static function create(string $socket, #[\SensitiveParameter] ?string $password = null): \Redis
    {
        if ($socket === '' || $socket[0] !== '/' || str_contains($socket, "\0")
            || ($password !== null && ($password === '' || strlen($password) > 512))) {
            throw new \RuntimeException('Redis cache connection failed.');
        }
        $redis = new \Redis();
        try {
            if ($redis->connect($socket, 0, 2.0, null, 0, 2.0) !== true
                || ($password !== null && $redis->auth($password) !== true)) {
                throw new \RuntimeException('Redis cache connection failed.');
            }
            $pong = $redis->ping();
            if ($pong !== true && $pong !== '+PONG' && $pong !== 'PONG') {
                throw new \RuntimeException('Redis cache connection failed.');
            }
            return $redis;
        } catch (\Throwable) {
            try { $redis->close(); } catch (\Throwable) {}
            throw new \RuntimeException('Redis cache connection failed.');
        }
    }
}
PHP;
        $magentoValues = 'server=' . $socketPath . "\n"
            . "port=0\n"
            . "default_cache_database=0\n"
            . "page_cache_database=1 (if enabled)\n"
            . "session_database=2 (if enabled)\n"
            . ($authConfigured === true ? "password=<paste the rotated ORM password>\n"
                : ($authConfigured === null ? "# Verify container AUTH and set password in protected configuration if required.\n" : ''));

        return [
            'socket_path' => $socketPath,
            'database' => 0,
            'authentication' => $authConfigured === null
                ? 'unix_socket_permissions_auth_unknown'
                : ($authConfigured ? 'unix_socket_permissions_and_redis_auth' : 'unix_socket_permissions'),
            'auth_configured' => $authConfigured,
            'php_example' => $phpExample,
            'php_check_example' => $phpCheck . "\n",
            'node_example' => $nodeExample,
            'python_example' => $pythonExample,
            'wordpress_example' => $wordpressExample,
            'litespeed_example' => $litespeedExample,
            'joomla_example' => $joomlaExample,
            'laravel_example' => $laravelExample,
            'drupal_example' => $drupalExample,
            'symfony_example' => $symfonyExample,
            'symfony_factory' => $symfonyFactory . "\n",
            'magento_values' => $magentoValues,
        ];
    }
}
