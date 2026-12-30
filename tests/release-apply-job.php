<?php
declare(strict_types=1);

require dirname(__DIR__) . '/src/Orm/Security/SessionRequestGuard.php';
require dirname(__DIR__) . '/src/Orm/Update/ReleasePreview.php';
require dirname(__DIR__) . '/src/Orm/Update/ReleaseApplyJob.php';

use Orm\Update\ReleaseApplyJob;

// Existing contract fixtures model an installation without a fleet timer.
// Dedicated cases below exercise the real inventory routing separately.
function fleetAbsentRunner(callable $runner): callable
{
    return static function (array $argv, array $environment) use ($runner): array {
        if (in_array('--type=timer', $argv, true)
            && (in_array('list-unit-files', $argv, true) || in_array('list-units', $argv, true))) {
            return ['exit_code' => 0, 'stdout' => ''];
        }
        return $runner($argv, $environment);
    };
}
function preflightWithFleet(array $preview, callable $runner): array
{
    return ReleaseApplyJob::maintenancePreflight($preview, fleetAbsentRunner($runner));
}
function submitWithFleet(string $user, array $server, array $request, array $preview, callable $runner): array
{
    return ReleaseApplyJob::submit($user, $server, $request, $preview, fleetAbsentRunner($runner));
}

$assertions = 0;
$assert = static function (bool $condition, string $message) use (&$assertions): void {
    ++$assertions;
    if (!$condition) {
        fwrite(STDERR, "FAIL: {$message}\n");
        exit(1);
    }
};

$preview = [
    'ok' => true,
    'installedVersion' => '0.1.0-dev',
    'candidateVersion' => '0.2.0',
    'release' => [
        'channel' => 'stable', 'stateMigrations' => 'none', 'sourceCommit' => str_repeat('b', 40),
        'keyId' => 'orm-release-2026', 'artifactSha256' => str_repeat('a', 64),
    ],
    'summary' => ['add' => 1, 'adopt' => 1, 'normalize' => 0, 'replace' => 2, 'unchanged' => 3, 'move' => 0, 'conflict' => 0, 'retire' => 0],
    'fileActions' => [
        ['key' => 'whm_cgi', 'action' => 'replace', 'target' => '/usr/local/cpanel/whostmgr/docroot/cgi/addon_open_redis_manager.php'],
        ['key' => 'cpanel_icon', 'action' => 'add', 'target' => '/usr/local/cpanel/whostmgr/docroot/addon_plugins/orm-whm.png'],
        ['key' => 'application_asset', 'action' => 'adopt', 'target' => '/usr/local/cpanel/3rdparty/orm/src/Orm/Cpanel/ApplicationDiscovery.php', 'requiresReview' => true],
        ['key' => 'theme_css', 'action' => 'unchanged', 'target' => '/usr/local/cpanel/base/frontend/jupiter/orm/index.live.php'],
    ],
];
$request = [
    'confirm_update' => '1', 'candidate_version' => '0.2.0', 'artifact_sha256' => str_repeat('a', 64),
    'preview_plan_sha256' => ReleaseApplyJob::previewPlanDigest($preview),
];
$assert(ReleaseApplyJob::previewIsConflictFree($preview), 'a verified preview with only supported file actions is applicable');
$assert(ReleaseApplyJob::submissionMatchesPreview($request, $preview), 'explicit confirmation binds to candidate version, digest, and the reviewed file plan');
$assert(is_string($request['preview_plan_sha256']) && preg_match('/\A[a-f0-9]{64}\z/D', $request['preview_plan_sha256']) === 1,
    'the reviewed file plan has a fixed SHA-256 confirmation token');
$changedPlan = $preview;
$changedPlan['summary']['add']++;
$assert(!ReleaseApplyJob::submissionMatchesPreview($request, $changedPlan),
    'a changed file plan is rejected even when release version and artifact digest remain the same');
$mismatch = $request;
$mismatch['confirm_update'] = '0';
$assert(!ReleaseApplyJob::submissionMatchesPreview($mismatch, $preview), 'missing explicit confirmation is rejected');
$mismatch = $request;
$mismatch['artifact_sha256'] = str_repeat('b', 64);
$assert(!ReleaseApplyJob::submissionMatchesPreview($mismatch, $preview), 'a mismatched artifact digest is rejected');
$mismatch = $request;
unset($mismatch['preview_plan_sha256']);
$assert(!ReleaseApplyJob::submissionMatchesPreview($mismatch, $preview), 'a confirmation without the displayed file-plan fingerprint is rejected');
$mismatch = $request;
$mismatch['candidate_version'] = '0.3.0';
$assert(!ReleaseApplyJob::submissionMatchesPreview($mismatch, $preview), 'a mismatched candidate version is rejected');

