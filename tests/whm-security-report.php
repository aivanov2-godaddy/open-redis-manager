<?php
declare(strict_types=1);

require dirname(__DIR__) . '/src/Orm/Security/WhmSecurityReport.php';
require dirname(__DIR__) . '/src/Orm/Security/WhmSecurityReportPolicyStore.php';

use Orm\Security\WhmSecurityReport;
use Orm\Security\WhmSecurityReportPolicyStore;

$checks = 0;
$assert = static function (bool $condition, string $message) use (&$checks): void {
    ++$checks;
    if (!$condition) {
        fwrite(STDERR, "FAIL: {$message}\n");
        exit(1);
    }
};
$now = 1794850000;
$fleet = [
    'success' => true,
    'partial' => false,
    'managed_count' => 5,
    'backend_counts' => ['redis' => 3, 'valkey' => 2],
    'metrics' => [
        'fresh_accounts' => 5,
        'high_memory_accounts' => 1,
        'high_client_accounts' => 2,
        'low_hit_ratio_accounts' => 1,
        'latest_sampled_at' => $now - 60,
        'oldest_sampled_at' => $now - 120,
        'rate_accounts' => 5,
        'rate_missing_accounts' => 0,
        'eviction_activity_accounts' => 2,
        'max_evictions_per_window' => 7,
        'max_operations_per_second' => 120,
        'rate_window_min_seconds' => 3600,
        'rate_window_max_seconds' => 7200,
        'rate_window_earliest_start_at' => $now - 7200,
        'rate_window_latest_end_at' => $now - 60,
        'auth_rate_accounts' => 5,
        'auth_rate_missing_accounts' => 0,
        'auth_failure_accounts' => 2,
        'max_auth_failures_per_window' => 4,
        'auth_rate_window_min_seconds' => 3600,
        'auth_rate_window_max_seconds' => 7200,
        'auth_rate_window_earliest_start_at' => $now - 7200,
        'auth_rate_window_latest_end_at' => $now - 60,
    ],
    'backend_metrics' => [
        'redis' => [
            'rate_accounts' => 3, 'rate_missing_accounts' => 0, 'eviction_activity_accounts' => 1,
            'max_evictions_per_window' => 7, 'max_operations_per_second' => 120,
            'rate_window_min_seconds' => 3600, 'rate_window_max_seconds' => 7200,
            'rate_window_earliest_start_at' => $now - 7200, 'rate_window_latest_end_at' => $now - 60,
            'auth_rate_accounts' => 3, 'auth_rate_missing_accounts' => 0, 'auth_failure_accounts' => 1,
            'max_auth_failures_per_window' => 4, 'auth_rate_window_min_seconds' => 3600,
            'auth_rate_window_max_seconds' => 7200, 'auth_rate_window_earliest_start_at' => $now - 7200,
            'auth_rate_window_latest_end_at' => $now - 60,
        ],
        'valkey' => [
            'rate_accounts' => 2, 'rate_missing_accounts' => 0, 'eviction_activity_accounts' => 1,
            'max_evictions_per_window' => 2, 'max_operations_per_second' => 60,
            'rate_window_min_seconds' => 3600, 'rate_window_max_seconds' => 7200,
            'rate_window_earliest_start_at' => $now - 7200, 'rate_window_latest_end_at' => $now - 60,
            'auth_rate_accounts' => 2, 'auth_rate_missing_accounts' => 0, 'auth_failure_accounts' => 1,
            'max_auth_failures_per_window' => 3, 'auth_rate_window_min_seconds' => 3600,
            'auth_rate_window_max_seconds' => 7200, 'auth_rate_window_earliest_start_at' => $now - 7200,
            'auth_rate_window_latest_end_at' => $now - 60,
        ],
    ],
];
foreach (['rate', 'auth_rate'] as $prefix) {
    $fleet['metrics'][$prefix . '_window_earliest_end_at'] = $fleet['metrics'][$prefix . '_window_latest_end_at'];
    foreach (['redis', 'valkey'] as $backend) {
        $fleet['backend_metrics'][$backend][$prefix . '_window_earliest_end_at'] =
            $fleet['backend_metrics'][$backend][$prefix . '_window_latest_end_at'];
    }
}
$fleet['podman_metrics'] = [
    'backend_counts' => ['redis' => 2, 'valkey' => 1],
    'discovered_count' => 3,
    'metrics' => [
        'connected_clients' => 6, 'evicted_keys' => 2, 'keyspace_hits' => 40,
        'keyspace_misses' => 10, 'memory_used_bytes' => 12288, 'total_commands_processed' => 300,
    ],
    'partial' => false,
    'reachable_count' => 3,
    'sampled_at' => $now - 60,
    'sampled_backend_counts' => ['redis' => 2, 'valkey' => 1],
    'sampled_count' => 3,
    'scan_complete' => true,
    'skipped_count' => 0,
    'success' => true,
    'unmeasured_count' => 0,
    'unverified_account_count' => 0,
    'version' => 1,
];
$audit = [
    'success' => true,
    'partial' => false,
    'sources' => [['status' => 'complete'], ['status' => 'complete']],
    'records' => [
        ['timestamp_utc' => gmdate('Y-m-d\TH:i:s\Z', $now - 300), 'action' => 'auth.rotate', 'result' => 'success', 'account' => 'testacct'],
        ['timestamp_utc' => gmdate('Y-m-d\TH:i:s\Z', $now - 240), 'action' => 'auth.enable', 'result' => 'success', 'account' => 'testacct'],
        ['timestamp_utc' => gmdate('Y-m-d\TH:i:s\Z', $now - 120), 'action' => 'auth.disable', 'result' => 'auth_disable_failed', 'account' => 'testacct'],
        ['timestamp_utc' => gmdate('Y-m-d\TH:i:s\Z', $now - 90000), 'action' => 'auth.rotate', 'result' => 'failed', 'account' => 'oldacct'],
        ['timestamp_utc' => gmdate('Y-m-d\TH:i:s\Z', $now - 60), 'action' => 'auth.rotate', 'result' => 'success', 'account' => 'unrelated', 'password' => 'report-secret-canary'],
    ],
];
$report = WhmSecurityReport::build($fleet, $audit, $now);
$byCategory = array_column($report['findings'], null, 'category');
$assert($report['mode'] === 'report-only' && !$report['partial'], 'produce a complete advisory-only report when inputs are complete');
$assert(($byCategory['podman_metrics_coverage']['severity'] ?? null) === 'info'
    && str_contains($byCategory['podman_metrics_coverage']['evidence'], '2 Redis, 1 Valkey')
    && str_contains($byCategory['podman_metrics_coverage']['evidence'], 'separate from ORM-managed accounts'),
    'report separate, anonymous Redis and Valkey Podman coverage');
