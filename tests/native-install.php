<?php
declare(strict_types=1);

require_once __DIR__ . '/../src/Orm/Security/SessionRequestGuard.php';
require_once __DIR__ . '/../src/Orm/Backend/NativeInstall.php';

use Orm\Backend\NativeInstall;

$checks = 0;
$assert = static function (bool $ok, string $message) use (&$checks): void {
    ++$checks;
    if (!$ok) { fwrite(STDERR, "FAIL: {$message}\n"); exit(1); }
};
$server = ['REQUEST_METHOD' => 'POST', 'REQUEST_URI' => '/cpsess1234567890/cgi/addon_open_redis_manager.php'];
$calls = [];
$response = "{\"state\":\"none\"}\n";
$runner = static function (array $argv) use (&$calls, &$response): array {
    $calls[] = $argv;
    return ['exit_code' => 0, 'stdout' => $response];
};
$allowInstall = true;
$requestNative = static function (string $user, bool $acl, array $server, array $request, callable $runner)
    use (&$allowInstall): array {
    return NativeInstall::request($user, $acl, $server, $request, $runner,
        static fn (): bool => $allowInstall);
};
$status = ['orm_action' => 'native.status'];
$assert($requestNative('root', true, $server, $status, $runner) === ['state' => 'none']
    && $calls === [['/usr/bin/timeout', '--signal=KILL', '8s', '/usr/bin/python3', '-I', '-B',
        '/usr/local/cpanel/3rdparty/orm/bin/native_package_cli.py', 'status']],
    'use only the fixed queue status command');
$getServer = ['REQUEST_METHOD' => 'GET', 'REQUEST_URI' => '/cpsess1234567890/cgi/addon_open_redis_manager.php'];
$assert($requestNative('root', true, $getServer, $status, $runner) === ['state' => 'none'],
    'allow only the fixed read-only status action through the exact tokenized WHM GET route');
$assert($requestNative('root', true, $getServer, ['orm_action' => 'native.install', 'native_confirm' => '1'], $runner) === ['state' => 'denied'],
    'never allow package installation through GET');
$response = "{\"state\":\"already_installed\"}\n";
$assert($requestNative('root', true, $server, $status, $runner) === ['state' => 'already_installed'],
    'preserve an existing fixed package state from the status helper');
$calls = []; $response = "{\"state\":\"prepared\"}\n";
$submit = ['orm_action' => 'native.install', 'native_confirm' => '1'];
$allowInstall = false;
$before = count($calls);
$assert($requestNative('root', true, $server, $submit, $runner) === ['state' => 'unavailable']
    && count($calls) === $before, 'default-off rollout denies before invoking the helper');
$allowInstall = true;
$assert($requestNative('root', true, $server, $submit, $runner) === ['state' => 'prepared']
    && count($calls) === 1 && end($calls[0]) === 'submit', 'confirmed root request invokes fixed submit');
$response = "{\"state\":\"already_installed\"}\n";
$assert($requestNative('root', true, $server, $submit, $runner) === ['state' => 'already_installed'],
    'surface a package installed after the confirmation page was loaded');
$calls = []; $response = "{\"state\":\"succeeded\"}\n";
$reconcile = ['orm_action' => 'native.reconcile', 'native_confirm' => '1'];
$assert($requestNative('root', true, $server, $reconcile, $runner) === ['state' => 'succeeded']
    && $calls === [['/usr/bin/timeout', '--signal=KILL', '25s', '/usr/bin/python3', '-I', '-B',
        '/usr/local/cpanel/3rdparty/orm/bin/native_package_cli.py', 'reconcile']],
    'use only the fixed operator reconciliation command');
foreach ([
    ['reseller', true, $server, $submit], ['root', false, $server, $submit],
    ['reseller', true, $server, $reconcile], ['root', false, $server, $reconcile],
    ['root', true, ['REQUEST_METHOD' => 'GET', 'REQUEST_URI' => $server['REQUEST_URI']], $submit],
    ['root', true, ['REQUEST_METHOD' => 'GET', 'REQUEST_URI' => '/cpsess1234567890/cgi/other_addon.php'], $status],
    ['root', true, ['REQUEST_METHOD' => 'POST', 'REQUEST_URI' => '/cgi/addon_open_redis_manager.php'], $submit],
    ['root', true, $server, ['orm_action' => 'native.install']],
    ['root', true, $server, $submit + ['package' => 'other']],
    ['root', true, $server, ['orm_action' => 'native.status', 'path' => '/tmp/test']],
] as [$user, $acl, $requestServer, $request]) {
    $before = count($calls);
    $assert($requestNative($user, $acl, $requestServer, $request, $runner) === ['state' => 'denied']
        && count($calls) === $before, 'deny unauthorized, unconfirmed, untokenized, or extended requests before execution');
}
foreach (["{\"state\":\"succeeded\"}\n", "{\"state\":\"prepared\",\"output\":\"secret\"}\n",
    "{\"state\":\"prepared\",\"state\":\"prepared\"}\n", "{\"state\":\"prepared\"}",
    str_repeat('x', 257) . "\n", "not-json\n"] as $bad) {
    $response = $bad;
    $assert($requestNative('root', true, $server, $submit, $runner) === ['state' => 'running_or_unknown'],
        'never trust malformed, oversized, unexpected, or extended helper output');
}
$failedRunner = static fn (array $argv): array => ['exit_code' => 124, 'stdout' => ''];
$assert($requestNative('root', true, $server, $submit, $failedRunner) === ['state' => 'running_or_unknown'],
    'a timeout is ambiguous and never reported as a safe failure');
$response = "{\"state\":\"recovery_required\"}\n";
$assert($requestNative('root', true, $server, $status, $runner) === ['state' => 'recovery_required'],
    'preserve recovery-required status without exposing output');
$response = "{\"state\":\"recovery_required\"}\n";
$assert($requestNative('root', true, $server, $reconcile, $runner) === ['state' => 'recovery_required'],
    'leave reconciliation unresolved when the helper cannot prove completion');
fwrite(STDOUT, "Native install bridge checks passed: {$checks}\n");
