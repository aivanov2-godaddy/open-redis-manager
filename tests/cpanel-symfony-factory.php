<?php
declare(strict_types=1);

/** Execute the generated factory against a deterministic PhpRedis test double. Run with php -n. */
if (class_exists('Redis', false)) {
    fwrite(STDOUT, "Symfony factory checks skipped: the Redis extension is built in.\n");
    exit(0);
}

eval(<<<'PHP'
class Redis {
    public static array $calls = [];
    public static mixed $connectResult = true;
    public static mixed $authResult = true;
    public static mixed $pingResult = true;
    public function connect(...$args): mixed { self::$calls[] = ['connect', $args]; if (self::$connectResult instanceof Throwable) { throw self::$connectResult; } return self::$connectResult; }
    public function auth($password): mixed { self::$calls[] = ['auth']; if (self::$authResult instanceof Throwable) { throw self::$authResult; } return self::$authResult; }
    public function ping(): mixed { self::$calls[] = ['ping']; if (self::$pingResult instanceof Throwable) { throw self::$pingResult; } return self::$pingResult; }
    public function close(): bool { self::$calls[] = ['close']; return true; }
}
PHP);

require dirname(__DIR__) . '/src/Orm/Cpanel/ConnectionDetails.php';
$details = \Orm\Cpanel\ConnectionDetails::forAccount('demo', ['success' => true, 'state' => 'running'], true);
if (!is_array($details) || !str_starts_with($details['symfony_factory'], "<?php\n")) {
    throw new RuntimeException('Generated Symfony factory is unavailable.');
}
eval(substr($details['symfony_factory'], 5));

$checks = 0;
$assert = static function (bool $ok, string $message) use (&$checks): void {
    ++$checks;
    if (!$ok) { throw new RuntimeException($message); }
};
$reset = static function (): void {
    Redis::$calls = [];
    Redis::$connectResult = true;
    Redis::$authResult = true;
    Redis::$pingResult = true;
};
$throws = static function (string $socket, ?string $password): ?Throwable {
    try { \App\Cache\OrmRedisFactory::create($socket, $password); }
    catch (Throwable $error) { return $error; }
    return null;
};

$socket = '/var/lib/orm-instances/demo/redis.sock';
$client = \App\Cache\OrmRedisFactory::create($socket, 'fixture-secret');
$assert($client instanceof Redis && Redis::$calls === [
    ['connect', [$socket, 0, 2.0, null, 0, 2.0]], ['auth'], ['ping'],
], 'Valid AUTH must connect with bounded timeouts, authenticate, then ping.');

$reset();
Redis::$connectResult = false;
$error = $throws($socket, 'fixture-secret');
$assert($error instanceof RuntimeException && $error->getMessage() === 'Redis cache connection failed.'
    && $error->getPrevious() === null && array_column(Redis::$calls, 0) === ['connect', 'close'],
    'Failed connect must close and return a sanitized error.');

$reset();
Redis::$authResult = false;
$error = $throws($socket, 'fixture-secret');
$assert($error instanceof RuntimeException && $error->getMessage() === 'Redis cache connection failed.'
    && $error->getPrevious() === null && array_column(Redis::$calls, 0) === ['connect', 'auth', 'close'],
    'Failed AUTH must stop before ping and close the connection.');

$reset();
Redis::$pingResult = false;
$error = $throws($socket, null);
$assert($error instanceof RuntimeException && $error->getMessage() === 'Redis cache connection failed.'
    && array_column(Redis::$calls, 0) === ['connect', 'ping', 'close'],
    'Failed ping must close and return a sanitized error.');

$reset();
Redis::$authResult = new RuntimeException('underlying-sensitive-detail');
$error = $throws($socket, 'fixture-secret');
$assert($error instanceof RuntimeException && $error->getMessage() === 'Redis cache connection failed.'
    && $error->getPrevious() === null && array_column(Redis::$calls, 0) === ['connect', 'auth', 'close'],
    'Thrown authentication errors must be replaced with a sanitized error.');

foreach (['+PONG', 'PONG'] as $pong) {
    $reset();
    Redis::$pingResult = $pong;
    $assert(\App\Cache\OrmRedisFactory::create($socket) instanceof Redis, 'Accept documented PhpRedis PING results.');
}

foreach ([['relative.sock', null], [$socket, ''], [$socket, str_repeat('x', 513)]] as [$badSocket, $badPassword]) {
    $reset();
    $error = $throws($badSocket, $badPassword);
    $assert($error instanceof RuntimeException && $error->getMessage() === 'Redis cache connection failed.'
        && Redis::$calls === [], 'Invalid socket or password must fail before connecting.');
}

fwrite(STDOUT, "Symfony factory checks passed: {$checks}\n");
