<?php
declare(strict_types=1);

// Render the actual WHM page with inert platform and broker doubles. This is
// not a cPanel integration test; it exercises GET navigation and escaping.
namespace Orm\Security {
    final class SessionRequestGuard {
        public static function rejectsMutation(array $server): bool { return false; }
        public static function allowsMutation(array $server): bool { return ($server['REQUEST_METHOD'] ?? '') === 'POST'; }
    }
    final class WhmAcl { public static function allowsAdministrativeAccess(?string $user): bool { return $user === 'root'; } }
    final class WhmSecurityReport { public static function registerMaintenanceAdmissionShutdown(): bool { return true; } }
    final class WhmSecurityReportPolicyStore { public function load(): ?array { return null; } }
}
namespace Orm\Backend {
    final class BackendDiscovery { public function discover(): array { return ['status' => 'supported-platform', 'backends' => []]; } }
    final class BackendPolicyStore { public function selectedBackend(): ?string { return null; } }
    final class ProviderPolicyStore { public function load(): ?array { return null; } }
}
namespace Orm\Cpanel {
    final class BrokerClient {
        public static array $calls = [];
        public static array $historyCalls = [];
        public static bool $historyAvailable = true;
        public function requestFleetPage(int $offset, ?string $query = null, ?string $state = null): ?array {
            self::$calls[] = [$offset, $query, $state];
            if ($offset > 5) { return null; }
            $page = ['entries' => [], 'offset' => $offset, 'total' => 5, 'success' => true, 'version' => 1];
            if ($query !== null) { $page += ['scanned' => min(4, 5 - $offset), 'unverified' => 1]; }
            return $page;
        }
        public function providerEventStatus(): ?array { return null; }
        public function providerEventQueueStatus(): ?array { return null; }
        public function requestFleetHistory(string $range): ?array {
            self::$historyCalls[] = $range;
            if (!self::$historyAvailable) { return null; }
            $length = $range === '7d' ? 168 : 24;
            $start = 1800000000 - ($length - 1) * 3600;
            $buckets = [];
            for ($index = 0; $index < $length; ++$index) {
                $measured = in_array($index, [0, 2, 3], true);
                $buckets[] = [
                    'bucket_start_at' => $start + $index * 3600,
                    'memory_used_bytes' => $measured ? ($index + 1) * 1048576 : null,
                    'connected_clients' => $measured ? $index + 1 : null,
                    'measured_count' => $measured ? 1 : 0,
                    'missing_count' => $measured ? 1 : 2,
                    'sampled_at' => $measured ? $start + $index * 3600 + 300 : null,
                    'coverage' => $measured ? 'partial' : 'unavailable',
                ];
            }
            return ['success' => true, 'version' => 1, 'range' => $range, 'source' => 'orm_managed_direct',
                'bucket_seconds' => 3600, 'scanned_count' => 2, 'unscanned_count' => 1,
                'unverified_count' => 0, 'coverage' => 'partial', 'partial' => true, 'buckets' => $buckets];
        }
        public function request(string $operation): ?array { return null; }
    }
}
namespace {
    final class WHM { public static function header(...$args): void {} public static function footer(): void {} }
    $source = file_get_contents(dirname(__DIR__) . '/packaging/whm/cgi/addon_open_redis_manager.php');
    if (!is_string($source)) { throw new RuntimeException('Cannot read WHM page'); }
    $source = preg_replace('/^require_once [^;]+;\R/m', '', $source);
    $source = preg_replace('/\A<\?php\s+declare\(strict_types=1\);/', '<?php', $source);
    if (!is_string($source)) { throw new RuntimeException('Cannot prepare WHM page'); }
    $render = static function (array $get, string $user, array $post = []) use ($source): string {
        $_GET = $get; $_POST = $post; $_ENV['REMOTE_USER'] = $user;
        $_SERVER['REQUEST_METHOD'] = $post === [] ? 'GET' : 'POST';
        ob_start();
        try { eval('?>' . $source); return (string) ob_get_clean(); }
        catch (\Throwable $e) { ob_end_clean(); throw $e; }
    };
    $assert = static function (bool $ok, string $message): void {
        if (!$ok) { throw new RuntimeException($message); }
    };