$assert(($byCategory['podman_counter_rates_unknown']['severity'] ?? null) === 'unknown'
    && array_key_exists('count', $byCategory['podman_counter_rates_unknown'])
    && $byCategory['podman_counter_rates_unknown']['count'] === null
    && str_contains($byCategory['podman_counter_rates_unknown']['evidence'], 'cannot prove the same Redis/Valkey server processes')
    && str_contains($byCategory['podman_counter_rates_unknown']['evidence'], 'thresholds were not evaluated')
    && $byCategory['podman_counter_rates_unknown']['sampled_at_utc'] === gmdate('Y-m-d\\TH:i:s\\Z', $now - 60)
    && $byCategory['podman_counter_rates_unknown']['window_start_utc'] === null
    && $byCategory['podman_counter_rates_unknown']['window_end_utc'] === null
    && isset($report['unmeasured']['ea_podman_counter_rates']),
    'keep Podman rate and threshold evidence explicitly unknown when the aggregate snapshot has no process continuity');
$measuredPodmanFleet = $fleet;
$measuredPodmanFleet['podman_metrics']['version'] = 2;
$measuredPodmanFleet['podman_metrics']['counter_window'] = [
    'auth_available' => true,
    'max_auth_failures_delta' => 6,
    'max_evictions_delta' => 9,
    'max_operations_per_second' => 500,
    'process_count' => 3,
    'reason' => 'matched_process_set',
    'sampled_at' => $now - 60,
    'status' => 'measured',
    'window_seconds' => 3600,
    'window_start_at' => $now - 3660,
];
$podmanThresholdPolicy = WhmSecurityReportPolicyStore::defaults();
$podmanThresholdPolicy['thresholds'] = [
    'evictions_per_window' => 7,
    'operations_per_second' => 120,
    'auth_failures_per_window' => 4,
];
$measuredPodmanReport = WhmSecurityReport::build($measuredPodmanFleet, $audit, $now, $podmanThresholdPolicy);
$measuredPodmanFindings = array_column($measuredPodmanReport['findings'], null, 'category');
$assert(($measuredPodmanFindings['podman_eviction_rate']['severity'] ?? null) === 'warning'
    && ($measuredPodmanFindings['podman_operation_rate']['severity'] ?? null) === 'warning'
    && ($measuredPodmanFindings['podman_authentication_failures']['severity'] ?? null) === 'warning'
    && $measuredPodmanFindings['podman_eviction_rate']['count'] === 3
    && $measuredPodmanFindings['podman_operation_rate']['count'] === 3
    && !isset($measuredPodmanFindings['podman_counter_rates_unknown'])
    && $measuredPodmanFindings['podman_operation_rate']['window_start_utc'] === gmdate('Y-m-d\\TH:i:s\\Z', $now - 3660)
    && !str_contains(json_encode($measuredPodmanReport, JSON_THROW_ON_ERROR), 'counter-baseline')
    && !isset($measuredPodmanReport['unmeasured']['ea_podman_counter_rates']),
    'report continuity-verified Podman counter deltas against advisory thresholds without exposing baseline identifiers');
foreach (['too few' => 2, 'too many' => 4] as $case => $processCount) {
    $mismatchedProcessFleet = $measuredPodmanFleet;
    $mismatchedProcessFleet['podman_metrics']['counter_window']['process_count'] = $processCount;
    $mismatchedProcessReport = WhmSecurityReport::build($mismatchedProcessFleet, $audit, $now, $podmanThresholdPolicy);
    $mismatchedProcessFindings = array_column($mismatchedProcessReport['findings'], null, 'category');
    $assert($mismatchedProcessReport['partial']
        && ($mismatchedProcessFindings['podman_metrics_unknown']['severity'] ?? null) === 'unknown'
        && ($mismatchedProcessFindings['podman_counter_rates_unknown']['severity'] ?? null) === 'unknown'
        && !isset($mismatchedProcessFindings['podman_eviction_rate'])
        && !isset($mismatchedProcessFindings['podman_operation_rate'])
        && !isset($mismatchedProcessFindings['podman_authentication_failures']),
        'reject a measured Podman window claiming ' . $case . ' processes');
}
$overboundSampleFleet = $measuredPodmanFleet;
$overboundSampleFleet['podman_metrics']['backend_counts'] = ['redis' => 257, 'valkey' => 0];
$overboundSampleFleet['podman_metrics']['discovered_count'] = 257;
$overboundSampleFleet['podman_metrics']['reachable_count'] = 257;
$overboundSampleFleet['podman_metrics']['sampled_backend_counts'] = ['redis' => 257, 'valkey' => 0];
$overboundSampleFleet['podman_metrics']['sampled_count'] = 257;
$overboundSampleReport = WhmSecurityReport::build($overboundSampleFleet, $audit, $now, $podmanThresholdPolicy);
$overboundSampleFindings = array_column($overboundSampleReport['findings'], null, 'category');
$assert($overboundSampleReport['partial']
    && ($overboundSampleFindings['podman_metrics_unknown']['severity'] ?? null) === 'unknown'
    && ($overboundSampleFindings['podman_counter_rates_unknown']['severity'] ?? null) === 'unknown'
    && !isset($overboundSampleFindings['podman_metrics_coverage'])
    && !isset($overboundSampleFindings['podman_eviction_rate'])
    && !isset($overboundSampleFindings['podman_operation_rate']),
    'do not trust a Podman summary that claims more samples than one collector run can probe');
$maximumSampleFleet = $fleet;
$maximumSampleFleet['podman_metrics']['backend_counts'] = ['redis' => 256, 'valkey' => 0];
$maximumSampleFleet['podman_metrics']['discovered_count'] = 256;
$maximumSampleFleet['podman_metrics']['reachable_count'] = 256;
$maximumSampleFleet['podman_metrics']['sampled_backend_counts'] = ['redis' => 256, 'valkey' => 0];
$maximumSampleFleet['podman_metrics']['sampled_count'] = 256;
$maximumSampleReport = WhmSecurityReport::build($maximumSampleFleet, $audit, $now, $podmanThresholdPolicy);
$maximumSampleFindings = array_column($maximumSampleReport['findings'], null, 'category');
$assert(!$maximumSampleReport['partial']
    && ($maximumSampleFindings['podman_metrics_coverage']['severity'] ?? null) === 'info'
    && str_contains($maximumSampleFindings['podman_metrics_coverage']['evidence'], '256 were probed'),
    'accept a complete report at the collector maximum of 256 probes');
