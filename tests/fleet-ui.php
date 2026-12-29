<?php
declare(strict_types=1);

$checks = 0;
$assert = static function (bool $condition, string $message) use (&$checks): void {
    ++$checks;
    if (!$condition) {
        fwrite(STDERR, "FAIL: {$message}\n");
        exit(1);
    }
};
$whm = file_get_contents(dirname(__DIR__) . '/packaging/whm/cgi/addon_open_redis_manager.php');
$cpanel = file_get_contents(dirname(__DIR__) . '/packaging/cpanel/files/orm/index.live.php');
$securityReport = file_get_contents(dirname(__DIR__) . '/src/Orm/Security/WhmSecurityReport.php');
$assert(is_string($whm) && is_string($cpanel) && is_string($securityReport),
    'read the installed WHM and cPanel interfaces and their report admission helper');
$assert(str_contains($whm, "requestFleetSummary()") && str_contains($whm, "'fleet.summary'"),
    'request fleet aggregates only through the root WHM POST action');
$assert(str_contains($whm, 'Managed ORM accounts') && str_contains($whm, "\$fleetSummary['backend_counts']")
    && str_contains($whm, 'Load root fleet summary') && str_contains($whm, 'Root-only aggregate'),
    'show backend-specific managed account counts only from a loaded root fleet summary');
$assert(str_contains($whm, "'security.policy.update'")
    && str_contains($whm, 'WhmSecurityReportPolicyStore')
    && str_contains($whm, 'Configure report-only thresholds')
    && str_contains($whm, 'security.thresholds.update'),
    'expose separately stored, root-authorized, auditable report-only thresholds');
$assert(str_contains($whm, 'Thresholds are disabled by default and are advisory only')
    && str_contains($whm, 'do not enforce') && str_contains($whm, 'remediate'),
    'explain default-off thresholds and prevent any implication of automatic enforcement');
$assert(str_contains($whm, 'count($selected) <= 2') && str_contains($whm, 'array_is_list($selected)'),
    'cap and validate the browser-selected batch account list');
$assert(str_contains($whm, "hash_equals(\$backup['id'], \$backupId)"),
    'bind a batch restore snapshot to the selected account row');
$assert(str_contains($whm, 'id="orm-fleet-batch-create"') && str_contains($whm, 'id="orm-fleet-batch-restore"'),
    'render separate accessible forms for snapshot creation and restoration');
$jobCard = strpos($whm, '<section class="orm-fleet-backup-jobs"');
$accountTable = strpos($whm, '<form method="get" class="orm-fleet-search">');
$assert(is_int($jobCard) && is_int($accountTable) && $jobCard < $accountTable
    && str_contains($whm, '<img class="orm-job-logo" src="/addon_plugins/orm-whm.png" alt="">')
    && str_contains($whm, 'name="partial_results_possible" value="1" required')
    && str_contains($whm, '<button type="button" disabled>Queue whole-fleet backup</button>'),
    'place the separate whole-fleet card before account controls with an explicit confirmation and disabled default');
$assert(str_contains($whm, 'Newer writes may be lost') && str_contains($whm, 'safety snapshot'),
    'warn about data loss and per-account restore recovery before a batch restore');
$assert(str_contains($whm, 'Missing and stale values are excluded from totals'),
    'explain partial metric totals in the fleet summary');
$assert(str_contains($whm, "'info_memory' => ['label' => 'INFO memory'")
    && str_contains($whm, 'name="command_class"') && str_contains($whm, 'Run read-only probe')
    && str_contains($whm, 'diagnoseFleetAccount($username, $commandClass)'),
    'offer an accessible fixed diagnostic-class selector and execute only the selected class');
$assert(str_contains($whm, 'parseRedisCommandLine($commandLine)')
    && str_contains($whm, 'executeFleetCommand($username, $arguments, $confirmed)')
    && str_contains($whm, 'value="fleet.command"')
    && str_contains($whm, 'I confirm this command may expose, change, or delete data')
    && str_contains($whm, 'htmlspecialchars($fleetCommandResult[\'output\'], ENT_QUOTES | ENT_SUBSTITUTE, \'UTF-8\')'),
    'offer root WHM one-command execution with explicit acknowledgement and escaped output');
$assert(str_contains($whm, 'Cache-Control: private, no-store, max-age=0')
    && str_contains($whm, 'Referrer-Policy: no-referrer')
    && str_contains($whm, 'Timed-out commands may already have been accepted')
    && str_contains($whm, 'does not target cPanel EA Podman containers'),
    'mark command output private and explain timeout and backend scope limits');
$assert(str_contains($whm, "'slowlog' => ['label' => 'SLOWLOG GET'")
    && str_contains($whm, "\$fleetDiagnosticsResult['command_class'] === 'slowlog'")
    && str_contains($whm, 'command arguments, client addresses, client names, and raw replies are discarded by the broker')
    && str_contains($whm, "diagnostics.slowlog"),
    'render the bounded slow-log view and explain its metadata-only privacy boundary');
