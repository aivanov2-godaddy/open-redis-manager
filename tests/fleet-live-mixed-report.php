<?php
declare(strict_types=1);
require_once __DIR__ . '/../src/Orm/Cpanel/BrokerClient.php';
require_once __DIR__ . '/../src/Orm/Security/WhmSecurityReport.php';
require_once __DIR__ . '/../src/Orm/Security/WhmSecurityReportPolicyStore.php';

$summary = (new \Orm\Cpanel\BrokerClient())->requestFleetSummary(true, true);
if (!is_array($summary) || $summary['managed_count'] !== 2
    || $summary['metrics']['fresh_accounts'] !== 2
    || $summary['metrics']['latest_sampled_at'] - $summary['metrics']['oldest_sampled_at'] !== 60) {
    throw new \RuntimeException('The broker did not return the two synthetic sample bounds.');
}
foreach (['rate', 'auth_rate'] as $prefix) {
    $field = $prefix . '_window_earliest_end_at';
    if ($summary['metrics'][$field] !== $summary['metrics']['oldest_sampled_at']
        || $summary['backend_metrics']['redis'][$field] !== $summary['metrics'][$field]) {
        throw new \RuntimeException('The broker did not preserve the synthetic oldest counter endpoint.');
    }
}
$report = \Orm\Security\WhmSecurityReport::build($summary, [
    'success' => true, 'partial' => false, 'records' => [], 'sources' => [],
], time());
$findings = array_column($report['findings'], null, 'category');
foreach (['memory_pressure', 'client_pressure', 'low_hit_ratio'] as $category) {
    $item = $findings[$category] ?? null;
    if (!is_array($item) || $item['count'] !== 2
        || $item['window_start_utc'] !== gmdate('Y-m-d\TH:i:s\Z', $summary['metrics']['oldest_sampled_at'])
        || $item['window_end_utc'] !== gmdate('Y-m-d\TH:i:s\Z', $summary['metrics']['latest_sampled_at'])
        || $item['sampled_at_utc'] !== $item['window_end_utc']) {
        throw new \RuntimeException('The report did not preserve the synthetic sample range.');
    }
}
echo "Synthetic mixed-age broker-to-report checks passed.\n";
