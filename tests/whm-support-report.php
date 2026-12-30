<?php
declare(strict_types=1);

require dirname(__DIR__) . '/src/Orm/Cpanel/BrokerClient.php';
require dirname(__DIR__) . '/src/Orm/Security/WhmSupportReport.php';

use Orm\Cpanel\BrokerClient;
use Orm\Security\WhmSupportReport;

$checks = 0;
$assert = static function (bool $condition, string $message) use (&$checks): void {
    ++$checks;
    if (!$condition) {
        throw new RuntimeException($message);
    }
};
$now = 1_798_000_000;
$fixture = [
    'action' => 'diagnostics.export', 'audit_logged' => true, 'backend' => 'redis',
    'configuration' => ['memory_mib' => 32, 'maxmemory_policy' => 'allkeys-lru', 'maxclients' => 100, 'timeout' => 0],
    'diagnostics' => [
        'backend' => 'redis', 'blocked_clients' => 0, 'commands_per_second' => 5,
        'connected_clients' => 3, 'database_keys' => 12, 'evicted_keys' => 0,
        'expired_keys' => 2, 'keyspace_hits' => 10, 'keyspace_misses' => 1,
        'maxclients' => 100, 'maxmemory_bytes' => 33_554_432,
        'memory_peak_bytes' => 2048, 'memory_used_bytes' => 1024,
        'server_version' => '7.2.1', 'uptime_seconds' => 3600,
    ],
    'diagnostics_captured_at' => $now, 'diagnostics_coverage' => 'fresh',
    'preset' => 'generic', 'state' => 'running', 'status_coverage' => 'verified',
    'success' => true, 'username' => 'ormfixture',
    'usage' => [
        'connected_clients' => 3, 'client_limit' => 100, 'generation' => 'verified',
        'memory_limit_bytes' => 33_554_432, 'memory_used_bytes' => 1024,
        'sampled_at' => $now - 30, 'state' => 'fresh',
    ],
    'version' => 1,
];
$encode = static fn (array $data): string => json_encode($data, JSON_THROW_ON_ERROR) . "\n";
$fixtureJson = file_get_contents(__DIR__ . '/fixtures/whm-support-export.json');
$assert(is_string($fixtureJson) && json_decode($fixtureJson, true, 6, JSON_THROW_ON_ERROR) == $fixture,
    'the PHP contract matches the broker-produced fixture');
$fixtureResponse = $encode(json_decode($fixtureJson, true, 6, JSON_THROW_ON_ERROR));
$clientFor = static fn (string $response): BrokerClient => new BrokerClient(
    static fn (string $request): string => $response
);
$requests = [];
$client = new BrokerClient(static function (string $request) use (&$requests, $fixtureResponse): string {
    $requests[] = $request;
    return $fixtureResponse;
});
$source = $client->requestFleetSupportExport('ormfixture');
$assert($source == $fixture, 'accept a strictly typed, account-bound broker response');
$assert($requests === ["{\"operation\":\"fleet.support_export\",\"username\":\"ormfixture\",\"version\":1}\n"],
    'send only the canonical account-selected read request');
$report = WhmSupportReport::build($source, $now);
$json = $report === null ? null : WhmSupportReport::toJson($report);
$assert(is_array($report) && is_string($json) && strlen($json) < 16_384, 'build a bounded JSON report');
$assert($report['partial'] === false && $report['diagnostics']['coverage'] === 'fresh'
    && $report['usage']['coverage'] === 'fresh', 'label complete coverage');
$assert(!str_contains($json, 'ormfixture') && !str_contains($json, 'username')
    && !str_contains($json, 'socket') && !str_contains($json, 'password'),
    'omit account identifiers, paths and credentials from downloadable content');
$assert($report['generated_at_utc'] === gmdate('Y-m-d\TH:i:s\Z', $now)
    && $report['usage']['sampled_at_utc'] === gmdate('Y-m-d\TH:i:s\Z', $now - 30),
    'use explicit UTC generation and source sample times');

