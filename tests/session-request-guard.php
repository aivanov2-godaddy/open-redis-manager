<?php
declare(strict_types=1);

require dirname(__DIR__) . '/src/Orm/Security/SessionRequestGuard.php';

use Orm\Security\SessionRequestGuard;

$checks = 0;
$assert = static function (bool $condition, string $message) use (&$checks): void {
    $checks++;
    if (!$condition) {
        throw new RuntimeException($message);
    }
};

$assert(SessionRequestGuard::allowsMutation([
    'REQUEST_METHOD' => 'POST',
    'REQUEST_URI' => '/cpsess1234567890/frontend/jupiter/orm/index.live.php',
]), 'Allow a POST through a tokenized cPanel session route.');
$assert(SessionRequestGuard::allowsMutation([
    'REQUEST_METHOD' => 'POST',
    'REQUEST_URI' => '/cpsess1234567890/cgi/addon_open_redis_manager.php?view=backends',
]), 'Allow a POST through a tokenized WHM session route.');
$assert(!SessionRequestGuard::rejectsMutation([
    'REQUEST_METHOD' => 'POST',
    'REQUEST_URI' => '/cpsess1234567890/frontend/jupiter/orm/index.live.php',
]), 'Do not reject a POST through a tokenized cPanel session route.');
$assert(!SessionRequestGuard::allowsMutation([
    'REQUEST_METHOD' => 'GET',
    'REQUEST_URI' => '/cpsess1234567890/cgi/addon_open_redis_manager.php',
]), 'Reject mutations on GET.');
$assert(!SessionRequestGuard::allowsMutation([
    'REQUEST_METHOD' => 'POST',
    'REQUEST_URI' => '/cgi/addon_open_redis_manager.php',
]), 'Reject POSTs without a cPanel session token in the route.');
$assert(SessionRequestGuard::rejectsMutation([
    'REQUEST_METHOD' => 'POST',
    'REQUEST_URI' => '/frontend/jupiter/orm/index.live.php',
]), 'Reject un-tokenized POSTs before either plugin page processes the request.');
$assert(!SessionRequestGuard::allowsMutation([
    'REQUEST_METHOD' => 'POST',
    'REQUEST_URI' => '/cpsess-invalid/cgi/addon_open_redis_manager.php',
]), 'Reject malformed session-token routes.');
$assert(!SessionRequestGuard::allowsMutation([
    'REQUEST_METHOD' => 'POST',
    'REQUEST_URI' => '/cpsess123456/cgi/addon_open_redis_manager.php',
]), 'Reject a token shorter than the cPanel cpsess format.');
$assert(!SessionRequestGuard::allowsMutation([
    'REQUEST_METHOD' => 'POST',
    'REQUEST_URI' => 'https://attacker.example/cpsess123/cgi/addon_open_redis_manager.php',
]), 'Reject absolute external URIs.');
$assert(!SessionRequestGuard::allowsMutation([
    'REQUEST_METHOD' => 'POST',
    'REQUEST_URI' => '/cpsess12345678901/cgi/addon_open_redis_manager.php',
]), 'Reject a cpsess token with an unexpected length.');
$assert(!SessionRequestGuard::allowsMutation([
    'REQUEST_METHOD' => 'POST',
    'REQUEST_URI' => null,
]), 'Reject a non-string request URI.');