$maximumMeasuredFleet = $measuredPodmanFleet;
$maximumMeasuredFleet['podman_metrics']['backend_counts'] = ['redis' => 256, 'valkey' => 0];
$maximumMeasuredFleet['podman_metrics']['discovered_count'] = 256;
$maximumMeasuredFleet['podman_metrics']['reachable_count'] = 256;
$maximumMeasuredFleet['podman_metrics']['sampled_backend_counts'] = ['redis' => 256, 'valkey' => 0];
$maximumMeasuredFleet['podman_metrics']['sampled_count'] = 256;
$maximumMeasuredFleet['podman_metrics']['counter_window']['process_count'] = 256;
$maximumMeasuredReport = WhmSecurityReport::build($maximumMeasuredFleet, $audit, $now, $podmanThresholdPolicy);
$maximumMeasuredFindings = array_column($maximumMeasuredReport['findings'], null, 'category');
$assert(!$maximumMeasuredReport['partial']
    && ($maximumMeasuredFindings['podman_operation_rate']['count'] ?? null) === 256
    && !isset($maximumMeasuredFindings['podman_counter_rates_unknown']),
    'accept a measured Podman window matching the 256-process probe limit');
$overboundUnverifiedFleet = $measuredPodmanFleet;
$overboundUnverifiedFleet['podman_metrics']['partial'] = true;
$overboundUnverifiedFleet['podman_metrics']['scan_complete'] = false;
$overboundUnverifiedFleet['podman_metrics']['unverified_account_count'] = 10_001;
$overboundUnverifiedFleet['podman_metrics']['counter_window'] = [
    'auth_available' => false,
    'max_auth_failures_delta' => 0,
    'max_evictions_delta' => 0,
    'max_operations_per_second' => 0,
    'process_count' => 0,
    'reason' => 'incomplete_scan',
    'sampled_at' => $now - 60,
    'status' => 'unknown',
    'window_seconds' => 0,
    'window_start_at' => 0,
];
$overboundUnverifiedReport = WhmSecurityReport::build($overboundUnverifiedFleet, $audit, $now, $podmanThresholdPolicy);
$overboundUnverifiedFindings = array_column($overboundUnverifiedReport['findings'], null, 'category');
$assert($overboundUnverifiedReport['partial']
    && ($overboundUnverifiedFindings['podman_metrics_unknown']['severity'] ?? null) === 'unknown'
    && !isset($overboundUnverifiedFindings['podman_metrics_coverage']),
    'do not accept an unverified-account count beyond the sampler account-enumeration bound');
$maximumUnverifiedFleet = $fleet;
$maximumUnverifiedFleet['podman_metrics']['partial'] = true;
$maximumUnverifiedFleet['podman_metrics']['scan_complete'] = false;
$maximumUnverifiedFleet['podman_metrics']['unverified_account_count'] = 10_000;
$maximumUnverifiedReport = WhmSecurityReport::build($maximumUnverifiedFleet, $audit, $now, $podmanThresholdPolicy);
$maximumUnverifiedFindings = array_column($maximumUnverifiedReport['findings'], null, 'category');
$assert($maximumUnverifiedReport['partial']
    && ($maximumUnverifiedFindings['podman_metrics_coverage']['severity'] ?? null) === 'unknown'
    && str_contains($maximumUnverifiedFindings['podman_metrics_coverage']['evidence'], '10000 accounts could not be verified'),
    'accept the sampler account-enumeration maximum as partial coverage');
$partialMeasuredPodmanFleet = $measuredPodmanFleet;
$partialMeasuredPodmanFleet['podman_metrics']['backend_counts'] = ['redis' => 3, 'valkey' => 1];
$partialMeasuredPodmanFleet['podman_metrics']['discovered_count'] = 4;
$partialMeasuredPodmanFleet['podman_metrics']['partial'] = true;
$partialMeasuredPodmanFleet['podman_metrics']['scan_complete'] = false;
$partialMeasuredPodmanFleet['podman_metrics']['skipped_count'] = 1;
$partialMeasuredPodmanFleet['podman_metrics']['unverified_account_count'] = 1;
$partialMeasuredPodmanReport = WhmSecurityReport::build(
    $partialMeasuredPodmanFleet,
    $audit,
    $now,
    $podmanThresholdPolicy
);
$partialMeasuredPodmanFindings = array_column($partialMeasuredPodmanReport['findings'], null, 'category');
$assert($partialMeasuredPodmanReport['partial']
    && ($partialMeasuredPodmanFindings['podman_metrics_unknown']['severity'] ?? null) === 'unknown'
    && ($partialMeasuredPodmanFindings['podman_counter_rates_unknown']['severity'] ?? null) === 'unknown'
    && !isset($partialMeasuredPodmanFindings['podman_eviction_rate'])
    && !isset($partialMeasuredPodmanFindings['podman_operation_rate'])
    && !isset($partialMeasuredPodmanFindings['podman_authentication_failures'])
    && isset($partialMeasuredPodmanReport['unmeasured']['ea_podman_counter_rates']),
    'do not evaluate a measured Podman counter window when its snapshot reports incomplete fleet coverage');
$emptyPartialMeasuredFleet = $measuredPodmanFleet;
$emptyPartialMeasuredFleet['podman_metrics']['partial'] = true;
$emptyPartialMeasuredFleet['podman_metrics']['scan_complete'] = false;
$emptyPartialMeasuredReport = WhmSecurityReport::build(
    $emptyPartialMeasuredFleet,
    $audit,
    $now,
    $podmanThresholdPolicy
);
$emptyPartialMeasuredFindings = array_column($emptyPartialMeasuredReport['findings'], null, 'category');
$assert($emptyPartialMeasuredReport['partial']
    && ($emptyPartialMeasuredFindings['podman_metrics_unknown']['severity'] ?? null) === 'unknown'
    && ($emptyPartialMeasuredFindings['podman_counter_rates_unknown']['severity'] ?? null) === 'unknown'
    && !isset($emptyPartialMeasuredFindings['podman_eviction_rate'])
    && !isset($emptyPartialMeasuredFindings['podman_operation_rate']),
    'do not trust a measured counter window when an incomplete scan returns no skipped or unmeasured counts');
$mismarkedPartialPodmanFleet = $fleet;
$mismarkedPartialPodmanFleet['podman_metrics']['partial'] = false;
$mismarkedPartialPodmanFleet['podman_metrics']['scan_complete'] = false;
$mismarkedPartialPodmanReport = WhmSecurityReport::build($mismarkedPartialPodmanFleet, $audit, $now);
$mismarkedPartialPodmanFindings = array_column($mismarkedPartialPodmanReport['findings'], null, 'category');
$assert($mismarkedPartialPodmanReport['partial']
    && ($mismarkedPartialPodmanFindings['podman_metrics_unknown']['severity'] ?? null) === 'unknown'
    && !isset($mismarkedPartialPodmanFindings['podman_metrics_coverage']),
    'reject Podman snapshots whose partial flag contradicts scan completeness');