foreach (['changed', 'unknown', 'legacy'] as $generation) {
    $previous = $fixture;
    if ($generation === 'legacy') {
        unset($previous['usage']['generation']);
    } else {
        $previous['usage']['generation'] = $generation;
    }
    $previousSource = $clientFor($encode($previous))->requestFleetSupportExport('ormfixture');
    $assert($previousSource !== null, "accept a valid $generation broker response");
    $partial = WhmSupportReport::build($previousSource, $now);
    $assert($partial !== null && $partial['partial'] === true && $partial['usage']['coverage'] === 'unknown'
        && $partial['usage']['sampled_at_utc'] === null && $partial['usage']['connected_clients'] === null
        && $partial['usage']['memory_used_bytes'] === null
        && $partial['usage']['client_limit'] === 100 && $partial['usage']['memory_limit_bytes'] === 33_554_432
        && $partial['diagnostics'] === $report['diagnostics'],
        "withhold $generation measurements while preserving manifest limits and live evidence");
    $previous['usage']['state'] = 'stale';
    $assert(WhmSupportReport::build($previous, $now)['usage'] === $partial['usage'],
        "suppress stale measurements with $generation generation too");
}
foreach ([null, 'invalid-token', ['verified']] as $invalidGeneration) {
    $untrusted = $fixture;
    $untrusted['usage']['generation'] = $invalidGeneration;
    $assert($clientFor($encode($untrusted))->requestFleetSupportExport('ormfixture') === null
        && WhmSupportReport::build($untrusted, $now) === null, 'reject malformed generation evidence');
}

$aged = $fixture;
$aged['usage']['sampled_at'] = $now - 901;
$aged['diagnostics_captured_at'] = $now - 61;
$agedReport = WhmSupportReport::build($aged, $now);
$assert($agedReport !== null && $agedReport['partial'] === true
    && $agedReport['usage']['coverage'] === 'stale'
    && $agedReport['diagnostics']['coverage'] === 'unavailable'
    && $agedReport['diagnostics']['values'] === null
    && $agedReport['diagnostics']['sampled_at_utc'] === null, 'downgrade expired samples at export time');
$boundary = $fixture;
$boundary['usage']['sampled_at'] = $now - 900;
$boundary['diagnostics_captured_at'] = $now - 60;
$assert(WhmSupportReport::build($boundary, $now)['partial'] === false, 'accept freshness boundary');
$future = $fixture;
$future['usage']['sampled_at'] = $now + 1;
$assert(WhmSupportReport::build($future, $now) === null, 'reject future usage sample');
$future = $fixture;
$future['diagnostics_captured_at'] = $now + 1;
$assert(WhmSupportReport::build($future, $now) === null, 'reject future live diagnostics');
$withCounters = $fixture;
$withCounters['usage']['keyspace_hits'] = 90;
$withCounters['usage']['keyspace_misses'] = 10;
$assert($clientFor($encode($withCounters))->requestFleetSupportExport('ormfixture') !== null,
    'accept paired bounded fleet counters');
unset($withCounters['usage']['keyspace_misses']);
$assert($clientFor($encode($withCounters))->requestFleetSupportExport('ormfixture') === null,
    'reject incomplete fleet counters');
$withCounters['usage']['keyspace_misses'] = -1;
$assert($clientFor($encode($withCounters))->requestFleetSupportExport('ormfixture') === null,
    'reject negative fleet counters');
$untrusted = $fixture;
$untrusted['username'] = 'another';
$assert($clientFor($encode($untrusted))->requestFleetSupportExport('ormfixture') === null,
    'reject a cross-account broker response');
$untrusted = $fixture;
$untrusted['password'] = 'sentinel-secret';
$assert($clientFor($encode($untrusted))->requestFleetSupportExport('ormfixture') === null,
    'reject an unexpected top-level secret field');
$untrusted = $fixture;
$untrusted['diagnostics']['socket'] = '/private/path';
$assert($clientFor($encode($untrusted))->requestFleetSupportExport('ormfixture') === null,
    'reject an unexpected diagnostics path field');