$cpanelPage = file_get_contents(dirname(__DIR__) . '/packaging/cpanel/files/orm/index.live.php');
$whmPage = file_get_contents(dirname(__DIR__) . '/packaging/whm/cgi/addon_open_redis_manager.php');
$assert(is_string($cpanelPage) && is_string($whmPage), 'Read both installed plugin entry points.');
foreach (['cPanel' => $cpanelPage, 'WHM' => $whmPage] as $surface => $page) {
    $forms = preg_match_all('/<form\b[^>]*>/i', $page, $matches);
    $postForms = array_values(array_filter(
        $matches[0] ?? [],
        static fn (string $form): bool => preg_match('/\bmethod\s*=\s*["\']?post\b/i', $form) === 1
    ));
    $assert(is_int($forms) && count($postForms) > 0, "{$surface} has POST forms to validate.");
    $assert(!array_filter(
        $postForms,
        static fn (string $form): bool => preg_match('/\baction\s*=/i', $form) === 1
    ), "{$surface} POST forms inherit the current cpsess route instead of overriding it.");
    $assert(str_contains($page, 'SessionRequestGuard::allowsMutation($_SERVER)'),
        "{$surface} mutation routes use the shared session-request guard.");
    $earlyDeny = strpos($page, 'SessionRequestGuard::rejectsMutation($_SERVER)');
    $firstPostRead = strpos($page, '$_POST');
    $firstPlatformWork = $surface === 'cPanel' ? strpos($page, "'/usr/local/cpanel/php/cpanel.php'")
        : strpos($page, "'/usr/local/cpanel/php/WHM.php'");
    $assert(is_int($earlyDeny) && is_int($firstPostRead) && $earlyDeny < $firstPostRead,
        "{$surface} rejects un-tokenized POSTs before reading submitted actions.");
    $assert(is_int($earlyDeny) && is_int($firstPlatformWork) && $earlyDeny < $firstPlatformWork,
        "{$surface} rejects un-tokenized POSTs before initializing the platform API.");
}

// Pin raw dispatch reads so a new handler must extend this route-level audit.
$actionReadCount = static function (string $page): int {
    $count = preg_match_all('/\$_POST\s*\[\s*[\'\"]orm_action[\'\"]\s*\]/', $page);
    return is_int($count) ? $count : -1;
};
$assert($actionReadCount($cpanelPage) === 1,
    'review every cPanel orm_action request read before adding another dispatch path');
$assert($actionReadCount($whmPage) === 26,
    'review every WHM orm_action request read before adding another dispatch path');

$actionsForInput = static function (string $page, string $inputName): array {
    preg_match_all('/\bname="' . preg_quote($inputName, '/') . '"\s+value="([^"]+)"/i', $page, $matches);
    $values = array_values(array_unique($matches[1] ?? []));
    sort($values);
    return $values;
};
$stringLiterals = static function (string $source): array {
    preg_match_all("/'([a-z][a-z0-9_.-]*)'/", $source, $matches);
    $values = array_values(array_unique($matches[1] ?? []));
    sort($values);
    return $values;
};
$cpanelActions = $actionsForInput($cpanelPage, 'orm_action');
$assert($cpanelActions === ['auth.disable', 'auth.rotate', 'backup.create', 'backup.restore', 'configure', 'provision', 'restart', 'start', 'stop'],
    'keep cPanel mutation forms on the reviewed fixed action set');
$cpanelAllowlistMatch = [];
$cpanelAllowlistFound = preg_match('/\$allowedActions\s*=\s*\[([^\]]*)\]/s', $cpanelPage, $cpanelAllowlistMatch);
$cpanelAllowedActions = $cpanelAllowlistFound === 1 ? $stringLiterals($cpanelAllowlistMatch[1]) : [];
$assert($cpanelAllowedActions === $cpanelActions,
    'dispatch every cPanel mutation form only through the exact UI action allowlist');
$assert(str_contains($cpanelPage, "if (\$brokerVerified && \\Orm\\Security\\SessionRequestGuard::allowsMutation(\$_SERVER)\n    && (\$_POST['orm_php_check'] ?? null) === 'run' && count(\$_POST) === 1)")
    && $actionsForInput($cpanelPage, 'orm_php_check') === ['run']
    && str_contains($cpanelPage, 'ConnectionDetails::checkPhpRuntime('),
    'require verified account and session authorization for the fixed PHP connection check');
