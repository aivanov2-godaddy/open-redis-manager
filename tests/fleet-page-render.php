<?php
declare(strict_types=1);

// Render the actual WHM page with inert platform and broker doubles. This is
// not a cPanel integration test; it exercises GET navigation and escaping.
namespace Orm\Security {
    final class SessionRequestGuard {
        public static function rejectsMutation(array $server): bool { return false; }
        public static function allowsMutation(array $server): bool { return ($server['REQUEST_METHOD'] ?? '') === 'POST'; }
        public static function allowsWhmRead(array $server): bool { return false; }
    }
    final class WhmAcl { public static function allowsAdministrativeAccess(?string $user): bool { return $user === 'root'; } }
    final class WhmSecurityReport { public static function registerMaintenanceAdmissionShutdown(): bool { return true; } }
    final class WhmSecurityReportPolicyStore { public function load(): ?array { return null; } }
}
namespace Orm\Backend {
    final class BackendDiscovery { public function discover(): array { return ['status' => 'supported-platform', 'backends' => []]; } }
    final class BackendPolicyStore {
        public static ?string $mode = null;
        public function selectedMode(): ?string { return self::$mode; }
    }
    final class ProviderPolicyStore { public function load(): ?array { return null; } }
}
namespace Orm\Cpanel {
    final class BrokerClient {
        public static array $calls = [];
        public static array $historyCalls = [];
        public static array $settingsPreviewCalls = [];
        public static array $settingsApplyCalls = [];
        public static bool $historyAvailable = true;
        public static array $supportCalls = [];
        public static array $transportCalls = [];
        public static int $transportSampleAge = 0;
        public static array $transportOverrides = [];
        public static array $persistenceCalls = [];
        public static int $persistenceSampleAge = 0;
        public static bool $persistenceDrift = true;
        public static bool $supportPreviewEntry = false;
        public static bool $healthPreview = false;
        public static bool $partialHealthEvidence = false;
        public static array $jobCalls = [];
        public static bool $jobCapabilitiesAvailable = true;
        public static bool $jobHistoryAvailable = false;
        public static bool $jobReady = false;
        public static string $historyScenario = 'unresolved';
        public static int $outcomeTotal = 2;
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
            $jobs = [];
            $count = match (self::$historyScenario) {
                'empty' => 0, 'full' => 16, default => 1,
            };
            for ($i = 0; $i < $count; ++$i) {
                $counts = self::jobCounts();
                if (self::$historyScenario !== 'unresolved') {
                    $counts['unknown'] = $counts['cap_exceeded'] = 0;
                    $counts['completed'] = 2;
                }
                $jobs[] = ['job_id' => $i === 0 ? self::$jobId : sprintf('%032x', $i),
                    'state' => match (self::$historyScenario) {
                        'active' => 'running', 'unresolved' => 'unknown', default => 'partial',
                    }, 'created' => 1764000000, 'updated' => 1764000120, 'counts' => $counts];
            }
            return ['success' => true, 'version' => 1, 'total_jobs' => $count, 'truncated' => false, 'jobs' => $jobs];
        }
        public function fleetBackupJobStatus(?string $jobId = null, int $offset = 0): ?array {
            self::$jobCalls[] = ['status', $jobId, $offset];
            if (!self::$jobStatusAvailable) { return null; }
            $entries = [];
            for ($pos = $offset; $pos < min($offset + 16, self::$outcomeTotal); ++$pos) {
                $entries[] = ['name' => 'ormfixture' . ($pos + 1), 'state' => $pos === 1 ? 'unknown' : 'completed',
                    'reason' => $pos === 1 ? 'private_internal' : 'none'];
            }
            return ['success' => true, 'version' => 1, 'active' => false, 'job_id' => self::$jobId,
                'state' => self::$outcomeTotal === 0 ? 'complete' : 'unknown', 'created' => 1764000000, 'updated' => 1764000120,
                'counts' => self::$outcomeTotal === 0 ? array_fill_keys(array_keys(self::jobCounts()), 0) : self::jobCounts(), 'entries' => $entries, 'offset' => $offset,
                'next_offset' => $offset + 16 < self::$outcomeTotal ? $offset + 16 : null,
                'total_rows' => self::$outcomeTotal];
        }
        public function submitFleetBackupJob(string $requestId, int $issuedAt): ?array {
            self::$jobCalls[] = ['submit', $requestId, $issuedAt];
            return self::$jobSubmitAvailable
                ? ['success' => true, 'version' => 1, 'job_id' => self::$jobId, 'state' => 'queued'] : null;
        }
        public static array $maintenanceCalls = [];
        public static bool $maintenanceAvailable = true;
        public static ?string $maintenanceError = null;
        public function requestFleetPage(int $offset, ?string $query = null, ?string $state = null): ?array {
            self::$calls[] = [$offset, $query, $state];
            if (self::$healthPreview || self::$partialHealthEvidence) {
                $sampledAt = time() - 75;
                $usage = static fn(int $memory, int $clients): array => [
                    'state' => 'fresh', 'generation' => 'verified', 'sampled_at' => $sampledAt,
                    'memory_limit_bytes' => 16 * 1048576, 'memory_used_bytes' => $memory,
                    'client_limit' => 40, 'connected_clients' => $clients,
                    'keyspace_hits' => $clients === 12 ? 90 : 40,
                    'keyspace_misses' => $clients === 12 ? 10 : 60,
                ];
                if (self::$partialHealthEvidence) {
                    $current = $usage(8 * 1048576, 12);
                    $withoutCounters = $current;
                    unset($withoutCounters['keyspace_hits'], $withoutCounters['keyspace_misses']);
                    $legacy = $withoutCounters;
                    unset($legacy['generation']);
                    $row = static fn(string $name, string $state, array $sample): array => [
                        'username' => $name, 'backend' => 'redis', 'state' => $state,
                        'usage' => $sample, 'backups_available' => false, 'backups' => [], 'package_policy' => null,
                    ];
                    return ['entries' => [
                        $row('ormpartial', 'running', $withoutCounters),
                        $row('ormlegacy', 'running', $legacy),
                        $row('ormchanged', 'running', ['generation' => 'changed'] + $current),
                        $row('ormstopped', 'stopped', $current),
                    ], 'offset' => 0, 'total' => 4, 'success' => true, 'version' => 1];
                }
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
        public function requestFleetTransportStatus(string $username): ?array {
            self::$transportCalls[] = $username;
            return self::$transportOverrides + [
                'backend' => 'valkey', 'config_auth' => 'enabled',
                'config_socket' => 'private_unix', 'config_plaintext_port' => 'disabled',
                'live_auth' => 'enabled', 'live_socket' => 'responding',
                'live_plaintext_port' => 'disabled', 'live_tls_port' => 'disabled',
                'sampled_at' => time() - self::$transportSampleAge,
                'service_state' => 'running', 'success' => true,
                'username' => $username, 'version' => 1,
            ];
        }
        public function requestFleetPersistenceStatus(string $username): ?array {
            self::$persistenceCalls[] = $username;
            return [
                'backend' => 'valkey', 'live_aof' => self::$persistenceDrift ? 'changed' : 'matched', 'live_databases' => 'matched',
                'live_scheduled_rdb' => 'matched', 'sampled_at' => time() - self::$persistenceSampleAge,
                'saved_databases' => 8, 'service_state' => 'running', 'success' => true,
                'username' => $username, 'version' => 1,
            ];
        }
        public function previewFleetSettings(string $username): ?array {
            self::$settingsPreviewCalls[] = $username;
            if ($username !== 'ormfixture1') { return null; }
            return [
                'backend' => 'valkey', 'config' => ['memory_mib' => 48, 'maxmemory_policy' => 'allkeys-lru', 'maxclients' => 50, 'timeout' => 0],
                'limits' => ['enabled' => true, 'max_clients' => 100, 'max_memory_mib' => 64, 'mode' => 'enforce'],
                'preset' => 'generic', 'revision' => str_repeat('a', 64), 'state' => 'running',
                'success' => true, 'username' => $username, 'version' => 1,
            ];
        }
        public function applyFleetSettings(string $username, string $revision, array $settings): ?array {
            self::$settingsApplyCalls[] = [$username, $revision, $settings];
            if ($revision !== str_repeat('a', 64)) {
                return ['action' => 'instance.configure', 'audit_logged' => true,
                    'error' => 'stale_request', 'success' => false, 'username' => $username, 'version' => 1];
            }
            return ['action' => 'instance.configure', 'audit_logged' => true,
                'config' => $settings, 'state' => 'running', 'success' => true,
                'username' => $username, 'version' => 1];
        }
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
        public function requestFleetMaintenance(string $action, ?string $jobId = null, ?int $afterScanned = null): ?array {
            self::$maintenanceCalls[] = [$action, $jobId, $afterScanned];
            if (!self::$maintenanceAvailable || ($action === 'next' && $afterScanned !== 1)) { return null; }
            if (self::$maintenanceError !== null) {
                return ['success' => false, 'error' => self::$maintenanceError, 'version' => 1];
            }
            if ($action === 'cancel') { return ['cancelled' => true, 'success' => true, 'version' => 1]; }
            $counts = array_fill_keys([
                'identity_unavailable', 'manifest_unavailable', 'service_unavailable',
                'service_failed', 'service_stopped', 'service_transitioning',
                'metrics_stale', 'metrics_unavailable', 'service_running', 'scan_unavailable',
            ], 0);
            $counts['service_stopped'] = $action === 'start' ? 1 : 2;
            return [
                'audit_logged' => true, 'counts' => $counts,
                'coverage' => $action === 'start' ? 'partial' : 'complete',
                'entries' => [[
                    'username' => 'ormfixture', 'backend' => 'redis', 'state' => 'stopped',
                    'metrics_coverage' => 'unknown', 'finding' => 'service_stopped',
                ]],
                'job_id' => str_repeat('a', 32), 'remaining' => $action === 'start' ? 1 : 0,
                'scanned' => $action === 'start' ? 1 : 2, 'success' => true,
                'total' => 2, 'version' => 1,
            ];
        }
        public function scanFleetRecovery(string $username): ?array {
            return [
                'success' => true, 'username' => $username, 'finding' => 'service_stopped',
                'repair' => 'start', 'state' => 'stopped', 'audit_logged' => true, 'version' => 1,
            ];
        }
    }
}
namespace {
    require dirname(__DIR__) . '/src/Orm/Backend/PersistenceChangePreview.php';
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
        echo '</div><p>These synthetic snapshots contain sufficient hit and miss counters. Other accounts and EA Podman containers are outside this preview.</p></main></body></html>', "\n";
        exit(0);
    }

