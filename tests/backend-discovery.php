<?php
declare(strict_types=1);

namespace Orm\Backend;

require dirname(__DIR__) . '/src/Orm/Backend/BackendDiscovery.php';

// Simulate the fixed Linux path inventory on every developer platform. No
// system directory, installed binary, package or service is changed or run.
function lstat(string $path): array|false
{
    global $metadata;
    return $metadata[$path] ?? false;
}

function is_executable(string $path): bool
{
    global $executable;
    return $executable[$path] ?? false;
}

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

$lookup = new \ReflectionMethod(BackendDiscovery::class, 'firstExecutable');
$discovery = new BackendDiscovery();
$binary = '/usr/local/bin/valkey-server';
$fallback = '/usr/bin/valkey-server';
$directory = ['mode' => 0040755, 'uid' => 0];
$program = ['mode' => 0100755, 'uid' => 0];
$executable = [$binary => true, $fallback => true];
$metadata = [
    '/' => $directory, '/usr' => $directory, '/usr/local' => $directory,
    '/usr/local/bin' => $directory, '/usr/bin' => $directory,
    $binary => $program, $fallback => $program,
];
$assert($lookup->invoke($discovery, [$binary, $fallback]) === $binary,
    'keep fixed search order when both candidates have trusted ownership and modes.');
foreach ([
    [$binary, false],
    [$binary, ['mode' => 0120777, 'uid' => 0]],
    [$binary, ['mode' => 0100775, 'uid' => 0]],
    [$binary, ['mode' => 0100757, 'uid' => 0]],
    [$binary, ['mode' => 0100755, 'uid' => 123]],
    ['/usr/local', ['mode' => 0120777, 'uid' => 0]],
    ['/usr/local/bin', ['mode' => 0040775, 'uid' => 0]],
    ['/usr/local/bin', ['mode' => 0040755, 'uid' => 123]],
] as [$component, $unsafe]) {
    $original = $metadata[$component];
    $metadata[$component] = $unsafe;
    $assert($lookup->invoke($discovery, [$binary]) === null
        && $lookup->invoke($discovery, [$binary, $fallback]) === $fallback,
        'skip missing, linked, untrusted or writable files and directories before the version probe.');
    $metadata[$component] = $original;
}
$executable[$binary] = false;
$assert($lookup->invoke($discovery, [$binary]) === null, 'a regular nonexecutable file cannot qualify.');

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