$podmanActions = $actionsForInput($cpanelPage, 'orm_podman_action');
$podmanAllowlistMatch = [];
$podmanAllowlistFound = preg_match('/in_array\(\$podmanAction,\s*\[([^\]]*)\],\s*true\)/s', $cpanelPage, $podmanAllowlistMatch);
$podmanAllowedActions = $podmanAllowlistFound === 1 ? $stringLiterals($podmanAllowlistMatch[1]) : [];
$assert($podmanActions === ['install', 'restart', 'start', 'stop'] && $podmanAllowedActions === ['restart', 'start', 'stop'],
    'keep EA Podman installation and lifecycle actions to the fixed UI action set');
$assert(str_contains($cpanelPage, "if (\$brokerVerified && \\Orm\\Security\\SessionRequestGuard::allowsMutation(\$_SERVER)\n    && \$applicationFeedbackAction !== null && \$action === null && \$podmanAction === null) {")
    && str_contains($cpanelPage, '\\Orm\\Cpanel\\ApplicationDiscovery::savePreference($account->username(), $applicationFeedbackAction)'),
    'allow account display feedback only through the session-guarded isolated action');
$assert(str_contains($cpanelPage, "if (\$brokerVerified && \\Orm\\Security\\SessionRequestGuard::allowsMutation(\$_SERVER)\n    && is_string(\$podmanAction))")
    && str_contains($cpanelPage, "if (\$podmanAction === 'install')")
    && str_contains($cpanelPage, '\\Orm\\Cpanel\\PodmanInstallJob::submit'),
    'require verified account identity and the cPanel session guard before enqueueing account installs');
$assert(str_contains($cpanelPage, "if (\$brokerVerified && \\Orm\\Security\\SessionRequestGuard::allowsMutation(\$_SERVER)) {\n    \$allowedActions ="),
    'place the cPanel action allowlist behind verified-account and cPanel-session authorization');
$controllerStart = strpos($cpanelPage, '$actionResult = null;');
$controllerEnd = strpos($cpanelPage, "if (in_array(\$action, ['auth.rotate', 'auth.disable'], true))", $controllerStart);
$assert(is_int($controllerStart) && is_int($controllerEnd) && $controllerEnd > $controllerStart,
    'locate the real account action dispatcher for restart authorization checks');
$controller = substr($cpanelPage, $controllerStart, $controllerEnd - $controllerStart);
$dispatchRestart = static function (array $server, array $post, bool $verified, ?array $reply = ['success' => true, 'state' => 'starting', 'version' => 1]) use ($controller): array {
    $previousServer = $_SERVER;
    $previousPost = $_POST;
    $_SERVER = $server;
    $_POST = $post;
    $brokerVerified = $verified;
    $instanceClient = new class($reply) {
        public array $calls = [];
        public function __construct(private ?array $reply) {}
        public function request(string $operation): ?array
        {
            $this->calls[] = $operation;
            return $this->reply;
        }
    };
    try {
        eval($controller);
        return [$instanceClient->calls, $actionResult, $restartDispatchAttempted];
    } finally {
        $_SERVER = $previousServer;
        $_POST = $previousPost;
    }
};
$validServer = ['REQUEST_METHOD' => 'POST', 'REQUEST_URI' => '/cpsess1234567890/frontend/jupiter/orm/index.live.php'];
$restartPost = ['orm_action' => 'restart', 'orm_confirm_restart' => '1'];
[$calls, $outcome, $attempted] = $dispatchRestart($validServer, $restartPost, true);
$assert($calls === ['instance.restart'] && ($outcome['state'] ?? null) === 'starting' && $attempted,
    'a confirmed authenticated restart dispatches exactly one fixed operation');
