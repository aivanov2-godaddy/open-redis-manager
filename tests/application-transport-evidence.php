<?php
declare(strict_types=1);

require_once __DIR__ . '/../src/Orm/Cpanel/ConnectionDetails.php';

use Orm\Cpanel\ConnectionDetails;

$root = dirname(__DIR__);
$assert = static function (bool $condition, string $message): void {
    if (!$condition) {
        fwrite(STDERR, "FAIL: {$message}\n");
        exit(1);
    }
};
$matrix = json_decode(file_get_contents($root . '/docs/validation/application-transport-evidence.json'), true,
    32, JSON_THROW_ON_ERROR);
$assert(($matrix['schemaVersion'] ?? null) === 1 && ($matrix['directTransport'] ?? null) === 'unix'
    && ($matrix['directTcpEnabled'] ?? null) === false
    && ($matrix['podmanTransport'] ?? null) === 'socket-template-only'
    && ($matrix['podmanAuth'] ?? null) === 'unknown', 'transport policy must remain explicit');

$socket = '/var/lib/orm-instances/demo/redis.sock';
$details = ConnectionDetails::forSocket('demo', $socket, false);
$assert(is_array($details), 'synthetic direct socket template');
$expected = array_values(array_filter(array_keys($details), static fn (string $key): bool =>
    (str_ends_with($key, '_example') && $key !== 'php_check_example') || $key === 'magento_values'));
sort($expected);
$helpers = $ids = [];
foreach ($matrix['integrations'] as $integration) {
    $id = $integration['id'] ?? '';
    $helper = $integration['helper'] ?? '';
    $guide = $integration['guide'] ?? '';
    $assert(is_string($id) && preg_match('/\A[a-z0-9-]+\z/', $id) === 1 && !isset($ids[$id]),
        'unique integration identifier');
    $assert(is_string($helper) && !isset($helpers[$helper]) && in_array($helper, $expected, true),
        'unique generated helper');
    $assert(is_string($guide) && preg_match('/\A[a-z0-9-]+\.md\z/', $guide) === 1
        && is_file($root . '/docs/guides/applications/' . $guide), 'integration guide exists');
    $ids[$id] = true;
    $helpers[$helper] = true;
    foreach ([false, true, null] as $auth) {
        $direct = ConnectionDetails::forSocket('demo', $socket, $auth);
        $podman = ConnectionDetails::forSocket('demo', '/home/demo/ea-podman.d/ea-redis62.demo.01/redis.sock', $auth);
        foreach ([$direct, $podman] as $template) {
            $value = $template[$helper] ?? null;
            $assert(is_string($value) && $value !== '', 'helper available for both socket types and AUTH states');
            $path = $template['socket_path'];
            $assert(str_contains($value, $path) || str_contains($value, base64_encode($path)),
                'helper contains the selected socket or its base64 encoding');
        }
    }
}
$actual = array_keys($helpers);
sort($actual);
$assert($actual === $expected, 'matrix covers every application helper');

$records = [];
foreach ($matrix['evidence'] as $evidence) {
    $id = $evidence['integration'] ?? '';
    $record = $evidence['record'] ?? '';
    $assert(isset($ids[$id]) && is_string($record)
        && preg_match('/\A[0-9]{4}-[0-9]{2}-[0-9]{2}-[a-z0-9-]+\.md\z/', $record) === 1
        && is_file($root . '/docs/validation/records/' . $record), 'evidence refers to a known integration and record');
    $assert(!isset($records[$record]) && in_array($evidence['scope'] ?? '',
        ['client-cli-only', 'isolated-handler-fixture', 'isolated-cache-fixture'], true)
        && in_array($evidence['backend'] ?? '', ['redis', 'valkey', 'redis-and-valkey'], true)
        && in_array($evidence['backendMode'] ?? '', ['ea-podman', 'temporary-unix-socket'], true)
        && is_string($evidence['runtime'] ?? null) && $evidence['runtime'] !== '', 'bounded evidence scope');
    $records[$record] = true;
}
echo "Application transport evidence contract passed.\n";
