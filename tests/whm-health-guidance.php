<?php
declare(strict_types=1);

require dirname(__DIR__) . '/src/Orm/Cpanel/HealthGuidance.php';

use Orm\Cpanel\HealthGuidance;

$checks = 0;
$assert = static function (bool $ok, string $message) use (&$checks): void {
    ++$checks;
    if (!$ok) {
        fwrite(STDERR, "FAIL: {$message}\n");
        exit(1);
    }
};
$now = 1_800_000_000;
$row = [
    'backend' => 'redis', 'state' => 'running',
    'usage' => [
        'state' => 'fresh', 'generation' => 'verified', 'sampled_at' => $now - 75,
        'memory_limit_bytes' => 16 * 1048576, 'memory_used_bytes' => 8 * 1048576,
        'client_limit' => 40, 'connected_clients' => 12,
    ],
];

$healthy = HealthGuidance::buildForFleetEntry($row, $now);
$assert($healthy['score']['value'] === 100 && $healthy['score']['label'] === 'Strong signals'
    && $healthy['score']['evaluated_checks'] === 3 && $healthy['score']['coverage_percent'] === 75,
    'reuse the cPanel thresholds while excluding the unavailable fleet hit-ratio check');
$assert($healthy['checks'] === ['service' => 'pass', 'memory' => 'pass',
    'clients' => 'pass', 'hit_ratio' => 'unknown'] && $healthy['sample_age_seconds'] === 75,
    'explain every counted and unknown check with exact sample age');
$withCounters = $row;
$withCounters['usage']['keyspace_hits'] = 40;
$withCounters['usage']['keyspace_misses'] = 60;
$scored = HealthGuidance::buildForFleetEntry($withCounters, $now);
$assert($scored['score']['value'] === 75 && $scored['score']['coverage_percent'] === 100
    && $scored['checks']['hit_ratio'] === 'fail', 'score verified cumulative hit counters');
$withCounters['usage']['keyspace_hits'] = 0;
$withCounters['usage']['keyspace_misses'] = 0;
$assert(HealthGuidance::buildForFleetEntry($withCounters, $now)['checks']['hit_ratio'] === 'unknown',
    'exclude reset counters from coverage');
$withCounters['usage']['generation'] = 'changed';
$assert(HealthGuidance::buildForFleetEntry($withCounters, $now)['score']['value'] === null,
    'withhold counters when generation changed');
$changedGeneration = $row;
$changedGeneration['usage']['generation'] = 'changed';
$changed = HealthGuidance::buildForFleetEntry($changedGeneration, $now);
$assert($changed['score']['value'] === null && $changed['checks']['service'] === 'pass'
    && $changed['checks']['memory'] === 'unknown' && $changed['sample_age_seconds'] === 75,
    'withhold the score when service or configuration changed after sampling');
$legacyGeneration = $row;
unset($legacyGeneration['usage']['generation']);
$assert(HealthGuidance::buildForFleetEntry($legacyGeneration, $now)['score']['value'] === null,
    'withhold the score for an older row without generation evidence');
$unverifiedGeneration = $row;
$unverifiedGeneration['usage']['generation'] = 'unknown';
$assert(HealthGuidance::buildForFleetEntry($unverifiedGeneration, $now)['score']['value'] === null,
    'withhold the score when systemd cannot verify the current generation');

$valkey = $row;
$valkey['backend'] = 'valkey';
$valkey['usage']['memory_used_bytes'] = (int) ceil(16 * 1048576 * 0.85);
$valkey['usage']['connected_clients'] = 34;
$pressed = HealthGuidance::buildForFleetEntry($valkey, $now);
$assert($pressed['score']['value'] === 33 && $pressed['score']['label'] === 'Needs attention'
    && $pressed['checks']['memory'] === 'fail' && $pressed['checks']['clients'] === 'fail',
    'apply the same 85% memory/client boundary to Valkey');
