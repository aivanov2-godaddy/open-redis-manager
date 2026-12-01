<?php
declare(strict_types=1);

require dirname(__DIR__) . '/src/Orm/Security/WhmSecurityReport.php';
require dirname(__DIR__) . '/src/Orm/Security/WhmSecurityReportPolicyStore.php';

use Orm\Security\WhmSecurityReport;
use Orm\Security\WhmSecurityReportPolicyStore;

function failLiveReportCheck(): never
{
    fwrite(STDERR, "Live Redis/Valkey report integration failed; details were withheld.\n");
    exit(1);
}

$payload = stream_get_contents(STDIN, 8193);
if (!is_string($payload) || $payload === '' || strlen($payload) > 8192) {
    failLiveReportCheck();
}

try {
    $podmanMetrics = json_decode($payload, true, 16, JSON_THROW_ON_ERROR);
} catch (JsonException) {
    failLiveReportCheck();
}
if (!is_array($podmanMetrics) || ($podmanMetrics['success'] ?? null) !== true
    || ($podmanMetrics['version'] ?? null) !== 2 || ($podmanMetrics['partial'] ?? true) !== false
    || ($podmanMetrics['scan_complete'] ?? false) !== true
    || ($podmanMetrics['counter_window']['status'] ?? null) !== 'measured'
    || ($podmanMetrics['counter_window']['process_count'] ?? null) !== 1
    || ($podmanMetrics['counter_window']['max_operations_per_second'] ?? 0) < 1) {
    failLiveReportCheck();
}
$counterWindow = $podmanMetrics['counter_window'];
$backendCounts = $podmanMetrics['backend_counts'] ?? null;
if (!is_bool($counterWindow['auth_available'] ?? null) || !is_array($backendCounts)
    || !is_int($backendCounts['redis'] ?? null) || !is_int($backendCounts['valkey'] ?? null)) {
    failLiveReportCheck();
}

$now = time();
$zeroBackendMetrics = [
    'auth_failure_accounts' => 0,
    'auth_rate_accounts' => 0,
    'auth_rate_missing_accounts' => 0,
    'auth_rate_window_earliest_start_at' => 0,
    'auth_rate_window_earliest_end_at' => 0,
    'auth_rate_window_latest_end_at' => 0,
    'auth_rate_window_max_seconds' => 0,
    'auth_rate_window_min_seconds' => 0,
    'eviction_activity_accounts' => 0,
    'max_auth_failures_per_window' => 0,
    'max_evictions_per_window' => 0,
    'max_operations_per_second' => 0,
    'rate_accounts' => 0,
    'rate_missing_accounts' => 0,
    'rate_window_earliest_start_at' => 0,
    'rate_window_earliest_end_at' => 0,
    'rate_window_latest_end_at' => 0,
    'rate_window_max_seconds' => 0,
    'rate_window_min_seconds' => 0,
];
$metrics = [
    'auth_failure_accounts' => 0,
    'auth_rate_accounts' => 0,
    'auth_rate_missing_accounts' => 0,
    'auth_rate_window_earliest_start_at' => 0,
    'auth_rate_window_earliest_end_at' => 0,
    'auth_rate_window_latest_end_at' => 0,
    'auth_rate_window_max_seconds' => 0,
    'auth_rate_window_min_seconds' => 0,
    'eviction_activity_accounts' => 0,
    'fresh_accounts' => 0,
    'high_client_accounts' => 0,
    'high_memory_accounts' => 0,
    'latest_sampled_at' => 0,
    'oldest_sampled_at' => 0,
    'low_hit_ratio_accounts' => 0,
    'max_auth_failures_per_window' => 0,
    'max_evictions_per_window' => 0,
    'max_operations_per_second' => 0,
    'rate_accounts' => 0,
    'rate_missing_accounts' => 0,
    'rate_window_earliest_start_at' => 0,
    'rate_window_earliest_end_at' => 0,
    'rate_window_latest_end_at' => 0,
    'rate_window_max_seconds' => 0,
    'rate_window_min_seconds' => 0,
];
$fleet = [
    'backend_counts' => ['redis' => 0, 'valkey' => 0],
    'backend_metrics' => [
        'redis' => $zeroBackendMetrics,
        'valkey' => $zeroBackendMetrics,
    ],
    'managed_count' => 0,
    'metrics' => $metrics,
    'partial' => false,
    'podman_metrics' => $podmanMetrics,
    'success' => true,
];
$audit = ['partial' => false, 'records' => [], 'sources' => [], 'success' => true];
$policy = WhmSecurityReportPolicyStore::defaults();
$policy['thresholds']['operations_per_second'] = 1;
$report = WhmSecurityReport::build($fleet, $audit, $now, $policy, true);
$findings = array_column($report['findings'], null, 'category');
$serializedReport = json_encode($report, JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR);
$expectedCoverage = $backendCounts['redis'] . ' Redis, ' . $backendCounts['valkey'] . ' Valkey';
$expectedAuthSeverity = $counterWindow['auth_available'] ? 'info' : 'unknown';

if (($report['mode'] ?? null) !== 'report-only' || ($report['partial'] ?? true) !== false
    || !isset($findings['podman_metrics_coverage'])
    || !str_contains($findings['podman_metrics_coverage']['evidence'] ?? '', $expectedCoverage)
    || !isset($findings['podman_operation_rate'])
    || ($findings['podman_operation_rate']['severity'] ?? null) !== 'warning'
    || ($findings['podman_operation_rate']['count'] ?? null) !== 1
    || !str_contains($findings['podman_operation_rate']['evidence'] ?? '', 'not an abuse verdict')
    || ($findings['podman_authentication_failures']['severity'] ?? null) !== $expectedAuthSeverity
    || isset($findings['podman_counter_rates_unknown'])
    || preg_match('/ea-(?:redis|valkey)[0-9]+\.[a-zA-Z0-9_-]+\.[0-9]+|ormtest/', $serializedReport) === 1) {
    failLiveReportCheck();
}