    if (($argv[1] ?? null) === '--transport-preview') {
        $page = $render([], 'root', [
            'orm_action' => 'fleet.transport.status', 'username' => 'ormfixture',
        ]);
        if (preg_match('/<style>.*?<\/style>/s', $page, $styles) !== 1
            || preg_match('/<section class="orm-transport-status".*?<\/section>/s', $page, $card) !== 1) {
            throw new RuntimeException('Cannot extract WHM transport-status preview');
        }
        echo '<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>ORM WHM transport status synthetic preview</title>';
        echo $styles[0];
        echo '<style>body{margin:0;padding:clamp(12px,3vw,40px);background:#eef2f6;color:#182230;font:16px/1.5 system-ui,-apple-system,"Segoe UI",sans-serif}.orm-transport-status{margin:0 auto}.orm-preview-label{max-width:1200px;margin:0 auto 12px;color:#526071;font-size:12px;font-weight:700;letter-spacing:.06em;text-transform:uppercase}</style></head><body>';
        $snapshot = preg_replace('/<time datetime="[^"]+">[^<]+<\/time>/',
            '<time datetime="2026-01-15T12:00:00Z">2026-01-15 12:00:00 UTC</time>', $card[0], 1);
        echo '<p class="orm-preview-label">Open Redis Manager · synthetic WHM transport preview</p>', $snapshot, '</body></html>', "\n";
        exit(0);
    }

