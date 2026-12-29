<?php
declare(strict_types=1);

// Run as the disposable account with its selected PHP binary. Input stays off argv.
if (PHP_SAPI !== 'cli' || !function_exists('posix_geteuid') || posix_geteuid() === 0) {
    fwrite(STDERR, "Run this probe as a non-root account in PHP CLI.\n");
    exit(2);
}

$input = stream_get_contents(STDIN, 8193);
$request = is_string($input) && strlen($input) <= 8192 ? json_decode($input, true) : null;
$path = is_array($request) ? ($request['socket'] ?? null) : null;
$password = is_array($request) ? ($request['password'] ?? null) : null;
if (!is_string($path) || strlen($path) > 1024 || !str_starts_with($path, '/')
    || preg_match('~(?:^|/)\.{1,2}(?:/|$)|[\x00-\x1f\x7f]~', $path)
    || ($password !== null && (!is_string($password) || strlen($password) > 512))) {
    echo "{\"status\":\"invalid_input\"}\n";
    exit(2);
}

$status = 'extension_unavailable';
if (extension_loaded('redis') && class_exists('Redis', false)) {
    $status = 'connection_failed';
    try {
        $redis = new Redis();
        if (@$redis->connect($path, 0, 1.0, null, 0, 1.0)) {
            if ($password !== null) {
                $status = 'authentication_failed';
                $authenticated = @$redis->auth($password);
            } else {
                $authenticated = true;
            }
            if ($authenticated) {
                $status = 'ping_failed';
                $pong = @$redis->ping();
                $status = in_array($pong, [true, 'PONG', '+PONG'], true) ? 'connected' : 'ping_failed';
            }
            @$redis->close();
        }
    } catch (Throwable) {
        // Never expose exception messages, socket paths or credentials.
    }
}
echo json_encode(['status' => $status, 'php_version' => PHP_VERSION,
    'redis_extension' => extension_loaded('redis')], JSON_THROW_ON_ERROR) . "\n";
exit($status === 'connected' ? 0 : 1);