$assert(str_contains($whm, "'security.report'") && str_contains($whm, 'WhmSecurityReport::consumeRateLimit'),
    'guard report generation behind the root WHM POST path and persistent throttle');
$assert(str_contains($whm, 'WhmSecurityReport::registerMaintenanceAdmissionShutdown()')
    && str_contains($whm, 'http_response_code(503)')
    && str_contains($securityReport, 'register_shutdown_function')
    && str_contains($securityReport, 'self::releaseMaintenanceAdmission($handle)'),
    'hold a shared maintenance admission lock through every authorized WHM request and fail closed');
$assert(str_contains($whm, "'fleet.migration.preflight'")
    && str_contains($whm, 'requestFleetMigrationPreflight($username)')
    && str_contains($whm, 'Check migration eligibility')
    && str_contains($whm, 'Eligible at check time')
    && str_contains($whm, 'does not pause application writers, create a snapshot, verify available snapshot space, or guarantee rollback'),
    'show read-only migration readiness with explicit check-time advisory limits');
$assert(str_contains($whm, '$fleetAuthRotationRequest = $rootAuthorized && \\Orm\\Security\\SessionRequestGuard::allowsMutation($_SERVER)')
    && str_contains($whm, "&& (\$_POST['orm_action'] ?? null) === 'fleet.auth.rotate'")
    && str_contains($whm, 'rotateFleetAuth($username)'),
    'guard per-account AUTH rotation behind root authorization and the WHM session token');
$assert(str_contains($whm, 'Enable / rotate AUTH password')
    && str_contains($whm, 'Cache-Control: private, no-store, max-age=0')
    && str_contains($whm, 'One-time AUTH password') && str_contains($whm, 'ORM will not show it again'),
    'show generated credentials once in a non-cacheable WHM response with explicit handling guidance');
$assert(str_contains($whm, 'Generate report-only review') && str_contains($whm, 'Signals not evaluated')
    && str_contains($whm, 'does not inspect passwords'),
    'show report-only findings, unsupported evidence gaps, and privacy limits');
$assert(str_contains($whm, 'class="orm-security-report"')
    && str_contains($whm, 'class="orm-report-threshold-grid"')
    && str_contains($whm, 'class="orm-report-findings"')
    && str_contains($whm, '.orm-report-completeness')
    && str_contains($whm, '@media(max-width:760px)'),
    'render the WHM security report as a responsive, evidence-status UI');
$fleetPageGuard = strpos($whm, '<?php if ($fleetPage === null): ?>');
$assert(str_contains($whm, 'Search ORM account directories')
    && str_contains($whm, 'name="fleet_query"') && str_contains($whm, 'name="fleet_state"')
    && str_contains($whm, '$fleetClient->requestFleetPage($fleetOffset, $fleetQuery, $fleetState)')
    && str_contains($whm, 'State matches across other pages are not counted.')
    && str_contains($whm, "\$fleetPage['unverified']")
    && str_contains($whm, '$fleetPageUrl($fleetOffset + $fleetScanned)'),
    'search identity-verified account directories with bounded state pages and honest incomplete coverage');
$assert(str_contains($whm, 'ORM account directories with verified cPanel identities match the name.')
    && str_contains($whm, 'ORM account directories have verified cPanel identities.')
    && str_contains($whm, 'Directory identity does not establish a valid instance.')
    && str_contains($whm, 'manifest, ownership, or service state may be unverifiable.')
    && !str_contains($whm, 'verified configured accounts match the name')
    && !str_contains($whm, 'No ORM-managed instances have been initialized.'),
    'distinguish directory identity from instance and manifest validity in search and default views');
$summaryForm = strpos($whm, 'name="orm_action" value="fleet.summary"');
$securitySection = strpos($whm, '<section class="orm-security-report" aria-labelledby="orm-security-report-title">');
$securitySectionEnd = $securitySection === false ? false : strpos($whm, '</section>', $securitySection);
$assert(is_int($fleetPageGuard) && is_int($summaryForm) && is_int($securitySection)
    && is_int($securitySectionEnd) && $summaryForm < $fleetPageGuard
    && $securitySection < $fleetPageGuard && $securitySectionEnd < $fleetPageGuard,
    'render the fleet summary and security report independently from transient fleet-list availability');
$assert(str_contains($whm, 'Counter-rate samples') && str_contains($whm, 'resets, and missing baselines')
    && str_contains($whm, 'actual sample times') && str_contains($whm, 'advisory only'),
    'explain bounded rate evidence, unknown resets, and report-only threshold behavior');
$assert(str_contains($whm, 'Authentication-failure counters')
    && str_contains($whm, 'do not identify clients')
    && str_contains($whm, 'Older backends may not expose this optional INFO field'),
    'explain anonymous backend authentication counters and unknown older-backend coverage');
$assert(str_contains($whm, 'Usage from snapshot') && str_contains($whm, "\$entry['usage']['state']")
    && str_contains($whm, 'memory_used_bytes') && str_contains($whm, 'connected_clients')
    && str_contains($whm, 'No valid metrics snapshot is available.'),
    'show per-account memory and client usage with explicit snapshot freshness and unknown values');