foreach ([['move', 1], ['conflict', 1], ['retire', 1]] as [$field, $value]) {
    $blocked = $preview;
    $blocked['summary'][$field] = $value;
    $assert(!ReleaseApplyJob::previewIsConflictFree($blocked), "a preview with {$field} actions is rejected");
}
$unsupported = $preview;
$unsupported['fileActions'][0]['action'] = 'replace_and_execute';
$assert(!ReleaseApplyJob::previewIsConflictFree($unsupported), 'an unknown file action is rejected');
$unreviewedAdopt = $preview;
$unreviewedAdopt['fileActions'][2]['requiresReview'] = false;
$assert(!ReleaseApplyJob::previewIsConflictFree($unreviewedAdopt), 'an adopt action without operator review is rejected');
$normalize = $preview;
$normalize['summary']['normalize'] = 1;
$normalize['fileActions'][] = ['key' => 'broker_handler', 'action' => 'normalize', 'target' => '/usr/local/cpanel/3rdparty/orm/lib/Orm/Broker/Handler.pm', 'requiresReview' => true];
$assert(ReleaseApplyJob::previewIsConflictFree($normalize), 'a reviewed normalize action can be applied');
$normalize['fileActions'][4]['requiresReview'] = false;
$assert(!ReleaseApplyJob::previewIsConflictFree($normalize), 'a normalize action without operator review is rejected');
$incomplete = $preview;
unset($incomplete['summary']['unchanged']);
$assert(!ReleaseApplyJob::previewIsConflictFree($incomplete), 'an incomplete file summary is rejected');

$maintenancePreview = $preview;
$maintenancePreview['fileActions'][0]['key'] = 'broker_handler';
$assert(ReleaseApplyJob::previewRequiresMaintenance($maintenancePreview), 'changed broker files require a maintenance window');
$maintenancePreview['fileActions'][0]['key'] = 'whm_cgi';
$maintenancePreview['fileActions'][0]['target'] = '/etc/systemd/system/orm-broker.service';
$assert(ReleaseApplyJob::previewRequiresMaintenance($maintenancePreview), 'a service target requires maintenance even when its preview key is not sensitive');
$maintenancePreview['fileActions'][0]['target'] = '/usr/local/cpanel/whostmgr/docroot/cgi/addon_open_redis_manager.php';
$maintenancePreview['fileActions'][0]['key'] = 'instance_unit';
$assert(ReleaseApplyJob::previewRequiresMaintenance($maintenancePreview), 'changed service units require a maintenance window');
// Match the shell apply policy for each key pattern, including future native installer keys.
$releasePolicy = file_get_contents(dirname(__DIR__) . '/packaging/release-lib.sh');
$assert(is_string($releasePolicy) && preg_match('/case "\\$key" in\s+([^)]*)\) return 0/', $releasePolicy, $keyPolicy) === 1,
    'the shell maintenance key policy is available for parity checks');
$patterns = explode('|', $keyPolicy[1]);
foreach (['broker_handler', 'broker_bin', 'broker_unit', 'fleet_backup_step_bin', 'instance_unit', 'metrics_service',
    'metrics_timer', 'native_install_example', 'whm_cgi'] as $key) {
    $shellRequires = false;
    foreach ($patterns as $pattern) {
        $regex = '/\\A' . str_replace('\\*', '.*', preg_quote($pattern, '/')) . '\\z/D';
        $shellRequires = $shellRequires || preg_match($regex, $key) === 1;
    }
    $keyPreview = $preview;
    $keyPreview['fileActions'][0]['key'] = $key;
    $assert(ReleaseApplyJob::previewRequiresMaintenance($keyPreview) === $shellRequires,
        "PHP and shell maintenance policy agree for {$key}");
    foreach (['unchanged', 'adopt'] as $action) {
        $keyPreview['fileActions'][0]['action'] = $action;
        $assert(!ReleaseApplyJob::previewRequiresMaintenance($keyPreview), "{$action} {$key} needs no maintenance");
    }
}
$maintenancePreview['fileActions'][0]['key'] = 'broker_handler';
$maintenancePreview['fileActions'][0]['action'] = 'unchanged';
$assert(!ReleaseApplyJob::previewRequiresMaintenance($maintenancePreview), 'unchanged broker files do not require a maintenance window');
$maintenancePreview['fileActions'][0]['action'] = 'adopt';
$maintenancePreview['fileActions'][0]['requiresReview'] = true;
$assert(!ReleaseApplyJob::previewRequiresMaintenance($maintenancePreview), 'exact adopted broker files do not require a maintenance window');
$maintenancePreview['fileActions'][0]['action'] = 'replace';
$maintenancePreview['fileActions'][0]['requiresReview'] = false;
$activePreflight = preflightWithFleet($maintenancePreview,
    static fn (array $argv, array $environment): array => ['exit_code' => 0, 'stdout' => "active\n"]);