$untrusted = $fixture;
$untrusted['configuration']['requirepass'] = 'sentinel-secret';
$assert($clientFor($encode($untrusted))->requestFleetSupportExport('ormfixture') === null,
    'reject an unexpected configuration credential');
$untrusted = $fixture;
$untrusted['usage']['memory_used_bytes'] = -1;
$assert($clientFor($encode($untrusted))->requestFleetSupportExport('ormfixture') === null,
    'reject negative usage');
$assert($clientFor(str_repeat('x', 16_385))->requestFleetSupportExport('ormfixture') === null,
    'reject an oversized broker response');
$assert($client->requestFleetSupportExport('../root') === null, 'reject path-shaped account input');

$untrusted = $fixture;
$untrusted['configuration']['requirepass'] = 'sentinel-secret';
$untrusted['diagnostics']['client_address'] = 'private-address';
$untrusted['raw_error'] = 'private-error';
$rebuilt = WhmSupportReport::build($untrusted, $now);
$rebuiltJson = $rebuilt === null ? null : WhmSupportReport::toJson($rebuilt);
$assert(is_string($rebuiltJson) && !str_contains($rebuiltJson, 'sentinel-secret')
    && !str_contains($rebuiltJson, 'private-address') && !str_contains($rebuiltJson, 'private-error'),
    'the report builder copies only fixed fields even if called with an untrusted source');
$untrusted = $fixture;
$untrusted['audit_logged'] = false;
$assert(WhmSupportReport::build($untrusted, $now) === null,
    'do not release a report without a verified metadata-only audit');
$untrusted = $fixture;
unset($untrusted['usage']['sampled_at']);
$assert(WhmSupportReport::build($untrusted, $now) === null,
    'reject missing snapshot fields without inventing evidence');
$untrusted = $fixture;
$untrusted['diagnostics']['memory_peak_bytes'] = 1;
$assert(WhmSupportReport::build($untrusted, $now) === null,
    'reject internally inconsistent live metrics');

$stopped = $fixture;
$stopped['state'] = 'stopped';
$stopped['usage']['state'] = 'stale';
$stopped['diagnostics'] = null;
$stopped['diagnostics_captured_at'] = null;
$stopped['diagnostics_coverage'] = 'not_running';
$stoppedSource = $clientFor($encode($stopped))->requestFleetSupportExport('ormfixture');
$stoppedReport = WhmSupportReport::build($stoppedSource, $now);
$assert($stoppedReport !== null && $stoppedReport['partial'] === true
    && $stoppedReport['usage']['coverage'] === 'stale'
    && $stoppedReport['diagnostics']['values'] === null,
    'label a stopped service and stale sample as partial without a live probe');
$unknown = $stopped;
$unknown['state'] = 'unavailable';
$unknown['status_coverage'] = 'unavailable';
$unknown['configuration'] = null;
$unknown['preset'] = null;
$unknown['usage'] = [
    'connected_clients' => null, 'client_limit' => null,
    'memory_limit_bytes' => null, 'memory_used_bytes' => null,
    'sampled_at' => null, 'state' => 'unknown',
];
$unknown['diagnostics_coverage'] = 'unavailable';
$unknownSource = $clientFor($encode($unknown))->requestFleetSupportExport('ormfixture');
$unknownReport = WhmSupportReport::build($unknownSource, $now);
$assert($unknownReport !== null && $unknownReport['instance']['configuration'] === null
    && $unknownReport['usage']['coverage'] === 'unknown',
    'keep unverifiable status and optional metrics explicitly unknown');

$error = [
    'action' => 'diagnostics.export', 'audit_logged' => true, 'error' => 'rate_limited',
    'success' => false, 'username' => 'ormfixture', 'version' => 1,
];
$assert(($clientFor($encode($error))->requestFleetSupportExport('ormfixture')['error'] ?? null) === 'rate_limited',
    'return a fixed rate-limit error without report data');
$assert(WhmSupportReport::toJson(['large' => str_repeat('x', 16_385)]) === null,
    'cap the downloadable payload size');

echo "WHM support report checks passed ({$checks}).\n";