$assert(($byCategory['memory_pressure']['count'] ?? null) === 1
    && ($byCategory['client_pressure']['count'] ?? null) === 2
    && ($byCategory['low_hit_ratio']['count'] ?? null) === 1
    && $byCategory['memory_pressure']['window_start_utc'] === gmdate('Y-m-d\TH:i:s\Z', $now - 120)
    && $byCategory['memory_pressure']['sampled_at_utc'] === gmdate('Y-m-d\TH:i:s\Z', $now - 60)
    && $byCategory['memory_pressure']['window_end_utc'] === gmdate('Y-m-d\TH:i:s\Z', $now - 60),
    'report the oldest and newest sample bounds and latest sample time for mixed-age fleet metrics');
foreach (['client_pressure', 'low_hit_ratio'] as $metricCategory) {
    $assert($byCategory[$metricCategory]['window_start_utc'] === gmdate('Y-m-d\TH:i:s\Z', $now - 120)
        && $byCategory[$metricCategory]['window_end_utc'] === gmdate('Y-m-d\TH:i:s\Z', $now - 60)
        && $byCategory[$metricCategory]['sampled_at_utc'] === gmdate('Y-m-d\TH:i:s\Z', $now - 60),
        'preserve mixed-age sample bounds for ' . $metricCategory);
}
$assert(($byCategory['eviction_rate']['count'] ?? null) === 2
    && str_contains($byCategory['eviction_rate']['evidence'], '3600–7200 seconds')
    && str_contains($byCategory['eviction_rate']['evidence'], gmdate('Y-m-d\TH:i:s\Z', $now - 7200))
    && $byCategory['eviction_rate']['window_start_utc'] === gmdate('Y-m-d\TH:i:s\Z', $now - 7200)
    && $byCategory['eviction_rate']['window_end_utc'] === gmdate('Y-m-d\TH:i:s\Z', $now - 60)
    && ($byCategory['operation_rate']['count'] ?? null) === 5
    && str_contains($byCategory['operation_rate']['evidence'], '120 operations per second')
    && str_contains($byCategory['operation_rate']['evidence'], 'not an abuse verdict'),
    'report measured counter rates with their actual window bounds and neutral interpretation');
$assert(($byCategory['client_authentication_failures']['count'] ?? null) === 2
    && str_contains($byCategory['client_authentication_failures']['evidence'], 'largest per-account counter delta was 4')
    && str_contains($byCategory['client_authentication_failures']['evidence'], 'do not identify clients')
    && str_contains($byCategory['client_authentication_failures']['evidence'], '3600–7200 seconds')
    && str_contains($byCategory['client_authentication_failures']['recommendation'], 'no authentication-failure threshold'),
    'report anonymous supported authentication-failure counter evidence without identifying clients or alleging attacks');
$assert(($byCategory['redis_operation_rate']['count'] ?? null) === 3
    && ($byCategory['valkey_operation_rate']['count'] ?? null) === 2
    && str_contains($byCategory['redis_operation_rate']['evidence'], 'maximum observed Redis average was 120')
    && str_contains($byCategory['valkey_operation_rate']['evidence'], 'maximum observed Valkey average was 60')
    && ($byCategory['managed_backend_coverage']['severity'] ?? null) === 'info'
    && str_contains($byCategory['managed_backend_coverage']['evidence'], '3 Redis and 2 Valkey')
    && !str_contains(json_encode([$byCategory['redis_operation_rate'], $byCategory['valkey_operation_rate']], JSON_THROW_ON_ERROR), 'testacct'),
    'report validated Redis and Valkey counter aggregates separately without account identifiers');
$assert(($byCategory['auth_management_events']['count'] ?? null) === 4
    && str_contains($byCategory['auth_management_events']['evidence'], '1 unsuccessful')
    && str_contains($byCategory['auth_management_events']['evidence'], 'not Redis client login attempts'),
    'count only normalized AUTH management events in the bounded 24-hour window');
$assert($byCategory['auth_management_events']['window_start_utc'] === gmdate('Y-m-d\TH:i:s\Z', $now - 86400)
    && $byCategory['auth_management_events']['window_end_utc'] === gmdate('Y-m-d\TH:i:s\Z', $now)
    && str_contains($byCategory['auth_management_events']['evidence'], gmdate('Y-m-d\TH:i:s\Z', $now - 86400)),
    'attach exact UTC bounds for the AUTH management event review window');
$encoded = json_encode($report, JSON_THROW_ON_ERROR);
$assert(!str_contains($encoded, 'testacct') && !str_contains($encoded, 'report-secret-canary'),
    'omit account names and secret-like input from the report');
$legacyBackendFleet = $fleet;
unset($legacyBackendFleet['backend_metrics'], $legacyBackendFleet['backend_counts']);
$legacyBackendReport = WhmSecurityReport::build($legacyBackendFleet, $audit, $now);
$legacyBackendFindings = array_column($legacyBackendReport['findings'], null, 'category');
$assert($legacyBackendReport['partial']
    && ($legacyBackendFindings['managed_backend_attribution_unknown']['severity'] ?? null) === 'unknown'
    && ($legacyBackendFindings['operation_rate']['count'] ?? null) === 5,
    'preserve fleet-wide findings while older broker schemas leave backend attribution explicitly unknown');
$invalidBackendFleet = $fleet;
$invalidBackendFleet['backend_metrics']['valkey']['rate_accounts'] = 3;
$invalidBackendReport = WhmSecurityReport::build($invalidBackendFleet, $audit, $now);
$invalidBackendFindings = array_column($invalidBackendReport['findings'], null, 'category');
$assert($invalidBackendReport['partial']
    && ($invalidBackendFindings['managed_backend_attribution_unknown']['severity'] ?? null) === 'unknown'
    && !isset($invalidBackendFindings['valkey_operation_rate']),
    'fail closed on backend counter coverage that does not reconcile with the verified backend count');