$assert($activePreflight['required'] && $activePreflight['ready'] && $activePreflight['state'] === 'active',
    'an active broker can use the installed coordinator for a maintenance-required preview');
$inactivePreflight = preflightWithFleet($maintenancePreview,
    static fn (array $argv, array $environment): array => in_array('is-active', $argv, true)
        ? ['exit_code' => 3, 'stdout' => "inactive\n"] : ['exit_code' => 0, 'stdout' => '']);
$assert($inactivePreflight['required'] && $inactivePreflight['ready'] && $inactivePreflight['state'] === 'inactive',
    'an inactive broker with no observed ORM jobs or transitions passes the maintenance preflight');
foreach ([
    ["17 orm-instance@test.service start running\n", '', 'busy'],
    ["17 orm-metrics-collect@test.timer stop waiting\n", '', 'busy'],
    ["17 other.service start running\n", '', 'inactive'],
    ['', "orm-instance@test.service loaded activating start ORM instance\n", 'busy'],
    ['', "orm-broker.service loaded deactivating stop ORM broker\n", 'busy'],
    ['', "orm-cache.service loaded maintenance maintenance ORM cache\n", 'busy'],
    ['', "orm-cache.service loaded refreshing refresh ORM cache\n", 'busy'],
    ['', "orm-cache.service loaded future_state waiting ORM cache\n", 'unavailable'],
    ['', "orm-instance@test.service loaded active running ORM instance\norm-broker.service loaded inactive dead ORM broker\norm-metrics@test.service loaded failed failed ORM metrics\n", 'inactive'],
    ['', "orm-cache.service not-found inactive dead ORM cache\n", 'unavailable'],
    ["invalid systemctl output\n", '', 'unavailable'],
    ["\0", '', 'unavailable'],
    ["17 orm-instance@test.service start unknown\n", '', 'unavailable'],
    ['', "unrecognized unit output\n", 'unavailable'],
    [str_repeat('x', 65537), '', 'unavailable'],
] as [$jobs, $units, $expected]) {
    $result = preflightWithFleet($maintenancePreview,
        static function (array $argv, array $environment) use ($jobs, $units): array {
            if (in_array('is-active', $argv, true)) {
                return ['exit_code' => 3, 'stdout' => "inactive\n"];
            }
            return ['exit_code' => 0, 'stdout' => in_array('list-jobs', $argv, true) ? $jobs : $units];
        });
    $assert($result['state'] === $expected && $result['ready'] === ($expected === 'inactive'),
        "maintenance preflight handles systemd output as {$expected}");
}
$unavailableJobs = preflightWithFleet($maintenancePreview,
    static fn (array $argv, array $environment): array => in_array('is-active', $argv, true)
        ? ['exit_code' => 3, 'stdout' => "inactive\n"] : ['exit_code' => 1, 'stdout' => '']);
$assert(!$unavailableJobs['ready'] && $unavailableJobs['state'] === 'unavailable',
    'a systemd job query failure does not establish an idle system');
$unknownPreflight = preflightWithFleet($maintenancePreview,
    static fn (array $argv, array $environment): array => ['exit_code' => 4, 'stdout' => "unknown\n"]);
$assert($unknownPreflight['required'] && !$unknownPreflight['ready'] && $unknownPreflight['state'] === 'unavailable',
    'an unverifiable broker state fails closed');
$notRequiredRunnerCalled = false;
$notRequiredPreflight = preflightWithFleet($preview,
    static function (array $argv, array $environment) use (&$notRequiredRunnerCalled): array {
        $notRequiredRunnerCalled = true;
        return ['exit_code' => 0, 'stdout' => "active\n"];
    });
$assert(!$notRequiredPreflight['required'] && $notRequiredPreflight['ready'] && !$notRequiredRunnerCalled,
    'a non-maintenance change set does not query or depend on broker state');