foreach ([
    [$validServer, ['orm_action' => 'restart'], true],
    [$validServer, ['orm_action' => 'restart', 'orm_confirm_restart' => '0'], true],
    [['REQUEST_METHOD' => 'GET', 'REQUEST_URI' => $validServer['REQUEST_URI']], $restartPost, true],
    [['REQUEST_METHOD' => 'POST', 'REQUEST_URI' => '/frontend/jupiter/orm/index.live.php'], $restartPost, true],
    [$validServer, $restartPost, false],
] as [$server, $post, $verified]) {
    [$calls, $outcome, $attempted] = $dispatchRestart($server, $post, $verified);
    $assert($calls === [] && $outcome === null && !$attempted, 'reject restart without confirmation, session guard, or verified account');
}
[$calls, $outcome, $attempted] = $dispatchRestart($validServer, $restartPost, true, null);
$assert($calls === ['instance.restart'] && $outcome === null && $attempted,
    'distinguish an attempted restart with an unknown broker response from a rejected request');
$alertStart = strpos($cpanelPage, '<p role="alert"><?php if ($restartDispatchAttempted): ?>');
$alertEnd = $alertStart === false ? false : strpos($cpanelPage, '</p>', $alertStart);
$assert(is_int($alertStart) && is_int($alertEnd), 'locate the real unknown-result alert');
$alertTemplate = substr($cpanelPage, $alertStart, $alertEnd + 4 - $alertStart);
foreach ([false, true] as $restartDispatchAttempted) {
    ob_start();
    eval('?>' . $alertTemplate);
    $alert = (string) ob_get_clean();
    $assert($restartDispatchAttempted ? str_contains($alert, 'may still be in progress')
        : str_contains($alert, 'was not accepted') && !str_contains($alert, 'may still be in progress'),
        'report uncertainty only after attempting the restart');
}

$whmActions = $actionsForInput($whmPage, 'orm_action');
$assert($whmActions === [
    'backend.auto.inspect', 'backend.select', 'fleet.auth.rotate', 'fleet.backup', 'fleet.backup.batch',
    'fleet.backup.jobs.history', 'fleet.backup.jobs.status', 'fleet.backup.jobs.submit',
    'fleet.command', 'fleet.control', 'fleet.diagnostics',
    'fleet.history', 'fleet.maintenance.cancel', 'fleet.maintenance.next', 'fleet.maintenance.start',
    'fleet.migrate', 'fleet.migration.preflight', 'fleet.persistence.status', 'fleet.recovery.repair', 'fleet.recovery.scan',
    'fleet.settings.apply', 'fleet.settings.preview', 'fleet.summary', 'fleet.support_export', 'fleet.transport.status',
    'native.install', 'native.reconcile', 'native.status',
    'provider.events.configure', 'provider.policy.update', 'security.policy.update', 'security.report',
    'update.apply', 'update.candidate.list', 'update.candidate.preview', 'update.discovery', 'update.preview', 'update.status',
], 'keep WHM mutation forms on the reviewed fixed action set');
$assert(str_contains($whmPage, "if (\$rootAuthorized && \\Orm\\Security\\SessionRequestGuard::allowsMutation(\$_SERVER)\n    && is_string(\$fleetMaintenanceAction)")
    && str_contains($whmPage, "'fleet.maintenance.start', 'fleet.maintenance.next', 'fleet.maintenance.cancel'")
    && str_contains($whmPage, '$fleetClient->requestFleetMaintenance('),
    'guard all fixed fleet maintenance POST actions with root authorization and the session token');