    if (($argv[1] ?? null) === '--settings-preview') {
        $page = $render([], 'root', ['orm_action' => 'fleet.settings.preview', 'username' => 'ormfixture1']);
        if (preg_match('/<style>.*?<\/style>/s', $page, $styles) !== 1
            || preg_match('/<details class="orm-fleet-settings" open>.*?<\/details>/s', $page, $settingsCard) !== 1) {
            throw new RuntimeException('Cannot extract WHM account settings preview');
        }
        echo '<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>ORM account settings preview</title>';
        echo $styles[0];
        echo '<style>body{margin:0;padding:44px;background:#eef2f6;font-family:system-ui,-apple-system,"Segoe UI",sans-serif;color:#172536}main{max-width:520px;margin:0 auto}.orm-fleet-settings{width:100%;margin-top:22px;padding:20px;background:#fff;box-shadow:0 10px 30px #17253612}.orm-preview-label{color:#667085;font-size:12px;font-weight:700;letter-spacing:.08em;text-transform:uppercase}h1{font-size:28px;margin:10px 0 7px}.orm-preview-note{color:#526071;font-size:14px;line-height:1.5;margin:0}</style></head><body><main>';
        echo '<p class="orm-preview-label">Open Redis Manager · synthetic WHM preview</p><h1>Settings for ormfixture1</h1><p class="orm-preview-note">Verified ORM-managed direct Valkey instance. Preview values and package limits are synthetic.</p>';
        echo $settingsCard[0], '</main></body></html>';
        exit(0);
    }