// A display-only plan must use the same fleet routing as the coordinator.
foreach ([
    ['', '', 0, 0, 'not_required'],
    ["orm-fleet-backup-step.timer disabled enabled\n", "orm-fleet-backup-step.timer loaded inactive dead Fleet\n", 0, 0, 'not_required'],
    ["orm-fleet-backup-step.timer enabled enabled\n", "orm-fleet-backup-step.timer loaded active waiting Fleet\n", 0, 0, 'active'],
    ["orm-fleet-backup-step.timer enabled enabled\n", "orm-fleet-backup-step.timer loaded inactive dead Fleet\n", 0, 0, 'active'],
    ["orm-fleet-backup-step.timer enabled-runtime enabled\n", "orm-fleet-backup-step.timer loaded inactive dead Fleet\n", 0, 0, 'active'],
    ["orm-fleet-backup-step.timer disabled enabled\n", "orm-fleet-backup-step.timer loaded active waiting Fleet\n", 0, 0, 'active'],
    ["orm-fleet-backup-step.timer masked enabled\n", "orm-fleet-backup-step.timer loaded inactive dead Fleet\n", 0, 0, 'unavailable'],
    ["orm-fleet-backup-step.timer enabled enabled\n", '', 0, 0, 'unavailable'],
    ['', "orm-fleet-backup-step.timer loaded active waiting Fleet\n", 0, 0, 'unavailable'],
    ["orm-fleet-backup-step.timer enabled enabled\n", "orm-fleet-backup-step.timer loaded activating start Fleet\n", 0, 0, 'unavailable'],
    ["orm-fleet-backup-step.timer enabled enabled\n", "orm-fleet-backup-step.timer not-found inactive dead Fleet\n", 0, 0, 'unavailable'],
    ["unexpected enabled\n", '', 0, 0, 'unavailable'],
    ["orm-fleet-backup-step.timer disabled enabled\norm-fleet-backup-step.timer disabled enabled\n", '', 0, 0, 'unavailable'],
    ['', '', 124, 0, 'unavailable'],
    ['', '', 0, 1, 'unavailable'],
    [str_repeat('x', 65537), '', 0, 0, 'unavailable'],
] as [$files, $units, $fileExit, $unitExit, $expected]) {
    $queries = [];
    $result = ReleaseApplyJob::maintenancePreflight($preview,
        static function (array $argv, array $environment) use ($files, $units, $fileExit, $unitExit, &$queries): array {
            if (in_array('--type=timer', $argv, true)) {
                $queries[] = $argv;
                return in_array('list-unit-files', $argv, true)
                    ? ['exit_code' => $fileExit, 'stdout' => $files]
                    : ['exit_code' => $unitExit, 'stdout' => $units];
            }
            if (end($argv) === 'orm-broker.service') {
                return ['exit_code' => 0, 'stdout' => "active\n"];
            }
            throw new RuntimeException('Unexpected systemd query');
        });
    $assert($result['state'] === $expected && $result['ready'] === ($expected !== 'unavailable')
        && $result['required'] === ($expected !== 'not_required'), "fleet preflight handles {$expected}");
    foreach ($queries as $query) {
        $assert(end($query) === 'orm-fleet-backup-step.timer' && in_array('5s', $query, true),
            'fleet preflight queries only the fixed timer with a timeout');
    }
}

$whmPage = file_get_contents(dirname(__DIR__) . '/packaging/whm/cgi/addon_open_redis_manager.php');
$assert(is_string($whmPage)
    && str_contains($whmPage, 'ReleaseApplyJob::maintenancePreflight($updatePreview)'),
    'the WHM preview queries maintenance readiness');
$assert(is_string($whmPage) && str_contains($whmPage, 'name="preview_plan_sha256"')
    && str_contains($whmPage, 'ReleaseApplyJob::previewPlanDigest($updatePreview)'),
    'the WHM confirmation form binds to the displayed release file plan');
$assert(is_string($whmPage)
    && str_contains($whmPage, 'This update requires a maintenance window for ORM services or the fleet backup timer.')
    && str_contains($whmPage, 'The update was not queued.'),
    'the WHM page explains the maintenance requirement and fail-closed result');
$assert(is_string($whmPage)
    && str_contains($whmPage, '($updateMaintenancePreflight[\'ready\'] ?? false) === true'),
    'the WHM queue control is conditional on a passing maintenance preflight');
$assert(is_string($whmPage)
    && str_contains($whmPage, '($updateJobStatus[\'reconciled\'] ?? false) === true')
    && str_contains($whmPage, 'htmlspecialchars((string) ($updateJobStatus[\'message\'] ??'),
    'the WHM page explains verified recovery and escapes unresolved status messages');
$assert(is_string($whmPage)
    && preg_match('/systemctl[^\n]*(?:stop|restart)[^\n]*orm-broker/i', $whmPage) !== 1,
    'the WHM page never stops or restarts the broker');

$id = str_repeat('c', 32);
$record = [
    'schema' => 'orm-update-job-v1', 'id' => $id, 'state' => 'queued',
    'createdAt' => '2026-11-17T10:00:00Z', 'installedVersion' => '0.1.0-dev',
    'candidateVersion' => '0.2.0', 'artifactSha256' => str_repeat('a', 64),
];
$assert(ReleaseApplyJob::normalizeRecord($record, $id) !== null, 'a valid bounded job record is accepted');
$tampered = $record;
$tampered['actor'] = 'browser';
$assert(ReleaseApplyJob::normalizeRecord($tampered, $id) === null, 'unexpected record fields are rejected');
$tampered = $record;
$tampered['state'] = 'running; touch /tmp/x';
$assert(ReleaseApplyJob::normalizeRecord($tampered, $id) === null, 'unknown job states are rejected');
$tampered = $record;
$tampered['id'] = '../other';
$assert(ReleaseApplyJob::normalizeRecord($tampered, $id) === null, 'job path traversal is rejected');