$incompleteBackendFleet = $fleet;
$incompleteBackendFleet['partial'] = true;
$incompleteBackendFleet['metrics']['rate_accounts'] = 4;
$incompleteBackendFleet['metrics']['rate_missing_accounts'] = 1;
$incompleteBackendFleet['backend_metrics']['redis']['rate_accounts'] = 2;
$incompleteBackendFleet['backend_metrics']['redis']['rate_missing_accounts'] = 1;
$incompleteThresholdPolicy = WhmSecurityReportPolicyStore::defaults();
$incompleteThresholdPolicy['thresholds'] = [
    'evictions_per_window' => 1, 'operations_per_second' => 1, 'auth_failures_per_window' => 1,
];
$incompleteBackendReport = WhmSecurityReport::build($incompleteBackendFleet, $audit, $now, $incompleteThresholdPolicy);
$incompleteBackendFindings = array_column($incompleteBackendReport['findings'], null, 'category');
$assert($incompleteBackendReport['partial']
    && ($incompleteBackendFindings['redis_operation_rate']['severity'] ?? null) === 'unknown'
    && array_key_exists('redis_operation_rate', $incompleteBackendFindings)
    && $incompleteBackendFindings['redis_operation_rate']['count'] === null
    && str_contains($incompleteBackendFindings['redis_operation_rate']['evidence'] ?? '', 'threshold was not evaluated'),
    'keep backend-specific thresholds unknown when any account in that backend lacks a bounded sample');
$assert(isset($report['unmeasured']['credential_strength'])
    && !isset($report['unmeasured']['client_authentication_failures'])
    && !isset($report['unmeasured']['eviction_rate']) && !isset($report['unmeasured']['operation_rate']),
    'explicitly disclose signal categories that are not measured');

$thresholdPolicy = WhmSecurityReportPolicyStore::defaults();
$thresholdPolicy['thresholds'] = [
    'evictions_per_window' => 7,
    'operations_per_second' => 120,
    'auth_failures_per_window' => 4,
];
$thresholdReport = WhmSecurityReport::build($fleet, $audit, $now, $thresholdPolicy);
$thresholdFindings = array_column($thresholdReport['findings'], null, 'category');
$assert($thresholdReport['mode'] === 'report-only'
    && $thresholdFindings['eviction_rate']['severity'] === 'warning'
    && str_contains($thresholdFindings['eviction_rate']['evidence'], 'Report-only threshold: 7')
    && $thresholdFindings['operation_rate']['severity'] === 'warning'
    && str_contains($thresholdFindings['operation_rate']['evidence'], 'Report-only threshold: 120')
    && $thresholdFindings['client_authentication_failures']['severity'] === 'warning'
    && $thresholdFindings['redis_eviction_rate']['severity'] === 'warning'
    && $thresholdFindings['redis_operation_rate']['severity'] === 'warning'
    && $thresholdFindings['valkey_operation_rate']['severity'] === 'info'
    && $thresholdFindings['podman_counter_rates_unknown']['severity'] === 'unknown'
    && !str_contains($thresholdFindings['podman_counter_rates_unknown']['evidence'], 'Report-only threshold:')
    && str_contains($thresholdFindings['client_authentication_failures']['evidence'], 'Report-only threshold: 4')
    && str_contains($thresholdFindings['client_authentication_failures']['recommendation'], 'does not identify a client'),
    'raise advisory severity at configured aggregate thresholds without taking enforcement action');

$belowThresholdPolicy = WhmSecurityReportPolicyStore::defaults();
$belowThresholdPolicy['thresholds'] = [
    'evictions_per_window' => 8,
    'operations_per_second' => 121,
    'auth_failures_per_window' => 5,
];
$belowThreshold = WhmSecurityReport::build($fleet, $audit, $now, $belowThresholdPolicy);
$belowThresholdFindings = array_column($belowThreshold['findings'], null, 'category');
$assert($belowThresholdFindings['eviction_rate']['severity'] === 'info'
    && $belowThresholdFindings['operation_rate']['severity'] === 'info'
    && $belowThresholdFindings['client_authentication_failures']['severity'] === 'info',
    'leave counter evidence informational below the configured inclusive threshold');

$disabledReport = WhmSecurityReport::build($fleet, $audit, $now, WhmSecurityReportPolicyStore::defaults());
$disabledFindings = array_column($disabledReport['findings'], null, 'category');
$assert($disabledFindings['eviction_rate']['severity'] === 'info'
    && $disabledFindings['operation_rate']['severity'] === 'info'
    && $disabledFindings['client_authentication_failures']['severity'] === 'info',
    'keep optional abuse thresholds disabled by default');

$invalidPolicyReport = WhmSecurityReport::build($fleet, $audit, $now, ['version' => 1, 'mode' => 'enforce']);
$invalidPolicyFindings = array_column($invalidPolicyReport['findings'], null, 'category');
$assert($invalidPolicyReport['partial'] && $invalidPolicyFindings['report_policy_unavailable']['count'] === null
    && $invalidPolicyFindings['operation_rate']['severity'] === 'info',
    'mark malformed report policy unknown and do not apply any threshold from it');

$unavailablePolicyReport = WhmSecurityReport::build($fleet, $audit, $now, null, false);
$unavailablePolicyFindings = array_column($unavailablePolicyReport['findings'], null, 'category');
$assert($unavailablePolicyReport['partial']
    && $unavailablePolicyFindings['report_policy_unavailable']['count'] === null,
    'mark unreadable root policy as partial instead of implying configured thresholds were checked');

$legacyFleet = $fleet;
foreach (['rate_accounts', 'rate_missing_accounts', 'eviction_activity_accounts', 'max_evictions_per_window',
    'max_operations_per_second', 'rate_window_min_seconds', 'rate_window_max_seconds',
    'rate_window_earliest_start_at', 'rate_window_latest_end_at'] as $field) {
    unset($legacyFleet['metrics'][$field]);
}
$legacyReport = WhmSecurityReport::build($legacyFleet, $audit, $now);
$legacyCategories = array_column($legacyReport['findings'], null, 'category');
$assert($legacyReport['partial'] && $legacyCategories['eviction_rate']['count'] === null
    && $legacyCategories['operation_rate']['count'] === null
    && $legacyCategories['client_authentication_failures']['count'] === null,
    'keep older brokers readable and show new counter signals as unknown until the extended schema is available');
$staleFleet = $fleet;
$staleFleet['metrics']['fresh_accounts'] = 0;
$staleFleet['metrics']['latest_sampled_at'] = 0;
$staleFleet['metrics']['oldest_sampled_at'] = 0;
$staleFleet['metrics']['high_memory_accounts'] = 0;
$staleFleet['metrics']['high_client_accounts'] = 0;
$staleFleet['metrics']['low_hit_ratio_accounts'] = 0;
$staleReport = WhmSecurityReport::build($staleFleet, $audit, $now);
$staleCategories = array_column($staleReport['findings'], null, 'category');
$assert($staleReport['partial'] && $staleCategories['metrics_unavailable']['count'] === null
    && $staleCategories['operation_rate']['count'] === 5
    && $staleCategories['client_authentication_failures']['count'] === 2,
    'preserve valid historical counter-rate and auth evidence when the separate fresh metrics source is unavailable');