    if (($argv[1] ?? null) === '--maintenance-preview') {
        $page = $render([], 'root', ['orm_action' => 'fleet.maintenance.start']);
        if (preg_match('/<style>.*?<\/style>/s', $page, $styles) !== 1
            || preg_match('/<section class="orm-fleet-history" aria-labelledby="orm-fleet-maintenance-title">.*?<\/section>/s', $page, $card) !== 1) {
            throw new RuntimeException('Cannot extract fleet maintenance preview');
        }
        echo '<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>ORM fleet maintenance synthetic preview</title>';
        echo $styles[0];
        echo '<style>body{margin:0;padding:32px;background:#eef2f6;color:#182230;font:15px/1.5 system-ui,-apple-system,"Segoe UI",sans-serif}.orm-fleet-history{margin:0 auto}.orm-fleet-history table{width:100%;border-collapse:collapse;margin:12px 0 18px}.orm-fleet-history th,.orm-fleet-history td{padding:9px 12px;border-bottom:1px solid #e1e7ee;text-align:left;vertical-align:top}.orm-fleet-history thead{background:#f5f8fc}.orm-fleet-actions{display:flex;flex-wrap:wrap;gap:10px}.orm-fleet-actions button,button{padding:8px 13px;border:1px solid #b42318;border-radius:7px;background:#b42318;color:#fff;font:650 14px system-ui}.orm-preview-label{max-width:1200px;margin:0 auto 12px;color:#526071;font-size:12px;font-weight:700;letter-spacing:.06em;text-transform:uppercase}</style></head><body>';
        echo '<p class="orm-preview-label">Open Redis Manager · synthetic fleet maintenance preview</p>', $card[0], '</body></html>', "\n";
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
    \Orm\Cpanel\BrokerClient::$outcomeTotal = 33;
    foreach ([0 => '1–16', 16 => '17–32', 32 => '33–33', 10000 => 'past the last account'] as $offset => $range) {
        $outcomes = $render([], 'root', ['orm_action' => 'fleet.backup.jobs.status',
            'job_id' => \Orm\Cpanel\BrokerClient::$jobId, 'job_offset' => (string) $offset]);
        $assert(str_contains($outcomes, $range)
            && str_contains($outcomes, 'Previous account outcomes') === ($offset > 0 && $offset < 33)
            && str_contains($outcomes, 'Next account outcomes') === ($offset < 32)
            && str_contains($outcomes, 'First account outcomes') === ($offset > 16)
            && preg_match('/name="job_offset" value="' . $offset . '">\s*<button type="submit">Refresh job status/', $outcomes) === 1
            && ($offset === 0 || $offset >= 33 || preg_match('/name="job_offset" value="' . max(0, $offset - 16) . '">\s*<button type="submit">Previous account outcomes/', $outcomes) === 1)
            && str_contains($outcomes, 'Refresh job status')
            && !str_contains($outcomes, 'name="request_id"'), 'bounded outcome controls for offset ' . $offset);
    }
    \Orm\Cpanel\BrokerClient::$outcomeTotal = 0;
    $emptyJob = $render([], 'root', ['orm_action' => 'fleet.backup.jobs.status',
        'job_id' => \Orm\Cpanel\BrokerClient::$jobId, 'job_offset' => '0']);
    $assert(str_contains($emptyJob, 'This job produced no account backups')
        && !str_contains($emptyJob, 'Every sealed eligible account')
        && str_contains($emptyJob, 'No sealed account outcomes') && !str_contains($emptyJob, 'Next account outcomes'),
        'empty inventory does not imply a successful job');
    \Orm\Cpanel\BrokerClient::$outcomeTotal = 2;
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
    foreach (['unresolved' => 'Unresolved backup coverage', 'active' => 'fleet backup job is active',
        'full' => 'Backup history is full'] as $scenario => $notice) {
        \Orm\Cpanel\BrokerClient::$historyScenario = $scenario;
        $blocked = $render([], 'root', ['orm_action' => 'fleet.backup.jobs.history']);
        $assert(str_contains($blocked, $notice) && !str_contains($blocked, 'name="request_id"'),
            'prevent a fresh form for blocked history ' . $scenario);
    }
    \Orm\Cpanel\BrokerClient::$jobHistoryAvailable = false;
    $missingHistory = $render([], 'root', ['orm_action' => 'fleet.backup.jobs.history']);
    $assert(!str_contains($missingHistory, 'name="request_id"'), 'unverified history cannot mint a new request');
    \Orm\Cpanel\BrokerClient::$jobHistoryAvailable = true;
    \Orm\Cpanel\BrokerClient::$historyScenario = 'empty';
    $freshQueue = $render([], 'root', ['orm_action' => 'fleet.backup.jobs.history']);
    $assert(str_contains($freshQueue, 'No retained jobs were found')
        && preg_match('/name="request_id" value="[a-f0-9]{32}"/', $freshQueue) === 1,
        'verified empty history and a ready worker admit the first confirmation form');
    \Orm\Cpanel\BrokerClient::$jobReady = false;
    $inertQueue = $render([], 'root', ['orm_action' => 'fleet.backup.jobs.history']);
    $assert(str_contains($inertQueue, 'No retained jobs were found')
        && !str_contains($inertQueue, 'name="request_id"'), 'empty history alone cannot enable submission');
    \Orm\Cpanel\BrokerClient::$jobReady = true;
    \Orm\Cpanel\BrokerClient::$historyScenario = 'settled';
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
    $transport = $render([], 'root', [
        'orm_action' => 'fleet.transport.status', 'username' => 'ormfixture',
    ]);
    $assert(\Orm\Cpanel\BrokerClient::$transportCalls === ['ormfixture']
        && str_contains($transport, 'Direct-instance transport and AUTH status')
        && str_contains($transport, 'Valkey')
        && str_contains($transport, 'reported zero for both plaintext and TLS ports')
        && str_contains($transport, 'TLS TCP port</th><td>No TLS port directive</td><td>Socket endpoint reports tls-port 0</td>')
        && !str_contains($transport, 'No CSF or host firewall change')
        && str_contains($transport, 'EA Podman Redis/Valkey transport and AUTH are <strong>not assessed</strong>'),
        'render one root-only direct-instance status with separate EA Podman coverage');
    $assert(!str_contains($transport, 'redis.sock') && !str_contains($transport, 'requirepass')
        && !str_contains($transport, 'must-not-appear'),
        'do not render a socket path or secret in transport status');
    foreach ([
        ['live_tls_port', 'unexpected', 'Unexpected nonzero TLS port'],
        ['live_plaintext_port', 'unexpected', 'Unexpected nonzero plaintext port'],
        ['live_socket', 'unexpected', 'Unexpected path'],
        ['live_auth', 'disabled', 'Unauthenticated PING accepted'],
        ['live_tls_port', 'unknown', 'TLS port directive</td><td>Unknown'],
        ['live_plaintext_port', 'unknown', 'Disabled (port 0)</td><td>Unknown'],
        ['live_auth', 'unknown', 'AUTH</th><td>enabled</td><td>Unknown'],
    ] as [$field, $value, $detail]) {
        \Orm\Cpanel\BrokerClient::$transportOverrides = [$field => $value];
        if ($field === 'live_auth' && $value === 'unknown') {
            \Orm\Cpanel\BrokerClient::$transportOverrides['live_socket'] = 'configured';
        }
        $variant = $render([], 'root', ['orm_action' => 'fleet.transport.status', 'username' => 'ormfixture']);
        $warning = $value === 'unknown' ? 'evidence is incomplete' : 'Unexpected transport or AUTH setting';
        $assert(str_contains($variant, $detail) && str_contains($variant, $warning)
            && !str_contains($variant, 'reported zero for both'), "show the correct warning for $field $value");
    }
    \Orm\Cpanel\BrokerClient::$transportOverrides = [
        'service_state' => 'stopped', 'live_plaintext_port' => 'unknown', 'live_tls_port' => 'unknown',
        'live_auth' => 'unknown', 'live_socket' => 'unknown',
    ];
    $stopped = $render([], 'root', ['orm_action' => 'fleet.transport.status', 'username' => 'ormfixture']);
    $assert(str_contains($stopped, 'Service: <strong>stopped') && str_contains($stopped, 'evidence is incomplete')
        && !str_contains($stopped, 'Socket endpoint reports'), 'a stopped service has no runtime listener evidence');
    \Orm\Cpanel\BrokerClient::$transportOverrides = [];
    \Orm\Cpanel\BrokerClient::$transportSampleAge = 61;
    $staleTransport = $render([], 'root', [
        'orm_action' => 'fleet.transport.status', 'username' => 'ormfixture',
    ]);
    $assert(str_contains($staleTransport, 'observation aged out')
        && !str_contains($staleTransport, 'Socket endpoint reports port 0'),
        'a status that ages out while the WHM page renders is not presented as current');
    \Orm\Cpanel\BrokerClient::$transportSampleAge = 0;
    $beforeDenied = \Orm\Cpanel\BrokerClient::$transportCalls;
    $render([], 'root', ['orm_action' => 'fleet.transport.status', 'username' => '../root']);
    $render([], 'reseller', ['orm_action' => 'fleet.transport.status', 'username' => 'ormfixture']);
    $assert(\Orm\Cpanel\BrokerClient::$transportCalls === $beforeDenied,
        'invalid names and non-root WHM users cannot invoke transport inspection');
    $persistence = $render([], 'root', [
        'orm_action' => 'fleet.persistence.status', 'username' => 'ormfixture',
    ]);
    $assert(\Orm\Cpanel\BrokerClient::$persistenceCalls === ['ormfixture']
        && str_contains($persistence, 'Direct-instance database and persistence status')
        && str_contains($persistence, 'Differs from saved count') === false
        && str_contains($persistence, 'Enabled at runtime')
        && str_contains($persistence, "Runtime settings differ from ORM's saved configuration")
        && str_contains($persistence, 'EA Podman containers are outside this check')
        && !str_contains($persistence, 'redis.sock'),
        'show a bounded root-only read-only persistence observation with drift warning');
    \Orm\Cpanel\BrokerClient::$persistenceSampleAge = 61;
    $agedPersistence = $render([], 'root', [
        'orm_action' => 'fleet.persistence.status', 'username' => 'ormfixture',
    ]);
    $assert(str_contains($agedPersistence, 'observation aged out')
        && !str_contains($agedPersistence, 'Enabled at runtime'),
        'hide a persistence observation that aged out before render');
    \Orm\Cpanel\BrokerClient::$persistenceSampleAge = 0;
    $render([], 'root', ['orm_action' => 'fleet.persistence.status', 'username' => '../root']);
    $render([], 'reseller', ['orm_action' => 'fleet.persistence.status', 'username' => 'ormfixture']);
    $assert(\Orm\Cpanel\BrokerClient::$persistenceCalls === ['ormfixture', 'ormfixture'],
        'invalid names and non-root WHM users cannot inspect persistence settings');
    $now = time();
    $sample = ['success' => true, 'backend' => 'redis', 'service_state' => 'running',
        'saved_databases' => 8, 'sampled_at' => $now, 'live_databases' => 'matched',
        'live_scheduled_rdb' => 'matched', 'live_aof' => 'matched'];
    foreach (['1' => 'decrease', '8' => 'unchanged', '16' => 'increase'] as $target => $direction) {
        $plan = \Orm\Backend\PersistenceChangePreview::databaseCount($sample, (string) $target, $now);
        $assert(($plan['direction'] ?? null) === $direction, 'classify database-count impact');
    }
    foreach ([[-1, 'none_observed'], [3, 'none_observed'], [4, 'populated'], [7, 'populated'], [8, 'unknown']] as [$highest, $expected]) {
        $withOccupancy = $sample + ['highest_populated_database' => $highest];
        $assert((\Orm\Backend\PersistenceChangePreview::databaseCount($withOccupancy, '4', $now)['occupancy'] ?? null) === $expected,
            'Classify sampled occupancy without authorizing a decrease.');
    }
    $assert(\Orm\Backend\PersistenceChangePreview::databaseCount($sample, '4', $now)['occupancy'] === 'unknown',
        'Missing occupancy remains unknown.');
    $limited = $sample + ['policy_max_databases' => 4, 'policy_mode' => 'enforce'];
    $assert(\Orm\Backend\PersistenceChangePreview::databaseCount($limited, '8', $now)['policy']['exceeds'] === true
        && \Orm\Backend\PersistenceChangePreview::databaseCount($limited, '4', $now)['policy']['exceeds'] === false
        && \Orm\Backend\PersistenceChangePreview::databaseCount($sample, '4', $now)['policy'] === null,
        'compare proposed counts with verified provider ceiling and preserve unknown policy');
    foreach (['0', '17', '01', '-1', '1e1', ' 2'] as $target) {
        $assert(\Orm\Backend\PersistenceChangePreview::databaseCount($sample, $target, $now) === null,
            'reject invalid proposed database counts');
    }
    $stale = $sample;
    $stale['sampled_at'] = $now - 61;
    $drift = $sample;
    $drift['live_aof'] = 'unknown';
    $assert(\Orm\Backend\PersistenceChangePreview::databaseCount($stale, '4', $now) === null
        && \Orm\Backend\PersistenceChangePreview::databaseCount($drift, '4', $now) === null,
        'reject stale or incomplete persistence observations');
    \Orm\Cpanel\BrokerClient::$persistenceDrift = false;
    $preview = $render([], 'root', ['orm_action' => 'fleet.persistence.status',
        'username' => 'ormfixture', 'target_databases' => '4']);
    $assert(str_contains($preview, 'Removing database indexes can discard data')
        && str_contains($preview, 'This preview makes no changes'), 'render read-only database impact');
    foreach (['none', 'rdb', 'aof', 'both'] as $mode) {
        $modePlan = \Orm\Backend\PersistenceChangePreview::persistenceMode($sample, $mode, $now);
        $assert(($modePlan['mode'] ?? null) === $mode && !empty($modePlan['consequence']), 'classify persistence scenario');
    }
    $assert(\Orm\Backend\PersistenceChangePreview::persistenceMode($stale, 'aof', $now) === null
        && \Orm\Backend\PersistenceChangePreview::persistenceMode($drift, 'rdb', $now) === null
        && \Orm\Backend\PersistenceChangePreview::persistenceMode($sample, 'invalid', $now) === null,
        'reject stale, drifted and unknown persistence scenarios');
    $modePreview = $render([], 'root', ['orm_action' => 'fleet.persistence.status',
        'username' => 'ormfixture', 'target_persistence_mode' => 'aof']);
    $assert(str_contains($modePreview, 'AOF requires an explicit fsync policy')
        && str_contains($modePreview, 'This advisory makes no changes'), 'render read-only persistence impact');
    \Orm\Cpanel\BrokerClient::$persistenceDrift = true;
    $beforeCalls = \Orm\Cpanel\BrokerClient::$persistenceCalls;
    $render([], 'root', ['orm_action' => 'fleet.persistence.status', 'username' => 'ormfixture', 'target_databases' => '17']);
    $render([], 'reseller', ['orm_action' => 'fleet.persistence.status', 'username' => 'ormfixture', 'target_databases' => '4']);
    $assert(\Orm\Cpanel\BrokerClient::$persistenceCalls === $beforeCalls,
        'invalid proposals and non-root users cannot inspect a preview');
    $settingsGet = $render([], 'root');
    $assert(substr_count($settingsGet, '<summary>Account settings</summary>') === 1
        && str_contains($settingsGet, 'Inspect current settings')
        && !str_contains($settingsGet, 'name="revision"'),
        'GET shows settings only for a verified direct instance and no unverified edit form');
    $settingsPreview = $render([], 'root', ['orm_action' => 'fleet.settings.preview', 'username' => 'ormfixture1']);
    $assert(\Orm\Cpanel\BrokerClient::$settingsPreviewCalls === ['ormfixture1']
        && str_contains($settingsPreview, 'name="revision" value="' . str_repeat('a', 64) . '"')
        && str_contains($settingsPreview, 'Package ceiling: 64 MiB and 100 clients')
        && str_contains($settingsPreview, 'Reducing memory can evict cached keys')
        && str_contains($settingsPreview, 'name="confirm_settings" value="1" required'),
        'root preview renders verified values, current caps, and explicit live-change confirmation');
    $render([], 'root', ['orm_action' => 'fleet.settings.preview', 'username' => 'other']);
    $assert(\Orm\Cpanel\BrokerClient::$settingsPreviewCalls === ['ormfixture1'],
        'hidden account name cannot inspect outside the verified fleet page');
    $settingsPost = ['orm_action' => 'fleet.settings.apply', 'username' => 'ormfixture1',
        'revision' => str_repeat('a', 64), 'memory_mib' => '48', 'maxmemory_policy' => 'allkeys-lru',
        'maxclients' => '50', 'timeout' => '0'];
    $missingConfirmation = $render([], 'root', $settingsPost);
    $assert(str_contains($missingConfirmation, 'confirm the change')
        && \Orm\Cpanel\BrokerClient::$settingsApplyCalls === [],
        'server rejects settings POST without the explicit confirmation checkbox');
    $settingsPost['confirm_settings'] = '1';
    $successSettings = $render([], 'root', $settingsPost);
    $assert(str_contains($successSettings, 'Settings for ormfixture1 were verified and saved.')
        && count(\Orm\Cpanel\BrokerClient::$settingsApplyCalls) === 1,
        'root settings POST reports verified apply receipt');
    $settingsPost['revision'] = str_repeat('b', 64);
    $staleSettings = $render([], 'root', $settingsPost);
    $assert(str_contains($staleSettings, 'Inspect again before saving.')
        && count(\Orm\Cpanel\BrokerClient::$settingsApplyCalls) === 2,
        'stale settings POST explains why another preview is required');
    $render([], 'reseller', $settingsPost);
    $assert(count(\Orm\Cpanel\BrokerClient::$settingsApplyCalls) === 2,
        'non-root WHM POST cannot invoke settings apply');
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
        && str_contains($preview, 'cannot be matched to the current service and configuration')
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
    $scan = $render([], 'root', ['orm_action' => 'fleet.maintenance.start']);
    $assert(\Orm\Cpanel\BrokerClient::$maintenanceCalls === [['start', null, null]]
        && str_contains($scan, 'partial coverage') && str_contains($scan, 'Scan next page')
        && str_contains($scan, 'name="maintenance_after_scanned" value="1"')
        && str_contains($scan, 'Scan this account'), 'root sees bounded scan progress and one-account follow-up');
    preg_match('/href="data:application\/json;base64,([A-Za-z0-9+\/=]+)"/', $scan, $exportMatch);
    $export = isset($exportMatch[1]) ? base64_decode($exportMatch[1], true) : false;
    $assert(is_string($export) && str_contains($export, '"coverage": "partial"')
        && !str_contains($export, 'ormfixture') && !str_contains($export, 'job_id'),
        'downloadable maintenance JSON contains only aggregate coverage and counts');
    $nextPost = [
        'orm_action' => 'fleet.maintenance.next', 'maintenance_job_id' => str_repeat('a', 32),
        'maintenance_after_scanned' => '1',
    ];
    foreach ([null, 'rate_limited', 'operation_in_progress'] as $error) {
        \Orm\Cpanel\BrokerClient::$maintenanceAvailable = $error !== null;
        \Orm\Cpanel\BrokerClient::$maintenanceError = $error;
        $beforeRetry = count(\Orm\Cpanel\BrokerClient::$maintenanceCalls);
        $interrupted = $render([], 'root', $nextPost);
        $assert(array_slice(\Orm\Cpanel\BrokerClient::$maintenanceCalls, $beforeRetry) === [
            ['next', $nextPost['maintenance_job_id'], 1],
        ], 'a transient failure never advances automatically or starts a replacement job');
        $assert(preg_match('~<form method="post">\s*<input type="hidden" name="orm_action" value="fleet\.maintenance\.next">\s*'
            . '<input type="hidden" name="maintenance_job_id" value="([a-f0-9]{32})">\s*'
            . '<input type="hidden" name="maintenance_after_scanned" value="([0-9]+)">\s*'
            . '<button type="submit">Retry next page</button>\s*</form>~', $interrupted, $retryForm) === 1
            && $retryForm[1] === $nextPost['maintenance_job_id'] && $retryForm[2] === '1',
            'offer an explicit POST retry bound to the exact original job and cursor');
        $assert(!str_contains($interrupted, 'Download counts-only JSON')
            && !str_contains($interrupted, 'Scan this account')
            && !str_contains($interrupted, 'Cancel scan')
            && substr_count($interrupted, $nextPost['maintenance_job_id']) === 1,
            'a retry discloses only the hidden cursor and job without stale rows, counts or exports');
    }
    foreach (['job_expired', 'inventory_changed', 'job_unavailable', 'not_authorized', 'invalid_request',
        'audit_unavailable', 'operation_failed'] as $error) {
        \Orm\Cpanel\BrokerClient::$maintenanceError = $error;
        $rejected = $render([], 'root', $nextPost);
        $assert(!str_contains($rejected, 'Retry next page') && !str_contains($rejected, $nextPost['maintenance_job_id']),
            'do not offer replay for a terminal scan rejection');
    }
    \Orm\Cpanel\BrokerClient::$maintenanceError = null;
    $next = $render([], 'root', $nextPost);
    $assert(end(\Orm\Cpanel\BrokerClient::$maintenanceCalls) === ['next', str_repeat('a', 32), 1]
        && str_contains($next, 'complete coverage') && !str_contains($next, 'Scan next page')
        && !str_contains($next, 'Retry next page'),
        'resume uses the bound job ID and cursor to render completed coverage');
    $invalidCursor = $render([], 'root', [
        'orm_action' => 'fleet.maintenance.next', 'maintenance_job_id' => str_repeat('a', 32),
        'maintenance_after_scanned' => '01',
    ]);
    $assert(end(\Orm\Cpanel\BrokerClient::$maintenanceCalls) === ['next', str_repeat('a', 32), null]
        && str_contains($invalidCursor, 'response could not be verified') && !str_contains($invalidCursor, 'Retry next page'),
        'malformed POST cursor cannot produce a maintenance page');
    $countBefore = count(\Orm\Cpanel\BrokerClient::$maintenanceCalls);
    $render([], 'reseller', ['orm_action' => 'fleet.maintenance.start']);
    $assert(count(\Orm\Cpanel\BrokerClient::$maintenanceCalls) === $countBefore,
        'non-root WHM user cannot invoke fleet maintenance');
    \Orm\Cpanel\BrokerClient::$maintenanceAvailable = false;
    $laterJob = str_repeat('6f', 16);
    $lostPage = $render([], 'root', array_replace($nextPost, [
        'maintenance_job_id' => $laterJob, 'maintenance_after_scanned' => '32',
    ]));
    $assert(str_contains($lostPage, 'name="maintenance_job_id" value="' . $laterJob . '"')
        && str_contains($lostPage, 'name="maintenance_after_scanned" value="32"')
        && str_contains($lostPage, 'Retry next page'), 'a lost later page keeps its own cursor instead of resetting to page one');
    foreach ([
        ['maintenance_job_id' => 'bad"><script>'],
        ['maintenance_job_id' => []],
        ['maintenance_after_scanned' => ['1']],
        ['maintenance_after_scanned' => '0'],
        ['maintenance_after_scanned' => '10000'],
        ['orm_action' => 'fleet.maintenance.cancel'],
    ] as $invalidFields) {
        $unverified = $render([], 'root', array_replace($nextPost, $invalidFields));
        $assert(!str_contains($unverified, 'Retry next page') && !str_contains($unverified, 'bad"><script>')
            && !str_contains($unverified, 'name="maintenance_job_id"'),
            'do not reflect invalid or non-resumable fields into retry controls');
    }
    $countBefore = count(\Orm\Cpanel\BrokerClient::$maintenanceCalls);
    $deniedNext = $render([], 'reseller', $nextPost);
    $getNext = $render($nextPost, 'root');
    $assert(count(\Orm\Cpanel\BrokerClient::$maintenanceCalls) === $countBefore
        && !str_contains($deniedNext . $getNext, 'Retry next page'),
        'GET and non-root requests never invoke a retry or disclose retry controls');
    $oldBroker = $render([], 'root', ['orm_action' => 'fleet.maintenance.start']);
    $assert(str_contains($oldBroker, 'broker may be unavailable or older')
        && !str_contains($oldBroker, 'Download counts-only JSON') && !str_contains($oldBroker, 'Retry next page'),
        'older broker produces an unavailable message without false scan data');
    \Orm\Cpanel\BrokerClient::$maintenanceAvailable = true;
    $recovery = $render([], 'root', [
        'orm_action' => 'fleet.recovery.scan', 'username' => 'ormfixture1',
    ]);
    preg_match_all('/<form\b[^>]*>.*?<\/form>/s', $recovery, $recoveryForms);
    $repairForms = array_values(array_filter($recoveryForms[0] ?? [],
        static fn (string $form): bool => str_contains($form, 'value="fleet.recovery.repair"')));
    $assert(count($repairForms) === 2, 'fresh recovery result renders both repair entry points');
    $assert(count(array_filter($repairForms, static fn (string $form): bool =>
        str_contains($form, 'name="confirm_repair" value="1" required')
        && str_contains($form, 'one-account repair')
        && str_contains($form, 'name="username" value="ormfixture1"')
    )) === 2, 'both repair forms submit the named required confirmation for the scanned account');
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
    $assert(str_contains($healthPage, '100/100 · 4/4 checks evaluated')
        && str_contains($healthPage, '25/100 · 4/4 checks evaluated')
        && str_contains($healthPage, 'The hit ratio requires at least 100 lookups.')
        && str_contains($healthPage, 'the hit ratio stays unknown')
        && !str_contains($healthPage, 'do not include hit/miss counters')
        && str_contains($healthPage, 'recent verified sample (up to 15 min)')
        && str_contains($healthPage, 'Service and configuration generation:')
        && str_contains($healthPage, 'matched to this sample')
        && !str_contains($healthPage, 'Strong signals')
        && str_contains($healthPage, 'Cumulative hit ratio at least 50% after 100 lookups: fail'),
        'keep coverage and generation limits inline with Redis and Valkey snapshot advisories');
    \Orm\Cpanel\BrokerClient::$healthPreview = false;
    \Orm\Cpanel\BrokerClient::$partialHealthEvidence = true;
    $partialPage = $render([], 'root');
    $assert(str_contains($partialPage, '100/100 · 3/4 checks evaluated')
        && str_contains($partialPage, 'Cumulative hit ratio at least 50% after 100 lookups: unknown')
        && substr_count($partialPage, '/100 · ') === 1,
        'score the counter-free sample only when the running service and generation are verified');
    $assert(substr_count($partialPage, 'Evidence: 1/4 checks') === 2
        && str_contains($partialPage, 'changed since this sample')
        && str_contains($partialPage, 'This sample has no verified service invocation')
        && substr_count($partialPage, 'recent verified sample (up to 15 min)') === 1,
        'withhold the score for missing or changed generations and for a stopped service');
    $assert(str_contains($partialPage, 'Service: stopped.')
        && str_contains($partialPage, 'historical sample only')
        && str_contains($partialPage, 'Evidence: 0/4 checks')
        && str_contains($partialPage, 'Cache service is stopped'),
        'identify stopped service and withhold current metric guidance even for a recent sample');
    \Orm\Cpanel\BrokerClient::$partialHealthEvidence = false;
    \Orm\Backend\BackendPolicyStore::$mode = 'auto';
    $autoPage = $render([], 'root');
    $assert(str_contains($autoPage, 'Auto-detect is selected, but no host/package row has been validated')
        && str_contains($autoPage, 'New native instances are blocked')
        && !str_contains($autoPage, '<option value="auto"'),
        'show a blocked Auto-detect policy without offering an unsupported mode for selection');
    \Orm\Backend\BackendPolicyStore::$mode = null;
    fwrite(STDOUT, "WHM fleet page render checks passed: {$checks}\n");
}