$runnerCalled = false;
$runner = static function (array $argv, array $environment) use (&$runnerCalled): array {
    $runnerCalled = true;
    return ['exit_code' => 0, 'stdout' => ''];
};
$session = [
    'REQUEST_METHOD' => 'POST',
    'REQUEST_URI' => '/cpsess1234567890/cgi/addon_open_redis_manager.php',
];
$denied = submitWithFleet('reseller', $session, $request, $preview, $runner);
$assert(($denied['ok'] ?? true) === false && !$runnerCalled, 'non-root users cannot launch the update worker');
$statusDenied = ReleaseApplyJob::status('reseller', $session, ['job_id' => $id], $runner);
$assert(($statusDenied['ok'] ?? true) === false && !$runnerCalled, 'non-root users cannot inspect job status');
$badId = ReleaseApplyJob::status('root', $session, ['job_id' => '../etc/passwd'], $runner);
$assert(($badId['ok'] ?? true) === false && !$runnerCalled, 'status rejects malformed IDs before process invocation');
$badRequest = $request;
$badRequest['confirm_update'] = '0';
$notConfirmed = submitWithFleet('root', $session, $badRequest, $preview, $runner);
$assert(($notConfirmed['ok'] ?? true) === false && !$runnerCalled, 'an unconfirmed request cannot reach the queue or systemd launcher');