foreach ([
    ['fresh_accounts', 6], ['high_memory_accounts', 6], ['high_client_accounts', 6],
    ['low_hit_ratio_accounts', 6], ['latest_sampled_at', $now + 1],
    ['latest_sampled_at', $now - 901],
] as [$field, $value]) {
    $invalidFleet = $fleet;
    $invalidFleet['metrics'][$field] = $value;
    $invalidReport = WhmSecurityReport::build($invalidFleet, $audit, $now);
    $invalidCategories = array_column($invalidReport['findings'], null, 'category');
    $assert($invalidReport['partial'] && ($invalidCategories['metrics_unavailable']['severity'] ?? null) === 'unknown'
        && !isset($invalidCategories['memory_pressure']) && !isset($invalidCategories['client_pressure'])
        && !isset($invalidCategories['low_hit_ratio']),
        'reject inconsistent or out-of-window fleet metrics: ' . $field);
}
$partialMetricsFleet = $fleet;
$partialMetricsFleet['metrics']['fresh_accounts'] = 4;
$partialMetricsReport = WhmSecurityReport::build($partialMetricsFleet, $audit, $now);
$assert($partialMetricsReport['partial'],
    'mark missing fresh fleet metrics partial even when the source incorrectly claims complete coverage');
$emptyMetricsFleet = $fleet;
$emptyMetricsFleet['managed_count'] = 0;
foreach (['fresh_accounts', 'high_memory_accounts', 'high_client_accounts', 'low_hit_ratio_accounts',
    'latest_sampled_at', 'oldest_sampled_at'] as $field) {
    $emptyMetricsFleet['metrics'][$field] = 0;
}
$emptyMetricsReport = WhmSecurityReport::build($emptyMetricsFleet, $audit, $now);
$emptyMetricsCategories = array_column($emptyMetricsReport['findings'], null, 'category');
$assert(!isset($emptyMetricsCategories['metrics_unavailable']),
    'accept a verified empty managed fleet with no fabricated sample timestamp');
$emptyMetricsFleet['metrics']['latest_sampled_at'] = $now;
$inconsistentEmptyReport = WhmSecurityReport::build($emptyMetricsFleet, $audit, $now);
$inconsistentEmptyCategories = array_column($inconsistentEmptyReport['findings'], null, 'category');
$assert(isset($inconsistentEmptyCategories['metrics_unavailable']),
    'reject a sample timestamp when the managed fleet contains no samples');

$oldestExpiredFleet = $fleet;
$oldestExpiredFleet['metrics']['oldest_sampled_at'] = $now - 901;
$expiredReport = WhmSecurityReport::build($oldestExpiredFleet, $audit, $now);
$expiredCategories = array_column($expiredReport['findings'], null, 'category');
$assert($expiredReport['partial'] && isset($expiredCategories['metrics_unavailable'])
    && !isset($expiredCategories['memory_pressure']),
    'do not let a newer sample conceal another sample older than the evidence window');
$missingOldestFleet = $fleet;
unset($missingOldestFleet['metrics']['oldest_sampled_at']);
$missingOldestReport = WhmSecurityReport::build($missingOldestFleet, $audit, $now);
$missingOldestCategories = array_column($missingOldestReport['findings'], null, 'category');
$assert($missingOldestReport['partial'] && isset($missingOldestCategories['metrics_unavailable']),
    'treat a legacy broker without oldest-sample evidence as unknown');

foreach (['rate', 'auth_rate'] as $prefix) {
    $expiredRateFleet = $fleet;
    $field = $prefix . '_window_earliest_end_at';
    $expiredRateFleet['metrics'][$field] = $now - 26 * 60 * 60 - 1;
    $expiredRateFleet['backend_metrics']['redis'][$field] = $expiredRateFleet['metrics'][$field];
    $start = $prefix . '_window_earliest_start_at';
    $expiredRateFleet['metrics'][$start] = $expiredRateFleet['metrics'][$field] - 60;
    $expiredRateFleet['backend_metrics']['redis'][$start] = $expiredRateFleet['metrics'][$start];
    $expiredRateReport = WhmSecurityReport::build($expiredRateFleet, $audit, $now);
    $expiredRateCategories = array_column($expiredRateReport['findings'], null, 'category');
    $assert($expiredRateReport['partial'] && isset($expiredRateCategories['managed_backend_attribution_unknown']),
        'an expired oldest rate endpoint cannot be concealed by a newer sample');
    $boundaryFleet = $fleet;
    $boundaryFleet['metrics'][$field] = $now - 26 * 60 * 60;
    $boundaryFleet['backend_metrics']['redis'][$field] = $boundaryFleet['metrics'][$field];
    $boundaryFleet['metrics'][$start] = $boundaryFleet['metrics'][$field] - 60;
    $boundaryFleet['backend_metrics']['redis'][$start] = $boundaryFleet['metrics'][$start];
    $boundaryReport = WhmSecurityReport::build($boundaryFleet, $audit, $now);
    $assert(!$boundaryReport['partial'], 'the exact rate freshness cutoff remains valid');
    $backendExpiredFleet = $fleet;
    $backendExpiredFleet['backend_metrics']['redis'][$field] = $now - 26 * 60 * 60 - 1;
    $backendExpiredFleet['backend_metrics']['redis'][$start] = $now - 26 * 60 * 60 - 61;
    $backendExpiredReport = WhmSecurityReport::build($backendExpiredFleet, $audit, $now);
    $backendExpiredCategories = array_column($backendExpiredReport['findings'], null, 'category');
    $assert(isset($backendExpiredCategories['managed_backend_attribution_unknown']),
        'an expired endpoint in a backend bucket is unknown even with a newer fleet endpoint');
}
$legacyRateFleet = $fleet;
unset($legacyRateFleet['metrics']['rate_window_earliest_end_at'], $legacyRateFleet['metrics']['auth_rate_window_earliest_end_at']);
foreach (['redis', 'valkey'] as $backend) {
    unset($legacyRateFleet['backend_metrics'][$backend]['rate_window_earliest_end_at'],
        $legacyRateFleet['backend_metrics'][$backend]['auth_rate_window_earliest_end_at']);
}
$legacyRateReport = WhmSecurityReport::build($legacyRateFleet, $audit, $now);
$legacyRateCategories = array_column($legacyRateReport['findings'], null, 'category');
$assert(($legacyRateCategories['eviction_rate']['severity'] ?? null) === 'unknown'
    && isset($legacyRateCategories['memory_pressure']) && !isset($legacyRateCategories['metrics_unavailable']),
    'missing oldest rate evidence leaves counter rates unknown without invalidating fresh gauge findings');