$assert(count($pressed['findings']) === 2
    && str_contains($pressed['findings'][0]['recommendation'], 'provider')
    && str_contains($pressed['findings'][1]['recommendation'], 'pooling'),
    'provide actionable, read-only recommendations for each exceeded threshold');

$stale = $row;
$stale['usage']['state'] = 'stale';
$stale['usage']['sampled_at'] = $now - 901;
$assert(HealthGuidance::buildForFleetEntry($stale, $now)['score']['value'] === null,
    'withhold the score for a stale snapshot');
$mislabeled = $stale;
$mislabeled['usage']['state'] = 'fresh';
$assert(HealthGuidance::buildForFleetEntry($mislabeled, $now)['score']['value'] === null,
    'recheck sample age even if a broker labels old evidence fresh');
$future = $row;
$future['usage']['sampled_at'] = $now + 1;
$assert(HealthGuidance::buildForFleetEntry($future, $now)['score']['value'] === null,
    'withhold the score for a future-dated sample');
$missing = $row;
unset($missing['usage']);
$assert(HealthGuidance::buildForFleetEntry($missing, $now)['score']['value'] === null,
    'withhold the score for older broker rows lacking the usage schema');
$stopped = $row;
$stopped['state'] = 'stopped';
$assert(HealthGuidance::buildForFleetEntry($stopped, $now)['score']['value'] === null,
    'withhold a numeric score for a non-running service even with a fresh sample');
$podman = $row;
$podman['backend'] = 'ea_podman';
$assert(HealthGuidance::buildForFleetEntry($podman, $now)['score']['value'] === null,
    'never treat an EA Podman row as an ORM-managed direct instance');
$unknown = $row;
$unknown['backend'] = 'unknown';
$assert(HealthGuidance::buildForFleetEntry($unknown, $now)['score']['value'] === null,
    'withhold the score when backend identity is unverified');

$boundary = $row;
$boundary['usage']['sampled_at'] = $now - 900;
$assert(HealthGuidance::buildForFleetEntry($boundary, $now)['score']['value'] === 100,
    'the injected WHM clock and scorer agree at the exact 15 minute boundary');
$boundary['usage']['state'] = 'stale';
$assert(HealthGuidance::buildForFleetEntry($boundary, $now)['score']['value'] === null,
    'an explicit stale flag wins within the allowed time window');

$cpanelStatus = ['success' => true, 'state' => 'running',
    'config' => ['memory_mib' => 16, 'maxclients' => 40]];
$resetCounters = HealthGuidance::build($cpanelStatus, [
    'success' => true, 'stale' => false, 'sampled_at' => $now, 'retained' => false, 'memory_used_bytes' => 8 * 1048576,
    'connected_clients' => 12, 'keyspace_hits' => 0, 'keyspace_misses' => 0,
], $now);
$assert($resetCounters['score']['value'] === $healthy['score']['value']
    && $resetCounters['checks']['hit_ratio'] === 'unknown',
    'a reset hit/miss counter stays unknown instead of becoming a pass');

$page = file_get_contents(dirname(__DIR__) . '/packaging/whm/cgi/addon_open_redis_manager.php');
$assert(is_string($page) && str_contains($page, 'HealthGuidance::buildForFleetEntry($entry)')
    && str_contains($page, 'Application connectivity: not checked.')
    && str_contains($page, 'EA Podman containers and application connectivity are not scored.'),
    'the WHM row renders the shared score with explicit backend and application scope');
$assert(is_string($page) && str_contains($page, "=== 'verified' ? 'recent verified sample (up to 15 min)' : 'stale or unverified'"),
    'the WHM row never labels an unverified generation as a recent verified sample');

$assert(is_string($page) && str_contains($page, 'Health recommendations')
    && str_contains($page, "foreach (\$healthGuidance['findings'] as \$finding)")
    && str_contains($page, "htmlspecialchars(\$finding['recommendation'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8')"),
    'render escaped recommendations alongside the evidence checks');

fwrite(STDOUT, "WHM health guidance checks passed: {$checks}\n");
