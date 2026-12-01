<?php
declare(strict_types=1);

namespace Orm\Security {
    final class SessionRequestGuard {
        public static function allowsMutation(array $server): bool { return true; }
    }
    final class WhmAuditLog {
        public function read(int $from, int $to): array {
            $GLOBALS['auditWindow'] = [$from, $to];
            return ['success' => true, 'partial' => false, 'records' => [], 'sources' => []];
        }
    }
    final class WhmAuditEventWriter {
        public static function securityReportGenerated(): bool { return true; }
    }
}
namespace {
    require dirname(__DIR__) . '/src/Orm/Security/WhmSecurityReport.php';
    require dirname(__DIR__) . '/src/Orm/Security/WhmSecurityReportPolicyStore.php';

    function fixtureClock(): int { return $GLOBALS['fixtureTime']; }
    function fixtureRateLimit(int $time): array {
        $GLOBALS['throttleTime'] = $time;
        return ['allowed' => $GLOBALS['rateAllowed'], 'retry_after' => 60];
    }
    final class FixtureFleetClient {
        public function requestFleetSummary(): array {
            ++$GLOBALS['fleetCalls'];
            $GLOBALS['fixtureTime'] = 1002;
            return ['success' => true, 'managed_count' => 1, 'partial' => true, 'metrics' => [
                'fresh_accounts' => 1, 'high_memory_accounts' => 1, 'high_client_accounts' => 0,
                'low_hit_ratio_accounts' => 0, 'latest_sampled_at' => 1001, 'oldest_sampled_at' => 1001,
            ]];
        }
    }
    $source = file_get_contents(dirname(__DIR__) . '/packaging/whm/cgi/addon_open_redis_manager.php');
    $startMarker = "if (\$rootAuthorized && \\Orm\\Security\\SessionRequestGuard::allowsMutation(\$_SERVER)\n"
        . "    && (\$_POST['orm_action'] ?? null) === 'security.report') {";
    $start = is_string($source) ? strpos($source, $startMarker) : false;
    $end = $start === false ? false : strpos($source, '$resellerSummary = null;', $start);
    if ($start === false || $end === false) { throw new \RuntimeException('Report action not found'); }
    $action = substr($source, $start, $end - $start);
    $action = str_replace('time()', 'fixtureClock()', $action, $clockReplacements);
    $action = str_replace('\\Orm\\Security\\WhmSecurityReport::consumeRateLimit(', 'fixtureRateLimit(', $action, $rateReplacements);
    if ($clockReplacements !== 2 || $rateReplacements !== 1) { throw new \RuntimeException('Report clock fixture no longer matches'); }
    $rootAuthorized = true; $_POST = ['orm_action' => 'security.report'];
    $securityReportPolicy = null; $fleetClient = new FixtureFleetClient();
    $GLOBALS['fixtureTime'] = 1000; $GLOBALS['fleetCalls'] = 0; $GLOBALS['rateAllowed'] = true;
    eval($action);
    $categories = array_column($securityReport['findings'], null, 'category');
    if ($GLOBALS['throttleTime'] !== 1000 || $GLOBALS['auditWindow'] !== [0, 1002]
        || $securityReport['generated_at_utc'] !== gmdate('Y-m-d\TH:i:s\Z', 1002)
        || isset($categories['metrics_unavailable']) || !isset($categories['memory_pressure'])) {
        throw new \RuntimeException('Fleet sampling after request start must use the later report cutoff');
    }
    $GLOBALS['fixtureTime'] = 1100; $GLOBALS['rateAllowed'] = false; $GLOBALS['fleetCalls'] = 0;
    eval($action);
    if ($GLOBALS['throttleTime'] !== 1100 || $GLOBALS['fleetCalls'] !== 0
        || ($securityReportMessage['type'] ?? null) !== 'error') {
        throw new \RuntimeException('Rate-limited requests must not fetch fleet metrics');
    }
    echo "WHM report cutoff checks passed: 2\n";
}