$unsupportedAuthFleet = $fleet;
$unsupportedAuthFleet['metrics']['auth_rate_accounts'] = 0;
$unsupportedAuthFleet['metrics']['auth_rate_missing_accounts'] = 5;
foreach (['auth_failure_accounts', 'max_auth_failures_per_window', 'auth_rate_window_min_seconds',
    'auth_rate_window_max_seconds', 'auth_rate_window_earliest_start_at', 'auth_rate_window_latest_end_at'] as $field) {
    $unsupportedAuthFleet['metrics'][$field] = 0;
}
$unsupportedAuthFleet['partial'] = true;
$unsupportedAuthReport = WhmSecurityReport::build($unsupportedAuthFleet, $audit, $now);
$unsupportedAuthCategories = array_column($unsupportedAuthReport['findings'], null, 'category');
$assert($unsupportedAuthReport['partial'] && $unsupportedAuthCategories['client_authentication_failures']['count'] === null
    && str_contains($unsupportedAuthCategories['client_authentication_failures']['evidence'], 'unavailable'),
    'show missing or version-unsupported authentication counters as unknown instead of zero');

$partialAudit = $audit;
$partialAudit['partial'] = true;
$partial = WhmSecurityReport::build($fleet, $partialAudit, $now);
$partialCategories = array_column($partial['findings'], null, 'category');
$assert($partial['partial'] && array_key_exists('auth_audit_unavailable', $partialCategories)
    && $partialCategories['auth_audit_unavailable']['count'] === null
    && $partialCategories['auth_audit_unavailable']['window_start_utc'] === gmdate('Y-m-d\TH:i:s\Z', $now - 86400),
    'show unknown authentication event coverage and its bounded review window when the audit source is partial');
$unavailable = WhmSecurityReport::build(null, null, $now);
$unavailableCategories = array_column($unavailable['findings'], null, 'category');
$assert($unavailable['partial'] && array_key_exists('metrics_unavailable', $unavailableCategories)
    && $unavailableCategories['metrics_unavailable']['count'] === null
    && array_key_exists('auth_audit_unavailable', $unavailableCategories)
    && $unavailableCategories['auth_audit_unavailable']['count'] === null,
    'represent unavailable inputs as unknown findings');
$missingPodmanFleet = $fleet;
$missingPodmanFleet['podman_metrics'] = null;
$missingPodman = WhmSecurityReport::build($missingPodmanFleet, $audit, $now);
$missingPodmanCategories = array_column($missingPodman['findings'], null, 'category');
$assert($missingPodman['partial'] && ($missingPodmanCategories['podman_metrics_unknown']['severity'] ?? null) === 'unknown'
    && ($missingPodmanCategories['podman_counter_rates_unknown']['severity'] ?? null) === 'unknown'
    && $missingPodmanCategories['podman_counter_rates_unknown']['sampled_at_utc'] === null
    && $missingPodmanCategories['podman_counter_rates_unknown']['window_start_utc'] === null
    && isset($missingPodman['unmeasured']['ea_podman_metrics'])
    && isset($missingPodman['unmeasured']['ea_podman_counter_rates']),
    'keep missing Podman snapshots and unavailable counter windows explicitly unknown and mark the report partial');

