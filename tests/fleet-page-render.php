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
        public static array $supportCalls = [];
        public static bool $supportPreviewEntry = false;
        public static bool $healthPreview = false;
        public static array $jobCalls = [];
        public static bool $jobCapabilitiesAvailable = true;
        public static bool $jobHistoryAvailable = false;
        public static bool $jobReady = false;
        public static bool $jobStatusAvailable = true;
        public static bool $jobSubmitAvailable = true;
        public static string $jobId = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
        private static function jobCounts(): array {
            return ['discovered' => 3, 'eligible' => 2, 'skipped' => 1, 'unknown' => 1,
                'pending' => 0, 'completed' => 1, 'failed' => 0, 'in_progress' => 0,
                'malformed' => 0, 'cap_exceeded' => 1];
        }
        public function fleetBackupJobCapabilities(): ?array {
            self::$jobCalls[] = ['capabilities'];
            return self::$jobCapabilitiesAvailable
                ? ['success' => true, 'version' => 1, 'submit_ready' => self::$jobReady,
                    'reason' => self::$jobReady ? 'ready' : 'worker_unavailable'] : null;
        }
        public function fleetBackupJobHistory(): ?array {
            self::$jobCalls[] = ['history'];
            if (!self::$jobHistoryAvailable) { return null; }
            return ['success' => true, 'version' => 1, 'total_jobs' => 1, 'truncated' => false,
                'jobs' => [['job_id' => self::$jobId, 'state' => 'partial', 'created' => 1764000000,
                    'updated' => 1764000120, 'counts' => self::jobCounts()]]];
        }
        public function fleetBackupJobStatus(?string $jobId = null, int $offset = 0): ?array {
            self::$jobCalls[] = ['status', $jobId, $offset];
            if (!self::$jobStatusAvailable) { return null; }
            return ['success' => true, 'version' => 1, 'active' => false, 'job_id' => self::$jobId,
                'state' => 'partial', 'created' => 1764000000, 'updated' => 1764000120,
                'counts' => self::jobCounts(), 'entries' => [
                    ['name' => 'ormfixture1', 'state' => 'completed', 'reason' => 'none'],
                    ['name' => 'ormfixture2', 'state' => 'unknown', 'reason' => 'private_internal'],
                ], 'offset' => $offset, 'next_offset' => null, 'total_rows' => 2];
        }
        public function submitFleetBackupJob(string $requestId, int $issuedAt): ?array {
            self::$jobCalls[] = ['submit', $requestId, $issuedAt];
            return self::$jobSubmitAvailable
                ? ['success' => true, 'version' => 1, 'job_id' => self::$jobId, 'state' => 'queued'] : null;
        }
        public function requestFleetPage(int $offset, ?string $query = null, ?string $state = null): ?array {
            self::$calls[] = [$offset, $query, $state];
            if (self::$healthPreview) {
                $sampledAt = time() - 75;
                $usage = static fn(int $memory, int $clients): array => [
                    'state' => 'fresh', 'sampled_at' => $sampledAt,
                    'memory_limit_bytes' => 16 * 1048576, 'memory_used_bytes' => $memory,
                    'client_limit' => 40, 'connected_clients' => $clients,
                ];
                return ['entries' => [
                    ['username' => 'ormsample1', 'backend' => 'redis', 'state' => 'running',
                        'usage' => $usage(8 * 1048576, 12), 'backups_available' => false,
                        'backups' => [], 'package_policy' => null],
                    ['username' => 'ormsample2', 'backend' => 'valkey', 'state' => 'running',
                        'usage' => $usage(15 * 1048576, 36), 'backups_available' => false,
                        'backups' => [], 'package_policy' => null],
                ], 'offset' => 0, 'total' => 2, 'success' => true, 'version' => 1];
            }
            if (self::$supportPreviewEntry) {
                return ['entries' => [[
                    'username' => 'ormfixture', 'backend' => 'redis', 'state' => 'unhealthy',
                    'usage' => [
                        'state' => 'unknown', 'memory_used_bytes' => null, 'memory_limit_bytes' => null,
                        'connected_clients' => null, 'client_limit' => null, 'sampled_at' => null,
                    ],
                    'backups_available' => false, 'backups' => [],
                ]], 'offset' => 0, 'total' => 1, 'success' => true, 'version' => 1];
            }
            if ($offset > 9) { return null; }
            $entry = static function (string $username, string $state, string $backend): array {
                return [
                    'backups' => [], 'backups_available' => false, 'backend' => $backend,
                    'package_policy' => null, 'username' => $username, 'state' => $state,
                    'usage' => [
                        'connected_clients' => null, 'client_limit' => null,
                        'memory_limit_bytes' => null, 'memory_used_bytes' => null,
                        'sampled_at' => null, 'state' => 'unknown',
                    ],
                ];
            };
            $entries = match ($offset) {
                0 => [$entry('ormfixture1', 'running', 'valkey'), $entry('ormfixture3', 'unhealthy', 'unknown')],
                8 => [$entry('ormfixture9', 'running', 'valkey')],
                default => [],
            };
            $page = ['entries' => $entries, 'offset' => $offset, 'total' => 9, 'success' => true, 'version' => 1];
            if ($query !== null) { $page += ['scanned' => min(4, 9 - $offset), 'unverified' => 1]; }
            return $page;
        }
        public function providerEventStatus(): ?array { return null; }
        public function providerEventQueueStatus(): ?array { return null; }
        public function requestFleetHistory(string $range): ?array {
            self::$historyCalls[] = $range;
            if (!self::$historyAvailable) { return null; }
            $length = $range === '7d' ? 168 : 24;
            $start = intdiv(time(), 3600) * 3600 - ($length - 1) * 3600;
            $buckets = [];
            for ($index = 0; $index < $length; ++$index) {
                $measured = !in_array($index, [1, 8, 15], true);
                $buckets[] = [
                    'bucket_start_at' => $start + $index * 3600,
                    'memory_used_bytes' => $measured ? (48 + ($index * 7) % 29 + intdiv($index, 6) * 3) * 1048576 : null,
                    'connected_clients' => $measured ? 18 + ($index * 3) % 31 : null,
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
        public function requestFleetSupportExport(string $username): ?array {
            self::$supportCalls[] = $username;
            return [
                'action' => 'diagnostics.export', 'audit_logged' => true, 'backend' => 'redis',
                'configuration' => null, 'diagnostics' => null, 'diagnostics_captured_at' => null,
                'diagnostics_coverage' => 'unavailable', 'preset' => null, 'state' => 'unavailable',
                'status_coverage' => 'unavailable', 'success' => true, 'username' => $username,
                'usage' => [
                    'connected_clients' => null, 'client_limit' => null, 'memory_limit_bytes' => null,
                    'memory_used_bytes' => null, 'sampled_at' => null, 'state' => 'unknown',
                ],
                'raw_secret' => 'must-not-appear', 'version' => 1,
            ];
        }
    }
}
namespace {
    require dirname(__DIR__) . '/src/Orm/Security/WhmSupportReport.php';
    require dirname(__DIR__) . '/src/Orm/Cpanel/HealthGuidance.php';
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
    $checks = 0;
    $assert = static function (bool $ok, string $message) use (&$checks): void {
        ++$checks;
        if (!$ok) { throw new RuntimeException($message); }
    };

    if (($argv[1] ?? null) === '--preview') {
        $page = $render([], 'root', ['orm_action' => 'fleet.history', 'history_range' => '24h']);
        if (preg_match('/<style>.*?<\/style>/s', $page, $styles) !== 1
            || preg_match('/<section class="orm-fleet-history".*?<\/section>/s', $page, $card) !== 1) {
            throw new RuntimeException('Cannot extract fleet history preview');
        }
        echo '<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>ORM fleet history preview</title>';
        echo $styles[0];
        echo '<style>body{margin:0;padding:36px;background:#eef2f6;font-family:system-ui,-apple-system,"Segoe UI",sans-serif}.orm-fleet-history{margin:0 auto}.orm-preview-label{max-width:1200px;margin:0 auto 12px;color:#526071;font-size:12px;font-weight:700;letter-spacing:.06em;text-transform:uppercase}</style></head><body>';
        echo '<p class="orm-preview-label">Open Redis Manager · synthetic UI preview</p>', $card[0], '</body></html>';
        exit(0);
    }

    if (($argv[1] ?? null) === '--fleet-backup-preview') {
        \Orm\Cpanel\BrokerClient::$jobHistoryAvailable = true;
        $page = $render([], 'root', ['orm_action' => 'fleet.backup.jobs.history']);
        $approvedLogo = file_get_contents(dirname(__DIR__) . '/packaging/whm/icons/orm-whm.png');
        if (!is_string($approvedLogo)) { throw new RuntimeException('Cannot read approved WHM icon'); }
        $page = str_replace('src="/addon_plugins/orm-whm.png"',
            'src="data:image/png;base64,' . base64_encode($approvedLogo) . '"', $page);
        if (preg_match('/<style>.*?<\/style>/s', $page, $styles) !== 1
            || preg_match('/<section class="orm-fleet-backup-jobs".*?<\/section>/s', $page, $card) !== 1) {
            throw new RuntimeException('Cannot extract whole-fleet backup preview');
        }
        echo '<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>ORM whole-fleet backup synthetic preview</title>', $styles[0];
        echo '<style>body{margin:0;padding:40px;background:#eef2f6;font-family:system-ui,-apple-system,"Segoe UI",sans-serif}.orm-fleet-backup-jobs{margin:0 auto}.orm-preview-label{max-width:1200px;margin:0 auto 12px;color:#526071;font-size:12px;font-weight:700;letter-spacing:.06em;text-transform:uppercase}</style></head><body>';
        echo '<p class="orm-preview-label">Open Redis Manager · synthetic WHM preview · no account data</p>', $card[0], '</body></html>', "\n";
        exit(0);
    }

    if (($argv[1] ?? null) === '--support-preview') {
        \Orm\Cpanel\BrokerClient::$supportPreviewEntry = true;
        $page = $render([], 'root', [
            'orm_action' => 'fleet.support_export', 'username' => 'ormfixture', 'support_export_mode' => 'preview',
        ]);
        if (preg_match('/<style>.*?<\/style>/s', $page, $styles) !== 1
            || preg_match('/<form method="post" class="orm-fleet-actions">\s*<input type="hidden" name="orm_action" value="fleet\.support_export">.*?<\/form>/s', $page, $form) !== 1
            || preg_match('/<section class="orm-support-report".*?<\/section>/s', $page, $card) !== 1) {
            throw new RuntimeException('Cannot extract WHM support report preview');
        }
        echo '<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>ORM WHM support report synthetic preview</title>';
        echo $styles[0];
        echo '<style>body{margin:0;padding:40px;background:#eef2f6;color:#182230;font:16px/1.5 system-ui,-apple-system,"Segoe UI",sans-serif}.orm-preview{max-width:1180px;margin:auto}.orm-preview-label{margin:0 0 12px;color:#526071;font-size:12px;font-weight:700;letter-spacing:.06em;text-transform:uppercase}.orm-preview-account{padding:18px 22px;border:1px solid #dbe5f1;border-radius:9px;background:#fff}.orm-preview-account h2{margin:2px 0 6px;font-size:22px}.orm-preview-account p{margin:0 0 14px;color:#526071}.orm-fleet-actions{display:flex;flex-wrap:wrap;gap:10px}.orm-fleet-actions button{min-height:40px;padding:8px 14px;border:1px solid #b42318;border-radius:7px;background:#b42318;color:#fff;font:650 14px system-ui;cursor:pointer}.orm-fleet-actions button+button{background:#fff;color:#912018}.orm-support-report{margin-top:20px}.orm-support-report h3{margin:0 0 8px;font-size:20px}.orm-support-report p{margin:0 0 12px}</style></head><body><main class="orm-preview">';
        echo '<p class="orm-preview-label">Open Redis Manager · synthetic composite of WHM account controls and report preview</p><section class="orm-preview-account"><h2>Selected ORM-managed account: <code>ormfixture</code></h2><p>Redis · service state unavailable · root-only support diagnostics</p>', $form[0], '</section>', $card[0], '</main></body></html>', "\n";
        exit(0);
    }

    if (($argv[1] ?? null) === '--health-preview') {
        \Orm\Cpanel\BrokerClient::$healthPreview = true;
        $page = $render([], 'root');
        if (preg_match('/<style>.*?<\/style>/s', $page, $styles) !== 1
            || preg_match_all('/<div class="orm-fleet-health">.*?<\/details>\s*<\/div>/s', $page, $cards) !== 2) {
            throw new RuntimeException('Cannot extract WHM health guidance preview');
        }
        echo '<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>ORM WHM health guidance synthetic preview</title>';
        echo $styles[0];
        echo '<style>body{margin:0;padding:40px;background:#eef2f6;color:#182230;font:16px/1.5 system-ui,-apple-system,"Segoe UI",sans-serif}.orm-preview{max-width:980px;margin:auto}.orm-preview-label{font-size:12px;font-weight:700;color:#526071;letter-spacing:.06em;text-transform:uppercase}.orm-preview-grid{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:18px}.orm-preview-account{padding:18px;border:1px solid #dbe5f1;border-radius:10px;background:#fff}.orm-preview-account h2{margin:0 0 8px;font-size:20px}.orm-preview-account p{margin:5px 0}.orm-fleet-health{margin:0}@media(max-width:700px){.orm-preview-grid{grid-template-columns:1fr}}</style></head><body><main class="orm-preview">';
        echo '<p class="orm-preview-label">Open Redis Manager · synthetic WHM account health preview</p><h1>Account health guidance</h1><p>Four-check advisory calculation · direct ORM-managed instances · application connectivity not tested</p><div class="orm-preview-grid">';
        foreach (['Redis · ormsample1', 'Valkey · ormsample2'] as $index => $label) {
            echo '<section class="orm-preview-account"><h2>', htmlspecialchars($label, ENT_QUOTES, 'UTF-8'), '</h2>',
                str_replace('<details>', '<details open>', $cards[0][$index]), '</section>';
        }
        echo '</div><p>Hit ratio is unknown in WHM snapshots. Other accounts and EA Podman containers are outside this preview.</p></main></body></html>', "\n";
        exit(0);
    }

    $first = $render(['fleet_query' => 'ormfixture', 'fleet_state' => 'running'], 'root');
    $assert(str_contains($first, 'Whole-fleet backup jobs')
        && str_contains($first, '<img class="orm-job-logo" src="/addon_plugins/orm-whm.png" alt="">')
        && str_contains($first, 'Queue whole-fleet backup</button>')
        && !str_contains($first, 'name="request_id"')
        && \Orm\Cpanel\BrokerClient::$jobCalls === [],
        'GET shows inert whole-fleet card and does not probe job broker');
    $notRoot = $render([], 'reseller', ['orm_action' => 'fleet.backup.jobs.history']);
    $assert(!str_contains($notRoot, 'Whole-fleet backup jobs')
        && \Orm\Cpanel\BrokerClient::$jobCalls === [], 'non-root cannot access job card or broker');
    $badHistory = $render([], 'root', ['orm_action' => 'fleet.backup.jobs.history', 'username' => 'ormfixture1']);
    $assert(str_contains($badHistory, 'backup job request was not valid')
        && \Orm\Cpanel\BrokerClient::$jobCalls === [], 'extra POST fields fail before broker');
    $uninitialized = $render([], 'root', ['orm_action' => 'fleet.backup.jobs.history']);
    $assert(\Orm\Cpanel\BrokerClient::$jobCalls === [['capabilities'], ['history']]
        && str_contains($uninitialized, 'this is not proof that no job exists')
        && !str_contains($uninitialized, 'No retained jobs were found'),
        'fresh uninitialized queue is not rendered as an empty job history');
    \Orm\Cpanel\BrokerClient::$jobCalls = [];
    \Orm\Cpanel\BrokerClient::$jobCapabilitiesAvailable = false;
    $oldBroker = $render([], 'root', ['orm_action' => 'fleet.backup.jobs.history']);
    $assert(str_contains($oldBroker, 'readiness could not be verified')
        && !str_contains($oldBroker, 'name="request_id"')
        && \Orm\Cpanel\BrokerClient::$jobCalls === [['capabilities'], ['history']],
        'old broker fails closed without a submit form');
    \Orm\Cpanel\BrokerClient::$jobCalls = [];
    \Orm\Cpanel\BrokerClient::$jobCapabilitiesAvailable = true;
    \Orm\Cpanel\BrokerClient::$jobHistoryAvailable = true;
    $historyCard = $render([], 'root', ['orm_action' => 'fleet.backup.jobs.history']);
    $assert(str_contains($historyCard, 'Worker unavailable')
        && str_contains($historyCard, 'Only the newest 16 retained job summaries') === false
        && str_contains($historyCard, 'aaaaaaa')
        && !str_contains($historyCard, 'name="request_id"'),
        'history shows a fixed limited receipt without enabling a job');
    \Orm\Cpanel\BrokerClient::$jobCalls = [];
    $statusCard = $render([], 'root', ['orm_action' => 'fleet.backup.jobs.status',
        'job_id' => \Orm\Cpanel\BrokerClient::$jobId, 'job_offset' => '0']);
    $assert(\Orm\Cpanel\BrokerClient::$jobCalls === [['status', \Orm\Cpanel\BrokerClient::$jobId, 0]]
        && str_contains($statusCard, 'Cap exceeded')
        && str_contains($statusCard, 'Coverage is not complete')
        && str_contains($statusCard, 'Reason unavailable')
        && !str_contains($statusCard, 'private_internal'),
        'status renders counts and fixed reason labels without private broker reasons');
    \Orm\Cpanel\BrokerClient::$jobCalls = [];
    $badStatus = $render([], 'root', ['orm_action' => 'fleet.backup.jobs.status',
        'job_id' => '../../etc/passwd', 'job_offset' => '0']);
    $assert(\Orm\Cpanel\BrokerClient::$jobCalls === []
        && str_contains($badStatus, 'Choose a valid job and page'),
        'invalid status identifiers stop before broker');
    $badSubmit = $render([], 'root', ['orm_action' => 'fleet.backup.jobs.submit',
        'request_id' => str_repeat('b', 32), 'issued_at' => '1764000000']);
    $assert(\Orm\Cpanel\BrokerClient::$jobCalls === []
        && str_contains($badSubmit, 'Confirm the partial-results warning'),
        'unchecked partial-results confirmation stops before broker');
    $notReady = $render([], 'root', ['orm_action' => 'fleet.backup.jobs.submit',
        'request_id' => str_repeat('b', 32), 'issued_at' => '1764000000',
        'partial_results_possible' => '1']);
    $assert(\Orm\Cpanel\BrokerClient::$jobCalls === [['capabilities']]
        && str_contains($notReady, 'scheduled backup worker is not verified')
        && !str_contains($notReady, 'name="request_id"'),
        'worker unavailable keeps even a crafted submit POST inert');
    \Orm\Cpanel\BrokerClient::$jobCalls = [];
    \Orm\Cpanel\BrokerClient::$jobReady = true;
    $ready = $render([], 'root', ['orm_action' => 'fleet.backup.jobs.history']);
    $assert(preg_match('/name="request_id" value="[a-f0-9]{32}"/', $ready) === 1
        && str_contains($ready, 'name="partial_results_possible" value="1" required'),
        'verified worker can expose a CSPRNG token and explicit checkbox');
    \Orm\Cpanel\BrokerClient::$jobCalls = [];
    \Orm\Cpanel\BrokerClient::$jobSubmitAvailable = false;
    $retry = $render([], 'root', ['orm_action' => 'fleet.backup.jobs.submit',
        'request_id' => str_repeat('b', 32), 'issued_at' => '1764000000',
        'partial_results_possible' => '1']);
    $assert(\Orm\Cpanel\BrokerClient::$jobCalls === [['capabilities'], ['submit', str_repeat('b', 32), 1764000000]]
        && str_contains($retry, 'name="request_id" value="' . str_repeat('b', 32) . '"')
        && str_contains($retry, 'name="issued_at" value="1764000000"')
        && str_contains($retry, 'outcome could not be verified'),
        'ambiguous submit preserves exact request ID and timestamp for replay');
    \Orm\Cpanel\BrokerClient::$jobCalls = [];
    \Orm\Cpanel\BrokerClient::$jobSubmitAvailable = true;
    $accepted = $render([], 'root', ['orm_action' => 'fleet.backup.jobs.submit',
        'request_id' => str_repeat('b', 32), 'issued_at' => '1764000000',
        'partial_results_possible' => '1']);
    $assert(\Orm\Cpanel\BrokerClient::$jobCalls === [['capabilities'], ['submit', str_repeat('b', 32), 1764000000]]
        && str_contains($accepted, 'The job was accepted')
        && str_contains($accepted, 'Check this job')
        && !str_contains($accepted, 'name="request_id"'),
        'accepted submit shows receipt and no second submit form');
    \Orm\Cpanel\BrokerClient::$jobReady = false;
    \Orm\Cpanel\BrokerClient::$jobCalls = [];
    $assert(str_contains($first, 'Recent-sample advisory:')
        && str_contains($first, 'Application connectivity: not checked.')
        && str_contains($first, 'Evidence: 0/4 checks'),
        'render unknown health evidence without a fabricated score');
    $assert(str_contains($first, 'Checked 1–4') && str_contains($first, 'Unverifiable states remain visible'), 'first page explains search coverage');
    $assert(str_contains($first, '2 match or have an unverifiable state')
        && str_contains($first, 'data-account="ormfixture1" data-state="running"')
        && str_contains($first, 'data-account="ormfixture3" data-state="unhealthy"'),
        'running filter includes a running row and an unverifiable row without claiming whole-fleet state totals');
    $assert(str_contains($first, 'id="orm-fleet-batch-create"')
        && str_contains($first, 'id="orm-fleet-batch-restore"')
        && str_contains($first, 'Each row shows snapshots retained for that account.')
        && str_contains($first, 'Per-account usage comes from the last root-owned metrics snapshot.'),
        'nonempty filtered page retains batch controls and row-specific guidance');
    $assert(str_contains($first, '?offset=4&amp;fleet_query=ormfixture&amp;fleet_state=running'), 'next page preserves filters');
    $assert(!str_contains($first, '>Previous page</a>'), 'first page omits previous link');
    $second = $render(['offset' => '4', 'fleet_query' => 'ormfixture', 'fleet_state' => 'running'], 'root');
    $assert(str_contains($second, 'Checked 5–8') && str_contains($second, '0 match or have an unverifiable state')
        && str_contains($second, 'If no rows appear, use Next page to continue checking.')
        && str_contains($second, 'No displayed accounts match the selected state on this scanned page.')
        && !str_contains($second, 'data-account="'),
        'empty filtered page reports scanned identities and keeps the continuation guidance');
    $assert(!str_contains($second, 'id="orm-fleet-batch-create"')
        && !str_contains($second, 'id="orm-fleet-batch-restore"')
        && !str_contains($second, 'Each row shows snapshots retained for that account.')
        && !str_contains($second, 'Per-account usage comes from the last root-owned metrics snapshot.')
        && str_contains($second, '<tbody id="orm-fleet-rows">'),
        'empty filtered page keeps the table while hiding row-only controls and guidance');
    $assert(str_contains($second, '?offset=0&amp;fleet_query=ormfixture&amp;fleet_state=running')
        && str_contains($second, '?offset=8&amp;fleet_query=ormfixture&amp;fleet_state=running'),
        'empty filtered page preserves both navigation directions and filters');
    $third = $render(['offset' => '8', 'fleet_query' => 'ormfixture', 'fleet_state' => 'running'], 'root');
    $assert(str_contains($third, 'Checked 9–9') && str_contains($third, 'data-account="ormfixture9" data-state="running"'),
        'final page recovers a matching row after an empty filtered page');
    $assert(str_contains($third, '?offset=4&amp;fleet_query=ormfixture&amp;fleet_state=running')
        && !str_contains($third, '>Next page</a>'), 'final page preserves backward filters and omits next');
    $allStates = $render(['offset' => '4', 'fleet_query' => 'ormfixture', 'fleet_state' => 'all'], 'root');
    $assert(!str_contains($allStates, 'No displayed accounts match the selected state on this scanned page.'),
        'unfiltered pages do not show the state-filter empty message');
    $invalidOffset = $render(['offset' => '999999', 'fleet_query' => 'ormfixture', 'fleet_state' => 'running'], 'root');
    $assert(str_contains($invalidOffset, 'Checked 1–4')
        && end(\Orm\Cpanel\BrokerClient::$calls) === [0, 'ormfixture', 'running'],
        'invalid page offset resets to the first bounded page without losing filters');
    $before = count(\Orm\Cpanel\BrokerClient::$calls);
    $invalid = $render(['fleet_query' => '<script>', 'fleet_state' => 'running'], 'root');
    $assert(count(\Orm\Cpanel\BrokerClient::$calls) === $before && !str_contains($invalid, 'value="<script>"')
        && str_contains($invalid, 'Enter up to 16 account-name'), 'invalid search is rejected before the broker');
    $invalidState = $render(['fleet_query' => 'ormfixture', 'fleet_state' => 'anything'], 'root');
    $assert(count(\Orm\Cpanel\BrokerClient::$calls) === $before
        && str_contains($invalidState, 'choose a valid state.'), 'unknown state filter is rejected before the broker');
    $render(['fleet_query' => 'ormfixture', 'fleet_state' => 'all'], 'reseller');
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
    $preview = $render([], 'root', [
        'orm_action' => 'fleet.support_export', 'username' => 'ormfixture', 'support_export_mode' => 'preview',
    ]);
    $assert(\Orm\Cpanel\BrokerClient::$supportCalls === ['ormfixture']
        && str_contains($preview, 'Support report preview for <code>ormfixture</code>'),
        'root can preview a selected account with explicit unavailable coverage');
    preg_match('/<section class="orm-support-report".*?<pre><code>(.*?)<\/code><\/pre>/s', $preview, $supportJson);
    $assert(isset($supportJson[1]) && !str_contains($supportJson[1], 'ormfixture')
        && !str_contains($supportJson[1], 'must-not-appear'),
        'preview JSON drops account identifiers and unexpected broker data');
    $render([], 'reseller', [
        'orm_action' => 'fleet.support_export', 'username' => 'ormfixture', 'support_export_mode' => 'preview',
    ]);
    $assert(\Orm\Cpanel\BrokerClient::$supportCalls === ['ormfixture'],
        'non-root WHM users cannot invoke support export');
    \Orm\Cpanel\BrokerClient::$supportPreviewEntry = true;
    $accountPage = $render([], 'root', [
        'orm_action' => 'fleet.support_export', 'username' => 'ormfixture', 'support_export_mode' => 'preview',
    ]);
    $assert(str_contains($accountPage, 'name="orm_action" value="fleet.support_export"')
        && str_contains($accountPage, 'Preview support JSON')
        && str_contains($accountPage, 'Download support JSON'),
        'show both explicit support actions in the selected account row');
    $assert(str_contains($accountPage, 'Support report preview for <code>ormfixture</code>'),
        'show the support preview alongside the account row');
    \Orm\Cpanel\BrokerClient::$healthPreview = true;
    $healthPage = $render([], 'root');
    $assert(str_contains($healthPage, '100/100 · 3/4 checks evaluated')
        && str_contains($healthPage, '33/100 · 3/4 checks evaluated')
        && str_contains($healthPage, 'recent sample (&lt;15 min)')
        && str_contains($healthPage, 'A sample may predate a restart or settings change; the current process generation is not verified.')
        && !str_contains($healthPage, 'Strong signals')
        && str_contains($healthPage, 'Cumulative hit ratio at least 50% after 100 lookups: unknown'),
        'keep coverage and generation limits inline with Redis and Valkey snapshot advisories');
    fwrite(STDOUT, "WHM fleet page render checks passed: {$checks}\n");
}