    $first = $render(['fleet_query' => 'fixture', 'fleet_state' => 'running'], 'root');
    $assert(str_contains($first, 'Checked 1–4') && str_contains($first, 'Unverifiable states remain visible'), 'first page explains search coverage');
    $assert(str_contains($first, '?offset=4&amp;fleet_query=fixture&amp;fleet_state=running'), 'next page preserves filters');
    $assert(!str_contains($first, '>Previous page</a>'), 'first page omits previous link');
    $second = $render(['offset' => '4', 'fleet_query' => 'fixture', 'fleet_state' => 'running'], 'root');
    $assert(str_contains($second, 'Checked 5–5'), 'second page reports the last scanned identity');
    $assert(str_contains($second, '?offset=0&amp;fleet_query=fixture&amp;fleet_state=running'), 'previous page preserves filters');
    $assert(!str_contains($second, '>Next page</a>'), 'last page omits next link');
    $before = count(\Orm\Cpanel\BrokerClient::$calls);
    $invalid = $render(['fleet_query' => '<script>', 'fleet_state' => 'running'], 'root');
    $assert(count(\Orm\Cpanel\BrokerClient::$calls) === $before && !str_contains($invalid, 'value="<script>"')
        && str_contains($invalid, 'Enter up to 16 account-name'), 'invalid search is rejected before the broker');
    $render(['fleet_query' => 'fixture', 'fleet_state' => 'all'], 'reseller');
    $assert(count(\Orm\Cpanel\BrokerClient::$calls) === $before, 'non-root request does not query fleet');
    $assert(\Orm\Cpanel\BrokerClient::$historyCalls === [], 'GET navigation does not query fleet history');
    $history = $render([], 'root', ['orm_action' => 'fleet.history', 'history_range' => '24h']);
    $assert(\Orm\Cpanel\BrokerClient::$historyCalls === ['24h'], 'root history action requests the selected range');
    $assert(str_contains($history, 'Observed memory used') && str_contains($history, 'Observed connected clients')
        && str_contains($history, 'partial coverage') && str_contains($history, 'observed subtotal'),
        'render both charts and disclose partial coverage');
    $assert(str_contains($history, 'View hourly values and coverage (24 rows)')
        && str_contains($history, 'class="is-unknown">Unknown</td>')
        && str_contains($history, '<circle cx=') && str_contains($history, 'stroke="#c42b24"'),
        'render equivalent table, unknown gaps, and separate measured segments');
    $render([], 'root', ['orm_action' => 'fleet.history', 'history_range' => 'invalid']);
    $assert(\Orm\Cpanel\BrokerClient::$historyCalls === ['24h'], 'invalid history range stops before broker request');
    $render([], 'reseller', ['orm_action' => 'fleet.history', 'history_range' => '7d']);
    $assert(\Orm\Cpanel\BrokerClient::$historyCalls === ['24h'], 'non-root history request stops before broker');
    $week = $render([], 'root', ['orm_action' => 'fleet.history', 'history_range' => '7d']);
    $assert(str_contains($week, 'View hourly values and coverage (168 rows)')
        && str_contains($week, '<option value="7d" selected>'), 'seven-day history uses 168 buckets and retains selection');
    \Orm\Cpanel\BrokerClient::$historyAvailable = false;
    $unavailable = $render([], 'root', ['orm_action' => 'fleet.history', 'history_range' => '7d']);
    $assert(str_contains($unavailable, 'could not be verified') && !str_contains($unavailable, 'View hourly values'),
        'older or unavailable broker produces no fabricated history');
    fwrite(STDOUT, "WHM fleet page render checks passed: 16\n");
}