$guardedActions = [
    'fleet.summary' => 'if',
    'fleet.history' => 'if',
    'fleet.transport.status' => 'if',
    'fleet.persistence.status' => 'if',
    'security.policy.update' => 'if',
    'security.report' => 'if',
    'fleet.control' => '$controlRequest',
    'fleet.auth.rotate' => '$fleetAuthRotationRequest',
    'fleet.backup' => '$fleetBackupRequest',
    'fleet.backup.batch' => '$fleetBatchRequest',
    'fleet.migrate' => '$fleetMigrationRequest',
    'fleet.migration.preflight' => '$fleetMigrationPreflightRequest',
    'backend.select' => 'if',
    'backend.auto.inspect' => 'if',
    'provider.events.configure' => 'if',
    'provider.policy.update' => 'if',
];
foreach ($guardedActions as $guardedAction => $guardedRequest) {
    $guardedPrefix = $guardedRequest === 'if'
        ? 'if ($rootAuthorized && \\Orm\\Security\\SessionRequestGuard::allowsMutation($_SERVER)'
        : "{$guardedRequest} = \$rootAuthorized && \\Orm\\Security\\SessionRequestGuard::allowsMutation(\$_SERVER)";
    $guardedCondition = $guardedPrefix . "\n    && (\$_POST['orm_action'] ?? null) === '{$guardedAction}'";
    $assert(str_contains($whmPage, $guardedCondition),
        "require root authorization and the WHM session guard for {$guardedAction}");
}
$assert(str_contains($whmPage, '$fleetJobPost = $rootAuthorized && \\Orm\\Security\\SessionRequestGuard::allowsMutation($_SERVER)')
    && str_contains($whmPage, "in_array(\$fleetJobAction, ['fleet.backup.jobs.history', 'fleet.backup.jobs.status',")
    && str_contains($whmPage, "'fleet.backup.jobs.submit'], true)")
    && str_contains($whmPage, "if (\$fleetJobAction === 'fleet.backup.jobs.history')")
    && str_contains($whmPage, "elseif (\$fleetJobAction === 'fleet.backup.jobs.status')")
    && str_contains($whmPage, "(\$fleetJobCapabilities['submit_ready'] ?? false) !== true"),
    'guard root-only fleet job actions and verify worker readiness before submission');
$assert(str_contains($whmPage, '$fleetDiagnosticsRequest = $rootAuthorized && \\Orm\\Security\\SessionRequestGuard::allowsMutation($_SERVER)')
    && str_contains($whmPage, "&& (\$_POST['orm_action'] ?? null) === 'fleet.diagnostics'"),
    'require root authorization and the WHM session guard for fleet.diagnostics');
$assert(str_contains($whmPage, "if (\$rootAuthorized && \\Orm\\Security\\SessionRequestGuard::allowsMutation(\$_SERVER)\n    && (\$_POST['orm_action'] ?? null) === 'fleet.support_export')")
    && str_contains($whmPage, "in_array(\$mode, ['preview', 'download'], true)"),
    'require root authorization, the WHM session guard and a fixed action for support export');
$assert(str_contains($whmPage, '$fleetCommandRequest = $rootAuthorized && \\Orm\\Security\\SessionRequestGuard::allowsMutation($_SERVER)')
    && str_contains($whmPage, "&& (\$_POST['orm_action'] ?? null) === 'fleet.command'")
    && str_contains($whmPage, 'executeFleetCommand($username, $arguments, $confirmed)'),
    'require root authorization and the WHM session guard for fleet.command');
$assert(str_contains($whmPage, "if (\$rootAuthorized && \\Orm\\Security\\SessionRequestGuard::allowsMutation(\$_SERVER)\n    && in_array(\$_POST['orm_action'] ?? null, ['fleet.settings.preview', 'fleet.settings.apply'], true))")
    && str_contains($whmPage, "\$confirmed !== '1'")
    && str_contains($whmPage, '$fleetClient->applyFleetSettings($username, $revision, $settings)'),
    'guard both WHM settings actions and require explicit server-side apply confirmation');
$assert(str_contains($whmPage, "if (\$rootAuthorized && \\Orm\\Security\\SessionRequestGuard::allowsMutation(\$_SERVER)) {\n    \$updateAction = \$_POST['orm_action'] ?? null;")
    && str_contains($whmPage, "in_array(\$updateAction, ['update.discovery', 'update.candidate.list', 'update.candidate.preview',\n        'update.preview', 'update.apply', 'update.status'], true)"),
    'guard every signed-update action behind root authorization and the WHM session guard');