$assert(str_contains($whm, 'Package policy:') && str_contains($whm, "\$packagePolicy['package_name']")
    && str_contains($whm, "\$packagePolicy['max_memory_mib']")
    && str_contains($whm, 'the root-owned policy could not be verified'),
    'show escaped effective package caps and fail closed when policy context is unavailable');
$assert(str_contains($whm, "'instance.provision','instance.configure','instance.start','instance.stop'")
    && str_contains($whm, 'ORM-managed cPanel provisioning, configuration, start, and stop requests are included')
    && str_contains($whm, 'cPanel EA Podman commands'),
    'filter normalized cPanel operation events and explain the audit coverage boundary');
$assert(str_contains($whm, "'config_drift' =>") && str_contains($whm, "'config_missing' =>")
    && str_contains($whm, "'config_malformed' =>") && str_contains($whm, "'config_reset'")
    && str_contains($whm, 'Rebuild config') && str_contains($whm, 'ORM will not start the service')
    && str_contains($whm, 'Reset config and replace AUTH') && str_contains($whm, 'recovery.config_reset')
    && str_contains($whm, 'One-time replacement AUTH password') && str_contains($whm, 'private, no-store'),
    'show scan-gated config rebuild/reset with explicit confirmation, one-time password and audit action');
$assert(str_contains($whm, "'data_directory_ownership' =>")
    && str_contains($whm, 'Repair data tree ownership')
    && str_contains($whm, 'data_directory_ownership')
    && str_contains($whm, 'recovery.ownership_fix') && str_contains($whm, 'hard-linked files'),
    'show scan-gated ownership repair with explicit stopped-service confirmation and fixed audit action');
$assert(str_contains($whm, "\$finding['window_start_utc']")
    && str_contains($whm, "\$finding['window_end_utc']") && str_contains($whm, 'Evidence window:'),
    'render escaped UTC evidence bounds on each WHM security report finding');
$assert(str_contains($cpanel, 'PodmanCacheDiscovery::currentAccountInventory')
    && str_contains($cpanel, 'PodmanLifecycleManager::manage')
    && str_contains($cpanel, 'read-only PING') && str_contains($cpanel, 'cPanel Podman caches')
    && str_contains($cpanel, 'orm_podman_action'),
    'show verified current-account Podman containers, bounded probe status, and fixed lifecycle actions');
$assert(str_contains($cpanel, 'valkey-via-containers') && str_contains($cpanel, 'redis-via-containers'),
    'link the cPanel Redis and Valkey container instructions');
$assert(str_contains($cpanel, 'First-time setup') && str_contains($cpanel, 'orm_setup=native')
    && str_contains($cpanel, 'orm_setup=podman') && str_contains($cpanel, "request('provider.backend.status')")
    && !str_contains($cpanel, 'new \Orm\Backend\BackendDiscovery')
    && str_contains($cpanel, "\$nativeState === 'binaries_available'")
    && str_contains($cpanel, 'PodmanLifecycleManager::inspectSetup'),
    'use broker-verified native policy and account-owned Podman discovery for onboarding');
$assert(str_contains($cpanel, 'Live usage') && str_contains($cpanel, 'memory_used_bytes')
    && str_contains($cpanel, 'metrics_sampled_at') && str_contains($cpanel, 'not retained')
    && str_contains($cpanel, 'PodmanCacheDiscovery::currentAccountInventory'),
    'show ephemeral allowlisted live metrics separately for verified current-account Podman sockets');
$assert(str_contains($cpanel, "extension_loaded('redis')")
    && str_contains($cpanel, "class_exists('Redis', false)")
    && str_contains($cpanel, 'PhpRedis in this cPanel page runtime')
    && str_contains($cpanel, 'does not report the PHP version or extensions selected for your domains'),
    'show truthful PhpRedis availability for only the cPanel page runtime and preserve domain-runtime uncertainty');
$assert(str_contains($cpanel, 'name="orm_podman_action" value="install"')
    && str_contains($cpanel, 'PodmanInstallJob::submit')
    && str_contains($cpanel, 'Check install status')
    && str_contains($cpanel, 'will not run a host package manager')
    && str_contains($cpanel, 'could not safely verify this account’s cPanel container inventory'),
    'offer the account-scoped fixed EA install job and preserve unknown inventory states');
$assert(str_contains($cpanel, 'PodmanCacheDiscovery::firstRunSetupPolicy')
    && str_contains($cpanel, '!$podmanInventoryVerifiedAbsent')
    && str_contains($cpanel, 'it will not recommend installing another one'),
    'keep first-run native setup available when Podman discovery is unknown while withholding duplicate Podman install steps');
$assert(str_contains($cpanel, 'Do not delete or recreate this cPanel account while its container installation is running')
    && str_contains($cpanel, 'An empty setup page alone does not confirm that installation has stopped'),
    'explain the account-removal race and avoid treating an empty page as proof that setup stopped');

fwrite(STDOUT, "Fleet UI checks passed: {$checks}\n");
