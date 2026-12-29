<?php
declare(strict_types=1);

// Run as the disposable account with its selected PHP binary. Input stays off argv.
if (PHP_SAPI !== 'cli') {
    http_response_code(404);
    exit;
}
if (!function_exists('posix_geteuid') || posix_geteuid() === 0) {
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

require_once __DIR__ . '/lib/php-socket-probe.php';
$available = extension_loaded('redis') && class_exists('Redis', false);
$status = ormProbePhpSocket($path, $password, $available, static fn () => new Redis());
echo json_encode(['status' => $status, 'php_version' => PHP_VERSION,
    'redis_extension' => $available], JSON_THROW_ON_ERROR) . "\n";
exit($status === 'connected' ? 0 : 1);