$assert(str_contains($whmPage, "\$fleetRecoveryAction = \$_POST['orm_action'] ?? null;\nif (\$rootAuthorized && \\Orm\\Security\\SessionRequestGuard::allowsMutation(\$_SERVER)")
    && str_contains($whmPage, "in_array(\$fleetRecoveryAction, ['fleet.recovery.scan', 'fleet.recovery.repair'], true)"),
    'guard both fleet recovery actions behind root authorization and the WHM session guard');
$recoveryStart = strpos($whmPage, '$fleetRecoveryMessage = null;');
$recoveryEnd = is_int($recoveryStart)
    ? strpos($whmPage, '$fleetAuthRotationMessage = null;', $recoveryStart) : false;
$assert(is_int($recoveryStart) && is_int($recoveryEnd) && $recoveryEnd > $recoveryStart,
    'locate the real WHM recovery dispatcher');
$recoveryController = substr($whmPage, $recoveryStart, $recoveryEnd - $recoveryStart);
$dispatchRecovery = static function (array $server, array $post, bool $isRoot) use ($recoveryController): array {
    $previousServer = $_SERVER;
    $previousPost = $_POST;
    $_SERVER = $server;
    $_POST = $post;
    $rootAuthorized = $isRoot;
    $fleetClient = new class {
        public array $calls = [];
        public function scanFleetRecovery(string $username): array
        {
            $this->calls[] = ['scan', $username];
            return ['success' => false, 'error' => 'repair_not_applicable', 'audit_logged' => true];
        }
        public function repairFleetAccount(string $username, string $repair): array
        {
            $this->calls[] = ['repair', $username, $repair];
            return ['success' => false, 'error' => 'repair_not_applicable', 'audit_logged' => true];
        }
    };
    try {
        eval($recoveryController);
        return [$fleetClient->calls, $fleetRecoveryMessage];
    } finally {
        $_SERVER = $previousServer;
        $_POST = $previousPost;
    }
};
$validWhmServer = ['REQUEST_METHOD' => 'POST',
    'REQUEST_URI' => '/cpsess1234567890/cgi/addon_open_redis_manager.php'];
foreach (['start', 'config_rebuild', 'config_reset', 'ownership_fix'] as $repairType) {
    $confirmedRepair = ['orm_action' => 'fleet.recovery.repair', 'username' => 'demo',
        'repair' => $repairType, 'confirm_repair' => '1'];
    [$calls, $message] = $dispatchRecovery($validWhmServer, $confirmedRepair, true);
    $assert($calls === [['repair', 'demo', $repairType]] && ($message['type'] ?? null) === 'error',
        "confirmed {$repairType} reaches the broker exactly once");
    foreach ([null, '0', true, ['1']] as $invalidConfirmation) {
        $unconfirmedRepair = $confirmedRepair;
        if ($invalidConfirmation === null) {
            unset($unconfirmedRepair['confirm_repair']);
        } else {
            $unconfirmedRepair['confirm_repair'] = $invalidConfirmation;
        }
        [$calls, $message] = $dispatchRecovery($validWhmServer, $unconfirmedRepair, true);
        $assert($calls === [] && ($message['type'] ?? null) === 'error',
            "unconfirmed {$repairType} cannot call the broker");
    }
}
$confirmedRepair = ['orm_action' => 'fleet.recovery.repair', 'username' => 'demo',
    'repair' => 'ownership_fix', 'confirm_repair' => '1'];
foreach ([
    [['REQUEST_METHOD' => 'GET', 'REQUEST_URI' => $validWhmServer['REQUEST_URI']], true],
    [['REQUEST_METHOD' => 'POST', 'REQUEST_URI' => '/cgi/addon_open_redis_manager.php'], true],
    [$validWhmServer, false],
] as [$server, $isRoot]) {
    [$calls, $message] = $dispatchRecovery($server, $confirmedRepair, $isRoot);
    $assert($calls === [] && $message === null,
        'recovery repair requires root and an authenticated WHM POST');
}
[$calls, $message] = $dispatchRecovery($validWhmServer,
    ['orm_action' => 'fleet.recovery.scan', 'username' => 'demo'], true);