if (function_exists('posix_geteuid')) {
    $directory = sys_get_temp_dir() . '/orm-security-report-' . bin2hex(random_bytes(5));
    if (!mkdir($directory, 0700)) {
        fwrite(STDERR, "Unable to create the rate-limit test directory.\n");
        exit(1);
    }
    $ratePath = $directory . '/report-rate';
    $maintenanceLockPath = $directory . '/maintenance.lock';
    $assert(touch($maintenanceLockPath) && chmod($maintenanceLockPath, 0600),
        'prepare the persistent private maintenance-admission lock');
    $requestAdmission = WhmSecurityReport::acquireMaintenanceAdmission($directory);
    $requestAdmissionAcquired = is_resource($requestAdmission);
    if (function_exists('posix_mkfifo')) {
        $savedMaintenanceLockPath = $directory . '/maintenance.lock.saved';
        $assert(rename($maintenanceLockPath, $savedMaintenanceLockPath), 'isolate the regular maintenance lock fixture');
        $assert(posix_mkfifo($maintenanceLockPath, 0600), 'create a FIFO maintenance-lock fixture');
        $fifoAdmission = WhmSecurityReport::acquireMaintenanceAdmission($directory);
        $assert(!is_resource($fifoAdmission), 'reject a FIFO maintenance lock before a blocking open');
        $assert(unlink($maintenanceLockPath) && rename($savedMaintenanceLockPath, $maintenanceLockPath),
            'restore the regular maintenance lock fixture after the FIFO check');
    }
    $maintenanceHandle = fopen($maintenanceLockPath, 'r');
    $writerEnteredDuringRequest = is_resource($maintenanceHandle)
        && flock($maintenanceHandle, LOCK_EX | LOCK_NB);
    if ($writerEnteredDuringRequest) {
        flock($maintenanceHandle, LOCK_UN);
    }
    WhmSecurityReport::releaseMaintenanceAdmission($requestAdmission);
    $writerEnteredAfterRequest = is_resource($maintenanceHandle)
        && flock($maintenanceHandle, LOCK_EX | LOCK_NB);
    if ($writerEnteredAfterRequest) {
        flock($maintenanceHandle, LOCK_UN);
    }
    if (is_resource($maintenanceHandle)) {
        fclose($maintenanceHandle);
    }
    $assert($requestAdmissionAcquired && !$writerEnteredDuringRequest && $writerEnteredAfterRequest,
        'hold the shared admission lock for a complete WHM request and release it at request shutdown');

    $reportSource = dirname(__DIR__) . '/src/Orm/Security/WhmSecurityReport.php';
    $shutdownCode = 'require ' . var_export($reportSource, true) . ';'
        . 'if (!\\Orm\\Security\\WhmSecurityReport::registerMaintenanceAdmissionShutdown('
        . var_export($directory, true) . ')) { exit(2); } echo "shutdown-lock-held\\n";';
    $shutdownProcess = proc_open([PHP_BINARY, '-r', $shutdownCode], [
        0 => ['pipe', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w'],
    ], $shutdownPipes);
    $shutdownOutput = '';
    $shutdownExit = 127;
    if (is_resource($shutdownProcess)) {
        fclose($shutdownPipes[0]);
        $shutdownOutput = stream_get_contents($shutdownPipes[1]);
        fclose($shutdownPipes[1]);
        fclose($shutdownPipes[2]);
        $shutdownExit = proc_close($shutdownProcess);
    }
    $maintenanceHandle = fopen($maintenanceLockPath, 'r');
    $shutdownReleasedLock = is_resource($maintenanceHandle)
        && flock($maintenanceHandle, LOCK_EX | LOCK_NB);
    if ($shutdownReleasedLock) {
        flock($maintenanceHandle, LOCK_UN);
    }
    if (is_resource($maintenanceHandle)) {
        fclose($maintenanceHandle);
    }
    $assert($shutdownExit === 0 && trim($shutdownOutput) === 'shutdown-lock-held' && $shutdownReleasedLock,
        'release the request admission lock from PHP process shutdown before another updater acquires it');

    $first = WhmSecurityReport::consumeRateLimit($now, $ratePath);
    $second = WhmSecurityReport::consumeRateLimit($now + 10, $ratePath);
    $third = WhmSecurityReport::consumeRateLimit($now + 60, $ratePath);
    $assert($first === ['allowed' => true, 'retry_after' => 0], 'allow the first report in the interval');
    $assert($second === ['allowed' => false, 'retry_after' => 50], 'throttle repeated report requests and return a bounded retry delay');
    $assert($third === ['allowed' => true, 'retry_after' => 0], 'allow the next report at the end of the interval');

    $rateContents = file_get_contents($ratePath);
    $maintenanceHandle = fopen($maintenanceLockPath, 'r');
    $exclusiveHeld = is_resource($maintenanceHandle) && flock($maintenanceHandle, LOCK_EX | LOCK_NB);
    $blockedByLock = WhmSecurityReport::consumeRateLimit($now + 120, $ratePath);
    if ($exclusiveHeld) {
        flock($maintenanceHandle, LOCK_UN);
    }
    if (is_resource($maintenanceHandle)) {
        fclose($maintenanceHandle);
    }
    $assert($exclusiveHeld && !$blockedByLock['allowed'] && file_get_contents($ratePath) === $rateContents,
        'deny WHM report work while an exclusive maintenance lock is held without consuming the report interval');

    $markerPath = $directory . '/maintenance.json';
    $assert(file_put_contents($markerPath, "{}\n") === 3 && chmod($markerPath, 0600),
        'prepare a maintenance marker fixture');
    $blockedByMarker = WhmSecurityReport::consumeRateLimit($now + 120, $ratePath);
    $assert(!$blockedByMarker['allowed'] && file_get_contents($ratePath) === $rateContents,
        'deny WHM report work while a maintenance marker exists without consuming the report interval');
    unlink($markerPath);

    $missingLockPath = $directory . '/maintenance.lock.saved';
    $assert(rename($maintenanceLockPath, $missingLockPath), 'temporarily remove the admission lock fixture');
    $blockedByMissingLock = WhmSecurityReport::consumeRateLimit($now + 120, $ratePath);
    $assert(!$blockedByMissingLock['allowed'] && file_get_contents($ratePath) === $rateContents
        && rename($missingLockPath, $maintenanceLockPath),
        'fail closed when the persistent maintenance lock is missing');

    if (function_exists('pcntl_fork') && function_exists('pcntl_waitpid')) {
        $burstPath = $directory . '/burst-rate';
        $workerCount = 8;
        $workers = [];
        for ($worker = 0; $worker < $workerCount; $worker++) {
            $pid = pcntl_fork();
            if ($pid === -1) {
                fwrite(STDERR, "Unable to fork a concurrent rate-limit worker.\n");
                exit(1);
            }
            if ($pid === 0) {
                $result = WhmSecurityReport::consumeRateLimit($now, $burstPath);
                $written = file_put_contents($directory . '/burst-' . $worker,
                    $result['allowed'] ? '1' : '0', LOCK_EX);
                exit($written === 1 ? 0 : 1);
            }
            $workers[] = $pid;
        }
        $workersExited = true;
        foreach ($workers as $pid) {
            $waited = pcntl_waitpid($pid, $status);
            $workersExited = $workersExited && $waited === $pid
                && pcntl_wifexited($status) && pcntl_wexitstatus($status) === 0;
        }
        $admitted = 0;
        for ($worker = 0; $worker < $workerCount; $worker++) {
            $result = @file_get_contents($directory . '/burst-' . $worker);
            if ($result === '1') {
                $admitted++;
            }
            @unlink($directory . '/burst-' . $worker);
        }
        $assert($workersExited && $admitted === 1,
            'admit only one report generation when multiple WHM requests race the shared rate limiter');
    }

    $unsafeDirectory = $directory . '/unsafe';
    mkdir($unsafeDirectory, 0777);
    chmod($unsafeDirectory, 0777);
    $unsafe = WhmSecurityReport::consumeRateLimit($now, $unsafeDirectory . '/report-rate');
    $assert(!$unsafe['allowed'], 'fail closed when the report rate-limit directory is group/world writable');

    $canaryPath = $directory . '/canary';
    $canaryContents = 'rate-limit target must remain unchanged';
    $assert(file_put_contents($canaryPath, $canaryContents) === strlen($canaryContents)
        && chmod($canaryPath, 0600), 'prepare a private rate-limit path canary');
    $canaryHash = hash_file('sha256', $canaryPath);

    $symlinkPath = $directory . '/report-rate-symlink';
    $assert(symlink($canaryPath, $symlinkPath), 'create a symlink rate-limit fixture');
    $symlinkResult = WhmSecurityReport::consumeRateLimit($now, $symlinkPath);
    $assert(!$symlinkResult['allowed'] && hash_file('sha256', $canaryPath) === $canaryHash,
        'reject a symlink rate-limit path without changing its target');

    $hardlinkPath = $directory . '/report-rate-hardlink';
    $assert(link($canaryPath, $hardlinkPath), 'create a hard-link rate-limit fixture');
    $hardlinkResult = WhmSecurityReport::consumeRateLimit($now, $hardlinkPath);
    clearstatcache(true, $canaryPath);
    $assert(!$hardlinkResult['allowed'] && hash_file('sha256', $canaryPath) === $canaryHash
        && (fileperms($canaryPath) & 0777) === 0600,
        'reject a hard-linked rate-limit path without changing its target');

    @unlink($ratePath);
    @unlink($maintenanceLockPath);
    @unlink($symlinkPath);
    @unlink($hardlinkPath);
    @unlink($canaryPath);
    @rmdir($unsafeDirectory);
    @rmdir($directory);
} else {
    fwrite(STDOUT, "POSIX rate-limit ownership checks skipped on this platform.\n");
}
fwrite(STDOUT, "WHM security report checks passed: {$checks}\n");