if (getenv('ORM_TEST_FIXED_QUEUE') === '1') {
    $assert(function_exists('posix_geteuid') && posix_geteuid() === 0, 'fixed-path queue integration runs as root');
    $queuePreview = array_replace_recursive(
        $preview,
        ['fileActions' => [['key' => 'broker_handler', 'action' => 'replace']]]
    );
    $queueRequest = $request;
    $queueRequest['preview_plan_sha256'] = ReleaseApplyJob::previewPlanDigest($queuePreview);
    $assert(is_string($queueRequest['preview_plan_sha256']), 'the maintenance queue fixture binds its exact displayed plan');
    $activeLaunchCalled = false;
    $activeSubmission = submitWithFleet('root', $session, $queueRequest, $queuePreview,
        static function (array $argv, array $environment) use (&$activeLaunchCalled): array {
        if (end($argv) === 'orm-broker.service') {
            return ['exit_code' => 0, 'stdout' => "active\n"];
        }
        $activeLaunchCalled = true;
        return ['exit_code' => 0, 'stdout' => ''];
    });
    $activeJobFile = '/var/cpanel/orm/updates/jobs/' . ($activeSubmission['jobId'] ?? '') . '.json';
    $assert(($activeSubmission['ok'] ?? false) === true && $activeLaunchCalled
        && preg_match('/\A\/var\/cpanel\/orm\/updates\/jobs\/[a-f0-9]{32}\.json\z/D', $activeJobFile) === 1
        && is_file($activeJobFile) && unlink($activeJobFile),
        'an active broker queues a maintenance-required update through the verified coordinator');

    $activeSafeProbeCalled = false;
    $activeSafeLaunchCalled = false;
    $activeSafeSubmission = submitWithFleet('root', $session, $request, $preview,
        static function (array $argv, array $environment) use (&$activeSafeProbeCalled, &$activeSafeLaunchCalled): array {
            if (end($argv) === 'orm-broker.service') {
                $activeSafeProbeCalled = true;
                return ['exit_code' => 0, 'stdout' => "active\n"];
            }
            $activeSafeLaunchCalled = true;
            return ['exit_code' => 0, 'stdout' => ''];
        });
    $assert(($activeSafeSubmission['ok'] ?? false) === true
        && !$activeSafeProbeCalled && $activeSafeLaunchCalled,
        'a change set without broker or service files can queue while the broker is active');
    $activeSafeJobFile = '/var/cpanel/orm/updates/jobs/' . ($activeSafeSubmission['jobId'] ?? '') . '.json';
    $assert(preg_match('/\A\/var\/cpanel\/orm\/updates\/jobs\/[a-f0-9]{32}\.json\z/D', $activeSafeJobFile) === 1
        && is_file($activeSafeJobFile) && unlink($activeSafeJobFile),
        'the active-safe queue fixture is removed after it is verified');

    $capturedArgv = null;
    $launchRunner = static function (array $argv, array $environment) use (&$capturedArgv): array {
        if (end($argv) === 'orm-broker.service') {
            return ['exit_code' => 3, 'stdout' => "inactive\n"];
        }
        $capturedArgv = $argv;
        return ['exit_code' => 0, 'stdout' => ''];
    };
    $queued = submitWithFleet('root', $session, $queueRequest, $queuePreview, $launchRunner);
    $assert(($queued['ok'] ?? false) === true,
        'a confirmed preview creates an asynchronous job record: ' . (string) ($queued['message'] ?? 'unknown queue error'));
    $assert(is_array($capturedArgv) && in_array('--no-block', $capturedArgv, true)
        && in_array('--collect', $capturedArgv, true)
        && end($capturedArgv) === $queued['jobId'], 'the launcher receives fixed transient-unit arguments and only the opaque job ID');
    $jobFile = '/var/cpanel/orm/updates/jobs/' . $queued['jobId'] . '.json';
    $stored = json_decode((string) file_get_contents($jobFile), true);
    $assert(ReleaseApplyJob::normalizeRecord($stored, $queued['jobId']) !== null
        && $stored['state'] === 'queued' && $stored['artifactSha256'] === str_repeat('a', 64),
        'the durable queue record binds the accepted release identity');

    $secondLaunchCalled = false;
    $second = submitWithFleet('root', $session, $queueRequest, $queuePreview,
        static function (array $argv, array $environment) use (&$secondLaunchCalled): array {
            $secondLaunchCalled = true;
            return ['exit_code' => 0, 'stdout' => ''];
        });
    $assert(($second['ok'] ?? true) === false && ($second['jobId'] ?? null) === $queued['jobId'] && !$secondLaunchCalled,
        'duplicate submissions are blocked and return the existing job ID');

    $reconciliationAudits = [];
    $status = ReleaseApplyJob::status('root', $session, ['job_id' => $queued['jobId']],
        static fn (array $argv, array $environment): array => ['exit_code' => 0, 'stdout' => ''],
        static function (string $state) use (&$reconciliationAudits): bool {
            $reconciliationAudits[] = $state;
            return true;
        });
    $assert(($status['ok'] ?? false) === true && $status['state'] === 'queued',
        'status reads a bounded job record while its transient unit is active');
    $assert($reconciliationAudits === [], 'routine status reads do not write reconciliation audit events');

    $queuedRecord = json_decode((string) file_get_contents($jobFile), true);
    $queuedRecord['createdAt'] = gmdate('Y-m-d\TH:i:s\Z', time() - 120);
    $assert(file_put_contents($jobFile, json_encode($queuedRecord, JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR) . "\n") !== false
        && chmod($jobFile, 0600), 'prepare a protected stale-job fixture for reconciliation');
    $probeCalled = false;
    $unknown = ReleaseApplyJob::status('root', $session, ['job_id' => $queued['jobId']],
        static function (array $argv, array $environment) use (&$probeCalled): array {
            $probeCalled = true;
            return ['exit_code' => 124, 'stdout' => ''];
        });
    $assert(($unknown['state'] ?? null) === 'queued' && $reconciliationAudits === [] && !$probeCalled,
        'an unavailable systemd probe does not reconcile or audit a stale job');
    $unknownSubmit = submitWithFleet('root', $session, $request, $preview,
        static fn (array $argv, array $environment): array => ['exit_code' => 4, 'stdout' => "unknown\n"]);
    $assert(($unknownSubmit['ok'] ?? true) === false && ($unknownSubmit['jobId'] ?? null) === $queued['jobId'],
        'unknown systemd state blocks a replacement job');
    $queuedRecord['state'] = 'running';
    $assert(file_put_contents($jobFile, json_encode($queuedRecord, JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR) . "\n") !== false,
        'prepare running-state fixture');
    $unknownRunning = ReleaseApplyJob::status('root', $session, ['job_id' => $queued['jobId']],
        static fn (array $argv, array $environment): array => ['exit_code' => 1, 'stdout' => '']);
    $assert(($unknownRunning['state'] ?? null) === 'running' && $reconciliationAudits === [],
        'a failed systemd query preserves a running job');
    $queuedRecord['state'] = 'queued';
    $assert(file_put_contents($jobFile, json_encode($queuedRecord, JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR) . "\n") !== false,
        'restore queued-state fixture');
    $reconciled = ReleaseApplyJob::status('root', $session, ['job_id' => $queued['jobId']],
        static fn (array $argv, array $environment): array => ['exit_code' => 3, 'stdout' => 'inactive'],
        static function (string $state) use (&$reconciliationAudits): bool {
            $reconciliationAudits[] = $state;
            return true;
        });
    $assert(($reconciled['ok'] ?? false) === true && $reconciled['state'] === 'queued'
        && $reconciliationAudits === [],
        'an inactive observation cannot reconcile a stale job while a start may be pending');
    @unlink($jobFile);

    $submitReconciliationAudits = [];
    $staleQueueJob = submitWithFleet('root', $session, $request, $preview,
        static fn (array $argv, array $environment): array => ['exit_code' => 0, 'stdout' => '']);
    $staleQueueFile = '/var/cpanel/orm/updates/jobs/' . ($staleQueueJob['jobId'] ?? '') . '.json';
    $staleQueueRecord = json_decode((string) file_get_contents($staleQueueFile), true);
    $staleQueueRecord['createdAt'] = gmdate('Y-m-d\TH:i:s\Z', time() - 120);
    $assert(file_put_contents($staleQueueFile, json_encode($staleQueueRecord, JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR) . "\n") !== false
        && chmod($staleQueueFile, 0600), 'prepare a stale queue-scan fixture');
    $replacement = submitWithFleet('root', $session, $request, $preview,
        static function (array $argv, array $environment): array {
            return str_contains((string) end($argv), 'orm-release-apply-')
                ? ['exit_code' => 3, 'stdout' => 'inactive']
                : ['exit_code' => 0, 'stdout' => ''];
        },
        static function (string $state) use (&$submitReconciliationAudits): bool {
            $submitReconciliationAudits[] = $state;
            return true;
        });
    $assert(($replacement['ok'] ?? true) === false && ($replacement['jobId'] ?? null) === ($staleQueueJob['jobId'] ?? null)
        && $submitReconciliationAudits === [],
        'an inactive observation cannot permit a replacement while the earlier job is unresolved');
    @unlink($staleQueueFile);
    if (is_string($replacement['jobId'] ?? null)) {
        @unlink('/var/cpanel/orm/updates/jobs/' . $replacement['jobId'] . '.json');
    }
    foreach (['nonzero', 'timeout', 'malformed', 'exception'] as $case) {
        $ambiguous = submitWithFleet('root', $session, $request, $preview,
            static function (array $argv, array $environment) use ($case): mixed {
                if ($case === 'exception') {
                    throw new RuntimeException('launch error');
                }
                return match ($case) {
                    'nonzero' => ['exit_code' => 1, 'stdout' => ''],
                    'timeout' => ['exit_code' => 124, 'stdout' => ''],
                    default => ['exit_code' => 0],
                };
            });
        $ambiguousId = $ambiguous['jobId'] ?? '';
        $ambiguousPath = '/var/cpanel/orm/updates/jobs/' . $ambiguousId . '.json';
        $persisted = json_decode((string) @file_get_contents($ambiguousPath), true);
        $assert(($ambiguous['ok'] ?? true) === false && ($persisted['state'] ?? null) === 'queued',
            "ambiguous $case launch leaves the protected queued record intact");
        $retryLaunched = false;
        $retry = submitWithFleet('root', $session, $request, $preview,
            static function (array $argv, array $environment) use (&$retryLaunched): array {
                $retryLaunched = true;
                return ['exit_code' => 0, 'stdout' => ''];
            });
        $assert(($retry['ok'] ?? true) === false && ($retry['jobId'] ?? null) === $ambiguousId && !$retryLaunched,
            "ambiguous $case launch prevents an immediate replacement");
        @unlink($ambiguousPath);
    }

    $writeRecoveryFixture = static function (): array {
        $recoveryId = bin2hex(random_bytes(16));
        $path = '/var/cpanel/orm/updates/jobs/' . $recoveryId . '.json';
        $fixture = [
            'schema' => 'orm-update-job-v2',
            'id' => $recoveryId,
            'state' => 'recovery_required',
            'createdAt' => gmdate('Y-m-d\\TH:i:s\\Z'),
            'startedAt' => gmdate('Y-m-d\\TH:i:s\\Z'),
            'installedVersion' => '1.0.0',
            'candidateVersion' => '2.0.0',
            'artifactSha256' => str_repeat('a', 64),
            'previewPlanSha256' => str_repeat('b', 64),
        ];
        if (file_put_contents($path, json_encode($fixture, JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR) . "\n") === false
            || !chmod($path, 0600)) {
            throw new RuntimeException('Could not write an isolated recovery-required queue fixture.');
        }
        return [$recoveryId, $path];
    };

    [$successRecoveryId, $successRecoveryPath] = $writeRecoveryFixture();
    $verifierArgv = null;
    $verificationSawUnlockedQueue = false;
    $submitDuringVerification = null;
    $nestedSubmitLaunched = false;
    $successAudits = [];
    $verifiedSuccess = ReleaseApplyJob::status('root', $session, ['job_id' => $successRecoveryId],
        static function (array $argv, array $environment) use (
            &$verifierArgv,
            &$verificationSawUnlockedQueue,
            &$submitDuringVerification,
            &$nestedSubmitLaunched,
            $session,
            $request,
            $preview
        ): array {
            $verifierArgv = $argv;
            $queue = @fopen('/var/cpanel/orm/updates/jobs/queue.lock', 'c+b');
            if (is_resource($queue)) {
                $verificationSawUnlockedQueue = flock($queue, LOCK_EX | LOCK_NB);
                if ($verificationSawUnlockedQueue) {
                    flock($queue, LOCK_UN);
                }
                fclose($queue);
            }
            if ($verificationSawUnlockedQueue) {
                $submitDuringVerification = submitWithFleet('root', $session, $request, $preview,
                    static function (array $submitArgv, array $submitEnvironment) use (&$nestedSubmitLaunched): array {
                        $nestedSubmitLaunched = true;
                        return ['exit_code' => 0, 'stdout' => ''];
                    });
            }
            return ['exit_code' => 0, 'stdout' => "success\n"];
        },
        static function (string $state) use (&$successAudits): bool {
            $successAudits[] = $state;
            return true;
        });
    $successRecord = json_decode((string) file_get_contents($successRecoveryPath), true);
    $assert(($verifiedSuccess['state'] ?? null) === 'succeeded' && ($verifiedSuccess['reconciled'] ?? false) === true
        && ($successRecord['state'] ?? null) === 'succeeded' && $verificationSawUnlockedQueue
        && ($submitDuringVerification['ok'] ?? true) === false
        && ($submitDuringVerification['jobId'] ?? null) === $successRecoveryId && !$nestedSubmitLaunched
        && str_contains((string) ($verifiedSuccess['message'] ?? ''), 'candidate release')
        && is_array($verifierArgv) && array_slice($verifierArgv, -6) === [
            '--verify-complete', $successRecoveryId, '1.0.0', '2.0.0', str_repeat('a', 64), str_repeat('b', 64),
        ] && $successAudits === ['succeeded'],
        'verified success reconciles atomically after releasing the queue lock and records one sanitized audit event');
    $repeatVerifierCalled = false;
    $repeatSuccess = ReleaseApplyJob::status('root', $session, ['job_id' => $successRecoveryId],
        static function (array $argv, array $environment) use (&$repeatVerifierCalled): array {
            $repeatVerifierCalled = true;
            return ['exit_code' => 1, 'stdout' => ''];
        });
    $assert(($repeatSuccess['state'] ?? null) === 'succeeded' && !$repeatVerifierCalled && $successAudits === ['succeeded'],
        'terminal reconciliation is stable and repeated status reads do not verify or duplicate audit records');
    @unlink($successRecoveryPath);

    [$rollbackRecoveryId, $rollbackRecoveryPath] = $writeRecoveryFixture();
    $rollbackAudits = [];
    $verifiedRollback = ReleaseApplyJob::status('root', $session, ['job_id' => $rollbackRecoveryId],
        static fn (array $argv, array $environment): array => ['exit_code' => 0, 'stdout' => "rolled_back\n"],
        static function (string $state) use (&$rollbackAudits): bool {
            $rollbackAudits[] = $state;
            return true;
        });
    $rollbackRecord = json_decode((string) file_get_contents($rollbackRecoveryPath), true);
    $assert(($verifiedRollback['state'] ?? null) === 'failed' && ($verifiedRollback['reconciled'] ?? false) === true
        && ($rollbackRecord['state'] ?? null) === 'failed'
        && str_contains((string) ($verifiedRollback['message'] ?? ''), 'after rollback')
        && $rollbackAudits === ['failed'],
        'verified rollback reconciles the job to failed while retaining its history');
    @unlink($rollbackRecoveryPath);

    [$ambiguousRecoveryId, $ambiguousRecoveryPath] = $writeRecoveryFixture();
    $ambiguousRecoveryAudits = [];
    $ambiguousRecovery = ReleaseApplyJob::status('root', $session, ['job_id' => $ambiguousRecoveryId],
        static fn (array $argv, array $environment): array => ['exit_code' => 0, 'stdout' => "success"],
        static function (string $state) use (&$ambiguousRecoveryAudits): bool {
            $ambiguousRecoveryAudits[] = $state;
            return true;
        });
    $blockedRecoverySubmit = submitWithFleet('root', $session, $request, $preview,
        static fn (array $argv, array $environment): array => ['exit_code' => 0, 'stdout' => '']);
    $ambiguousRecoveryRecord = json_decode((string) file_get_contents($ambiguousRecoveryPath), true);
    $assert(($ambiguousRecovery['state'] ?? null) === 'recovery_required'
        && ($ambiguousRecoveryRecord['state'] ?? null) === 'recovery_required'
        && ($blockedRecoverySubmit['ok'] ?? true) === false
        && ($blockedRecoverySubmit['jobId'] ?? null) === $ambiguousRecoveryId
        && $ambiguousRecoveryAudits === [],
        'malformed verification output preserves recovery-required history and blocks a replacement update');
    @unlink($ambiguousRecoveryPath);
}

fwrite(STDOUT, "Release apply job contract checks passed: {$assertions}\n");
