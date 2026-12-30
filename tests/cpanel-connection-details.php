<?php
declare(strict_types=1);

require_once __DIR__ . '/../src/Orm/Cpanel/ConnectionDetails.php';

use Orm\Cpanel\ConnectionDetails;

$checks = 0;
$assert = static function (bool $condition, string $message) use (&$checks): void {
    ++$checks;
    if (!$condition) {
        fwrite(STDERR, "FAIL: {$message}\n");
        exit(1);
    }
};

$assert(ConnectionDetails::forAccount('demo', ['success' => true, 'state' => 'not_configured']) === null,
    'unprovisioned account has no connection details');
$assert(ConnectionDetails::forAccount('demo', ['success' => false, 'state' => 'running']) === null,
    'failed status has no connection details');
$assert(ConnectionDetails::forAccount('demo/../../root', ['success' => true, 'state' => 'running']) === null,
    'unsafe account name is rejected');

$running = ['success' => true, 'state' => 'running'];
$probe = new class {
    public array $calls = [];
    public bool $pingFails = false;
    public function connect(...$args): bool { $this->calls[] = $args; return true; }
    public function ping(): string { $this->calls[] = 'ping'; return $this->pingFails ? 'invalid' : '+PONG'; }
    public function close(): void { $this->calls[] = 'close'; }
};
$factory = static fn () => $probe;
$identity = static fn () => 'demo';
$assert(ConnectionDetails::checkPhpRuntime('demo', $running, false, $factory, $identity) === 'connected'
    && $probe->calls === [['/var/lib/orm-instances/demo/redis.sock', 0, 1.0, null, 0, 1.0], 'ping', 'close'],
    'test only the verified account socket with bounded timeouts and close it');
$probe->calls = [];
$assert(ConnectionDetails::checkPhpRuntime('demo', $running, true, $factory, $identity) === 'authentication_required'
    && ConnectionDetails::checkPhpRuntime('demo', $running, null, $factory, $identity) === 'unavailable'
    && ConnectionDetails::checkPhpRuntime('demo', $running, false, $factory, static fn () => 'other') === 'unavailable'
    && ConnectionDetails::checkPhpRuntime('demo', ['success' => true, 'state' => 'stopped'], false, $factory, $identity) === 'unavailable'
    && $probe->calls === [], 'never connect for unverified identity, state or AUTH');
$probe->pingFails = true;
$assert(ConnectionDetails::checkPhpRuntime('demo', $running, false, $factory, $identity) === 'ping_failed'
    && end($probe->calls) === 'close', 'close the connection after an unsuccessful PING');
$assert(ConnectionDetails::checkPhpRuntime('demo', $running, false,
    static fn () => throw new RuntimeException('private detail'), $identity) === 'connection_failed',
    'return a fixed failure without exposing exception details');

