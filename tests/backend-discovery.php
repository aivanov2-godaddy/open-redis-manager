<?php
declare(strict_types=1);

require dirname(__DIR__) . '/src/Orm/Backend/BackendDiscovery.php';

use Orm\Backend\BackendDiscovery;

$checks = 0;
$assert = static function (bool $condition, string $message) use (&$checks): void {
    ++$checks;
    if (!$condition) {
        fwrite(STDERR, "FAIL: {$message}\n");
        exit(1);
    }
};

$assert(BackendDiscovery::availabilityStatus('/usr/bin/redis-server', '/usr/bin/redis-cli') === 'detected',
    'mark a native backend ready only when both server and matching CLI are present.');
$assert(BackendDiscovery::availabilityStatus('/usr/bin/redis-server', null) === 'server-only',
    'distinguish a missing CLI from a completely absent native server.');
$assert(BackendDiscovery::availabilityStatus(null, '/usr/bin/redis-cli') === 'client-only',
    'distinguish a missing server binary from a completely absent native CLI.');
$assert(BackendDiscovery::availabilityStatus(null, null) === 'not-detected',
    'report neither binary found as not detected rather than claiming global absence.');

$status = ['backends' => [
    'redis' => ['state' => 'present', 'version' => '7.2.1'],
    'valkey' => ['state' => 'absent', 'version' => null],
], 'resolution' => 'unsupported', 'schema' => 'orm-auto-backend-status-v1'];
$encode = static fn (array $value): string => json_encode($value, JSON_THROW_ON_ERROR) . "\n";
$assert(BackendDiscovery::parseAutoBackendStatus($encode($status)) === $status,
    'accept bounded path-free evidence.');
foreach ([
    ['ready', 'present', 'absent', true],
    ['ready', 'absent', 'absent', false],
    ['ready', 'present', 'unknown', false],
    ['ready', 'present', 'present', false],
    ['missing', 'absent', 'absent', true],
    ['missing', 'present', 'absent', false],
    ['ambiguous', 'present', 'present', true],
    ['ambiguous', 'partial', 'present', false],
    ['incomplete', 'partial', 'present', true],
    ['incomplete', 'partial', 'unknown', false],
] as [$resolution, $redis, $valkey, $accepted]) {
    $candidate = $status;
    $candidate['resolution'] = $resolution;
    foreach (['redis' => $redis, 'valkey' => $valkey] as $backend => $state) {
        $candidate['backends'][$backend] = ['state' => $state, 'version' => $state === 'present' ? '7.2.1' : null];
    }
    $assert((BackendDiscovery::parseAutoBackendStatus($encode($candidate)) !== null) === $accepted,
        'reject inconsistent automatic backend resolutions.');
}
$invalid = $status;
$invalid['backends']['redis']['version'] = '/private/path';
$assert(BackendDiscovery::parseAutoBackendStatus($encode($invalid)) === null, 'reject path disclosure.');
$invalid = $status;
$invalid['backends']['valkey']['version'] = '7.2.1';
$assert(BackendDiscovery::parseAutoBackendStatus($encode($invalid)) === null, 'reject contradictory absence.');
$invalid = $status;
$invalid['extra'] = 'unexpected';
$assert(BackendDiscovery::parseAutoBackendStatus($encode($invalid)) === null
    && BackendDiscovery::parseAutoBackendStatus(str_repeat('x', 1025)) === null,
    'reject extra fields and oversized responses.');

fwrite(STDOUT, "Backend discovery checks passed: {$checks}\n");