$assert($calls === [['scan', 'demo']] && ($message['type'] ?? null) === 'error',
    'read-only recovery scan does not require repair confirmation');
$repairFormStart = strpos($whmPage, '<input type="hidden" name="orm_action" value="fleet.recovery.repair">');
$repairFormEnd = is_int($repairFormStart) ? strpos($whmPage, '</form>', $repairFormStart) : false;
$assert(is_int($repairFormStart) && is_int($repairFormEnd)
    && str_contains(substr($whmPage, $repairFormStart, $repairFormEnd - $repairFormStart),
        '<input type="checkbox" name="confirm_repair" value="1" required>'),
    'the WHM recovery form submits explicit confirmation');
$auditActions = $actionsForInput($whmPage, 'orm_audit_action');
$assert($auditActions === ['export', 'search']
    && str_contains($whmPage, "\$auditRequest = \$rootAuthorized && \\Orm\\Security\\SessionRequestGuard::allowsMutation(\$_SERVER)\n    && in_array(\$_POST['orm_audit_action'] ?? null, ['search', 'export'], true)"),
    'guard the fixed WHM audit search/export actions behind root authorization and the WHM session guard');

$templatePhpBlocks = static function (string $page, int $templateStart): string {
    preg_match_all('/<\?(?:php|=)(.*?)\?>/s', substr($page, $templateStart), $blocks);
    return implode("\n", $blocks[1] ?? []);
};
$cpanelTemplateStart = strpos($cpanelPage, '?>');
$whmHeaderStart = strpos($whmPage, "WHM::header('Open Redis Manager'");
$whmTemplateStart = is_int($whmHeaderStart) ? strpos($whmPage, '?>', $whmHeaderStart) : false;
$assert(is_int($cpanelTemplateStart) && is_int($whmTemplateStart),
    'identify the start of the cPanel and WHM rendered templates');
if (is_int($cpanelTemplateStart) && is_int($whmTemplateStart)) {
    $privilegedTemplatePattern = '/\b(?:BrokerClient|PodmanLifecycleManager|shell_exec|exec|passthru|fpassthru|proc_open|popen|system|file_put_contents|unlink|rename|chmod|chown|mkdir)\s*(?:\(|::)|\$(?:instanceClient|fleetClient)\s*->/i';
    $cpanelTemplatePhp = $templatePhpBlocks($cpanelPage, $cpanelTemplateStart);
    $whmTemplatePhp = $templatePhpBlocks($whmPage, $whmTemplateStart);
    $assert(preg_match($privilegedTemplatePattern, $cpanelTemplatePhp) === 0
        && preg_match($privilegedTemplatePattern, $whmTemplatePhp) === 0,
        'keep privileged broker, Podman, process, and filesystem operations out of rendered templates');
}

$liveHarness = file_get_contents(__DIR__ . '/cpanel-live-session-token-smoke.py');
$assert(is_string($liveHarness)
    && str_contains($liveHarness, 'INVALID_ACTION = "orm-csrf-probe-unsupported"')
    && str_contains($liveHarness, 'session_post_accepted')
    && str_contains($liveHarness, 'valid-token-post-not-accepted')
    && str_contains($liveHarness, 'session_post_denied')
    && str_contains($liveHarness, 'mismatched_session_path')
    && str_contains($liveHarness, 'mismatched-token-post-not-denied')
    && str_contains($liveHarness, 'verify_source('),
    'The source-matched live harness uses an unsupported no-op POST as a valid-token positive control and checks missing and mismatched cpsess tokens.');
$assert(is_string($liveHarness)
    && str_contains($liveHarness, 'never printed or written to disk.'),
    'The live harness keeps session data and response bodies out of logs and files.');

fwrite(STDOUT, "cPanel session request guard checks passed: {$checks}\n");