// Execute the generated CLI diagnostic with a local fake client. No socket,
// credential store or application data is accessed by this fixture.
$runCheck = static function (string $example, ?string $password, bool $serverRequiresAuth = false): array {
    token_get_all($example, TOKEN_PARSE);
    $example = str_replace(
        ["!extension_loaded('redis') || !class_exists('Redis', false)", 'new Redis()'],
        ['false', 'new OrmTestRedis()'],
        $example
    );
    $fixture = <<<'PHP'
class OrmTestRedis {
    private bool $authenticated = false;
    public function connect(...$args): bool { return $args[1] === 0 && $args[2] === 1.0; }
    public function auth(string $password): bool { return $this->authenticated = $password === 'fixture-password'; }
    public function ping(): string {
        if (getenv('ORM_TEST_AUTH_REQUIRED') === '1' && !$this->authenticated) { throw new RuntimeException(); }
        return 'PONG';
    }
    public function close(): void {}
}
PHP;
    $example = substr_replace($example, "\n" . $fixture . "\n", strlen('<?php'), 0);
    $environment = getenv();
    unset($environment['ORM_REDIS_PASSWORD']);
    $environment['ORM_TEST_AUTH_REQUIRED'] = $serverRequiresAuth ? '1' : '0';
    if ($password !== null) {
        $environment['ORM_REDIS_PASSWORD'] = $password;
    }
    $process = proc_open([PHP_BINARY, '-n', '-r', substr($example, 5)], [0 => ['pipe', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']],
        $pipes, null, $environment);
    if (!is_resource($process)) {
        throw new RuntimeException('Could not launch the PHP diagnostic fixture.');
    }
    fclose($pipes[0]);
    $out = stream_get_contents($pipes[1]);
    $err = stream_get_contents($pipes[2]);
    fclose($pipes[1]);
    fclose($pipes[2]);
    return [proc_close($process), $out, $err];
};
$checkOff = ConnectionDetails::forSocket('demo', '/var/lib/orm-instances/demo/redis.sock', false)['php_check_example'];
$checkAuth = ConnectionDetails::forSocket('demo', '/var/lib/orm-instances/demo/redis.sock', true)['php_check_example'];
$checkUnknown = ConnectionDetails::forSocket('demo', '/home/demo/ea-podman.d/ea-redis62.demo.01/redis.sock')['php_check_example'];
[$code, $out, $err] = $runCheck($checkOff, 'ignored-secret');
$assert($code === 0 && str_contains($out, 'connection confirmed') && $err === '', 'verify the no-AUTH CLI check');
[$code, $out, $err] = $runCheck($checkAuth, null);
$assert($code !== 0 && str_contains($err, 'protected environment'), 'require a protected password when AUTH is enabled');
[$code, $out, $err] = $runCheck($checkAuth, 'fixture-password');
$assert($code === 0 && !str_contains($out . $err, 'fixture-password'), 'never print the password on success');
[$code, $out, $err] = $runCheck($checkUnknown, 'wrong-secret');
$assert($code !== 0 && !str_contains($out . $err, 'wrong-secret'), 'never print the password on failure');
[$code, $out, $err] = $runCheck($checkUnknown, null, false);
$assert($code === 0 && str_contains($out, 'connection confirmed'), 'unknown AUTH can connect to an open fixture');
[$code, $out, $err] = $runCheck($checkUnknown, null, true);
$assert($code !== 0 && str_contains($err, 'could not be verified'), 'unknown AUTH cannot silently pass a protected fixture');
[$code, $out, $err] = $runCheck($checkUnknown, 'fixture-password', true);
$assert($code === 0 && !str_contains($out . $err, 'fixture-password'), 'unknown AUTH accepts a supplied valid password');
[$code, $out, $err] = $runCheck($checkAuth, 'fixture-password', true);
$assert($code === 0 && !str_contains($out . $err, 'fixture-password'), 'required AUTH authenticates before PING');
[$code, $out, $err] = $runCheck($checkOff, 'fixture-password', true);
$assert($code !== 0, 'disabled AUTH does not silently authenticate to a protected fixture');

$details = ConnectionDetails::forAccount('demo', ['success' => true, 'state' => 'stopped']);
$assert(is_array($details), 'provisioned stopped instance has connection details');
$assert($details['socket_path'] === '/var/lib/orm-instances/demo/redis.sock', 'socket path is account-scoped');
$assert($details['database'] === 0, 'default database is zero');
$assert($details['authentication'] === 'unix_socket_permissions' && $details['auth_configured'] === false,
    'direct instance has a verified disabled AUTH state');
$assert(str_contains($details['php_example'], "->connect('/var/lib/orm-instances/demo/redis.sock')"),
    'PhpRedis snippet uses the account socket');
$assert(str_contains($details['php_example'], '$redis->select(0);'), 'PhpRedis snippet selects database zero');
$assert(!str_contains($details['php_example'], 'password') && !str_contains($details['php_example'], 'tcp://'),
    'snippet contains no password or TCP endpoint');
$assert(str_contains($details['node_example'], 'path: "/var/lib/orm-instances/demo/redis.sock"'),
    'node-redis snippet uses the selected Unix socket');
$guide = file_get_contents(dirname(__DIR__) . '/docs/guides/applications/nodejs.md');
$assert(is_string($guide) && preg_match('/\x60{3}js\R(.*?)\R\x60{3}/s', $guide, $match) === 1,
    'provide a standalone Node.js module in the application guide');
$nodeExamples = [$match[1]];
foreach ([false, true, null] as $auth) {
    $example = ConnectionDetails::forSocket('demo', $details['socket_path'], $auth)['node_example'];
    $guard = strpos($example, 'if (!process.env.ORM_REDIS_PASSWORD)');
    $assert(($guard !== false) === ($auth === true)
        && ($guard === false || $guard < strpos($example, 'createClient({')),
        'check known required AUTH before constructing the Node client');
    $assert(str_contains($example, 'process.env.ORM_REDIS_PASSWORD || undefined') === ($auth === null),
        'permit optional credentials only for unknown container AUTH');
    $nodeExamples[] = $example;
}
$assert(str_contains($match[1], "path?.startsWith('/')")
    && str_contains($match[1], "auth === 'off' ? undefined")
    && str_contains($match[1], "auth === 'required' && !password"),
    'the standalone guide requires a Unix path and respects explicit AUTH settings');
foreach ($nodeExamples as $example) {
    $assert(str_contains($example, "import { createClient } from 'redis';")
        && str_contains($example, 'socket: {') && str_contains($example, 'database: 0')
        && !str_contains($example, 'host:') && !str_contains($example, 'port:') && !str_contains($example, 'url:'),
        'use named ES module import and database zero without a TCP fallback');
    $assert(str_contains($example, 'connectTimeout: 1500') && str_contains($example, 'socketTimeout: 1500')
        && str_contains($example, 'commandOptions: { timeout: 1500 }')
        && str_contains($example, 'reconnectStrategy: false') && str_contains($example, 'disableOfflineQueue: true')
        && str_contains($example, 'setTimeout(reject, 3000)') && str_contains($example, 'clearTimeout(timer)'),
        'limit connection, idle and command waits and disable retries and offline queuing');
    $listener = strpos($example, "client.on('error', () => {})");
    $assert($listener !== false && $listener < strpos($example, 'await client.connect()')
        && str_contains($example, 'return client.ping()')
        && str_contains($example, "Promise.race([check(), deadline]) !== 'PONG'")
        && str_contains($example, 'if (client.isOpen) client.destroy()'),
        'handle client events before connecting, require PONG and close the one-shot probe');
    $assert(str_contains($example, "console.error('Cache connection or authentication failed.');")
        && substr_count($example, 'console.') === 1 && str_contains($example, 'process.exitCode = 1;')
        && str_contains($example, '} catch {'), 'emit a single static failure without client error details');
}
$assert(str_contains($details['python_example'], "unix_socket_path='/var/lib/orm-instances/demo/redis.sock'"),
    'redis-py snippet uses a Unix socket');
foreach ([false, true, null] as $auth) {
    $example = ConnectionDetails::forSocket('demo', $details['socket_path'], $auth)['python_example'];
    $assert(str_contains($example, 'socket_timeout=1.5, retry=Retry(NoBackoff(), 0)')
        && str_contains($example, 'from redis.backoff import NoBackoff') && str_contains($example, 'from redis.retry import Retry')
        && !str_contains($example, 'host=') && !str_contains($example, 'port='),
        'bound redis-py reply waits and disable retries without a TCP fallback');
    $assert(str_contains($example, 'except redis.exceptions.RedisError:')
        && str_contains($example, 'raise RuntimeError("Cache connection or authentication failed.") from None')
        && !str_contains($example, 'print('), 'hide raw socket failures when testing a connection');
    $assert(str_contains($example, 'if not os.environ.get("ORM_REDIS_PASSWORD")') === ($auth === true),
        'require an environment secret before connecting only when AUTH is known on');
}
$assert(!str_contains($details['node_example'], 'password') && !str_contains($details['python_example'], 'password'),
    'Node and Python snippets contain no password');
$assert(str_contains($details['wordpress_example'], "WP_REDIS_SCHEME', 'unix'")
    && str_contains($details['wordpress_example'], "WP_REDIS_PATH', '/var/lib/orm-instances/demo/redis.sock'")
    && str_contains($details['wordpress_example'], "WP_REDIS_DATABASE', 0"),
    'WordPress helper selects the account socket and database zero');
$assert(str_contains($details['wordpress_example'], 'WP_REDIS_PREFIX')
    && !str_contains($details['wordpress_example'], 'WP_REDIS_PASSWORD'),
    'WordPress helper scopes keys without inventing an authentication secret');
$assert(str_contains($details['litespeed_example'], 'Host: /var/lib/orm-instances/demo/redis.sock')
    && str_contains($details['litespeed_example'], 'Port: 0')
    && str_contains($details['litespeed_example'], 'Password: leave blank'),
    'LiteSpeed helper uses its documented Unix socket settings without a password');
$assert(str_contains($details['joomla_example'], 'Redis server host: /var/lib/orm-instances/demo/redis.sock')
    && str_contains($details['joomla_example'], 'Redis server port: 6379')
    && str_contains($details['joomla_example'], 'database dedicated')
    && str_contains($details['joomla_example'], 'verify whether this instance requires a password'),
    'Joomla helper provides the socket and a valid form port without exposing credentials');
$laravelSocket = "REDIS_CLIENT=phpredis\n"
    . "REDIS_HOST=\"/var/lib/orm-instances/demo/redis.sock\"\n"
    . "REDIS_PORT=0\nREDIS_DB=0\n"
    . "# Cache flush clears DB 0, including sessions and jobs. Use a separate cache DB when available.\nREDIS_CACHE_DB=0\n";
$assert($details['laravel_example'] === $laravelSocket,
    'Laravel selects the only valid default and cache database on a one-database instance without AUTH');
$laravelGuide = file_get_contents(dirname(__DIR__) . '/docs/guides/applications/laravel.md');
$assert(is_string($laravelGuide)
    && str_contains($laravelGuide, "```dotenv\n" . str_replace('/demo/', '/<your-cpanel-account>/', $laravelSocket) . "```"),
    'Laravel setup guide matches the direct instance helper with a placeholder account');
$settings = [];
eval($details['drupal_example']);
$assert(($settings['redis.connection'] ?? null) === [
    'interface' => 'PhpRedis', 'host' => '/var/lib/orm-instances/demo/redis.sock', 'port' => 0, 'base' => 0,
], 'Drupal helper evaluates to the expected no-AUTH socket settings');
$assert(str_contains($details['symfony_example'], 'ORM_REDIS_SOCKET_BASE64=' . base64_encode('/var/lib/orm-instances/demo/redis.sock'))
    && str_contains($details['symfony_example'], 'provider: app.orm_redis_provider')
    && !str_contains($details['symfony_example'], 'ORM_REDIS_PASSWORD'),
    'Symfony helper builds a named socket pool without inventing a password');
$assert(str_contains($details['magento_values'], 'server=/var/lib/orm-instances/demo/redis.sock')
    && str_contains($details['magento_values'], 'port=0')
    && str_contains($details['magento_values'], 'page_cache_database=1'),
    'Magento helper shows version-neutral socket values and separate cache databases');
$authDetails = ConnectionDetails::forAccount('demo', [
    'success' => true, 'state' => 'running', 'secret' => 'actual-secret-canary',
], true);
$assert(is_array($authDetails) && $authDetails['auth_configured']
    && $authDetails['authentication'] === 'unix_socket_permissions_and_redis_auth',
    'identify enabled AUTH while retaining the account-private socket transport');
$assert(str_contains($authDetails['php_example'], "->auth(getenv('ORM_REDIS_PASSWORD'))")
    && str_contains($authDetails['node_example'], 'password: process.env.ORM_REDIS_PASSWORD')
    && str_contains($authDetails['python_example'], 'password=os.environ["ORM_REDIS_PASSWORD"]'),
    'provide client-specific environment variable placeholders without embedding a real password');
$assert(str_contains($authDetails['wordpress_example'], 'WP_REDIS_PASSWORD')
    && str_contains($authDetails['litespeed_example'], 'Password: set to the ORM_REDIS_PASSWORD environment value')
    && $authDetails['laravel_example'] === $laravelSocket
        . "# Set ORM_REDIS_PASSWORD in the protected environment before loading this file.\n"
        . 'REDIS_PASSWORD=${ORM_REDIS_PASSWORD}' . "\n"
    && str_contains($authDetails['magento_values'], 'password=<paste the rotated ORM password>'),
    'include password guidance for WordPress, LiteSpeed, Laravel, and Magento');
$assert(str_contains($authDetails['joomla_example'], 'supply the instance password')
    && !str_contains($authDetails['joomla_example'], 'actual-secret-canary'),
    'Joomla AUTH guidance does not embed credentials');
$assert(str_contains($authDetails['symfony_example'], "- '%env(ORM_REDIS_PASSWORD)%'")
    && str_contains($authDetails['symfony_example'], "factory: ['App\\Cache\\OrmRedisFactory', 'create']"),
    'Symfony helper supplies AUTH separately from the socket');
$savedDrupalPassword = getenv('ORM_REDIS_PASSWORD');
putenv('ORM_REDIS_PASSWORD');
$settings = [];
$missingDrupalPasswordRejected = false;
try {
    eval($authDetails['drupal_example']);
} catch (RuntimeException) {
    $missingDrupalPasswordRejected = true;
}
putenv('ORM_REDIS_PASSWORD=');
$emptyDrupalPasswordRejected = false;
try {
    eval($authDetails['drupal_example']);
} catch (RuntimeException) {
    $emptyDrupalPasswordRejected = true;
}
putenv('ORM_REDIS_PASSWORD=fixture-only-password');
$settings = [];
eval($authDetails['drupal_example']);
$assert($missingDrupalPasswordRejected && $emptyDrupalPasswordRejected
    && ($settings['redis.connection']['password'] ?? null) === 'fixture-only-password'
    && !str_contains($authDetails['drupal_example'], 'fixture-only-password'),
    'Drupal AUTH requires a separately supplied password and does not embed it');
if ($savedDrupalPassword === false) { putenv('ORM_REDIS_PASSWORD'); } else { putenv('ORM_REDIS_PASSWORD=' . $savedDrupalPassword); }
$assert(str_contains($authDetails['symfony_factory'], 'connect($socket, 0, 2.0, null, 0, 2.0) !== true')
    && str_contains($authDetails['symfony_factory'], 'auth($password) !== true')
    && str_contains($authDetails['symfony_factory'], '$redis->ping()')
    && str_contains($authDetails['symfony_factory'], "throw new \\RuntimeException('Redis cache connection failed.')"),
    'Symfony factory checks connection, authentication and ping with bounded connect/read timeouts');
$assert(!str_contains(implode("\n", $authDetails), 'actual-secret-canary'),
    'never put a credential value into generated helper text');
$podmanDetails = ConnectionDetails::forSocket('demo', '/home/demo/ea-podman.d/ea-redis62.demo.01/redis.sock');
$assert(is_array($podmanDetails) && $podmanDetails['auth_configured'] === null
    && $podmanDetails['authentication'] === 'unix_socket_permissions_auth_unknown',
    'Redis Podman AUTH is unknown to ORM rather than reported disabled');
$assert(str_contains($podmanDetails['php_example'], "getenv('ORM_REDIS_PASSWORD')")
    && str_contains($podmanDetails['php_example'], 'Verify container AUTH')
    && str_contains($podmanDetails['node_example'], 'process.env.ORM_REDIS_PASSWORD || undefined')
    && str_contains($podmanDetails['python_example'], 'os.environ.get("ORM_REDIS_PASSWORD")')
    && str_contains($podmanDetails['wordpress_example'], "getenv('ORM_REDIS_PASSWORD')"),
    'unknown container AUTH permits an explicitly supplied password without assuming it is disabled');
$assert($podmanDetails['laravel_example'] === str_replace($details['socket_path'], $podmanDetails['socket_path'], $laravelSocket)
        . "# Verify container AUTH. Set REDIS_PASSWORD through protected configuration if required.\n"
    && str_contains($podmanDetails['drupal_example'], "getenv('ORM_REDIS_PASSWORD')")
    && str_contains($podmanDetails['symfony_example'], 'If container AUTH is required')
    && str_contains($podmanDetails['magento_values'], 'Verify container AUTH'),
    'all framework guidance identifies unassessed container AUTH');
$assert(!str_contains($details['python_example'], 'ORM_REDIS_PASSWORD')
    && !str_contains($details['node_example'], 'ORM_REDIS_PASSWORD'),
    'verified disabled AUTH does not require a password');
$assert(str_contains($podmanDetails['litespeed_example'], 'Password: verify container AUTH')
    && !str_contains($podmanDetails['litespeed_example'], 'Password: leave blank')
    && !str_contains($podmanDetails['litespeed_example'], 'ORM_REDIS_PASSWORD'),
    'LiteSpeed Podman helper does not assume an empty or ORM-managed password');
$assert(!str_contains(implode("\n", $podmanDetails), 'tcp://')
    && !str_contains(implode("\n", $podmanDetails), 'actual-secret-canary'),
    'Podman helpers contain no TCP endpoint or embedded credential');
$assert(is_array($podmanDetails)
    && str_contains($podmanDetails['joomla_example'], 'Redis server host: /home/demo/ea-podman.d/ea-redis62.demo.01/redis.sock')
    && str_contains($podmanDetails['joomla_example'], 'verify whether this instance requires a password'),
    'Joomla Podman guidance does not assume container authentication is disabled');
$assert(is_array($podmanDetails)
    && $podmanDetails['socket_path'] === '/home/demo/ea-podman.d/ea-redis62.demo.01/redis.sock'
    && str_contains($podmanDetails['php_example'], "->connect('/home/demo/ea-podman.d/ea-redis62.demo.01/redis.sock')"),
    'build application connection helpers for the current account Redis pod socket');
$valkeyPodmanDetails = ConnectionDetails::forSocket('demo', '/home/demo/ea-podman.d/ea-valkey72.demo.02/valkey.sock');
$assert(is_array($valkeyPodmanDetails)
    && $valkeyPodmanDetails['laravel_example'] === str_replace($podmanDetails['socket_path'],
        $valkeyPodmanDetails['socket_path'], $podmanDetails['laravel_example'])
    && $valkeyPodmanDetails['auth_configured'] === null
    && $valkeyPodmanDetails['authentication'] === 'unix_socket_permissions_auth_unknown',
    'Valkey Podman socket guidance keeps AUTH unassessed');
$specialSocket = '/home/a space]#&?/demo/ea-podman.d/ea-redis62.demo.01/redis.sock';
$specialDetails = ConnectionDetails::forSocket('demo', $specialSocket);
$assert(is_array($specialDetails)
    && str_contains($specialDetails['symfony_example'], 'ORM_REDIS_SOCKET_BASE64=' . base64_encode($specialSocket))
    && !str_contains($specialDetails['symfony_example'], $specialSocket),
    'Symfony helper safely represents reserved socket path characters');
$quotedSocket = "/home/a'\\quoted/demo/ea-podman.d/ea-redis62.demo.01/redis.sock";
$quotedDetails = ConnectionDetails::forSocket('demo', $quotedSocket);
$settings = [];
eval($quotedDetails['drupal_example']);
$assert(($settings['redis.connection']['host'] ?? null) === $quotedSocket,
    'Drupal helper preserves quotes and backslashes in a valid account socket path');
$dotenvSocket = '/home/a space#"\\${CANARY}/demo/ea-podman.d/ea-redis62.demo.01/redis.sock';
$dotenvDetails = ConnectionDetails::forSocket('demo', $dotenvSocket);
$assert(is_array($dotenvDetails)
    && str_contains($dotenvDetails['laravel_example'], 'REDIS_HOST="/home/a space#\\"\\\\\\${CANARY}/demo/ea-podman.d/ea-redis62.demo.01/redis.sock"'),
    'Laravel helper quotes and escapes whitespace, comments, quotes, backslashes, and interpolation');
$assert(ConnectionDetails::forSocket('demo', '/home/other/ea-podman.d/ea-redis62.other.01/redis.sock') === null
    && ConnectionDetails::forSocket('demo', '/var/lib/orm-instances/other/redis.sock') === null
    && ConnectionDetails::forSocket('demo', '/home/demo/ea-podman.d/ea-redis62.demo.01/../redis.sock') === null,
    'reject pod sockets outside the current cPanel account and unsafe paths');
$podSuffix = '/demo/ea-podman.d/ea-redis62.demo.01/redis.sock';
foreach (['/home/..' . $podSuffix, '/home/.' . $podSuffix, "/home/a\tb" . $podSuffix,
    '/home/' . str_repeat('a', 4096) . $podSuffix] as $unsafePath) {
    $assert(ConnectionDetails::forSocket('demo', $unsafePath) === null,
        'reject unsafe prefix components and oversized pod socket paths');
}
$assert(ConnectionDetails::forSocket('demo', '/mnt/disk..v1' . $podSuffix) !== null,
    'retain legitimate mount names containing dots');

$page = file_get_contents(dirname(__DIR__) . '/packaging/cpanel/files/orm/index.live.php');
$assert(is_string($page), 'read the installed cPanel page template');
$podmanSection = strpos($page, 'Existing cPanel Podman caches');
$podmanWarning = $podmanSection === false ? false : strpos($page, 'Container AUTH is not assessed.', $podmanSection);
$podmanExample = $podmanSection === false ? false : strpos($page, '<summary>PHP with PhpRedis</summary>', $podmanSection);
$assert($podmanWarning !== false && $podmanExample !== false && $podmanWarning < $podmanExample
    && str_contains($page, "a PING result does not verify application connection settings"),
    'show the container AUTH caveat before generated Podman connection examples');
$renderHelperSection = static function (string $template, string $variable, string $field, array $value): string {
    $startMarker = "<?php if (is_string(\$" . $variable . "['" . $field . "'] ?? null)): ?>";
    $endMarker = '<?php endif; ?>';
    $start = strpos($template, $startMarker);
    $end = $start === false ? false : strpos($template, $endMarker, $start);
    if ($start === false || $end === false) {
        throw new RuntimeException('Helper section guard is missing.');
    }
    $fragment = substr($template, $start, $end + strlen($endMarker) - $start);
    $$variable = $value;
    ob_start();
    try {
        eval('?>' . $fragment);
        return (string) ob_get_contents();
    } finally {
        ob_end_clean();
    }
};
foreach (['connectionDetails', 'podmanDetails'] as $detailsVariable) {
    foreach (['drupal_example', 'joomla_example'] as $field) {
        $assert(trim($renderHelperSection($page, $detailsVariable, $field, [])) === '',
            'hide the section when an older helper omits the field: ' . $detailsVariable . ' ' . $field);
        $assert(trim($renderHelperSection($page, $detailsVariable, $field, [$field => 42])) === '',
            'hide the section when the field is not a string: ' . $detailsVariable . ' ' . $field);
        $rendered = $renderHelperSection($page, $detailsVariable, $field, [$field => '<fixture>']);
        $assert(str_contains($rendered, '&lt;fixture&gt;') && !str_contains($rendered, '<fixture>'),
            'render and escape a current helper: ' . $detailsVariable . ' ' . $field);
    }
}
$assert(substr_count($page, 'Joomla cache cleanup can delete unrelated keys') === 2,
    'both Joomla helpers warn about database-wide cache cleanup');
foreach ([
    'orm-example-php' => 'Copy PHP with PhpRedis example',
    'orm-example-wordpress' => 'Copy WordPress and WooCommerce example',
    'orm-example-litespeed' => 'Copy LiteSpeed Cache settings',
    'orm-example-laravel' => 'Copy Laravel environment settings',
    'orm-example-drupal' => 'Copy Drupal connection settings',
    'orm-example-joomla' => 'Copy Joomla connection settings',
    'orm-example-symfony' => 'Copy Symfony cache settings',
    'orm-example-symfony-factory' => 'Copy Symfony Redis factory',
    'orm-example-magento' => 'Copy Magento connection values',
    'orm-example-node' => 'Copy Node.js with node-redis example',
    'orm-example-python' => 'Copy Python with redis-py example',
] as $target => $label) {
    $assert(str_contains($page, 'data-copy-target="' . $target . '"'), 'provide a copy button for ' . $target);
    $assert(str_contains($page, 'id="' . $target . '"'), 'provide a matching copy target for ' . $target);
    $assert(str_contains($page, 'aria-label="' . $label . '"'), 'give the ' . $target . ' copy action a specific accessible name');
}
$assert(str_contains($page, 'navigator.clipboard?.writeText'), 'copy through the browser clipboard API after a click');
$assert(str_contains($page, 'role="status" aria-live="polite"'), 'announce copy success and failure accessibly');
$assert(str_contains($page, 'Select and copy the example manually.'), 'explain the manual copy fallback');
$assert(str_contains($page, "request('instance.metrics')") && str_contains($page, "!== 'not_configured'"),
    'request current or stale metrics for every configured instance state');
$assert(str_contains($page, 'aria-labelledby="orm-usage-title"'), 'label the live usage section');
$assert(str_contains($page, 'Cache hit ratio') && str_contains($page, 'Operations per second'), 'show activity and hit-ratio metrics');
$assert(str_contains($page, 'Stale sample') && str_contains($page, 'sampled_at'), 'label stale values and show their sample time');
$assert(str_contains($page, 'This latest sample is saved for up to 30 days.')
    && str_contains($page, 'Hourly history'), 'explain latest-sample retention and the separate hourly history view');
$assert(str_contains($page, 'could not be saved for fallback use'), 'disclose a failed snapshot write to the account user');
$assert(str_contains($page, 'name="orm_preset"'), 'offer a preset when initializing an instance');
foreach (['generic', 'wordpress', 'laravel', 'magento', 'session'] as $preset) {
    $assert(str_contains($page, 'value="' . $preset . '"'), 'expose the ' . $preset . ' setup preset');
}
$assert(str_contains($page, "request('instance.provision', \$preset, expectedBackend: \$expectedBackend)"), 'send the selected preset through the broker client');
$assert(str_contains($page, 'name="orm_action" value="configure"'), 'provide a session-protected configuration form action');
$assert(str_contains($page, 'name="orm_memory_mib"') && str_contains($page, 'max="64"'), 'bound the memory field in the account UI');
$assert(str_contains($page, 'name="orm_maxmemory_policy"'), 'offer an eviction policy selector');
$assert(str_contains($page, 'name="orm_maxclients"') && str_contains($page, 'name="orm_timeout"'), 'expose the client and timeout controls');
$assert(str_contains($page, 'those evictions cannot be undone.'), 'warn that lowering memory can irreversibly evict keys');
$assert(str_contains($page, "request('instance.configure', null, ["), 'send configuration through the fixed broker operation');
$assert(str_contains($page, 'Configuration saved.'), 'announce configuration changes accessibly after they are accepted');
$assert(str_contains($page, 'name="orm_action" value="auth.rotate"')
    && str_contains($page, '$instanceClient->rotateAuth()'), 'offer one account-scoped, explicit POST rotation action');
$assert(str_contains($page, 'name="orm_action" value="auth.disable"')
    && str_contains($page, '$instanceClient->disableAuth()')
    && str_contains($page, 'confirm(\'Disable Redis AUTH?'), 'require an explicit confirmation before disabling AUTH');
$assert(str_contains($page, 'Cache-Control: no-store, private')
    && str_contains($page, 'window.addEventListener(\'pagehide\'')
    && str_contains($page, 'Copy the new Redis AUTH password'),
    'no-store the one-time response, clear it on page exit, and expose an explicit accessible copy action');

// Execute generated client and Drupal snippets with a fake client and a
// fixture-only environment. No Redis server or application data is accessed.
final class OrmConnectionExampleFixture
{
    public array $calls = [];
    public function connect(string $socket): void { $this->calls[] = ['connect', $socket]; }
    public function auth(string $password): void { $this->calls[] = ['auth', $password]; }
    public function select(int $database): void { $this->calls[] = ['select', $database]; }
}
$savedExamplePassword = getenv('ORM_REDIS_PASSWORD');
$socket = '/home/demo/ea-podman.d/ea-redis62.demo.01/redis.sock';
try {
    foreach ([
        [false, null, false], [false, '', false], [false, 'fixture-password', false],
        [null, null, false], [null, '', false], [null, 'fixture-password', true],
        [true, 'fixture-password', true],
    ] as [$mode, $password, $expectAuth]) {
        $password === null ? putenv('ORM_REDIS_PASSWORD') : putenv('ORM_REDIS_PASSWORD=' . $password);
        $generated = ConnectionDetails::forSocket('demo', $socket, $mode);
        $clientExample = str_replace('new Redis()', 'new OrmConnectionExampleFixture()', $generated['php_example']);
        eval($clientExample);
        $expected = [['connect', $socket]];
        if ($expectAuth) { $expected[] = ['auth', 'fixture-password']; }
        $expected[] = ['select', 0];
        $assert($redis->calls === $expected, 'generated PHP client respects the AUTH state and environment');

        $settings = [];
        eval($generated['drupal_example']);
        $expectedSettings = ['interface' => 'PhpRedis', 'host' => $socket, 'port' => 0, 'base' => 0];
        if ($expectAuth) { $expectedSettings['password'] = 'fixture-password'; }
        $assert($settings['redis.connection'] === $expectedSettings, 'generated Drupal settings respect the AUTH state and environment');
    }
    foreach ([null, ''] as $password) {
        $password === null ? putenv('ORM_REDIS_PASSWORD') : putenv('ORM_REDIS_PASSWORD=');
        $required = ConnectionDetails::forSocket('demo', $socket, true);
        $settings = [];
        $rejected = false;
        try { eval($required['drupal_example']); } catch (RuntimeException) { $rejected = true; }
        $assert($rejected && !isset($settings['redis.connection']['password']),
            'generated Drupal settings reject a missing required password');
    }
} finally {
    if ($savedExamplePassword === false) { putenv('ORM_REDIS_PASSWORD'); }
    else { putenv('ORM_REDIS_PASSWORD=' . $savedExamplePassword); }
}

fwrite(STDOUT, "cPanel connection details checks passed: {$checks}\n");
