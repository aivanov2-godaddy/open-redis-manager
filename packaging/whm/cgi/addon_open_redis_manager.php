<?php
declare(strict_types=1);

require_once '/usr/local/cpanel/3rdparty/orm/src/Orm/Security/SessionRequestGuard.php';
if (\Orm\Security\SessionRequestGuard::rejectsMutation($_SERVER)) {
    http_response_code(403);
    exit;
}

require_once '/usr/local/cpanel/php/WHM.php';
require_once '/usr/local/cpanel/3rdparty/orm/src/Orm/Security/WhmAcl.php';
require_once '/usr/local/cpanel/3rdparty/orm/src/Orm/Backend/BackendDiscovery.php';
require_once '/usr/local/cpanel/3rdparty/orm/src/Orm/Backend/PersistenceChangePreview.php';
require_once '/usr/local/cpanel/3rdparty/orm/src/Orm/Backend/BackendPolicyStore.php';
require_once '/usr/local/cpanel/3rdparty/orm/src/Orm/Backend/ProviderPolicyStore.php';
require_once '/usr/local/cpanel/3rdparty/orm/src/Orm/Security/WhmAuditLog.php';
require_once '/usr/local/cpanel/3rdparty/orm/src/Orm/Security/WhmAuditEventWriter.php';
require_once '/usr/local/cpanel/3rdparty/orm/src/Orm/Security/WhmSecurityReportPolicyStore.php';
require_once '/usr/local/cpanel/3rdparty/orm/src/Orm/Security/WhmSecurityReport.php';
require_once '/usr/local/cpanel/3rdparty/orm/src/Orm/Security/WhmSupportReport.php';
require_once '/usr/local/cpanel/3rdparty/orm/src/Orm/Cpanel/BrokerClient.php';
require_once '/usr/local/cpanel/3rdparty/orm/src/Orm/Cpanel/HealthGuidance.php';
require_once '/usr/local/cpanel/3rdparty/orm/src/Orm/Update/ReleasePreview.php';
require_once '/usr/local/cpanel/3rdparty/orm/src/Orm/Update/SignedReleaseIndex.php';
require_once '/usr/local/cpanel/3rdparty/orm/src/Orm/Update/RemoteReleaseFeed.php';
require_once '/usr/local/cpanel/3rdparty/orm/src/Orm/Update/ReleaseApplyJob.php';
$nativeInstallBridgePath = '/usr/local/cpanel/3rdparty/orm/src/Orm/Backend/NativeInstall.php';
$nativeInstallBridgeTrusted = static function (string $path): bool {
    foreach (['/usr', '/usr/local', '/usr/local/cpanel', '/usr/local/cpanel/3rdparty', '/usr/local/cpanel/3rdparty/orm', '/usr/local/cpanel/3rdparty/orm/src', '/usr/local/cpanel/3rdparty/orm/src/Orm', '/usr/local/cpanel/3rdparty/orm/src/Orm/Backend'] as $directory) {
        $stat = @lstat($directory);
        if (!is_array($stat) || ($stat['mode'] & 0170000) !== 0040000 || $stat['uid'] !== 0 || ($stat['mode'] & 0022) !== 0) {
            return false;
        }
    }
    $stat = @lstat($path);
    return is_array($stat) && ($stat['mode'] & 0170000) === 0100000 && $stat['uid'] === 0
        && $stat['nlink'] === 1 && ($stat['mode'] & 0022) === 0;
};
if ($nativeInstallBridgeTrusted($nativeInstallBridgePath)) {
    require_once $nativeInstallBridgePath;
}

$authenticatedUser = $_ENV['REMOTE_USER'] ?? getenv('REMOTE_USER');
$authenticatedUser = is_string($authenticatedUser) ? $authenticatedUser : null;
$authorized = \Orm\Security\WhmAcl::allowsAdministrativeAccess($authenticatedUser);
$rootAuthorized = $authorized && $authenticatedUser === 'root';
if ($authorized) {
    if (!\Orm\Security\WhmSecurityReport::registerMaintenanceAdmissionShutdown()) {
        http_response_code(503);
        header('Retry-After: 30');
        header('Cache-Control: private, no-store, max-age=0');
        echo 'Open Redis Manager is temporarily unavailable while maintenance is active. Please retry shortly.';
        exit;
    }
}
$report = $authorized ? (new \Orm\Backend\BackendDiscovery())->discover() : null;
$selectableBackends = is_array($report)
    ? array_values(array_filter($report['backends'] ?? [], static fn (array $backend): bool => ($backend['status'] ?? null) === 'detected'))
    : [];
$policyStore = new \Orm\Backend\BackendPolicyStore();
$policy = $rootAuthorized ? $policyStore->selectedMode() : null;
$providerPolicyStore = new \Orm\Backend\ProviderPolicyStore();
$providerPolicy = $rootAuthorized ? $providerPolicyStore->load() : null;
$securityReportPolicyStore = new \Orm\Security\WhmSecurityReportPolicyStore();
$securityReportPolicy = $rootAuthorized ? $securityReportPolicyStore->load() : null;
$fleetOffset = filter_var($_GET['offset'] ?? 0, FILTER_VALIDATE_INT, ['options' => ['min_range' => 0, 'max_range' => 10000]]);
$fleetOffset = $fleetOffset === false ? 0 : $fleetOffset;
$fleetSearchMode = isset($_GET['fleet_query']) || isset($_GET['fleet_state']);
$fleetQuery = $_GET['fleet_query'] ?? '';
$fleetState = $_GET['fleet_state'] ?? 'all';
$fleetSearchValid = is_string($fleetQuery) && preg_match('/\A[a-zA-Z0-9_-]{0,16}\z/', $fleetQuery) === 1
    && is_string($fleetState) && in_array($fleetState, ['all', 'running', 'starting', 'stopping', 'stopped', 'failed', 'unhealthy'], true);
$fleetQuery = $fleetSearchValid ? $fleetQuery : '';
$fleetState = $fleetSearchValid ? $fleetState : 'all';
$fleetClient = new \Orm\Cpanel\BrokerClient();
$fleetPage = $rootAuthorized && $fleetSearchValid
    ? ($fleetSearchMode ? $fleetClient->requestFleetPage($fleetOffset, $fleetQuery, $fleetState)
        : $fleetClient->requestFleetPage($fleetOffset)) : null;
$fleetPageUrl = static function (int $offset) use ($fleetSearchMode, $fleetQuery, $fleetState): string {
    $params = ['offset' => $offset];
    if ($fleetSearchMode) {
        $params['fleet_query'] = $fleetQuery;
        $params['fleet_state'] = $fleetState;
    }
    return '?' . http_build_query($params, '', '&', PHP_QUERY_RFC3986);
};
$fleetJobCapabilities = null;
$fleetJobHistory = null;
$fleetJobBlocker = null;
$fleetJobStatus = null;
$fleetJobSubmit = null;
$fleetJobMessage = null;
$fleetJobRequestId = null;
$fleetJobIssuedAt = null;
$fleetJobAction = $_POST['orm_action'] ?? null;
$fleetJobPost = $rootAuthorized && \Orm\Security\SessionRequestGuard::allowsMutation($_SERVER)
    && is_string($fleetJobAction)
    && in_array($fleetJobAction, ['fleet.backup.jobs.history', 'fleet.backup.jobs.status',
        'fleet.backup.jobs.submit'], true);
if ($fleetJobPost) {
    header('Cache-Control: private, no-store, max-age=0');
    header('Referrer-Policy: no-referrer');
    header('X-Content-Type-Options: nosniff');
    $hasFields = static function (array $expected): bool {
        $actual = array_keys($_POST);
        sort($actual);
        sort($expected);
        return $actual === $expected;
    };
    if ($fleetJobAction === 'fleet.backup.jobs.history') {
        if (!$hasFields(['orm_action'])) {
            $fleetJobMessage = ['type' => 'error', 'text' => 'The backup job request was not valid.'];
        } else {
            $fleetJobCapabilities = $fleetClient->fleetBackupJobCapabilities();
            $fleetJobHistory = $fleetClient->fleetBackupJobHistory();
            // Mirror the store's new-request checks for the displayed history only.
            // Submission must still allow an exact replay of an uncertain request.
            if (($fleetJobHistory['success'] ?? false) !== true) {
                $fleetJobBlocker = 'Refresh job history before starting a new backup.';
            } else {
                foreach ($fleetJobHistory['jobs'] as $receipt) {
                    if (!in_array($receipt['state'], ['complete', 'partial', 'unknown'], true)) {
                        $fleetJobBlocker = 'A fleet backup job is active. Check its status before starting another job.';
                        break;
                    }
                    if ($receipt['state'] === 'unknown' || $receipt['counts']['unknown'] > 0
                        || $receipt['counts']['cap_exceeded'] > 0 || $receipt['counts']['pending'] > 0) {
                        $fleetJobBlocker = 'Unresolved backup coverage blocks new jobs. Review the affected receipts before proceeding.';
                        break;
                    }
                }
                if ($fleetJobBlocker === null && $fleetJobHistory['total_jobs'] >= 16) {
                    $fleetJobBlocker = 'Backup history is full. Preserve the 16 retained receipts for operator review. New jobs are blocked.';
                }
            }
            if (($fleetJobCapabilities['success'] ?? false) !== true) {
                $fleetJobMessage = ['type' => 'error', 'text' => 'The backup worker readiness could not be verified. Submitting a job is unavailable.'];
            } elseif (($fleetJobHistory['success'] ?? false) !== true) {
                $fleetJobMessage = ['type' => 'error', 'text' => 'Job history could not be verified. A new queue may not have a history yet; this is not proof that no job exists.'];
            }
        }
    } elseif ($fleetJobAction === 'fleet.backup.jobs.status') {
        $jobId = $_POST['job_id'] ?? null;
        $offsetRaw = $_POST['job_offset'] ?? null;
        if (!$hasFields(['orm_action', 'job_id', 'job_offset']) || !is_string($jobId)
            || preg_match('/\A[a-f0-9]{32}\z/', $jobId) !== 1
            || !is_string($offsetRaw) || preg_match('/\A(?:0|[1-9][0-9]{0,4})\z/', $offsetRaw) !== 1
            || (int) $offsetRaw > 10000) {
            $fleetJobMessage = ['type' => 'error', 'text' => 'Choose a valid job and page before checking status.'];
        } else {
            $fleetJobStatus = $fleetClient->fleetBackupJobStatus($jobId, (int) $offsetRaw);
            if (($fleetJobStatus['success'] ?? false) !== true) {
                $fleetJobMessage = ['type' => 'error', 'text' => 'The job status could not be verified. Check recent jobs before retrying an operation.'];
            }
        }
    } else {
        $requestId = $_POST['request_id'] ?? null;
        $issuedRaw = $_POST['issued_at'] ?? null;
        $confirmed = $_POST['partial_results_possible'] ?? null;
        if (!$hasFields(['orm_action', 'request_id', 'issued_at', 'partial_results_possible'])
            || !is_string($requestId) || preg_match('/\A[a-f0-9]{32}\z/', $requestId) !== 1
            || !is_string($issuedRaw) || preg_match('/\A[1-9][0-9]{9}\z/', $issuedRaw) !== 1
            || $confirmed !== '1') {
            $fleetJobMessage = ['type' => 'error', 'text' => 'Confirm the partial-results warning on a fresh backup form. No job was submitted.'];
        } else {
            $fleetJobRequestId = $requestId;
            $fleetJobIssuedAt = (int) $issuedRaw;
            $fleetJobCapabilities = $fleetClient->fleetBackupJobCapabilities();
            if (($fleetJobCapabilities['success'] ?? false) !== true
                || ($fleetJobCapabilities['submit_ready'] ?? false) !== true) {
                $fleetJobMessage = ['type' => 'error', 'text' => 'The scheduled backup worker is not verified. No job was submitted.'];
            } else {
                $fleetJobSubmit = $fleetClient->submitFleetBackupJob($requestId, $fleetJobIssuedAt);
                if (($fleetJobSubmit['success'] ?? false) === true) {
                    $fleetJobMessage = ['type' => 'success', 'text' => 'The job was accepted. This receipt does not mean every account was backed up. Check status and coverage.'];
                } elseif (($fleetJobSubmit['error'] ?? null) === 'job_active') {
                    $fleetJobMessage = ['type' => 'error', 'text' => 'A fleet backup job is already active. Check recent jobs before another submission.'];
                } elseif (($fleetJobSubmit['error'] ?? null) === 'worker_unavailable') {
                    $fleetJobMessage = ['type' => 'error', 'text' => 'The scheduled backup worker is unavailable. No job was queued.'];
                } elseif (($fleetJobSubmit['error'] ?? null) === 'rate_limited') {
                    $fleetJobMessage = ['type' => 'error', 'text' => 'Wait before retrying the same request ID; the rate limit does not prove a job was queued.'];
                } else {
                    $fleetJobMessage = ['type' => 'error', 'text' => 'The submission outcome could not be verified. Check recent jobs before retrying the same request ID.'];
                }
            }
        }
    }
}
if (($fleetJobCapabilities['success'] ?? false) === true
    && ($fleetJobCapabilities['submit_ready'] ?? false) === true
    && $fleetJobBlocker === null && $fleetJobSubmit === null && $fleetJobRequestId === null) {
    try {
        $fleetJobRequestId = bin2hex(random_bytes(16));
        $fleetJobIssuedAt = time();
    } catch (\Throwable) {
        $fleetJobMessage = ['type' => 'error', 'text' => 'A new request ID could not be created. Submitting a job is unavailable.'];
    }
}
$providerEventStatus = $rootAuthorized ? $fleetClient->providerEventStatus() : null;
$providerEventQueue = $rootAuthorized ? $fleetClient->providerEventQueueStatus() : null;
$providerEventMessage = null;
$fleetSummary = null;
$fleetSummaryMessage = null;
$nativeInstallResult = null;
$nativeInstallEnabled = $rootAuthorized && class_exists(\Orm\Backend\NativeInstall::class, false)
    && \Orm\Backend\NativeInstall::rolloutEnabled();
if ($rootAuthorized && \Orm\Security\SessionRequestGuard::allowsWhmRead($_SERVER)) {
    header('Cache-Control: private, no-store, max-age=0');
    header('Referrer-Policy: no-referrer');
    header('X-Content-Type-Options: nosniff');
    $nativeInstallResult = class_exists(\Orm\Backend\NativeInstall::class, false)
        ? \Orm\Backend\NativeInstall::request($authenticatedUser ?? '', $authorized, $_SERVER, ['orm_action' => 'native.status'])
        : ['state' => 'unavailable'];
}
if ($rootAuthorized && \Orm\Security\SessionRequestGuard::allowsMutation($_SERVER)) {
    $nativeAction = $_POST['orm_action'] ?? null;
    if (in_array($nativeAction, ['native.install', 'native.reconcile', 'native.status'], true)) {
        header('Cache-Control: private, no-store, max-age=0');
        header('Referrer-Policy: no-referrer');
        header('X-Content-Type-Options: nosniff');
        $nativeInstallResult = class_exists(\Orm\Backend\NativeInstall::class, false)
            ? \Orm\Backend\NativeInstall::request($authenticatedUser ?? '', $authorized, $_SERVER, $_POST)
            : ['state' => 'unavailable'];
    }
}
if ($rootAuthorized && \Orm\Security\SessionRequestGuard::allowsMutation($_SERVER)
    && ($_POST['orm_action'] ?? null) === 'fleet.summary') {
    $fleetSummary = $fleetClient->requestFleetSummary();
    $fleetSummaryMessage = $fleetSummary === null
        ? ['type' => 'error', 'text' => 'The fleet summary could not be verified. Refresh the page and try again.']
        : ['type' => 'success', 'text' => 'Fleet summary loaded from verified account records and recent scheduled metric snapshots.'];
}
$transportStatus = null;
$transportMessage = null;
if ($rootAuthorized && \Orm\Security\SessionRequestGuard::allowsMutation($_SERVER)
    && ($_POST['orm_action'] ?? null) === 'fleet.transport.status') {
    header('Cache-Control: private, no-store, max-age=0');
    header('Pragma: no-cache');
    header('Referrer-Policy: no-referrer');
    $transportAccount = $_POST['username'] ?? null;
    if (!is_string($transportAccount) || preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $transportAccount) !== 1) {
        $transportMessage = 'Enter a valid cPanel account name to inspect.';
    } else {
        $result = $fleetClient->requestFleetTransportStatus($transportAccount);
        if ($result === null || !$result['success']) {
            $transportMessage = 'The direct-instance transport state could not be verified. The account may be unconfigured, unavailable, or served by an older broker.';
        } else {
            $transportStatus = $result;
        }
    }
}
$persistenceStatus = null;
$persistenceMessage = null;
$persistencePlan = null;
$persistenceModePlan = null;
if ($rootAuthorized && \Orm\Security\SessionRequestGuard::allowsMutation($_SERVER)
    && ($_POST['orm_action'] ?? null) === 'fleet.persistence.status') {
    header('Cache-Control: private, no-store, max-age=0');
    header('Pragma: no-cache');
    header('Referrer-Policy: no-referrer');
    $persistenceAccount = $_POST['username'] ?? null;
    $requestedDatabases = $_POST['target_databases'] ?? null;
    $requestedMode = $_POST['target_persistence_mode'] ?? null;
    if ($requestedMode !== null && (!is_string($requestedMode)
        || !in_array($requestedMode, ['none', 'rdb', 'aof', 'both'], true) || $requestedDatabases !== null)) {
        $persistenceMessage = 'Choose one recognized persistence preview mode.';
    } elseif ($requestedDatabases !== null && (!is_string($requestedDatabases)
        || preg_match('/\A(?:[1-9]|1[0-6])\z/', $requestedDatabases) !== 1)) {
        $persistenceMessage = 'Choose a database count from 1 through 16.';
    } elseif (!is_string($persistenceAccount) || preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $persistenceAccount) !== 1) {
        $persistenceMessage = 'Enter a valid cPanel account name to inspect.';
    } else {
        $result = $fleetClient->requestFleetPersistenceStatus($persistenceAccount);
        if ($result === null || !$result['success']) {
            $persistenceMessage = 'The direct-instance persistence settings could not be verified. The account may be unconfigured, unavailable, or served by an older broker.';
        } else {
            $persistenceStatus = $result;
            if (is_string($requestedMode)) {
                $persistenceModePlan = \Orm\Backend\PersistenceChangePreview::persistenceMode($result, $requestedMode, time());
                if ($persistenceModePlan === null) {
                    $persistenceMessage = 'A fresh, matching running configuration is required for a persistence preview.';
                }
            }
            if (is_string($requestedDatabases)) {
                $persistencePlan = \Orm\Backend\PersistenceChangePreview::databaseCount($result, $requestedDatabases, time());
                if ($persistencePlan === null) {
                    $persistenceMessage = 'A fresh, matching running configuration is required for a database-count preview.';
                }
            }
        }
    }
}
$fleetMaintenance = null;
$fleetMaintenanceMessage = null;
$maintenanceNext = null;
$fleetMaintenanceAction = $_POST['orm_action'] ?? null;
if ($rootAuthorized && \Orm\Security\SessionRequestGuard::allowsMutation($_SERVER)
    && is_string($fleetMaintenanceAction)
    && in_array($fleetMaintenanceAction, [
        'fleet.maintenance.start', 'fleet.maintenance.next', 'fleet.maintenance.cancel',
    ], true)) {
    header('Cache-Control: private, no-store, max-age=0');
    header('Pragma: no-cache');
    header('Referrer-Policy: no-referrer');
    header('X-Content-Type-Options: nosniff');
    $jobId = $_POST['maintenance_job_id'] ?? null;
    $afterScanned = $_POST['maintenance_after_scanned'] ?? null;
    $cursor = is_string($afterScanned)
        && preg_match('/\A(?:0|[1-9][0-9]{0,4})\z/', $afterScanned) === 1
        && (int) $afterScanned <= 10000 ? (int) $afterScanned : null;
    $verb = substr($fleetMaintenanceAction, strlen('fleet.maintenance.'));
    $result = $fleetClient->requestFleetMaintenance(
        $verb, $verb === 'start' ? null : (is_string($jobId) ? $jobId : null),
        $verb === 'next' ? $cursor : null
    );
    // A Next reply may be lost after the broker committed its page. Only the
    // original cursor can request that page again without skipping findings.
    if ($verb === 'next' && is_string($jobId) && preg_match('/\A[a-f0-9]{32}\z/', $jobId) === 1
        && $cursor !== null && $cursor > 0 && $cursor < 10000
        && ($result === null || in_array($result['error'] ?? null, ['rate_limited', 'operation_in_progress'], true))) {
        $maintenanceNext = ['job_id' => $jobId, 'after_scanned' => $cursor];
    }
    if ($result === null) {
        $fleetMaintenanceMessage = ['type' => 'error', 'text' =>
            'Fleet maintenance coverage is unavailable: the response could not be verified. The broker may be unavailable or older than this page.'];
    } elseif (!$result['success']) {
        $errors = [
            'inventory_unavailable' => 'The protected ORM inventory could not be read within its bounds.',
            'inventory_changed' => 'The ORM inventory changed during the scan. Start a new scan.',
            'job_unavailable' => 'This scan job is no longer available. Start a new scan.',
            'job_expired' => 'This scan job expired. Start a new scan.',
            'audit_unavailable' => 'The scan audit event could not be recorded.',
            'rate_limited' => 'Wait before requesting another fleet maintenance page.',
            'operation_in_progress' => 'The broker is busy. Wait for the current operation to finish.',
        ];
        $fleetMaintenanceMessage = ['type' => 'error', 'text' => 'Fleet maintenance coverage is unavailable. '
            . ($errors[$result['error']] ?? 'The fleet maintenance request was rejected.')];
    } elseif ($verb === 'cancel') {
        $fleetMaintenanceMessage = ['type' => 'success', 'text' => 'The in-memory fleet maintenance job was cancelled. No account or service was changed.'];
    } else {
        $fleetMaintenance = $result;
        if ($result['remaining'] > 0) {
            $maintenanceNext = ['job_id' => $result['job_id'], 'after_scanned' => $result['scanned']];
        }
        $fleetMaintenanceMessage = ['type' => 'success', 'text' =>
            $result['coverage'] === 'complete'
                ? 'The bounded scan finished with complete metadata coverage.'
                : 'The scan has partial coverage. Review the counts and continue if accounts remain.'];
    }
}
$fleetHistory = null;
$fleetHistoryRange = '24h';
$fleetHistoryMessage = null;
if ($rootAuthorized && \Orm\Security\SessionRequestGuard::allowsMutation($_SERVER)
    && ($_POST['orm_action'] ?? null) === 'fleet.history') {
    header('Cache-Control: private, no-store, max-age=0');
    header('Pragma: no-cache');
    header('Referrer-Policy: no-referrer');
    header('X-Content-Type-Options: nosniff');
    $requestedRange = $_POST['history_range'] ?? null;
    if (!is_string($requestedRange) || !in_array($requestedRange, ['24h', '7d'], true)) {
        $fleetHistoryMessage = ['type' => 'error', 'text' => 'Choose a valid history range and try again.'];
    } else {
        $fleetHistoryRange = $requestedRange;
        $fleetHistory = $fleetClient->requestFleetHistory($requestedRange);
        $fleetHistoryMessage = $fleetHistory === null
            ? ['type' => 'error', 'text' => 'Fleet history could not be verified. The broker may be unavailable or older than this page. No usage is assumed for missing data.']
            : ['type' => 'success', 'text' => 'Fleet history loaded from verified, stored ORM-managed direct-instance samples.'];
    }
}
$fleetHistorySeries = static function (array $buckets, string $field): array {
    $count = count($buckets);
    $maximum = 0;
    foreach ($buckets as $bucket) {
        $value = $bucket[$field] ?? null;
        if (is_int($value) && $value >= 0) {
            $maximum = max($maximum, $value);
        }
    }
    $scale = max(1, $maximum);
    $paths = [];
    $dots = [];
    $segment = [];
    $flush = static function () use (&$segment, &$paths, &$dots): void {
        if (count($segment) === 1) {
            $dots[] = explode(',', substr($segment[0], 1), 2);
        } elseif ($segment !== []) {
            $paths[] = implode(' ', $segment);
        }
        $segment = [];
    };
    foreach ($buckets as $index => $bucket) {
        $value = $bucket[$field] ?? null;
        if (!is_int($value) || $value < 0) {
            $flush();
            continue;
        }
        $x = number_format(20 + 680 * $index / max(1, $count - 1), 2, '.', '');
        $y = number_format(140 - 120 * $value / $scale, 2, '.', '');
        $segment[] = (count($segment) === 0 ? 'M' : 'L') . $x . ',' . $y;
    }
    $flush();
    return ['paths' => $paths, 'dots' => $dots, 'maximum' => $maximum];
};
$updatePreview = null;
$releaseDiscovery = null;
$candidateList = null;
$candidatePreview = null;
$updateApplyMessage = null;
$updateJobStatus = null;
$updateMaintenancePreflight = null;
$updateAuditWarning = false;
if ($rootAuthorized && \Orm\Security\SessionRequestGuard::allowsMutation($_SERVER)) {
    $updateAction = $_POST['orm_action'] ?? null;
    if (in_array($updateAction, ['update.discovery', 'update.candidate.list', 'update.candidate.preview',
        'update.preview', 'update.apply', 'update.status'], true)) {
        header('Cache-Control: private, no-store, max-age=0');
        header('X-Content-Type-Options: nosniff');
    }
    if ($updateAction === 'update.discovery') {
        $releaseDiscovery = \Orm\Update\LocalReleaseDiscovery::run(
            $authenticatedUser ?? '', $_SERVER, ($_POST['verify_metadata'] ?? null) === '1'
        );
        $updateAuditWarning = !\Orm\Security\WhmAuditEventWriter::updateDiscovery(($releaseDiscovery['ok'] ?? false) === true);
    } elseif ($updateAction === 'update.candidate.list') {
        $candidateList = \Orm\Update\LocalReleaseDiscovery::listCandidates($authenticatedUser ?? '', $_SERVER, $_POST);
    } elseif ($updateAction === 'update.candidate.preview') {
        $candidatePreview = \Orm\Update\LocalReleaseDiscovery::previewCandidate($authenticatedUser ?? '', $_SERVER, $_POST);
        $updateAuditWarning = !\Orm\Security\WhmAuditEventWriter::updatePreview(($candidatePreview['ok'] ?? false) === true);
    } elseif ($updateAction === 'update.preview') {
        $updatePreview = \Orm\Update\ReleasePreview::run($authenticatedUser ?? '', $_SERVER);
        $updateAuditWarning = !\Orm\Security\WhmAuditEventWriter::updatePreview(($updatePreview['ok'] ?? false) === true);
        $updateMaintenancePreflight = \Orm\Update\ReleaseApplyJob::maintenancePreflight($updatePreview);
    } elseif ($updateAction === 'update.apply') {
        $updatePreview = \Orm\Update\ReleasePreview::run($authenticatedUser ?? '', $_SERVER);
        $updateApplyMessage = \Orm\Update\ReleaseApplyJob::submit(
            $authenticatedUser ?? '', $_SERVER, $_POST, $updatePreview
        );
        $updateAuditWarning = !\Orm\Security\WhmAuditEventWriter::updateApplyRequest(($updateApplyMessage['ok'] ?? false) === true)
            || ($updateApplyMessage['auditWarning'] ?? false) === true;
        $updateMaintenancePreflight = \Orm\Update\ReleaseApplyJob::maintenancePreflight($updatePreview);
    } elseif ($updateAction === 'update.status') {
        $updateJobStatus = \Orm\Update\ReleaseApplyJob::status(
            $authenticatedUser ?? '', $_SERVER, $_POST
        );
        $updateAuditWarning = ($updateJobStatus['auditWarning'] ?? false) === true;
    }
}
$securityReport = null;
$securityReportMessage = null;
$securityReportPolicyMessage = $rootAuthorized && $securityReportPolicy === null
    ? ['type' => 'error', 'text' => 'The root-owned report policy could not be verified. Thresholds are not evaluated until the policy is repaired.']
    : null;
if ($rootAuthorized && \Orm\Security\SessionRequestGuard::allowsMutation($_SERVER)
    && ($_POST['orm_action'] ?? null) === 'security.policy.update') {
    $readSecurityThreshold = static function (string $key): ?int {
        $raw = $_POST[$key] ?? null;
        if (!is_string($raw) || preg_match('/\A(?:0|[1-9][0-9]*)\z/', $raw) !== 1) {
            return null;
        }
        $value = filter_var($raw, FILTER_VALIDATE_INT);
        return is_int($value) && $value >= 0 && $value <= 9_000_000_000_000_000 ? $value : null;
    };
    $evictionsThreshold = $readSecurityThreshold('security_evictions_threshold');
    $operationsThreshold = $readSecurityThreshold('security_operations_threshold');
    $authThreshold = $readSecurityThreshold('security_auth_failures_threshold');
    $submittedPolicy = [
        'version' => 1,
        'thresholds' => [
            'evictions_per_window' => $evictionsThreshold,
            'operations_per_second' => $operationsThreshold,
            'auth_failures_per_window' => $authThreshold,
        ],
    ];
    if ($evictionsThreshold === null || $operationsThreshold === null || $authThreshold === null
        || !$securityReportPolicyStore->save($submittedPolicy)) {
        $securityReportPolicyMessage = ['type' => 'error', 'text' => 'The report-only thresholds are invalid or could not be saved securely. No changes were applied.'];
        \Orm\Security\WhmAuditEventWriter::securityReportPolicyChanged(false);
    } else {
        $securityReportPolicy = $securityReportPolicyStore->load();
        $auditLogged = \Orm\Security\WhmAuditEventWriter::securityReportPolicyChanged(true);
        $securityReportPolicyMessage = [
            'type' => 'success',
            'text' => $auditLogged
                ? 'Report-only thresholds saved. No automatic enforcement or service changes were applied.'
                : 'Report-only thresholds were saved, but the audit event could not be confirmed.',
        ];
    }
}
if ($rootAuthorized && \Orm\Security\SessionRequestGuard::allowsMutation($_SERVER)
    && ($_POST['orm_action'] ?? null) === 'security.report') {
    $requestedAt = time();
    $rate = \Orm\Security\WhmSecurityReport::consumeRateLimit($requestedAt);
    if (!$rate['allowed']) {
        $securityReportMessage = ['type' => 'error', 'text' => 'Security reports are limited to one request per minute. Retry in ' . $rate['retry_after'] . ' seconds.'];
    } else {
        $securityFleet = $fleetClient->requestFleetSummary(true, true);
        $generatedAt = time();
        $securityAudit = (new \Orm\Security\WhmAuditLog())->read(
            max(0, $generatedAt - 86400), $generatedAt
        );
        $securityReport = \Orm\Security\WhmSecurityReport::build(
            $securityFleet, $securityAudit, $generatedAt, $securityReportPolicy, $securityReportPolicy !== null
        );
        $auditLogged = \Orm\Security\WhmAuditEventWriter::securityReportGenerated();
        $securityReportMessage = [
            'type' => $securityFleet === null ? 'error' : 'success',
            'text' => $securityFleet === null
                ? 'The report is partial because verified fleet metrics were unavailable.'
                : 'A bounded report-only review was generated. No enforcement or automatic remediation was applied.',
        ];
        if (!$auditLogged) {
            $securityReport['partial'] = true;
            $securityReportMessage['text'] .= ' The report event could not be confirmed in the audit log.';
        }
    }
}
$resellerSummary = null;
$diagnosticCommands = [
    'ping' => ['label' => 'PING', 'fields' => ['response' => 'Response']],
    'info_server' => ['label' => 'INFO server', 'fields' => ['server_version' => 'Server version', 'uptime_seconds' => 'Uptime (seconds)']],
    'info_memory' => ['label' => 'INFO memory', 'fields' => ['memory_used_bytes' => 'Memory used (bytes)', 'memory_peak_bytes' => 'Memory peak (bytes)', 'maxmemory_bytes' => 'Configured memory limit (bytes)']],
    'info_clients' => ['label' => 'INFO clients', 'fields' => ['connected_clients' => 'Connected clients', 'blocked_clients' => 'Blocked clients', 'maxclients' => 'Client limit']],
    'info_stats' => ['label' => 'INFO stats', 'fields' => ['commands_per_second' => 'Commands per second', 'keyspace_hits' => 'Keyspace hits', 'keyspace_misses' => 'Keyspace misses', 'expired_keys' => 'Expired keys', 'evicted_keys' => 'Evicted keys']],
    'info_commandstats' => ['label' => 'INFO commandstats', 'fields' => []],
    'slowlog' => ['label' => 'SLOWLOG GET', 'fields' => []],
    'dbsize' => ['label' => 'DBSIZE', 'fields' => ['database_keys' => 'Keys in database 0']],
];
$fleetDiagnosticsMessage = null;
$fleetDiagnosticsResult = null;
$fleetDiagnosticsRequest = $rootAuthorized && \Orm\Security\SessionRequestGuard::allowsMutation($_SERVER)
    && ($_POST['orm_action'] ?? null) === 'fleet.diagnostics';
if ($fleetDiagnosticsRequest) {
    $username = $_POST['username'] ?? null;
    $commandClass = $_POST['command_class'] ?? null;
    $result = is_string($username) && is_string($commandClass)
        ? $fleetClient->diagnoseFleetAccount($username, $commandClass) : null;
    if ($result === null) {
        $fleetDiagnosticsMessage = ['type' => 'error', 'text' => 'The diagnostic request could not be verified. Refresh the page and try again.'];
    } elseif ($result['success']) {
        $fleetDiagnosticsResult = $result;
        $fleetDiagnosticsMessage = [
            'type' => 'success',
            'text' => 'Read-only ' . $diagnosticCommands[$result['command_class']]['label'] . ' probe completed for ' . $result['username'] . '.'
                . ($result['audit_logged'] ? ' The action was recorded in the system authentication log.'
                    : ' Warning: the result is available, but its audit record could not be confirmed.'),
        ];
    } else {
        $diagnosticMessages = [
            'account_unavailable' => 'The selected cPanel account could not be verified.',
            'not_configured' => 'The selected account does not have an ORM instance.',
            'not_running' => 'Start the selected cache before requesting diagnostics.',
            'rate_limited' => 'Wait a few seconds before requesting diagnostics for this account again.',
            'diagnostics_unavailable' => 'The fixed read-only probes could not produce a complete, validated result.',
        ];
        $fleetDiagnosticsMessage = [
            'type' => 'error',
            'text' => ($diagnosticMessages[$result['error'] ?? ''] ?? 'The diagnostic request was rejected.')
                . (array_key_exists('audit_logged', $result) && !$result['audit_logged']
                    ? ' The denial could not be confirmed in the audit log.' : ''),
        ];
    }
}
$supportReport = null;
$supportReportJson = null;
$supportReportAccount = null;
$supportReportMessage = null;
if ($rootAuthorized && \Orm\Security\SessionRequestGuard::allowsMutation($_SERVER)
    && ($_POST['orm_action'] ?? null) === 'fleet.support_export') {
    header('Cache-Control: private, no-store, max-age=0');
    header('Pragma: no-cache');
    header('Referrer-Policy: no-referrer');
    header('X-Content-Type-Options: nosniff');
    $username = $_POST['username'] ?? null;
    $mode = $_POST['support_export_mode'] ?? null;
    if (!is_string($username) || !is_string($mode) || !in_array($mode, ['preview', 'download'], true)) {
        $supportReportMessage = ['type' => 'error', 'text' => 'Choose a valid account and report action.'];
    } else {
        $source = $fleetClient->requestFleetSupportExport($username);
        if ($source === null) {
            $supportReportMessage = ['type' => 'error', 'text' => 'The support report response could not be verified. No report was released.'];
        } elseif (!$source['success']) {
            $errors = [
                'account_unavailable' => 'The selected cPanel account could not be verified.',
                'not_configured' => 'The selected account has no verified ORM-managed direct instance.',
                'instance_unavailable' => 'The selected ORM instance manifest could not be verified.',
                'rate_limited' => 'Wait before requesting another support report for this account.',
            ];
            $supportReportMessage = ['type' => 'error', 'text' => $errors[$source['error']] ?? 'The support report request was rejected.'];
        } else {
            $supportReport = \Orm\Security\WhmSupportReport::build($source);
            $supportReportJson = $supportReport === null ? null : \Orm\Security\WhmSupportReport::toJson($supportReport);
            if ($supportReportJson === null) {
                $supportReport = null;
                $supportReportMessage = ['type' => 'error', 'text' => 'The report or its metadata-only audit could not be verified. No report was released.'];
            } elseif ($mode === 'download') {
                header('Content-Type: application/json; charset=utf-8');
                header('Content-Disposition: attachment; filename="orm-support-diagnostics-' . gmdate('Ymd-His') . '.json"');
                header('Content-Length: ' . strlen($supportReportJson));
                echo $supportReportJson;
                exit;
            } else {
                $supportReportAccount = $source['username'];
                $supportReportMessage = [
                    'type' => 'success',
                    'text' => 'A redacted, account-neutral support report was generated for '
                        . $supportReportAccount . ($supportReport['partial'] ? ' with partial coverage.' : '.'),
                ];
            }
        }
    }
}
$fleetCommandMessage = null;
$fleetCommandResult = null;
$fleetCommandRequest = $rootAuthorized && \Orm\Security\SessionRequestGuard::allowsMutation($_SERVER)
    && ($_POST['orm_action'] ?? null) === 'fleet.command';
if ($fleetCommandRequest) {
    header('Cache-Control: private, no-store, max-age=0');
    header('Pragma: no-cache');
    header('Referrer-Policy: no-referrer');
    header('X-Content-Type-Options: nosniff');
    $username = $_POST['username'] ?? null;
    $commandLine = $_POST['redis_command'] ?? null;
    $confirmed = ($_POST['confirm_command'] ?? null) === '1';
    $arguments = is_string($commandLine) ? \Orm\Cpanel\BrokerClient::parseRedisCommandLine($commandLine) : null;
    if (!is_string($username) || $arguments === null || !$confirmed) {
        $fleetCommandMessage = ['type' => 'error', 'text' => 'Enter one valid command and acknowledge its possible effects before running it.'];
    } else {
        $result = $fleetClient->executeFleetCommand($username, $arguments, $confirmed);
        if ($result === null) {
            $fleetCommandMessage = ['type' => 'error', 'text' => 'The command request could not be verified. Refresh the page and try again.'];
        } elseif ($result['success']) {
            $fleetCommandResult = $result;
            $fleetCommandMessage = [
                'type' => 'success',
                'text' => 'The command completed for ' . $result['username'] . '.'
                    . ($result['audit_logged'] ? ' The action was recorded in the system authentication log.'
                        : ' Warning: its audit record could not be confirmed.'),
            ];
        } else {
            $commandMessages = [
                'account_unavailable' => 'The selected cPanel account could not be verified.',
                'not_configured' => 'The selected account does not have an ORM instance.',
                'not_running' => 'Start the selected cache before running a command.',
                'command_unavailable' => 'The command could not complete within the safety limits or its response was invalid or too large.',
                'rate_limited' => 'Wait a few seconds before running another command for this account.',
            ];
            $fleetCommandMessage = [
                'type' => 'error',
                'text' => ($commandMessages[$result['error'] ?? ''] ?? 'The command request was rejected.')
                    . (array_key_exists('audit_logged', $result) && !$result['audit_logged']
                        ? ' The denial could not be confirmed in the audit log.' : ''),
            ];
        }
    }
}
$fleetRecoveryMessage = null;
$fleetRecoveryResult = null;
$fleetRecoveryCredentialResult = null;
$fleetRecoveryAction = $_POST['orm_action'] ?? null;
if ($rootAuthorized && \Orm\Security\SessionRequestGuard::allowsMutation($_SERVER)
    && in_array($fleetRecoveryAction, ['fleet.recovery.scan', 'fleet.recovery.repair'], true)) {
    $isConfigResetRequest = $fleetRecoveryAction === 'fleet.recovery.repair'
        && ($_POST['repair'] ?? null) === 'config_reset';
    if ($isConfigResetRequest) {
        header('Cache-Control: private, no-store, max-age=0');
        header('Pragma: no-cache');
        header('Referrer-Policy: no-referrer');
        header('X-Content-Type-Options: nosniff');
    }
    $username = $_POST['username'] ?? null;
    if (!is_string($username)) {
        $recovery = null;
    } elseif ($fleetRecoveryAction === 'fleet.recovery.scan') {
        $recovery = $fleetClient->scanFleetRecovery($username);
    } else {
        $repair = $_POST['repair'] ?? null;
        $confirmed = ($_POST['confirm_repair'] ?? null) === '1';
        $recovery = $confirmed && is_string($repair)
            ? $fleetClient->repairFleetAccount($username, $repair) : null;
    }
    if ($recovery === null) {
        $fleetRecoveryMessage = ['type' => 'error', 'text' => 'The recovery request could not be verified. Refresh the page and try again.'];
    } elseif ($recovery['success'] && $fleetRecoveryAction === 'fleet.recovery.scan') {
        $fleetRecoveryResult = $recovery;
        $findingMessages = [
            'health_probe_failed' => 'The service reports running, but fixed health probes could not verify it. No automatic repair is available.',
            'not_configured' => 'The selected cPanel account does not have an ORM instance.',
            'config_drift' => 'The root-owned config contains valid bounded ORM settings plus noncanonical directives. A rebuild can remove the unrecognized additions while preserving those settings and AUTH. It is available only while the service is stopped or failed.',
            'config_missing' => 'The config file is missing. A reset can recreate it with a small safe profile and a new AUTH password. Existing Redis data will be left in place; update applications before starting the service.',
            'config_malformed' => 'The config file is malformed. A reset will replace it with a small safe profile and a new AUTH password. Existing Redis data will be left in place; update applications before starting the service.',
            'data_directory_ownership' => 'The managed Redis data tree has incorrect ownership or permissions. A repair can restore account ownership and private modes on supported directories, regular files, and the canonical Redis socket while preserving file contents. Symlinks, hard-linked files, special files, unexpected owners, cross-device paths, and trees beyond the scan limit are refused. It is available only while the service is stopped or failed.',
            'service_failed' => 'The service is failed. ORM verified the instance manifest; the fixed Start service repair is available.',
            'service_healthy' => 'The service is running and passed the fixed read-only health probes.',
            'service_stopped' => 'The service is stopped. ORM verified the instance manifest; the fixed Start service repair is available.',
            'service_transitioning' => 'The service is changing state. Wait for it to settle, then scan again.',
        ];
        $fleetRecoveryMessage = [
            'type' => in_array($recovery['finding'], ['config_drift', 'data_directory_ownership', 'service_healthy', 'service_stopped', 'service_failed'], true) ? 'success' : 'error',
            'text' => 'Recovery scan for ' . $recovery['username'] . ': '
                . ($findingMessages[$recovery['finding']] ?? 'The scan returned an unknown finding.')
                . ($recovery['audit_logged'] ? ' The scan was recorded in the system authentication log.'
                    : ' Warning: the scan completed, but its audit record could not be confirmed.'),
        ];
    } elseif ($recovery['success']) {
        $isConfigRebuild = ($recovery['action'] ?? null) === 'recovery.config_rebuild';
        $isConfigReset = ($recovery['action'] ?? null) === 'recovery.config_reset';
        $isOwnershipFix = ($recovery['action'] ?? null) === 'recovery.ownership_fix';
        if ($isConfigReset) {
            $fleetRecoveryCredentialResult = $recovery;
        }
        $fleetRecoveryMessage = [
            'type' => 'success',
            'text' => ($isConfigReset ? 'Configuration reset and verified for ' : ($isConfigRebuild ? 'Configuration rebuilt and verified for ' : ($isOwnershipFix ? 'Data ownership and private modes restored and verified for ' : 'Start requested for ')))
                . $recovery['username'] . '. Current state: ' . $recovery['state'] . '.'
                . ($isConfigRebuild || $isConfigReset || $isOwnershipFix ? ' The service was not started.' : '')
                . ($recovery['audit_logged'] ? ' The repair was recorded in the system authentication log.'
                    : ($isConfigRebuild || $isConfigReset || $isOwnershipFix ? ' Warning: the repair was verified, but its audit record could not be confirmed.'
                        : ' Warning: the service may have started, but its audit record could not be confirmed.')),
        ];
    } else {
        $recoveryErrors = [
            'account_unavailable' => 'The selected cPanel account could not be verified.',
            'auth_generation_failed' => 'A new AUTH password could not be generated; the configuration was not reset.',
            'configuration_storage_unavailable' => 'The configuration could not be safely rebuilt and verified.',
            'instance_unavailable' => 'The instance manifest, ownership, or service state could not be verified; no repair was attempted.',
            'operation_in_progress' => 'Another operation is active for this account. Wait for it to finish, then scan again.',
            'rate_limited' => 'Wait before sending another recovery request for this account.',
            'repair_not_applicable' => 'The service is no longer verified as stopped or failed; scan it again before any repair.',
            'service_failed' => 'The fixed start operation failed. Scan the service again before retrying.',
        ];
        $fleetRecoveryMessage = [
            'type' => 'error',
            'text' => ($recoveryErrors[$recovery['error'] ?? ''] ?? 'The recovery request was rejected.')
                . (array_key_exists('audit_logged', $recovery) && !$recovery['audit_logged']
                    ? ' The result could not be confirmed in the audit log.' : ''),
        ];
    }
}
$fleetAuthRotationMessage = null;
$fleetAuthRotationResult = null;
$fleetAuthRotationRequest = $rootAuthorized && \Orm\Security\SessionRequestGuard::allowsMutation($_SERVER)
    && ($_POST['orm_action'] ?? null) === 'fleet.auth.rotate';
if ($fleetAuthRotationRequest) {
    header('Cache-Control: private, no-store, max-age=0');
    header('Pragma: no-cache');
    header('Referrer-Policy: no-referrer');
    header('X-Content-Type-Options: nosniff');
    $username = $_POST['username'] ?? null;
    $rotation = is_string($username) ? $fleetClient->rotateFleetAuth($username) : null;
    if ($rotation === null) {
        $fleetAuthRotationMessage = ['type' => 'error', 'text' => 'The AUTH rotation result could not be verified. Check this account before retrying.'];
    } elseif ($rotation['success']) {
        $fleetAuthRotationResult = $rotation;
        $fleetAuthRotationMessage = [
            'type' => 'success',
            'text' => 'AUTH was enabled or rotated for ' . $rotation['username'] . '. The previous password is revoked; update its applications now.'
                . ($rotation['audit_logged'] ? ' The action was recorded in the system authentication log.'
                    : ' Warning: the credential changed, but its audit record could not be confirmed.'),
        ];
    } else {
        $rotationErrors = [
            'account_unavailable' => 'The selected cPanel account could not be verified.',
            'auth_generation_failed' => 'A new password could not be generated; no change was applied.',
            'auth_recovery_required' => 'ORM could not verify the rotation rollback. Check the service and applications before retrying.',
            'auth_rotation_failed' => 'The rotation failed; ORM attempted to restore the previous password.',
            'configuration_storage_unavailable' => 'The new credential could not be stored safely; no change was applied.',
            'configuration_unavailable' => 'The instance configuration could not be verified; no change was applied.',
            'instance_unavailable' => 'The instance could not be verified; no change was applied.',
            'not_configured' => 'The selected account does not have an ORM-managed instance.',
            'not_running' => 'The selected instance must be running before its AUTH password can be rotated.',
            'operation_in_progress' => 'Another operation is active for this account. Wait, then scan the account before retrying.',
            'rate_limited' => 'Wait one minute before rotating AUTH for this account again.',
        ];
        $fleetAuthRotationMessage = [
            'type' => 'error',
            'text' => ($rotationErrors[$rotation['error'] ?? ''] ?? 'The AUTH rotation was rejected.')
                . (array_key_exists('audit_logged', $rotation) && !$rotation['audit_logged']
                    ? ' The denial could not be confirmed in the audit log.' : ''),
        ];
    }
}
$fleetControlMessage = null;
$fleetBackupMessage = null;
$fleetBatchResult = null;
$fleetBatchMessage = null;
$fleetMigrationMessage = null;
$fleetMigrationPreflightResult = null;
$fleetMigrationPreflightMessage = null;
$fleetMigrationPreflightRequest = $rootAuthorized && \Orm\Security\SessionRequestGuard::allowsMutation($_SERVER)
    && ($_POST['orm_action'] ?? null) === 'fleet.migration.preflight';
if ($fleetMigrationPreflightRequest) {
    $username = $_POST['username'] ?? null;
    $result = is_string($username) ? $fleetClient->requestFleetMigrationPreflight($username) : null;
    if ($result === null) {
        $fleetMigrationPreflightMessage = ['type' => 'error', 'text' => 'Migration eligibility could not be verified. Refresh and try again.'];
    } elseif ($result['success']) {
        $fleetMigrationPreflightResult = $result;
        $fleetMigrationPreflightMessage = [
            'type' => $result['readiness'] === 'ready' ? 'success' : 'status',
            'text' => 'Read-only migration eligibility check completed for ' . $result['username'] . '.',
        ];
    } else {
        $fleetMigrationPreflightMessage = [
            'type' => 'error',
            'text' => ($result['error'] === 'rate_limited'
                ? 'Wait a few seconds before checking this account again.'
                : 'Migration eligibility could not be verified. Refresh and try again.'),
        ];
    }
}
$controlRequest = $rootAuthorized && \Orm\Security\SessionRequestGuard::allowsMutation($_SERVER)
    && ($_POST['orm_action'] ?? null) === 'fleet.control';
if ($controlRequest) {
    $username = $_POST['username'] ?? null;
    $action = $_POST['fleet_action'] ?? null;
    $control = is_string($username) && is_string($action)
        ? $fleetClient->controlFleetAccount($username, $action)
        : null;
    if ($control === null) {
        $fleetControlMessage = ['type' => 'error', 'text' => 'The account action could not be verified. Refresh the page and try again.'];
    } elseif ($control['success']) {
        $fleetControlMessage = [
            'type' => 'success',
            'text' => ucfirst($control['action']) . ' requested for ' . $control['username'] . '. Current state: ' . $control['state'] . '.'
                . ($control['audit_logged'] ? ' The result was recorded in the system authentication log.'
                    : ' Warning: the service action may have completed, but its audit record could not be confirmed.'),
        ];
        if (is_array($fleetPage)) {
            foreach ($fleetPage['entries'] as &$entry) {
                if ($entry['username'] === $control['username']) {
                    $entry['state'] = $control['state'];
                }
            }
            unset($entry);
        }
    } else {
        $fleetMessages = [
            'account_unavailable' => 'The selected cPanel account could not be verified.',
            'instance_unavailable' => 'The selected cache instance could not be verified.',
            'not_configured' => 'The selected account does not have an ORM instance.',
            'rate_limited' => 'Wait a moment before sending another account action.',
            'service_failed' => 'The service action could not be completed. Check its status before trying again.',
        ];
        $fleetControlMessage = [
            'type' => 'error',
            'text' => ($fleetMessages[$control['error'] ?? ''] ?? 'The account action was rejected.')
                . (array_key_exists('audit_logged', $control) && !$control['audit_logged']
                    ? ' The denial could not be confirmed in the audit log.' : ''),
        ];
    }
}
$fleetSettingsPreview = null;
$fleetSettingsMessage = null;
if ($rootAuthorized && \Orm\Security\SessionRequestGuard::allowsMutation($_SERVER)
    && in_array($_POST['orm_action'] ?? null, ['fleet.settings.preview', 'fleet.settings.apply'], true)) {
    header('Cache-Control: private, no-store, max-age=0');
    header('Pragma: no-cache');
    header('Referrer-Policy: no-referrer');
    $username = $_POST['username'] ?? null;
    $settingsAction = $_POST['orm_action'];
    $accountOnPage = false;
    if (is_string($username) && is_array($fleetPage)) {
        foreach ($fleetPage['entries'] as $entry) {
            if ($entry['username'] === $username
                && in_array($entry['backend'], ['redis', 'valkey'], true)
                && in_array($entry['state'], ['running', 'stopped', 'failed'], true)) {
                $accountOnPage = true;
                break;
            }
        }
    }
    if (!is_string($username) || preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $username) !== 1) {
        $fleetSettingsMessage = ['type' => 'error', 'text' => 'Choose a valid account before editing settings.'];
    } elseif (!$accountOnPage) {
        $fleetSettingsMessage = ['type' => 'error', 'text' => 'The selected account is no longer on this verified fleet page. Refresh and inspect again.'];
    } elseif ($settingsAction === 'fleet.settings.preview') {
        $fleetSettingsPreview = $fleetClient->previewFleetSettings($username);
        if ($fleetSettingsPreview === null || !$fleetSettingsPreview['success']) {
            $fleetSettingsPreview = null;
            $fleetSettingsMessage = ['type' => 'error', 'text' => 'This account has no verified editable ORM instance, or the broker is unavailable. Refresh and try again.'];
        }
    } else {
        $revision = $_POST['revision'] ?? null;
        $confirmed = $_POST['confirm_settings'] ?? null;
        $memoryRaw = $_POST['memory_mib'] ?? null;
        $policyRaw = $_POST['maxmemory_policy'] ?? null;
        $clientsRaw = $_POST['maxclients'] ?? null;
        $timeoutRaw = $_POST['timeout'] ?? null;
        $validNumbers = is_string($memoryRaw) && preg_match('/\A(?:0|[1-9][0-9]{0,2})\z/', $memoryRaw) === 1
            && is_string($clientsRaw) && preg_match('/\A(?:0|[1-9][0-9]{0,2})\z/', $clientsRaw) === 1
            && is_string($timeoutRaw) && preg_match('/\A(?:0|[1-9][0-9]{0,2})\z/', $timeoutRaw) === 1;
        if (!is_string($revision) || preg_match('/\A[a-f0-9]{64}\z/', $revision) !== 1
            || $confirmed !== '1' || !$validNumbers || !is_string($policyRaw)
            || !in_array($policyRaw, ['allkeys-lru', 'allkeys-lfu', 'allkeys-random',
                'volatile-lru', 'volatile-lfu', 'volatile-random', 'volatile-ttl', 'noeviction'], true)) {
            $fleetSettingsMessage = ['type' => 'error', 'text' => 'Review the settings and confirm the change before submitting.'];
        } else {
            $settings = [
                'memory_mib' => (int) $memoryRaw, 'maxmemory_policy' => $policyRaw,
                'maxclients' => (int) $clientsRaw, 'timeout' => (int) $timeoutRaw,
            ];
            $result = $fleetClient->applyFleetSettings($username, $revision, $settings);
            if ($result === null) {
                $fleetSettingsMessage = ['type' => 'error', 'text' => 'The settings response could not be verified. Check live and saved values before retrying.'];
            } elseif ($result['success']) {
                $fleetSettingsMessage = [
                    'type' => 'success',
                    'text' => 'Settings for ' . $result['username'] . ' were verified and saved.'
                        . ($result['state'] === 'running' ? ' Live Redis/Valkey values were read back.'
                            : ' The service is ' . $result['state'] . '; the new values apply on its next start.')
                        . ($result['audit_logged'] ? '' : ' The audit record could not be confirmed.'),
                ];
            } else {
                $errors = [
                    'stale_request' => 'Account settings, service state, or package limits changed. Inspect again before saving.',
                    'provider_policy_denied' => 'The requested memory or client limit exceeds the current package ceiling.',
                    'account_unavailable' => 'The selected cPanel account could not be verified.',
                    'operation_in_progress' => 'Another operation is in progress for this account.',
                    'provider_policy_unavailable' => 'The current package policy or live values could not be verified. No change was applied.',
                    'instance_unavailable' => 'The instance state or manifest could not be verified. No change was applied.',
                    'configuration_unavailable' => 'The saved or live configuration could not be verified. No change was applied.',
                    'configuration_uncertain' => 'The live rollback could not be verified. Inspect the instance before any retry.',
                    'configuration_failed' => 'The live change failed; previous values were read back.',
                    'configuration_storage_unavailable' => 'The saved configuration could not be written. Previous live values were read back when running.',
                ];
                $fleetSettingsMessage = ['type' => 'error',
                    'text' => $errors[$result['error']] ?? 'The settings change was rejected. Inspect the account before retrying.'];
            }
        }
    }
}
$fleetBackupRequest = $rootAuthorized && \Orm\Security\SessionRequestGuard::allowsMutation($_SERVER)
    && ($_POST['orm_action'] ?? null) === 'fleet.backup';
if ($fleetBackupRequest) {
    $username = $_POST['username'] ?? null;
    $action = $_POST['fleet_action'] ?? null;
    $backupId = $_POST['backup_id'] ?? null;
    $result = is_string($username) && is_string($action)
        ? $fleetClient->backupFleetAccount($username, $action, $action === 'restore' && is_string($backupId) ? $backupId : null)
        : null;
    if ($result === null) {
        $fleetBackupMessage = ['type' => 'error', 'text' => 'The account backup action could not be verified. Refresh the page and try again.'];
    } elseif ($result['success']) {
        if ($action === 'create' && is_array($result['backup'] ?? null) && is_array($fleetPage)) {
            foreach ($fleetPage['entries'] as &$entry) {
                if ($entry['username'] === $result['username']) {
                    $entry['backups'] = array_values(array_filter(
                        $entry['backups'],
                        static fn (array $backup): bool => $backup['id'] !== $result['backup']['id']
                    ));
                    array_unshift($entry['backups'], $result['backup']);
                    $entry['backups'] = array_slice($entry['backups'], 0, 3);
                    $entry['backups_available'] = true;
                }
            }
            unset($entry);
        }
        if ($action === 'create') {
            $text = 'Backup created for ' . $result['username'] . ': ' . $result['backup']['id'] . '.';
        } else {
            $text = 'Restored ' . $result['backup_id'] . ' for ' . $result['username']
                . '. Safety snapshot ' . $result['safety_backup_id'] . ' was retained; the cache is running.';
        }
        $fleetBackupMessage = [
            'type' => 'success',
            'text' => $text . ($result['audit_logged']
                ? ' The result was recorded in the system authentication log.'
                : ' Warning: the operation completed, but its audit record could not be confirmed.'),
        ];
    } else {
        $backupMessages = [
            'account_unavailable' => 'The selected cPanel account could not be verified.',
            'not_configured' => 'The selected account does not have an ORM instance.',
            'not_running' => 'Start the selected cache before creating or restoring a snapshot.',
            'rate_limited' => 'Wait a moment before repeating this account backup action.',
            'backup_not_found' => 'The selected snapshot is no longer retained for this account.',
            'backup_failed' => 'The snapshot could not be created.',
            'backup_invalid' => 'The snapshot did not pass validation and was not applied.',
            'backup_validation_unavailable' => 'The installed RDB validator is unavailable; no new snapshot was kept.',
            'backup_in_progress' => 'A backup or restore is already running for this account.',
            'backup_retention_failed' => 'The snapshot operation could not safely finish retention cleanup.',
            'backup_recovery_required' => 'A previous backup was interrupted. Ask your hosting provider to review the backup transaction before retrying.',
            'backup_storage_unavailable' => 'Backup storage is unavailable or failed its security checks.',
            'restore_validation_unavailable' => 'The installed RDB validator is unavailable; no restore was applied.',
            'restore_failed' => 'The restore failed; ORM attempted to keep the cache available.',
            'restore_rollback_failed' => 'ORM could not verify its restore rollback. Check this account before retrying.',
        ];
        $operation = $action === 'restore' ? 'Restore' : 'Backup';
        $text = $operation . ' for ' . $result['username'] . ' was not completed. '
            . ($backupMessages[$result['error'] ?? ''] ?? 'The account action was rejected.');
        if (is_string($result['safety_backup_id'] ?? null)) {
            $text .= ' Safety snapshot ' . $result['safety_backup_id'] . ' was retained.';
        }
        if (array_key_exists('audit_logged', $result) && !$result['audit_logged']) {
            $text .= ' The denial could not be confirmed in the audit log.';
        }
        $fleetBackupMessage = ['type' => 'error', 'text' => $text];
    }
}
$fleetBatchRequest = $rootAuthorized && \Orm\Security\SessionRequestGuard::allowsMutation($_SERVER)
    && ($_POST['orm_action'] ?? null) === 'fleet.backup.batch';
if ($fleetBatchRequest) {
    $action = $_POST['fleet_batch_action'] ?? null;
    $selected = $_POST['accounts'] ?? null;
    $targets = [];
    $entryByUsername = [];
    foreach (is_array($fleetPage['entries'] ?? null) ? $fleetPage['entries'] : [] as $entry) {
        $entryByUsername[$entry['username']] = $entry;
    }
    $validSelection = is_string($action) && in_array($action, ['create', 'restore'], true)
        && is_array($selected) && array_is_list($selected) && count($selected) >= 1 && count($selected) <= 2;
    if ($validSelection) {
        $seen = [];
        foreach ($selected as $username) {
            if (!is_string($username) || !isset($entryByUsername[$username]) || isset($seen[$username])
                || $entryByUsername[$username]['state'] !== 'running') {
                $validSelection = false;
                break;
            }
            $seen[$username] = true;
            if ($action === 'create') {
                $targets[] = ['username' => $username];
                continue;
            }
            $backupId = $_POST['backup_ids'][$username] ?? null;
            $ownedBackup = false;
            foreach ($entryByUsername[$username]['backups'] as $backup) {
                $ownedBackup = $ownedBackup || (is_string($backupId) && hash_equals($backup['id'], $backupId));
            }
            if (!$ownedBackup) {
                $validSelection = false;
                break;
            }
            $targets[] = ['username' => $username, 'backup_id' => $backupId];
        }
    }
    if (!$validSelection) {
        $fleetBatchMessage = ['type' => 'error', 'text' => 'Select one or two running accounts from this page and choose a retained snapshot for every restore target.'];
    } else {
        $fleetBatchResult = $fleetClient->backupFleetBatch($action, $targets);
        if ($fleetBatchResult === null) {
            $fleetBatchMessage = ['type' => 'error', 'text' => 'The batch result could not be verified. Check account status before retrying.'];
        } else {
            $outcomes = [];
            foreach ($fleetBatchResult['results'] as $item) {
                $outcomes[] = $item['success']
                    ? $item['username'] . ': ' . ($action === 'create' ? 'snapshot created' : 'snapshot restored with safety snapshot retained')
                    : $item['username'] . ': not completed (' . $item['error'] . ')';
            }
            $fleetBatchMessage = [
                'type' => $fleetBatchResult['partial'] ? 'error' : 'success',
                'text' => implode('; ', $outcomes) . ($fleetBatchResult['partial']
                    ? '. Some selected accounts failed; review each outcome before retrying.' : '.'),
            ];
        }
    }
}
$fleetMigrationRequest = $rootAuthorized && \Orm\Security\SessionRequestGuard::allowsMutation($_SERVER)
    && ($_POST['orm_action'] ?? null) === 'fleet.migrate';
if ($fleetMigrationRequest) {
    $username = $_POST['username'] ?? null;
    $targetBackend = $_POST['target_backend'] ?? null;
    $writesQuiesced = ($_POST['writes_quiesced'] ?? null) === '1';
    $result = is_string($username) && is_string($targetBackend)
        ? $fleetClient->migrateFleetAccount($username, $targetBackend, $writesQuiesced)
        : null;
    if ($result === null) {
        $fleetMigrationMessage = ['type' => 'error', 'text' => 'The migration request could not be verified. Refresh the page and try again.'];
    } elseif ($result['success']) {
        if (is_array($fleetPage)) {
            foreach ($fleetPage['entries'] as &$entry) {
                if ($entry['username'] === $result['username']) {
                    $entry['backend'] = 'valkey';
                    $entry['state'] = 'running';
                }
            }
            unset($entry);
        }
        $fleetMigrationMessage = [
            'type' => 'success',
            'text' => 'Migrated ' . $result['username'] . ' to Valkey. Safety snapshot '
                . $result['safety_backup_id'] . ' was retained; the service is running.'
                . ($result['audit_logged'] ? ' The result was recorded in the system authentication log.'
                    : ' Warning: the migration completed, but its audit record could not be confirmed.'),
        ];
    } else {
        $migrationMessages = [
            'account_unavailable' => 'The selected cPanel account could not be verified.',
            'backend_unavailable' => 'Valkey is not installed or available on this server.',
            'backup_recovery_required' => 'A previous backup was interrupted. Ask your hosting provider to review the backup transaction before retrying.',
            'backup_storage_unavailable' => 'Snapshot storage is unavailable or failed its security checks.',
            'migration_failed' => 'The switch did not complete; ORM restored Redis from the safety snapshot.',
            'migration_pause_failed' => 'ORM could not pause Redis writes; no migration was started.',
            'migration_recovery_required' => 'ORM could not verify automatic recovery. Keep application writers paused and inspect the account before retrying.',
            'migration_rollback_failed' => 'Automatic recovery failed. Keep application writers paused and inspect the retained snapshot before retrying.',
            'migration_state_unavailable' => 'ORM could not verify the source keyspace; no migration was started.',
            'migration_timeout' => 'The safety window expired; ORM cancelled the switch and resumed Redis.',
            'migration_unsupported' => 'This Redis/Valkey version combination is outside the supported migration range.',
            'migration_validation_failed' => 'The Valkey RDB validator rejected the safety snapshot; no switch was made.',
            'migration_validation_unavailable' => 'The Valkey RDB validator is unavailable; no switch was made.',
            'migration_snapshot_failed' => 'ORM could not create a safety snapshot; no switch was made.',
            'not_configured' => 'The selected account does not have an ORM instance.',
            'not_running' => 'Start the Redis instance before migrating it.',
            'operation_in_progress' => 'Another operation is already running for this account.',
            'rate_limited' => 'Wait before retrying this account migration.',
        ];
        $text = 'Migration for ' . ($result['username'] ?? $username) . ' was not completed. '
            . ($migrationMessages[$result['error'] ?? ''] ?? 'The account action was rejected.');
        if (is_string($result['safety_backup_id'] ?? null)) {
            $text .= ' Safety snapshot ' . $result['safety_backup_id'] . ' was retained.';
        }
        if (array_key_exists('audit_logged', $result) && !$result['audit_logged']) {
            $text .= ' The result could not be confirmed in the audit log.';
        }
        $fleetMigrationMessage = ['type' => 'error', 'text' => $text];
    }
}
$policyMessage = null;
$autoBackendStatus = null;
if ($rootAuthorized && \Orm\Security\SessionRequestGuard::allowsMutation($_SERVER)
    && ($_POST['orm_action'] ?? null) === 'backend.auto.inspect') {
    header('Cache-Control: private, no-store, max-age=0');
    header('X-Content-Type-Options: nosniff');
    $autoBackendStatus = (new \Orm\Backend\BackendDiscovery())->autoBackendStatus() ?? ['unavailable' => true];
}
if ($rootAuthorized && \Orm\Security\SessionRequestGuard::allowsMutation($_SERVER)
    && ($_POST['orm_action'] ?? null) === 'backend.select') {
    $submittedBackend = $_POST['backend'] ?? null;
    $available = is_string($submittedBackend) && in_array($submittedBackend, ['redis', 'valkey'], true)
        ? array_filter($report['backends'] ?? [], static fn (array $backend): bool =>
            $backend['id'] === $submittedBackend && $backend['status'] === 'detected')
        : [];
    if ($available && $policyStore->select($submittedBackend)) {
        $policy = $submittedBackend;
        $fleetClient->providerBackendSelected($submittedBackend);
        $policyMessage = 'The default backend for new ORM instances has been updated.';
        $auditLogged = \Orm\Security\WhmAuditEventWriter::backendSelection($submittedBackend, true);
        if (!$auditLogged) {
            $policyMessage .= ' Warning: the change succeeded, but its audit record could not be confirmed.';
        }
    } else {
        $policyMessage = 'The backend choice could not be saved. Choose an installed Redis-compatible backend.';
        \Orm\Security\WhmAuditEventWriter::backendSelection(
            is_string($submittedBackend) && in_array($submittedBackend, ['redis', 'valkey'], true) ? $submittedBackend : 'unavailable',
            false
        );
    }
}
if ($rootAuthorized && \Orm\Security\SessionRequestGuard::allowsMutation($_SERVER)
    && ($_POST['orm_action'] ?? null) === 'provider.events.configure') {
    header('Cache-Control: private, no-store, max-age=0');
    header('X-Content-Type-Options: nosniff');
    $destination = $_POST['provider_event_destination'] ?? null;
    $enabledRaw = $_POST['provider_event_enabled'] ?? null;
    $rotateRaw = $_POST['provider_event_rotate_key'] ?? '0';
    $validInput = is_string($destination) && strlen($destination) <= 2048
        && is_string($enabledRaw) && in_array($enabledRaw, ['0', '1'], true)
        && is_string($rotateRaw) && in_array($rotateRaw, ['0', '1'], true);
    $saved = $validInput
        ? $fleetClient->configureProviderEvents($destination, $enabledRaw === '1', $rotateRaw === '1')
        : null;
    $success = is_array($saved) && ($saved['success'] ?? false) === true;
    $enabled = $success && ($saved['enabled'] ?? false) === true;
    $rotated = $success && ($saved['key_rotated'] ?? false) === true;
    $auditLogged = \Orm\Security\WhmAuditEventWriter::providerEventsChanged($success, $enabled, $rotated);
    if ($success) {
        $providerEventStatus = $fleetClient->providerEventStatus();
        $providerEventQueue = $fleetClient->providerEventQueueStatus();
        $providerEventMessage = $enabled
            ? 'Provider event delivery is enabled. The endpoint is revalidated before every HTTPS delivery.'
            : 'Provider event delivery is disabled.';
        if ($rotated) {
            $providerEventMessage .= ' The signing key was rotated; update the receiver with the new secret, which ORM will not display.';
        }
        if (!$auditLogged) {
            $providerEventMessage .= ' Warning: the change succeeded, but its audit record could not be confirmed.';
        }
    } else {
        $providerEventMessage = 'Provider event settings could not be saved or audited. Check the HTTPS URL and root-owned configuration.';
    }
}
$providerPolicyMessage = null;
if ($rootAuthorized && \Orm\Security\SessionRequestGuard::allowsMutation($_SERVER)
    && ($_POST['orm_action'] ?? null) === 'provider.policy.update') {
    $providerAction = $_POST['provider_rule_action'] ?? null;
    $submittedMode = $_POST['provider_mode'] ?? null;
    $submittedExposure = $_POST['provider_exposure'] ?? ($providerPolicy['exposure'] ?? 'simple');
    $readPolicyInteger = static function (string $key, int $minimum, int $maximum): ?int {
        $raw = $_POST[$key] ?? null;
        if (!is_string($raw) || preg_match('/\A(?:0|[1-9][0-9]*)\z/', $raw) !== 1) {
            return null;
        }
        $value = filter_var($raw, FILTER_VALIDATE_INT);
        return is_int($value) && $value >= $minimum && $value <= $maximum ? $value : null;
    };
    $packageName = $_POST['package_name'] ?? '';
    if ($providerPolicy === null || !in_array($providerAction, [
        'default', 'save-package', 'remove-package', 'save-reseller', 'remove-reseller', 'save-branding',
    ], true)
    ) {
        $providerPolicyMessage = 'The provider policy is unavailable or contains invalid values. No changes were saved.';
    } else {
        $updatedProviderPolicy = $providerPolicy;
        if ($providerAction === 'default') {
            $defaultMemory = $readPolicyInteger('default_memory_mib', 8, 64);
            $defaultRetention = $readPolicyInteger('default_backup_retention', 2, 3);
            $defaultClients = $readPolicyInteger('default_max_clients', 10, 100);
            $defaultDatabases = $readPolicyInteger('default_max_databases', 1, 16);
            $instanceMemory = $readPolicyInteger('instance_default_memory_mib', 8, 64);
            $instanceDatabases = $readPolicyInteger('instance_default_databases', 1, 16);
            $historyRetention = $readPolicyInteger('instance_default_history_days', 7, 90);
            $instanceEviction = $_POST['instance_default_eviction'] ?? null;
            if (!in_array($submittedMode, ['report-only', 'warn', 'enforce'], true)
                || !in_array($submittedExposure, ['simple', 'developer', 'advanced'], true)
                || $defaultMemory === null || $defaultRetention === null || $defaultClients === null
                || $defaultDatabases === null || $instanceMemory === null
                || $instanceDatabases === null || $historyRetention === null
                || !is_string($instanceEviction) || !in_array($instanceEviction, [
                    'allkeys-lru', 'allkeys-lfu', 'allkeys-random', 'volatile-lru',
                    'volatile-lfu', 'volatile-random', 'volatile-ttl', 'noeviction',
                ], true)) {
                $providerPolicyMessage = 'The global defaults contain invalid values. No changes were saved.';
            } else {
                $updatedProviderPolicy['mode'] = $submittedMode;
                $updatedProviderPolicy['exposure'] = $submittedExposure;
                $updatedProviderPolicy['default'] = [
                    'enabled' => ($_POST['default_enabled'] ?? null) === '1',
                    'max_memory_mib' => $defaultMemory,
                    'backup_retention' => $defaultRetention,
                    'max_clients' => $defaultClients,
                    'max_databases' => $defaultDatabases,
                ];
                $updatedProviderPolicy['instance_defaults'] = [
                    'memory_mib' => $instanceMemory,
                    'maxmemory_policy' => $instanceEviction,
                    'databases' => $instanceDatabases,
                    'metrics_history_retention_days' => $historyRetention,
                ];
            }
        }
        $validPackageName = is_string($packageName)
            && preg_match('/\A[a-zA-Z0-9_.-]{1,64}\z/', $packageName) === 1 && $packageName !== 'default';
        if ($providerPolicyMessage === null && $providerAction === 'save-package') {
            $packageMemory = $readPolicyInteger('package_memory_mib', 8, 64);
            $packageRetention = $readPolicyInteger('package_backup_retention', 2, 3);
            $packageClients = $readPolicyInteger('package_max_clients', 10, 100);
            $packageDatabases = $readPolicyInteger('package_max_databases', 1, 16);
            if (!$validPackageName || $packageMemory === null || $packageRetention === null
                || $packageClients === null || $packageDatabases === null) {
                $providerPolicyMessage = 'Enter a valid package name and resource ceilings. No changes were saved.';
            } else {
                $updatedProviderPolicy['packages'][$packageName] = [
                    'enabled' => ($_POST['package_enabled'] ?? null) === '1',
                    'max_memory_mib' => $packageMemory,
                    'backup_retention' => $packageRetention,
                    'max_clients' => $packageClients,
                    'max_databases' => $packageDatabases,
                    'auto_provision' => ($_POST['package_auto_provision'] ?? null) === '1',
                ];
            }
        } elseif ($providerPolicyMessage === null && $providerAction === 'remove-package') {
            if (!$validPackageName || !array_key_exists($packageName, $updatedProviderPolicy['packages'])) {
                $providerPolicyMessage = 'The requested package rule was not found. No changes were saved.';
            } else {
                unset($updatedProviderPolicy['packages'][$packageName]);
            }
        } elseif ($providerPolicyMessage === null && $providerAction === 'save-reseller') {
            $resellerOwner = $_POST['reseller_owner'] ?? null;
            $maxInstances = $readPolicyInteger('reseller_max_instances', 0, 100000);
            $maxMemory = $readPolicyInteger('reseller_max_memory_mib', 0, 1000000);
            if (!is_string($resellerOwner) || preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $resellerOwner) !== 1
                || $maxInstances === null || $maxMemory === null) {
                $providerPolicyMessage = 'Enter a valid trusted OWNER name and non-negative quota values. No changes were saved.';
            } else {
                $updatedProviderPolicy['resellers'][$resellerOwner] = [
                    'max_instances' => $maxInstances,
                    'max_memory_mib' => $maxMemory,
                ];
            }
        } elseif ($providerPolicyMessage === null && $providerAction === 'remove-reseller') {
            $resellerOwner = $_POST['reseller_owner'] ?? null;
            if (!is_string($resellerOwner) || !array_key_exists($resellerOwner, $updatedProviderPolicy['resellers'])) {
                $providerPolicyMessage = 'The requested reseller rule was not found. No changes were saved.';
            } else {
                unset($updatedProviderPolicy['resellers'][$resellerOwner]);
            }
        } elseif ($providerPolicyMessage === null && $providerAction === 'save-branding') {
            $logoUpload = $_FILES['branding_logo'] ?? null;
            $logoUploadError = is_array($logoUpload) ? ($logoUpload['error'] ?? UPLOAD_ERR_NO_FILE) : UPLOAD_ERR_NO_FILE;
            $clearLogo = ($_POST['branding_clear_logo'] ?? null) === '1';
            $branding = $providerPolicy['branding'];
            $branding['product_name'] = $_POST['branding_product_name'] ?? null;
            $branding['support_url'] = $_POST['branding_support_url'] ?? null;
            $branding['preset'] = $_POST['branding_preset'] ?? null;
            $branding['primary_color'] = $_POST['branding_primary_color'] ?? null;
            $branding['secondary_color'] = $_POST['branding_secondary_color'] ?? null;
            $branding['surface_color'] = $_POST['branding_surface_color'] ?? null;
            $branding['text_color'] = $_POST['branding_text_color'] ?? null;
            $branding['footer_visible'] = ($_POST['branding_footer_visible'] ?? null) === '1';
            if ($clearLogo && $logoUploadError !== UPLOAD_ERR_NO_FILE) {
                $providerPolicyMessage = 'Choose either a new logo or remove the current logo, not both. No changes were saved.';
            } elseif ($clearLogo) {
                $branding['logo_png_base64'] = '';
            } elseif ($logoUploadError !== UPLOAD_ERR_NO_FILE) {
                $temporaryPath = is_array($logoUpload) && is_string($logoUpload['tmp_name'] ?? null)
                    ? $logoUpload['tmp_name'] : '';
                $uploadedSize = is_array($logoUpload) ? ($logoUpload['size'] ?? null) : null;
                if ($logoUploadError !== UPLOAD_ERR_OK || !is_int($uploadedSize) || $uploadedSize < 1 || $uploadedSize > 32768
                    || $temporaryPath === '' || !is_uploaded_file($temporaryPath)) {
                    $providerPolicyMessage = 'The logo upload must be a PNG no larger than 32 KiB. No changes were saved.';
                } else {
                    $logoBytes = @file_get_contents($temporaryPath);
                    if (!is_string($logoBytes) || strlen($logoBytes) !== $uploadedSize || strlen($logoBytes) > 32768) {
                        $providerPolicyMessage = 'The logo upload could not be read safely. No changes were saved.';
                    } else {
                        $branding['logo_png_base64'] = base64_encode($logoBytes);
                    }
                }
            }
            if ($providerPolicyMessage === null) {
                $normalizedBranding = \Orm\Backend\ProviderPolicyStore::normalizeBranding($branding);
                if ($normalizedBranding === null) {
                    $providerPolicyMessage = 'Check the product name, HTTPS support URL, PNG dimensions, and color contrast. No changes were saved.';
                } else {
                    $updatedProviderPolicy['branding'] = $normalizedBranding;
                }
            }
        }

        if ($providerPolicyMessage === null) {
            if ($providerPolicyStore->save($updatedProviderPolicy)) {
                $providerPolicy = $providerPolicyStore->load();
                $providerPolicyMessage = $providerPolicy === null
                    ? 'The policy was written, but could not be re-read safely. Check the root-owned policy file.'
                    : ($providerAction === 'save-branding'
                        ? 'Provider branding saved and mirrored to cPanel.'
                        : 'Provider policy saved. Reseller quotas gate new provisions only; existing instances were not rewritten.');
                if (!\Orm\Security\WhmAuditEventWriter::providerPolicyChanged($providerAction)) {
                    $providerPolicyMessage .= ' Warning: the change succeeded, but its audit record could not be confirmed.';
                }
            } else {
                $providerPolicyMessage = 'The provider policy could not be saved safely. No changes were applied.';
            }
        }
    }
}
$fleetPageStateCounts = array_fill_keys(['failed', 'running', 'starting', 'stopped', 'stopping', 'unhealthy'], 0);
if (is_array($fleetPage)) {
    foreach ($fleetPage['entries'] as $fleetEntry) {
        if (isset($fleetPageStateCounts[$fleetEntry['state']])) {
            ++$fleetPageStateCounts[$fleetEntry['state']];
        }
    }
}
$resellerSummary = $rootAuthorized ? $fleetClient->request('provider.resellers') : null;
$auditToday = gmdate('Y-m-d');
$auditYesterday = gmdate('Y-m-d', time() - 86400);
$auditForm = [
    'from' => is_string($_POST['audit_from'] ?? null) ? $_POST['audit_from'] : $auditYesterday,
    'to' => is_string($_POST['audit_to'] ?? null) ? $_POST['audit_to'] : $auditToday,
    'account' => is_string($_POST['audit_account'] ?? null) ? $_POST['audit_account'] : '',
    'action' => is_string($_POST['audit_action'] ?? null) ? $_POST['audit_action'] : '',
    'result' => is_string($_POST['audit_result'] ?? null) ? $_POST['audit_result'] : '',
];
$auditResult = null;
$auditMessage = null;
$auditPage = filter_var($_POST['audit_page'] ?? 0, FILTER_VALIDATE_INT, ['options' => ['min_range' => 0, 'max_range' => 19]]);
$auditPage = $auditPage === false ? 0 : $auditPage;
$auditRequest = $rootAuthorized && \Orm\Security\SessionRequestGuard::allowsMutation($_SERVER)
    && in_array($_POST['orm_audit_action'] ?? null, ['search', 'export'], true);
if ($auditRequest) {
    $datesMatchShape = preg_match('/\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z/', $auditForm['from']) === 1
        && preg_match('/\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z/', $auditForm['to']) === 1;
    $fromDate = $datesMatchShape ? DateTimeImmutable::createFromFormat('!Y-m-d', $auditForm['from'], new DateTimeZone('UTC')) : false;
    $toDate = $datesMatchShape ? DateTimeImmutable::createFromFormat('!Y-m-d', $auditForm['to'], new DateTimeZone('UTC')) : false;
    $datesValid = $fromDate instanceof DateTimeImmutable && $toDate instanceof DateTimeImmutable
        && $fromDate->format('Y-m-d') === $auditForm['from'] && $toDate->format('Y-m-d') === $auditForm['to'];
    $auditFilters = \Orm\Security\WhmAuditLog::normalizeFilters([
        'account' => $auditForm['account'], 'action' => $auditForm['action'], 'result' => $auditForm['result'],
    ]);
    if (!$datesValid || $auditFilters === null
        || $toDate->getTimestamp() + 86399 < $fromDate->getTimestamp()
        || $toDate->getTimestamp() + 86399 - $fromDate->getTimestamp() >= 604800) {
        $auditMessage = 'Choose valid filters and a UTC date range no longer than seven days.';
    } else {
        $auditResult = (new \Orm\Security\WhmAuditLog())->read(
            $fromDate->getTimestamp(), $toDate->getTimestamp() + 86399, $auditFilters
        );
        if (($auditResult['success'] ?? false) !== true) {
            $auditMessage = 'The audit query could not be completed. Check the filters and try again.';
        } elseif ($_POST['orm_audit_action'] === 'export') {
            $json = \Orm\Security\WhmAuditLog::toJson($auditResult);
            if ($json === null) {
                http_response_code(500);
                exit;
            }
            header('Content-Type: application/json; charset=utf-8');
            header('Cache-Control: private, no-store, max-age=0');
            header('X-Content-Type-Options: nosniff');
            header('Content-Disposition: attachment; filename="orm-audit-' . gmdate('Ymd-His') . '.json"');
            echo $json;
            exit;
        }
    }
}

if (!$authorized) {
    http_response_code(403);
}

WHM::header('Open Redis Manager', 0, 0);
?>
<style>
.orm-entry h1{display:flex;align-items:center;gap:10px}
.orm-fleet-batch-controls{display:flex;flex-wrap:wrap;align-items:center;gap:10px;padding:12px 0}
.orm-fleet-batch-controls p{flex-basis:100%;margin:0}
.orm-fleet-backup-jobs{max-width:1200px;margin:24px 0;padding:22px;border:1px solid #d6dee8;border-radius:12px;background:#fff;color:#1f2937;box-shadow:0 3px 12px rgba(31,41,55,.07);font:14px/1.5 system-ui,-apple-system,"Segoe UI",sans-serif}
.orm-fleet-backup-jobs *{box-sizing:border-box}
.orm-fleet-backup-jobs .orm-job-logo{display:block;width:40px;height:40px;object-fit:contain;flex:none}
.orm-fleet-backup-jobs h3{margin:0;color:#182230;font-size:21px}
.orm-fleet-backup-jobs p{max-width:100ch;color:#526071}
.orm-job-head{display:flex;align-items:center;gap:13px}
.orm-job-head svg{flex:none;color:#b42318}
.orm-job-kicker{margin:0;color:#a62620;font-size:11px;font-weight:750;letter-spacing:.07em;text-transform:uppercase}
.orm-job-state{display:inline-block;padding:3px 9px;border-radius:999px;background:#fff4e5;color:#8a4b08;font-size:11px;font-weight:700;text-transform:uppercase}
.orm-job-state.is-complete{background:#eaf8f1;color:#176b43}
.orm-job-actions{display:flex;flex-wrap:wrap;align-items:center;gap:10px;margin:14px 0}
.orm-job-actions button{min-height:40px;padding:8px 14px;border:1px solid #b42318;border-radius:7px;background:#b42318;color:#fff;font:650 14px system-ui;cursor:pointer}
.orm-job-actions button:disabled{border-color:#cbd5e1;background:#e2e8f0;color:#475467;cursor:not-allowed}
.orm-job-actions :focus-visible,.orm-fleet-backup-jobs summary:focus-visible{outline:3px solid #fdb9b0;outline-offset:2px}
.orm-job-warning{padding:10px 12px;border-left:4px solid #c48112;background:#fff8eb;color:#71420d}
.orm-job-message{padding:10px 12px;border:1px solid #dbe5f1;border-radius:8px;background:#f5f8fc}
.orm-job-message.is-error{border-color:#f0cbc6;background:#fff8f7}
.orm-job-confirm{display:block;margin:10px 0;font-weight:650}
.orm-job-confirm input{margin-right:7px}
.orm-job-counts{display:grid;grid-template-columns:repeat(5,minmax(0,1fr));gap:8px;margin:14px 0}
.orm-job-counts div{padding:10px;border:1px solid #e2e8f0;border-radius:8px;background:#f8fafc}
.orm-job-counts dt{color:#526071;font-size:12px}
.orm-job-counts dd{margin:3px 0 0;color:#182230;font-size:21px;font-weight:700;font-variant-numeric:tabular-nums}
.orm-job-table-wrap{overflow:auto;max-height:420px;margin-top:12px}
.orm-fleet-backup-jobs table{width:100%;border-collapse:collapse}
.orm-fleet-backup-jobs th,.orm-fleet-backup-jobs td{text-align:left;padding:9px 10px;border-bottom:1px solid #e2e8f0;vertical-align:top}
.orm-fleet-backup-jobs code{overflow-wrap:anywhere}
@media(max-width:760px){.orm-fleet-backup-jobs{padding:16px}.orm-job-counts{grid-template-columns:repeat(2,minmax(0,1fr))}}
.orm-fleet-health{margin:12px 0;padding:10px 12px;border:1px solid #dbe5f1;border-radius:8px;background:#f8fafc}
.orm-fleet-health p{margin:4px 0}
.orm-fleet-health summary{cursor:pointer;font-weight:650}
.orm-fleet-health summary:focus-visible{outline:3px solid #fdb9b0;outline-offset:2px}
.orm-fleet-health ul{margin:8px 0 0;padding-left:20px}
.orm-fleet-search{display:flex;flex-wrap:wrap;align-items:end;gap:10px;padding:12px 0}
.orm-transport-status{max-width:1200px;margin:22px 0;padding:22px;border:1px solid #d6dee8;border-radius:12px;background:#fff;color:#1f2937;font:14px/1.5 system-ui,-apple-system,"Segoe UI",sans-serif}
.orm-transport-status h3{margin:0;color:#182230;font-size:21px}
.orm-transport-status form{display:flex;flex-wrap:wrap;align-items:end;gap:10px;margin:16px 0}
.orm-transport-status label{display:grid;gap:5px;font-weight:650}
.orm-transport-status input{box-sizing:border-box;min-height:38px;padding:7px 10px;border:1px solid #cbd5e1;border-radius:7px;font:inherit}
.orm-transport-status button{min-height:38px;padding:7px 13px;border:1px solid #b42318;border-radius:7px;background:#b42318;color:#fff;font:inherit;font-weight:650;cursor:pointer}
.orm-transport-status :focus-visible{outline:3px solid #fdb9b0;outline-offset:2px}
.orm-transport-table{overflow-x:auto}
.orm-transport-status table{width:100%;border-collapse:collapse;margin:15px 0}
.orm-transport-status th,.orm-transport-status td{text-align:left;padding:9px 11px;border-bottom:1px solid #e7ebf0}
.orm-transport-status th{background:#f8fafc}
.orm-transport-table + [role=status]{padding:10px 12px;border-left:4px solid #3867e8;background:#f5f8fc}
.orm-transport-status [role=alert]{padding:10px 12px;border-left:4px solid #b42318;background:#fff4f2}
@media(max-width:700px){.orm-transport-status{padding:16px}.orm-transport-status input{width:100%;min-width:0}.orm-transport-status label{min-width:0;max-width:100%}}
.orm-fleet-settings{width:min(340px,100%);margin-top:10px;padding:12px;border:1px solid #d6dee8;border-radius:9px;background:#f8fafc;color:#1f2937;font:14px/1.45 system-ui,-apple-system,"Segoe UI",sans-serif}
.orm-fleet-settings summary{font-weight:700;cursor:pointer}
.orm-fleet-settings p{margin:10px 0;color:#526071}
.orm-fleet-settings form{display:grid;gap:10px;margin-top:12px}
.orm-fleet-settings form>label:not(.orm-fleet-settings-confirm){display:grid;gap:4px;font-weight:650}
.orm-fleet-settings input[type=number],.orm-fleet-settings select{width:100%;min-height:36px;padding:6px 9px;border:1px solid #b9c5d3;border-radius:6px;background:#fff;color:#172536;font:inherit}
.orm-fleet-settings-confirm{display:flex;align-items:flex-start;gap:8px;font-weight:600}
.orm-fleet-settings-confirm input{margin-top:3px}
.orm-fleet-settings button{min-height:36px;padding:7px 11px;border:1px solid #b42318;border-radius:6px;background:#b42318;color:#fff;font:inherit;font-weight:700;cursor:pointer}
.orm-fleet-settings button:disabled{opacity:.5;cursor:not-allowed}
.orm-fleet-settings :focus-visible{outline:3px solid #fdb9b0;outline-offset:2px}
.orm-fleet-settings-warning{padding:9px 10px;border-left:3px solid #b42318;background:#fff4f2}
.orm-visually-hidden{position:absolute;width:1px;height:1px;padding:0;margin:-1px;overflow:hidden;clip:rect(0,0,0,0);white-space:nowrap;border:0}
.orm-fleet-history{max-width:1200px;margin:22px 0;padding:22px;border:1px solid #d6dee8;border-radius:12px;background:#fff;color:#1f2937;box-shadow:0 3px 12px rgba(31,41,55,.07);font:14px/1.5 system-ui,-apple-system,"Segoe UI",sans-serif}
.orm-fleet-history *{box-sizing:border-box}
.orm-fleet-history h3{margin:0;color:#182230;font-size:21px}
.orm-fleet-history p{max-width:100ch;color:#526071}
.orm-fleet-history-actions{display:flex;flex-wrap:wrap;align-items:end;gap:10px;margin:16px 0}
.orm-fleet-history-actions label{display:block;font-weight:650;font-size:12px}
.orm-fleet-history-actions select{min-height:38px;min-width:145px;padding:7px 10px;border:1px solid #cbd5e1;border-radius:7px;background:#fff;color:#182230;font:inherit}
.orm-fleet-history-actions button{min-height:38px;padding:7px 13px;border:1px solid #b42318;border-radius:7px;background:#b42318;color:#fff;font:inherit;font-weight:650;cursor:pointer}
.orm-fleet-history-actions :focus-visible,.orm-fleet-history details:focus-visible{outline:3px solid #fdb9b0;outline-offset:2px}
.orm-fleet-history-message{padding:10px 12px;border:1px solid #dbe5f1;border-radius:8px;background:#f5f8fc}
.orm-fleet-history-coverage{display:inline-block;margin:2px 0 8px;padding:4px 9px;border-radius:999px;background:#fff4e5;color:#8a4b08;font-size:11px;font-weight:700;text-transform:uppercase;letter-spacing:.04em}
.orm-fleet-history-coverage.is-complete{background:#eaf8f1;color:#176b43}
.orm-fleet-history-charts{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:14px;margin:16px 0}
.orm-fleet-history-figure{min-width:0;margin:0;padding:14px;border:1px solid #e2e8f0;border-radius:9px;background:#fbfcfe}
.orm-fleet-history-figure figcaption{font-weight:700;color:#202939}
.orm-fleet-history-figure svg{display:block;width:100%;height:auto;margin:8px 0}
.orm-fleet-history-axis{display:flex;justify-content:space-between;gap:8px;color:#667085;font-size:11px;font-variant-numeric:tabular-nums}
.orm-fleet-history details{margin-top:16px}
.orm-fleet-history summary{font-weight:650;cursor:pointer}
.orm-fleet-history-table-wrap{max-height:420px;overflow:auto;margin-top:10px}
.orm-fleet-history table{width:100%;border-collapse:collapse;font-variant-numeric:tabular-nums}
.orm-fleet-history th,.orm-fleet-history td{padding:7px 9px;border-bottom:1px solid #e2e8f0;text-align:left;white-space:nowrap}
.orm-fleet-history th{color:#344054}
.orm-fleet-history td.is-unknown{color:#667085;font-style:italic}
@media(max-width:760px){.orm-fleet-history{padding:16px}.orm-fleet-history-charts{grid-template-columns:1fr}}
.orm-security-report{max-width:1200px;margin:22px 0;padding:24px;border:1px solid #d6dee8;border-radius:12px;background:#fff;color:#1f2937;box-shadow:0 3px 12px rgba(31,41,55,.07);font:14px/1.55 system-ui,-apple-system,"Segoe UI",sans-serif}
.orm-security-report *{box-sizing:border-box}
.orm-report-header{display:flex;align-items:center;justify-content:space-between;gap:20px;margin-bottom:8px}
.orm-report-header h3{margin:0;color:#182230;font-size:22px;line-height:1.25}
.orm-report-kicker{margin:0 0 5px;color:#b42318;font-size:11px;font-weight:750;letter-spacing:.08em;text-transform:uppercase}
.orm-report-shield{width:38px;height:38px;flex:none;padding:7px;border-radius:10px;background:#fff1ef;color:#b42318}
.orm-report-intro{max-width:100ch;margin:10px 0 18px;color:#526071}
.orm-report-threshold-form{display:grid;grid-template-columns:minmax(0,1fr) auto;gap:14px 18px;margin:0 0 16px;padding:16px;border:1px solid #e3e8ef;border-radius:10px;background:#f8fafc}
.orm-report-threshold-grid{grid-column:1/-1;display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:12px}
.orm-report-threshold-field{min-width:0}
.orm-report-threshold-field label{display:block;margin:0 0 6px;color:#344054;font-size:12px;font-weight:650}
.orm-report-threshold-field input{width:100%;min-height:38px;padding:7px 10px;border:1px solid #cbd5e1;border-radius:7px;background:#fff;color:#182230;font:inherit}
.orm-report-threshold-field input:focus-visible,.orm-report-button:focus-visible{outline:3px solid #fdb9b0;outline-offset:2px}
.orm-report-threshold-form>p{grid-column:1;margin:0;color:#667085;font-size:12px}
.orm-report-button{display:inline-flex;align-items:center;justify-content:center;gap:8px;min-height:38px;padding:8px 13px;border:1px solid #b42318;border-radius:7px;background:#b42318;color:#fff;font-family:inherit;font-size:13px;font-weight:650;line-height:1.2;cursor:pointer}
.orm-report-button:hover{background:#912018;border-color:#912018}
.orm-report-button-secondary{grid-column:2;background:#fff;color:#912018}
.orm-report-button-secondary:hover{background:#fff1ef;color:#7a1b14}
.orm-report-generate-form{margin:0 0 14px}
.orm-support-report{margin:16px 0;padding:16px;border:1px solid #dbe5f1;border-radius:9px;background:#f8fafc}
.orm-support-report pre{max-height:28rem;overflow:auto;padding:14px;border:1px solid #dbe5f1;border-radius:7px;background:#fff;font-size:14px;line-height:1.55;white-space:pre}
.orm-report-message,.orm-report-result-status,.orm-report-empty{margin:12px 0;padding:11px 13px;border:1px solid #dbe5f1;border-radius:8px;background:#f5f8fc;color:#344054}
.orm-report-result-status{border-left:4px solid #3867e8}
.orm-report-results{margin-top:18px;padding-top:16px;border-top:1px solid #e7ebf0}
.orm-report-results-heading{display:flex;align-items:center;justify-content:space-between;gap:14px}
.orm-report-results-heading h4{margin:0;color:#182230;font-size:17px}
.orm-report-completeness{display:inline-flex;padding:4px 9px;border-radius:999px;font-size:11px;font-weight:700}
.orm-report-completeness.is-complete{background:#eaf8f1;color:#176b43}
.orm-report-completeness.is-partial{background:#fff4e5;color:#8a4b08}
.orm-report-findings{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:12px;margin:14px 0 0;padding:0;list-style:none}
.orm-report-findings>li{min-width:0;margin:0;padding:14px;border:1px solid #e2e8f0;border-radius:9px;background:#fff}
.orm-report-findings>li::marker{content:""}
.orm-report-findings strong{color:#202939;font-size:13px}
.orm-report-findings>li p{margin:7px 0 0;color:#526071;font-size:12px;overflow-wrap:anywhere}
.orm-report-findings>li .orm-report-recommendation{padding-top:8px;border-top:1px solid #edf0f4;color:#344054}
.orm-report-findings time{font-variant-numeric:tabular-nums}
.orm-security-report details{margin-top:14px;padding:12px 14px;border:1px solid #e2e8f0;border-radius:8px;background:#f8fafc}
.orm-security-report summary{color:#344054;font-weight:650;cursor:pointer}
@media(max-width:760px){.orm-security-report{padding:16px}.orm-report-threshold-grid,.orm-report-findings{grid-template-columns:1fr}.orm-report-threshold-form{grid-template-columns:1fr}.orm-report-threshold-form>p,.orm-report-button-secondary{grid-column:1}.orm-report-header h3{font-size:19px}}
</style>
<main class="orm-entry" aria-labelledby="orm-title">
  <h1 id="orm-title"><svg width="34" height="34" viewBox="0 0 256 256" aria-hidden="true"><title>Open Redis Manager cache cube</title>
  <rect x="4" y="4" width="248" height="248" rx="58" fill="#D92D20"/><rect x="5" y="5" width="246" height="246" rx="57" fill="none" stroke="#FFF" stroke-opacity=".18" stroke-width="2"/>
  <path d="m128 47 67 37-67 37-67-37 67-37Z" fill="#FFF"/><path d="m61 84 67 37v67l-67-37V84Z" fill="#FFE5E1"/><path d="m128 121 67-37v67l-67 37v-67Z" fill="#FFF"/><path d="m128 63 39 21-39 22-39-22 39-21Z" fill="#D92D20"/><path d="m128 72 23 12-23 13-23-13 23-12Z" fill="#F9BDB6"/><path d="m68 128 60 32 60-32M68 140l60 32 60-32" fill="none" stroke="#D92D20" stroke-linecap="round" stroke-linejoin="round" stroke-width="8"/>
</svg>Open Redis Manager</h1>
  <?php if (!$authorized): ?>
    <p role="alert">Access denied. This page requires root-level WHM access.</p>
  <?php elseif ($report['status'] !== 'supported-platform'): ?>
    <p role="status">Backend discovery is unavailable on this platform.</p>
  <?php else: ?>
    <p>Live backend discovery from the authenticated WHM session.</p>
    <?php if ($rootAuthorized): ?>
    <section aria-labelledby="orm-update-preview-title">
      <h2 id="orm-update-preview-title">Signed update preview</h2>
      <h3>Local release discovery</h3>
      <p>Check the signed index provisioned by root, then verify the matching metadata to find a private candidate. Both checks run offline.</p>
      <?php if (is_array($releaseDiscovery)): ?>
        <?php if (($releaseDiscovery['ok'] ?? false) !== true): ?>
          <p role="alert"><?= htmlspecialchars((string) $releaseDiscovery['message'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p>
        <?php endif; ?>
        <?php $verifiedIndex = $releaseDiscovery['verifiedIndex'] ?? $releaseDiscovery; ?>
        <?php if (($verifiedIndex['ok'] ?? false) === true): ?>
          <p role="status">Installed version <strong><?= htmlspecialchars($verifiedIndex['installedVersion'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></strong>.
            Signed index generation <?= (int) $verifiedIndex['generation'] ?> expires
            <?= htmlspecialchars($verifiedIndex['expiresAt'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>.</p>
          <?php $advertised = $verifiedIndex['latestAdvertisedCompatible']; ?>
          <?php if (is_array($advertised)): ?>
            <p>Latest advertised compatible stable release: <strong><?= htmlspecialchars($advertised['version'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></strong></p>
            <dl>
              <dt>Supported installed versions</dt>
              <dd><?= htmlspecialchars($advertised['minFromVersion'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?> through <?= htmlspecialchars($advertised['maxFromVersion'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></dd>
              <dt>Release signing key</dt><dd><code><?= htmlspecialchars($advertised['keyId'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code></dd>
              <dt>Source commit</dt><dd><code><?= htmlspecialchars($advertised['sourceCommit'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code></dd>
              <dt>Advertised archive size</dt><dd><?= number_format($advertised['artifactSize']) ?> bytes</dd>
              <dt>Advertised archive SHA-256</dt><dd><code><?= htmlspecialchars($advertised['artifactSha256'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code></dd>
            </dl>
            <?php if (is_array($releaseDiscovery['metadataBinding'] ?? null)): ?>
              <p role="status">Matching release metadata signature verified.</p>
              <?php if ($releaseDiscovery['candidatePresence'] === 'present'): ?>
                <p>A matching private candidate directory exists. Preview it to verify the archive and compare installed files.</p>
                <form method="post">
                  <input type="hidden" name="orm_action" value="update.candidate.preview">
                  <input type="hidden" name="candidate_id" value="<?= htmlspecialchars($releaseDiscovery['candidateId'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                  <button type="submit">Preview matching candidate</button>
                </form>
              <?php elseif ($releaseDiscovery['candidatePresence'] === 'absent'): ?>
                <p>No private candidate matches this signed index and metadata. Check private staging capacity before using the root CLI to stage the candidate.</p>
              <?php else: ?>
                <p role="alert">Private candidate inventory unavailable. Check directory permissions and contents.</p>
              <?php endif; ?>
            <?php elseif (($releaseDiscovery['ok'] ?? false) === true): ?>
              <p>Verify the advertised metadata to check for a matching private candidate.</p>
            <?php endif; ?>
          <?php else: ?>
            <p>No compatible stable release was advertised for this installed version.</p>
          <?php endif; ?>
        <?php endif; ?>
      <?php endif; ?>
      <form method="post">
        <input type="hidden" name="orm_action" value="update.discovery">
        <button type="submit">Check local signed index</button>
      </form>
      <form method="post">
        <input type="hidden" name="orm_action" value="update.discovery">
        <input type="hidden" name="verify_metadata" value="1">
        <button type="submit">Verify advertised release metadata</button>
      </form>
      <h3>Private release candidates</h3>
      <p>List privately staged candidate IDs and request a read-only signed preview. Candidate previews cannot queue or apply an update.</p>
      <form method="post">
        <input type="hidden" name="orm_action" value="update.candidate.list">
        <button type="submit">List private candidates</button>
      </form>
      <?php if (is_array($candidateList)): ?>
        <?php if (($candidateList['ok'] ?? false) !== true): ?>
          <p role="alert"><?= htmlspecialchars((string) $candidateList['message'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p>
        <?php elseif ($candidateList['candidateIds'] === []): ?>
          <p role="status">No private candidates are present.</p>
        <?php else: ?>
          <ul>
          <?php foreach ($candidateList['candidateIds'] as $candidateId): ?>
            <li>
              <form method="post">
                <input type="hidden" name="orm_action" value="update.candidate.preview">
                <input type="hidden" name="candidate_id" value="<?= htmlspecialchars($candidateId, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                <code><?= htmlspecialchars($candidateId, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code>
                <button type="submit">Preview candidate</button>
              </form>
            </li>
          <?php endforeach; ?>
          </ul>
        <?php endif; ?>
      <?php endif; ?>
      <?php if (is_array($candidatePreview)): ?>
        <?php if (($candidatePreview['ok'] ?? false) !== true): ?>
          <p role="alert"><?= htmlspecialchars((string) $candidatePreview['message'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p>
        <?php else: ?>
          <section aria-labelledby="orm-private-candidate-preview-title">
            <h4 id="orm-private-candidate-preview-title">Read-only candidate preview</h4>
            <p role="status">Verified candidate <strong><?= htmlspecialchars($candidatePreview['candidateVersion'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></strong>
              from installed version <?= htmlspecialchars($candidatePreview['installedVersion'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>.
              No update was queued.</p>
            <p>Candidate ID <code><?= htmlspecialchars($candidatePreview['candidateId'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code></p>
            <p>File plan fingerprint <code><?= htmlspecialchars($candidatePreview['previewPlanSha256'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code></p>
            <?php if (($candidatePreview['summary']['conflict'] ?? 0) > 0): ?>
              <p role="alert">The candidate has file conflicts. Review the plan before any future activation.</p>
            <?php endif; ?>
            <table>
              <caption>Verified candidate file comparison</caption>
              <thead><tr><th scope="col">File</th><th scope="col">Action</th></tr></thead>
              <tbody>
              <?php foreach ($candidatePreview['fileActions'] as $candidateFile): ?>
                <tr><td><code><?= htmlspecialchars($candidateFile['target'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code></td>
                  <td><?= htmlspecialchars($candidateFile['action'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></td></tr>
              <?php endforeach; ?>
              </tbody>
            </table>
          </section>
        <?php endif; ?>
      <?php endif; ?>
      <p>Verify a root-staged ORM release and review its signed version, trusted key, artifact digest, and managed file changes. Applying a reviewed release runs asynchronously and uses the transactional updater.</p>
      <p role="note">Signed updates do not verify or register the cPanel account-create and account-removal hooks. After updating, follow the <a href="https://github.com/aivanov2-godaddy/open-redis-manager/blob/main/docs/guides/update-lifecycle.md#reviewed-no-migration-release-contract">hook registration instructions</a> to verify and register them if needed. If registration fails, inspect the registry before retrying; one hook may already be registered.</p>
      <?php if ($updateAuditWarning): ?>
        <p role="alert">The updater action completed with the result shown above, but ORM could not confirm that its audit event was recorded. Check the host audit journal before proceeding.</p>
      <?php endif; ?>
      <p role="note">Some older signed-update verifiers cannot preview a later release that adds file paths outside their fixed allowlist (for example, the RC17 to RC18 package layout). Before applying such a release, use the <a href="https://github.com/aivanov2-godaddy/open-redis-manager/blob/main/docs/guides/update-lifecycle.md">reviewed root-only CLI bootstrap path</a>. Its preview independently verifies the signature and compares the candidate with the installed manifest. Continue only when it verifies and reports zero conflicts; never bypass the verifier or allowlist.</p>
      <?php if (is_array($updateApplyMessage)): ?>
        <p role="<?= ($updateApplyMessage['ok'] ?? false) === true ? 'status' : 'alert' ?>"><?= htmlspecialchars((string) ($updateApplyMessage['message'] ?? 'The update request could not be confirmed.'), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p>
        <?php if (is_string($updateApplyMessage['jobId'] ?? null)): ?>
          <p>Job <code><?= htmlspecialchars($updateApplyMessage['jobId'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code><?php if (is_string($updateApplyMessage['candidateVersion'] ?? null)): ?> for version <strong><?= htmlspecialchars($updateApplyMessage['candidateVersion'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></strong><?php endif; ?>.</p>
        <?php endif; ?>
      <?php endif; ?>
      <?php if (is_array($updateJobStatus)): ?>
        <?php if (($updateJobStatus['ok'] ?? false) === true): ?>
          <p role="status">Update job <code><?= htmlspecialchars($updateJobStatus['jobId'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code>: <strong><?= htmlspecialchars(str_replace('_', ' ', ucfirst($updateJobStatus['state'])), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></strong> for version <?= htmlspecialchars($updateJobStatus['candidateVersion'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>.</p>
          <?php if (($updateJobStatus['reconciled'] ?? false) === true): ?>
            <p role="note"><?= htmlspecialchars((string) ($updateJobStatus['message'] ?? 'The verified recovery result was recorded.'), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p>
          <?php endif; ?>
          <?php if (($updateJobStatus['state'] ?? null) === 'recovery_required'): ?>
            <p role="alert"><?= htmlspecialchars((string) ($updateJobStatus['message'] ?? 'The updater retained recovery material.'), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?> Review the <a href="https://github.com/aivanov2-godaddy/open-redis-manager/blob/main/docs/guides/update-recovery.md">recovery guide</a> before attempting another update.</p>
          <?php elseif (($updateJobStatus['state'] ?? null) === 'interrupted'): ?>
            <p role="alert">The worker stopped before recording a result. Inspect updater state and the audit journal before retrying.</p>
          <?php elseif (($updateJobStatus['state'] ?? null) === 'succeeded'): ?>
            <p role="note">The signed update does not register or verify account creation and removal hooks. If a hook is missing or its registration is unverified, follow the <a href="https://github.com/aivanov2-godaddy/open-redis-manager/blob/main/docs/guides/update-lifecycle.md">post-update hook registration steps</a> before relying on it.</p>
          <?php endif; ?>
        <?php else: ?>
          <p role="alert"><?= htmlspecialchars((string) ($updateJobStatus['message'] ?? 'The update job status is unavailable.'), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p>
        <?php endif; ?>
      <?php endif; ?>
      <?php if ($updatePreview !== null): ?>
        <?php if (($updatePreview['ok'] ?? false) !== true): ?>
          <p role="alert"><?= htmlspecialchars((string) ($updatePreview['message'] ?? 'The update preview could not be verified.'), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p>
        <?php else: ?>
          <p role="status">Signature and compatibility verified. No files were changed.</p>
          <?php if (($updateMaintenancePreflight['required'] ?? false) === true): ?>
            <p role="note">This update requires a maintenance window for ORM services or the fleet backup timer. The background coordinator manages the window and restores the original service and timer states.</p>
            <?php if (($updateMaintenancePreflight['ready'] ?? false) !== true): ?>
              <?php if (($updateApplyMessage['requiresMaintenance'] ?? false) !== true): ?>
                <p role="alert"><?= htmlspecialchars((string) ($updateMaintenancePreflight['message'] ?? 'Broker maintenance readiness could not be verified. The update was not queued.'), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p>
              <?php endif; ?>
            <?php else: ?>
              <p role="status"><?= htmlspecialchars((string) $updateMaintenancePreflight['message'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p>
            <?php endif; ?>
          <?php endif; ?>
          <dl>
            <dt>Installed version</dt><dd><?= htmlspecialchars($updatePreview['installedVersion'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></dd>
            <dt>Candidate version</dt><dd><?= htmlspecialchars($updatePreview['candidateVersion'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></dd>
            <dt>Release channel</dt><dd><?= htmlspecialchars($updatePreview['release']['channel'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></dd>
            <dt>Source commit</dt><dd><code><?= htmlspecialchars($updatePreview['release']['sourceCommit'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code></dd>
            <dt>ORM state migrations</dt><dd><?= htmlspecialchars($updatePreview['release']['stateMigrations'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></dd>
            <dt>Trusted key ID</dt><dd><?= htmlspecialchars($updatePreview['release']['keyId'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></dd>
            <dt>Artifact SHA-256</dt><dd><code><?= htmlspecialchars($updatePreview['release']['artifactSha256'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code></dd>
          </dl>
          <ul aria-label="Update file change summary">
            <?php foreach (['add' => 'Add', 'adopt' => 'Adopt exact file', 'normalize' => 'Normalize line endings', 'replace' => 'Replace', 'unchanged' => 'Unchanged', 'move' => 'Move', 'conflict' => 'Conflict', 'retire' => 'Retire'] as $action => $label): ?>
              <li><?= htmlspecialchars($label, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>: <?= (int) $updatePreview['summary'][$action] ?></li>
            <?php endforeach; ?>
          </ul>
          <?php if (($updatePreview['summary']['adopt'] ?? 0) > 0): ?>
            <p role="note">An exact file already on disk matches the signed release’s path, content, owner, and mode but is missing from the install manifest. Applying will record that file in the new manifest without rewriting its contents. Review the adopt action below before confirming.</p>
          <?php endif; ?>
          <?php if (($updatePreview['summary']['normalize'] ?? 0) > 0): ?>
            <p role="note">A root-owned file missing from the install manifest differs from the signed file only by CRLF line endings. Applying replaces it with the signed LF version and records it in the new manifest. The original bytes are backed up for rollback. Review each normalize action before confirming.</p>
          <?php endif; ?>
          <details>
            <summary>Review managed file actions</summary>
            <table>
              <thead><tr><th scope="col">File key</th><th scope="col">Action</th><th scope="col">Target</th><th scope="col">Review</th></tr></thead>
              <tbody>
                <?php foreach ($updatePreview['fileActions'] as $fileAction): ?>
                  <tr>
                    <th scope="row"><?= htmlspecialchars($fileAction['key'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></th>
                    <td><?= htmlspecialchars(ucfirst($fileAction['action']), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></td>
                    <td><code><?= htmlspecialchars($fileAction['target'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code></td>
                    <td><?= $fileAction['requiresReview'] ? 'Required' : 'No' ?></td>
                  </tr>
                <?php endforeach; ?>
              </tbody>
            </table>
          </details>
          <?php if (\Orm\Update\ReleaseApplyJob::previewIsConflictFree($updatePreview)
              && (($updateMaintenancePreflight['required'] ?? false) !== true || ($updateMaintenancePreflight['ready'] ?? false) === true)): ?>
            <form method="post">
              <input type="hidden" name="orm_action" value="update.apply">
              <input type="hidden" name="candidate_version" value="<?= htmlspecialchars($updatePreview['candidateVersion'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
              <input type="hidden" name="artifact_sha256" value="<?= htmlspecialchars($updatePreview['release']['artifactSha256'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
              <input type="hidden" name="preview_plan_sha256" value="<?= htmlspecialchars((string) (\Orm\Update\ReleaseApplyJob::previewPlanDigest($updatePreview) ?? ''), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
              <label><input type="checkbox" name="confirm_update" value="1" required> I reviewed this signed release and its exact file plan and confirm the update.</label>
              <button type="submit">Queue signed update</button>
            </form>
          <?php elseif (!\Orm\Update\ReleaseApplyJob::previewIsConflictFree($updatePreview)): ?>
            <p role="alert">This preview contains conflicts, file moves, retirements, or unsupported actions. Resolve them before applying this release.</p>
          <?php endif; ?>
        <?php endif; ?>
      <?php endif; ?>
      <form method="post">
        <input type="hidden" name="orm_action" value="update.preview">
        <button type="submit">Verify staged release</button>
      </form>
      <form method="post">
        <input type="hidden" name="orm_action" value="update.status">
        <label for="orm-update-job-id">Update job ID</label>
        <input id="orm-update-job-id" name="job_id" inputmode="text" pattern="[a-f0-9]{32}" maxlength="32" value="<?= htmlspecialchars((string) ($updateJobStatus['jobId'] ?? $updateApplyMessage['jobId'] ?? ''), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>" required>
        <button type="submit">Check update status</button>
      </form>
      <p>The preview reads fixed root-owned paths: <code>/var/cpanel/orm/updates/staged/</code> and <code>/etc/orm/release-keys/</code>. Releases are not downloaded automatically. The worker records bounded status separately from its protected transaction and recovery journal.</p>
      <p>Signed updates do not register or verify account creation and removal hooks. If a hook is missing or its registration is unverified, follow the <a href="https://github.com/aivanov2-godaddy/open-redis-manager/blob/main/docs/guides/update-lifecycle.md">post-update hook registration steps</a> before relying on it.</p>
    </section>
    <section aria-labelledby="orm-fleet-title">
      <h2 id="orm-fleet-title">Managed ORM instances</h2>
      <?php if ($fleetControlMessage !== null): ?>
        <p role="<?= $fleetControlMessage['type'] === 'error' ? 'alert' : 'status' ?>"><?= htmlspecialchars($fleetControlMessage['text'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p>
      <?php endif; ?>
      <?php if ($fleetSettingsMessage !== null): ?>
        <p role="<?= $fleetSettingsMessage['type'] === 'error' ? 'alert' : 'status' ?>"><?= htmlspecialchars($fleetSettingsMessage['text'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p>
      <?php endif; ?>
      <?php if ($fleetBackupMessage !== null): ?>
        <p role="<?= $fleetBackupMessage['type'] === 'error' ? 'alert' : 'status' ?>"><?= htmlspecialchars($fleetBackupMessage['text'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p>
      <?php endif; ?>
      <?php if ($fleetMigrationMessage !== null): ?>
        <p role="<?= $fleetMigrationMessage['type'] === 'error' ? 'alert' : 'status' ?>"><?= htmlspecialchars($fleetMigrationMessage['text'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p>
      <?php endif; ?>
      <?php if ($fleetMigrationPreflightMessage !== null): ?>
        <p role="<?= $fleetMigrationPreflightMessage['type'] === 'error' ? 'alert' : 'status' ?>"><?= htmlspecialchars($fleetMigrationPreflightMessage['text'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p>
      <?php endif; ?>
      <?php if ($fleetAuthRotationMessage !== null): ?>
        <p role="<?= $fleetAuthRotationMessage['type'] === 'error' ? 'alert' : 'status' ?>"><?= htmlspecialchars($fleetAuthRotationMessage['text'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p>
        <?php if ($fleetAuthRotationResult !== null): ?>
          <section aria-labelledby="orm-auth-rotation-title">
            <h3 id="orm-auth-rotation-title">One-time AUTH password for <?= htmlspecialchars($fleetAuthRotationResult['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></h3>
            <p>Copy this password now and update the account’s applications. ORM will not show it again. Keep it private.</p>
            <output><code><?= htmlspecialchars($fleetAuthRotationResult['secret'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code></output>
          </section>
        <?php endif; ?>
      <?php endif; ?>
      <?php if ($fleetDiagnosticsMessage !== null): ?>
        <p role="<?= $fleetDiagnosticsMessage['type'] === 'error' ? 'alert' : 'status' ?>"><?= htmlspecialchars($fleetDiagnosticsMessage['text'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p>
      <?php endif; ?>
      <?php if ($fleetCommandMessage !== null): ?>
        <p role="<?= $fleetCommandMessage['type'] === 'error' ? 'alert' : 'status' ?>"><?= htmlspecialchars($fleetCommandMessage['text'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p>
      <?php endif; ?>
      <?php if ($fleetCommandResult !== null): ?>
        <section aria-labelledby="orm-command-result-title">
          <h3 id="orm-command-result-title">Redis/Valkey command output for <code><?= htmlspecialchars($fleetCommandResult['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code></h3>
          <pre class="orm-command-output"><?= htmlspecialchars($fleetCommandResult['output'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></pre>
          <p>Output is shown once in this private response and is not stored in the ORM audit log. Timed-out commands may already have been accepted by Redis/Valkey.</p>
        </section>
      <?php endif; ?>
      <?php if ($fleetRecoveryMessage !== null): ?>
        <p role="<?= $fleetRecoveryMessage['type'] === 'error' ? 'alert' : 'status' ?>"><?= htmlspecialchars($fleetRecoveryMessage['text'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p>
      <?php endif; ?>
      <?php if ($fleetRecoveryResult !== null && in_array($fleetRecoveryResult['repair'] ?? null, ['start', 'config_rebuild', 'config_reset', 'ownership_fix'], true)): ?>
        <form method="post" class="orm-fleet-actions">
          <input type="hidden" name="orm_action" value="fleet.recovery.repair">
          <input type="hidden" name="username" value="<?= htmlspecialchars($fleetRecoveryResult['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
          <input type="hidden" name="repair" value="<?= htmlspecialchars($fleetRecoveryResult['repair'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
          <label><input type="checkbox" name="confirm_repair" value="1" required> I reviewed the fresh recovery scan for <code><?= htmlspecialchars($fleetRecoveryResult['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code> and confirm this one-account repair.
            <?php if ($fleetRecoveryResult['repair'] === 'config_reset'): ?> It replaces a malformed or missing config with an 8 MiB safe profile and a new AUTH password. The old password is lost; existing Redis data remains and the service stays stopped. Update applications with the one-time password before starting it.
            <?php elseif ($fleetRecoveryResult['repair'] === 'config_rebuild'): ?> It replaces noncanonical config directives while preserving validated settings and AUTH. The service stays stopped.
            <?php elseif ($fleetRecoveryResult['repair'] === 'ownership_fix'): ?> It repairs supported data-tree ownership and private modes without starting the service. Symlinks, hard-linked files, and special files block the repair.
            <?php else: ?> It starts the verified stopped or failed service.
            <?php endif; ?>
          </label>
          <button type="submit">Apply verified one-account repair</button>
        </form>
      <?php endif; ?>
      <?php if ($fleetRecoveryCredentialResult !== null): ?>
        <section aria-labelledby="orm-recovery-password-title">
          <h3 id="orm-recovery-password-title">One-time replacement AUTH password for <?= htmlspecialchars($fleetRecoveryCredentialResult['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></h3>
          <p>Copy this password now and update the account’s applications before starting the service. ORM will not show it again. Keep it private.</p>
          <output><code><?= htmlspecialchars($fleetRecoveryCredentialResult['secret'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code></output>
        </section>
      <?php endif; ?>
      <?php if ($fleetDiagnosticsResult !== null): ?>
        <?php $diagnosticDefinition = $diagnosticCommands[$fleetDiagnosticsResult['command_class']]; ?>
        <h3>Read-only <?= htmlspecialchars($diagnosticDefinition['label'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?> result for <code><?= htmlspecialchars($fleetDiagnosticsResult['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code></h3>
        <?php if ($fleetDiagnosticsResult['command_class'] === 'info_commandstats'): ?>
          <p>Command calls and CPU time since the Redis/Valkey process started. Command arguments, keys and values are not returned.</p>
          <table><thead><tr><th scope="col">Command</th><th scope="col">Calls</th><th scope="col">Total CPU time (µs)</th></tr></thead><tbody>
            <?php foreach ($fleetDiagnosticsResult['result']['commands'] as $command): ?>
              <tr><th scope="row"><code><?= htmlspecialchars(strtoupper($command['command']), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code></th>
                <td><?= number_format($command['calls']) ?></td><td><?= number_format($command['usec']) ?></td></tr>
            <?php endforeach; ?>
            <?php if ($fleetDiagnosticsResult['result']['commands'] === []): ?><tr><td colspan="3">No command statistics were returned.</td></tr><?php endif; ?>
          </tbody></table>
          <p><?= $fleetDiagnosticsResult['result']['truncated'] ? 'Showing the 60 most-called command types.' : 'Showing all reported command types.' ?> These counters reset when the service restarts and are not a time-window rate.</p>
        <?php elseif ($fleetDiagnosticsResult['command_class'] === 'slowlog'): ?>
          <p>Newest slow-log entries for this ORM-managed cache. Only command names and execution timing are shown; command arguments, client addresses, client names, and raw replies are discarded by the broker.</p>
          <table><thead><tr><th scope="col">Command</th><th scope="col">Logged at (UTC)</th><th scope="col">Execution time (µs)</th></tr></thead><tbody>
            <?php foreach ($fleetDiagnosticsResult['result']['entries'] as $entry): ?>
              <tr><th scope="row"><code><?= htmlspecialchars(strtoupper($entry['command']), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code></th>
                <td><time datetime="<?= gmdate('Y-m-d\TH:i:s\Z', $entry['timestamp']) ?>"><?= gmdate('Y-m-d H:i:s\Z', $entry['timestamp']) ?></time></td>
                <td><?= number_format($entry['duration_usec']) ?></td></tr>
            <?php endforeach; ?>
            <?php if ($fleetDiagnosticsResult['result']['entries'] === []): ?><tr><td colspan="3">No slow commands were recorded.</td></tr><?php endif; ?>
          </tbody></table>
          <p><?= $fleetDiagnosticsResult['result']['truncated'] ? 'Showing the 10 most recent entries; more are available.' : 'Showing all returned entries.' ?> Redis/Valkey controls the slow-log threshold and retention length; ORM does not change them.</p>
        <?php else: ?>
        <table><tbody>
          <?php foreach ($diagnosticDefinition['fields'] as $field => $label): ?>
            <tr><th scope="row"><?= htmlspecialchars($label, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></th>
              <td><?= htmlspecialchars(is_int($fleetDiagnosticsResult['result'][$field])
                    ? number_format($fleetDiagnosticsResult['result'][$field])
                    : (string) $fleetDiagnosticsResult['result'][$field], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></td></tr>
          <?php endforeach; ?>
        </tbody></table>
        <?php endif; ?>
        <p>Only the selected fixed, read-only Redis/Valkey command class was run. This view never returns keys, values, credentials, or raw command output.</p>
      <?php endif; ?>
      <?php if ($supportReportMessage !== null): ?>
        <p role="<?= $supportReportMessage['type'] === 'error' ? 'alert' : 'status' ?>"><?= htmlspecialchars($supportReportMessage['text'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p>
      <?php endif; ?>
      <?php if ($supportReport !== null && $supportReportJson !== null): ?>
        <section class="orm-support-report" aria-labelledby="orm-support-report-title">
          <h3 id="orm-support-report-title">Support report preview for <code><?= htmlspecialchars($supportReportAccount, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code></h3>
          <p>Generated <?= htmlspecialchars($supportReport['generated_at_utc'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>. <?= $supportReport['partial'] ? 'Some sources are stale or unavailable; their coverage is marked in the JSON.' : 'All report sources were available.' ?> The JSON omits account identifiers, credentials, paths, key names and values, client addresses, logs, and raw command output.</p>
          <?php if ($supportReport['usage']['coverage'] === 'unknown'): ?>
            <p>Usage is unknown when a snapshot is missing or cannot be matched to the current service and configuration.</p>
          <?php endif; ?>
          <pre><code><?= htmlspecialchars($supportReportJson, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code></pre>
        </section>
      <?php endif; ?>
        <?php if ($fleetSummaryMessage !== null): ?><p role="<?= $fleetSummaryMessage['type'] === 'error' ? 'alert' : 'status' ?>"><?= htmlspecialchars($fleetSummaryMessage['text'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p><?php endif; ?>
        <form method="post" class="orm-fleet-actions">
          <input type="hidden" name="orm_action" value="fleet.summary">
          <button type="submit"><svg aria-hidden="true" viewBox="0 0 20 20" width="14" height="14"><path d="M3 16V9m5 7V4m5 12v-5m4 5V7" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"/></svg> Load fleet summary</button>
        </form>
        <?php if ($fleetSummary !== null): ?>
          <?php $fleetMetrics = $fleetSummary['metrics']; $fleetStates = $fleetSummary['state_counts']; ?>
          <section aria-labelledby="orm-fleet-summary-title">
            <h3 id="orm-fleet-summary-title">Verified fleet summary<?= $fleetSummary['partial'] ? ' · partial data' : '' ?></h3>
            <p><?= (int) $fleetSummary['managed_count'] ?> managed, <?= (int) $fleetStates['running'] ?> running, <?= (int) $fleetSummary['unconfigured_count'] ?> unconfigured, <?= (int) $fleetSummary['unverified_count'] ?> unverified. States are read from one bounded systemd query; metrics use scheduled snapshots no older than 15 minutes.</p>
            <p>Fresh metrics for <?= (int) $fleetMetrics['fresh_accounts'] ?> accounts: <?= number_format($fleetMetrics['memory_used_bytes']) ?> bytes used across <?= number_format($fleetMetrics['connected_clients']) ?> connected clients. Alerts: <?= (int) $fleetMetrics['alert_accounts'] ?> accounts (<?= (int) $fleetMetrics['high_memory_accounts'] ?> memory, <?= (int) $fleetMetrics['high_client_accounts'] ?> clients, <?= (int) $fleetMetrics['low_hit_ratio_accounts'] ?> hit ratio). Stale <?= (int) $fleetMetrics['stale_accounts'] ?>; missing <?= (int) $fleetMetrics['missing_accounts'] ?>. Missing and stale values are excluded from totals, never treated as zero.</p>
            <?php if (($fleetMetrics['rate_accounts'] ?? 0) > 0): ?><p>Counter-rate samples: <?= (int) $fleetMetrics['rate_accounts'] ?> measured, <?= (int) $fleetMetrics['rate_missing_accounts'] ?> unknown. <?= (int) $fleetMetrics['eviction_activity_accounts'] ?> accounts recorded evictions; maximum per-account delta <?= number_format($fleetMetrics['max_evictions_per_window']) ?>. Maximum average operations rate <?= number_format($fleetMetrics['max_operations_per_second']) ?> per second. Actual windows range <?= (int) $fleetMetrics['rate_window_min_seconds'] ?>–<?= (int) $fleetMetrics['rate_window_max_seconds'] ?> seconds and span <?= gmdate('Y-m-d\TH:i:s\Z', $fleetMetrics['rate_window_earliest_start_at']) ?> through <?= gmdate('Y-m-d\TH:i:s\Z', $fleetMetrics['rate_window_latest_end_at']) ?> UTC; intervals over 26 hours, resets, and missing baselines are unknown.</p><?php else: ?><p>Counter-rate samples are not yet available. They require two compatible samples; resets, missing baselines, and gaps over 26 hours remain unknown.</p><?php endif; ?>
            <?php if (($fleetMetrics['auth_rate_accounts'] ?? 0) > 0): ?><p>Authentication-failure counters: <?= (int) $fleetMetrics['auth_rate_accounts'] ?> measured, <?= (int) $fleetMetrics['auth_rate_missing_accounts'] ?> unknown. <?= (int) $fleetMetrics['auth_failure_accounts'] ?> accounts recorded failures; the largest per-account delta was <?= number_format($fleetMetrics['max_auth_failures_per_window']) ?>. These anonymous backend counters do not identify clients or establish abuse. Sample windows range <?= (int) $fleetMetrics['auth_rate_window_min_seconds'] ?>–<?= (int) $fleetMetrics['auth_rate_window_max_seconds'] ?> seconds.</p><?php else: ?><p>Authentication-failure counters are not yet available for a bounded sample window. Older backends may not expose this optional INFO field; missing fields, resets, and missing baselines are unknown.</p><?php endif; ?>
            <?php $podmanMetrics = $fleetSummary['podman_metrics'] ?? null; ?>
            <?php if (is_array($podmanMetrics)): ?>
              <p>EA Podman Redis/Valkey coverage (separate from ORM-managed accounts): <?= (int) $podmanMetrics['discovered_count'] ?> discovered (<?= (int) $podmanMetrics['backend_counts']['redis'] ?> Redis, <?= (int) $podmanMetrics['backend_counts']['valkey'] ?> Valkey), <?= (int) $podmanMetrics['sampled_count'] ?> probed (<?= (int) $podmanMetrics['reachable_count'] ?> responded, <?= (int) $podmanMetrics['unmeasured_count'] ?> unmeasured), <?= (int) $podmanMetrics['skipped_count'] ?> skipped, <?= (int) $podmanMetrics['unverified_account_count'] ?> accounts unverified. Snapshot: <?= gmdate('Y-m-d\\TH:i:s\\Z', $podmanMetrics['sampled_at']) ?> UTC<?= $podmanMetrics['partial'] ? ' · partial coverage; unknown containers are excluded from totals' : '' ?>. Aggregate memory <?= number_format($podmanMetrics['metrics']['memory_used_bytes']) ?> bytes, clients <?= number_format($podmanMetrics['metrics']['connected_clients']) ?>, commands processed <?= number_format($podmanMetrics['metrics']['total_commands_processed']) ?>, evicted keys <?= number_format($podmanMetrics['metrics']['evicted_keys']) ?>, hits <?= number_format($podmanMetrics['metrics']['keyspace_hits']) ?>, misses <?= number_format($podmanMetrics['metrics']['keyspace_misses']) ?>.</p>
            <?php else: ?>
              <p>EA Podman Redis/Valkey coverage is unknown because no fresh, verified root snapshot is available. These containers are separate from ORM-managed account totals.</p>
            <?php endif; ?>
          </section>
        <?php endif; ?>
        <section class="orm-transport-status" aria-labelledby="orm-transport-status-title">
          <h3 id="orm-transport-status-title">Direct-instance transport and AUTH status</h3>
          <p>Compare saved Redis or Valkey settings with a snapshot from the account socket. Repeat the check before acting on an older result.</p>
          <form method="post">
            <input type="hidden" name="orm_action" value="fleet.transport.status">
            <label for="orm-transport-account">cPanel account
              <input id="orm-transport-account" name="username" type="text" maxlength="16" pattern="[A-Za-z0-9_-]{1,16}" autocomplete="off" value="<?= htmlspecialchars($transportStatus['username'] ?? '', ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>" required>
            </label>
            <button type="submit">Inspect transport</button>
          </form>
          <?php if ($transportStatus !== null && ($transportStatus['sampled_at'] < time() - 60 || $transportStatus['sampled_at'] > time() + 5)) {
              $transportStatus = null;
              $transportMessage = 'The transport observation aged out before this page rendered. Inspect the account again.';
          } ?>
          <?php if ($transportMessage !== null): ?><p role="alert"><?= htmlspecialchars($transportMessage, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p><?php endif; ?>
          <?php if ($transportStatus !== null): ?>
            <p role="status">Checked <strong><?= htmlspecialchars($transportStatus['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></strong> (<?= htmlspecialchars(ucfirst($transportStatus['backend']), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>) at <time datetime="<?= gmdate('Y-m-d\TH:i:s\Z', $transportStatus['sampled_at']) ?>"><?= gmdate('Y-m-d H:i:s', $transportStatus['sampled_at']) ?> UTC</time>. Service: <strong><?= htmlspecialchars($transportStatus['service_state'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></strong>.</p>
            <div class="orm-transport-table" role="region" aria-label="Saved and observed transport settings" tabindex="0">
            <table><thead><tr><th scope="col">Control</th><th scope="col">Verified saved config</th><th scope="col">Observed at check time</th></tr></thead><tbody>
              <tr><th scope="row">Unix socket</th><td>Private socket requested, mode 0700</td><td><?= match ($transportStatus['live_socket']) {
                  'responding' => 'Responding; socket type, owner, and mode verified',
                  'configured' => 'Configured; response unverified',
                  'unexpected' => 'Unexpected path, type, owner, or mode',
                  default => 'Unknown',
              } ?></td></tr>
              <tr><th scope="row">Plaintext Redis/Valkey TCP port</th><td>Disabled (port 0)</td><td><?= match ($transportStatus['live_plaintext_port']) {
                  'disabled' => 'Socket endpoint reports port 0',
                  'unexpected' => 'Unexpected nonzero plaintext port',
                  default => 'Unknown',
              } ?></td></tr>
              <tr><th scope="row">TLS TCP port</th><td>No TLS port directive</td><td><?= match ($transportStatus['live_tls_port']) {
                  'disabled' => 'Socket endpoint reports tls-port 0',
                  'unexpected' => 'Unexpected nonzero TLS port',
                  default => 'Unknown',
              } ?></td></tr>
              <tr><th scope="row">AUTH</th><td><?= htmlspecialchars($transportStatus['config_auth'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></td><td><?= match ($transportStatus['live_auth']) {
                  'enabled' => 'Unauthenticated PING requires AUTH',
                  'disabled' => 'Unauthenticated PING accepted',
                  default => 'Unknown',
              } ?></td></tr>
            </tbody></table>
            </div>
            <?php if ($transportStatus['live_plaintext_port'] === 'unexpected' || $transportStatus['live_tls_port'] === 'unexpected'
                || $transportStatus['live_socket'] === 'unexpected'
                || ($transportStatus['live_auth'] !== 'unknown' && $transportStatus['live_auth'] !== $transportStatus['config_auth'])): ?>
              <p role="alert">Unexpected transport or AUTH setting. Check the service’s listeners and access policy before changing firewall rules or restarting the service.</p>
            <?php elseif ($transportStatus['service_state'] !== 'running' || $transportStatus['live_plaintext_port'] === 'unknown'
                || $transportStatus['live_tls_port'] === 'unknown'
                || $transportStatus['live_socket'] !== 'responding' || $transportStatus['live_auth'] === 'unknown'): ?>
              <p role="status">Transport or AUTH evidence is incomplete. Check the service and retry. An unknown result cannot confirm isolation.</p>
            <?php else: ?>
              <p role="status">The socket endpoint reported zero for both plaintext and TLS ports. Check other listeners and host firewall policy separately.</p>
            <?php endif; ?>
          <?php endif; ?>
          <p>EA Podman Redis/Valkey transport and AUTH are <strong>not assessed</strong> here. Its cPanel-owned containers have separate coverage in the fleet summary when a fresh snapshot is available.</p>
        </section>
        <section class="orm-persistence-status" aria-labelledby="orm-persistence-status-title">
          <h3 id="orm-persistence-status-title">Direct-instance database and persistence status</h3>
          <p>Inspect one ORM-managed direct Redis or Valkey instance. Saved configuration and live settings are shown separately. This read-only check never inspects keys or persistence files and does not prove that writes are durable. EA Podman containers are outside this check.</p>
          <form method="post">
            <input type="hidden" name="orm_action" value="fleet.persistence.status">
            <label for="orm-persistence-account">cPanel account
              <input id="orm-persistence-account" name="username" type="text" maxlength="16" pattern="[A-Za-z0-9_-]{1,16}" autocomplete="off" value="<?= htmlspecialchars($persistenceStatus['username'] ?? '', ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>" required>
            </label>
            <button type="submit">Inspect persistence settings</button>
          </form>
          <?php if ($persistenceStatus !== null && ($persistenceStatus['sampled_at'] < time() - 60 || $persistenceStatus['sampled_at'] > time() + 5)) {
              $persistenceStatus = null;
              $persistencePlan = null;
              $persistenceModePlan = null;
              $persistenceMessage = 'The persistence observation aged out before this page rendered. Inspect the account again.';
          } ?>
          <?php if ($persistenceMessage !== null): ?><p role="alert"><?= htmlspecialchars($persistenceMessage, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p><?php endif; ?>
          <?php if ($persistenceStatus !== null): ?>
            <p role="status">Checked <strong><?= htmlspecialchars($persistenceStatus['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></strong> (<?= htmlspecialchars(ucfirst($persistenceStatus['backend']), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>) at <time datetime="<?= gmdate('Y-m-d\TH:i:s\Z', $persistenceStatus['sampled_at']) ?>"><?= gmdate('Y-m-d H:i:s', $persistenceStatus['sampled_at']) ?> UTC</time>. Service: <strong><?= htmlspecialchars($persistenceStatus['service_state'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></strong>.</p>
            <table><thead><tr><th scope="col">Setting</th><th scope="col">Verified saved configuration</th><th scope="col">Live observation</th></tr></thead><tbody>
              <tr><th scope="row">Logical databases</th><td><?= (int) $persistenceStatus['saved_databases'] ?></td><td><?= match ($persistenceStatus['live_databases']) {
                  'matched' => 'Matches saved count', 'changed' => 'Differs from saved count', default => 'Unknown',
              } ?></td></tr>
              <tr><th scope="row">Scheduled RDB saves</th><td>Disabled</td><td><?= match ($persistenceStatus['live_scheduled_rdb']) {
                  'matched' => 'Disabled', 'changed' => 'Enabled at runtime', default => 'Unknown',
              } ?></td></tr>
              <tr><th scope="row">Append-only file (AOF)</th><td>Disabled</td><td><?= match ($persistenceStatus['live_aof']) {
                  'matched' => 'Disabled', 'changed' => 'Enabled at runtime', default => 'Unknown',
              } ?></td></tr>
            </tbody></table>
            <?php if (in_array('changed', [$persistenceStatus['live_databases'], $persistenceStatus['live_scheduled_rdb'], $persistenceStatus['live_aof']], true)): ?>
              <p role="alert">Runtime settings differ from ORM's saved configuration. Inspect this account and its service before changing any settings. ORM made no repair.</p>
            <?php elseif (in_array('unknown', [$persistenceStatus['live_databases'], $persistenceStatus['live_scheduled_rdb'], $persistenceStatus['live_aof']], true)): ?>
              <p role="status">Live settings could not be verified. A stopped service, socket or process change, or unavailable response leaves them unknown.</p>
            <?php else: ?>
              <p role="status">The sampled runtime settings match the saved configuration. This does not verify that any data is durable on disk.</p>
              <?php if ($persistenceStatus['service_state'] === 'running'): ?>
              <form method="post">
                <input type="hidden" name="orm_action" value="fleet.persistence.status">
                <input type="hidden" name="username" value="<?= htmlspecialchars($persistenceStatus['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                <label for="orm-target-databases">Proposed logical database count</label>
                <select id="orm-target-databases" name="target_databases" required>
                  <?php for ($count = 1; $count <= 16; ++$count): ?>
                    <option value="<?= $count ?>"<?= $count === $persistenceStatus['saved_databases'] ? ' selected' : '' ?>><?= $count ?></option>
                  <?php endfor; ?>
                </select>
                <button type="submit">Preview database-count impact</button>
              </form>
              <form method="post">
                <input type="hidden" name="orm_action" value="fleet.persistence.status">
                <input type="hidden" name="username" value="<?= htmlspecialchars($persistenceStatus['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                <label for="orm-target-persistence">Persistence scenario</label>
                <select id="orm-target-persistence" name="target_persistence_mode" required>
                  <option value="none">Neither scheduled RDB nor AOF</option>
                  <option value="rdb">Scheduled RDB</option>
                  <option value="aof">AOF</option>
                  <option value="both">Scheduled RDB and AOF</option>
                </select>
                <button type="submit">Preview persistence impact</button>
              </form>
              <?php endif; ?>
            <?php endif; ?>
            <?php if ($persistenceModePlan !== null): ?>
              <p role="status">Persistence scenario: <?= htmlspecialchars($persistenceModePlan['mode'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>.
                <?= htmlspecialchars($persistenceModePlan['consequence'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>
                This advisory makes no changes. Persistence editing remains disabled.
              </p>
            <?php endif; ?>
            <?php if ($persistencePlan !== null): ?>
              <p role="status">Proposed count: <?= $persistencePlan['current'] ?> → <?= $persistencePlan['proposed'] ?>.
                <?= htmlspecialchars($persistencePlan['consequence'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>
                This preview makes no changes. Database-count and persistence editing remain disabled.
              </p>
              <?php if ($persistencePlan['occupancy'] !== null): ?>
                <p role="status"><?php
                  echo htmlspecialchars(match ($persistencePlan['occupancy']) {
                      'populated' => 'At least one index that would be removed contained keys when sampled.',
                      'none_observed' => 'No keys were observed in the indexes that would be removed.',
                      default => 'The contents of the indexes that would be removed could not be established.',
                  }, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8');
                ?> Writers can change this immediately. A safe decrease still requires paused writers and a verified snapshot.</p>
              <?php endif; ?>
              <?php if ($persistencePlan['policy'] !== null): ?>
                <p role="status">Current package ceiling for new provisioning: <?= (int) $persistencePlan['policy']['ceiling'] ?> databases
                  (<?= htmlspecialchars($persistencePlan['policy']['mode'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?> mode).
                  <?= $persistencePlan['policy']['exceeds'] ? 'The proposal exceeds this ceiling.' : 'The proposal is within this ceiling.' ?>
                  Existing instances are not changed by provider policy.
                </p>
              <?php else: ?>
                <p role="status">The effective provider ceiling is unavailable. No policy eligibility can be established.</p>
              <?php endif; ?>
            <?php endif; ?>
          <?php endif; ?>
        </section>
        <section class="orm-fleet-history" aria-labelledby="orm-fleet-maintenance-title">
          <h3 id="orm-fleet-maintenance-title">Fleet maintenance scan</h3>
          <p>Read-only review of verified ORM-managed direct Redis and Valkey instances. Start enumerates at most 10,000 protected inventory entries; each page then checks at most 16 valid candidate names, their current cPanel identity and ORM manifest, one bounded service-state batch, and stored metrics. Malformed inventory names are counted without disclosure. It does not open Redis sockets, inspect account data, or manage EA Podman containers. Running with a fresh snapshot does not prove service health.</p>
          <form method="post" class="orm-fleet-actions">
            <input type="hidden" name="orm_action" value="fleet.maintenance.start">
            <button type="submit">Start maintenance scan</button>
          </form>
          <?php if ($fleetMaintenanceMessage !== null): ?><p role="<?= $fleetMaintenanceMessage['type'] === 'error' ? 'alert' : 'status' ?>"><?= htmlspecialchars($fleetMaintenanceMessage['text'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p><?php endif; ?>
          <?php if ($fleetMaintenance !== null): ?>
            <p role="status"><strong><?= htmlspecialchars($fleetMaintenance['coverage'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?> coverage</strong>: <?= number_format($fleetMaintenance['scanned']) ?> of <?= number_format($fleetMaintenance['total']) ?> inventory candidates processed; <?= number_format($fleetMaintenance['remaining']) ?> remain. Missing, stale, and unverifiable evidence never counts as healthy.</p>
            <?php $maintenanceLabels = [
                'identity_unavailable' => 'Identity unavailable',
                'manifest_unavailable' => 'Manifest unavailable',
                'service_unavailable' => 'Service state unavailable',
                'service_failed' => 'Service failed',
                'service_stopped' => 'Service stopped',
                'service_transitioning' => 'Service transitioning',
                'metrics_stale' => 'Stored metrics stale',
                'metrics_unavailable' => 'Stored metrics unavailable',
                'service_running' => 'Running with fresh stored metrics (health unverified)',
                'scan_unavailable' => 'Scan unavailable',
            ]; ?>
            <table><thead><tr><th scope="col">Fixed finding</th><th scope="col">Candidates</th></tr></thead><tbody>
              <?php foreach ($maintenanceLabels as $code => $label): ?>
                <tr><th scope="row"><?= htmlspecialchars($label, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></th><td><?= number_format($fleetMaintenance['counts'][$code]) ?></td></tr>
              <?php endforeach; ?>
            </tbody></table>
            <?php $maintenanceExport = json_encode([
                'version' => 1, 'coverage' => $fleetMaintenance['coverage'],
                'scanned' => $fleetMaintenance['scanned'], 'total' => $fleetMaintenance['total'],
                'remaining' => $fleetMaintenance['remaining'], 'counts' => $fleetMaintenance['counts'],
            ], JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR); ?>
            <p><a download="orm-fleet-maintenance.json" href="data:application/json;base64,<?= base64_encode($maintenanceExport) ?>">Download counts-only JSON</a>. The export omits account names, job IDs, paths, credentials, and raw service output.</p>
            <?php if ($fleetMaintenance['entries'] !== []): ?>
              <h4>Verified account findings on this page</h4>
              <table><thead><tr><th scope="col">cPanel account</th><th scope="col">Backend</th><th scope="col">Service state</th><th scope="col">Stored metrics</th><th scope="col">Finding</th><th scope="col">Next step</th></tr></thead><tbody>
                <?php foreach ($fleetMaintenance['entries'] as $entry): ?>
                  <tr><th scope="row"><code><?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code></th>
                    <td><?= htmlspecialchars($entry['backend'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></td>
                    <td><?= htmlspecialchars($entry['state'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></td>
                    <td><?= htmlspecialchars($entry['metrics_coverage'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></td>
                    <td><?= htmlspecialchars($maintenanceLabels[$entry['finding']], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></td>
                    <td><?php if ($entry['finding'] === 'service_running'): ?>Observation only<?php else: ?>
                      <form method="post">
                        <input type="hidden" name="orm_action" value="fleet.recovery.scan">
                        <input type="hidden" name="username" value="<?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                        <button type="submit">Scan this account</button>
                      </form>
                    <?php endif; ?></td></tr>
                <?php endforeach; ?>
              </tbody></table>
              <p>A one-account recovery scan reads fresh evidence and offers only applicable repairs. No fleet scan result authorizes a repair.</p>
            <?php endif; ?>
          <?php endif; ?>
          <?php if ($maintenanceNext !== null): ?>
            <?php if ($fleetMaintenance === null): ?>
              <p>Retry the same page to resume this scan. Starting a new scan can replace the current job.</p>
            <?php endif; ?>
            <div class="orm-fleet-actions">
              <form method="post">
                <input type="hidden" name="orm_action" value="fleet.maintenance.next">
                <input type="hidden" name="maintenance_job_id" value="<?= htmlspecialchars($maintenanceNext['job_id'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                <input type="hidden" name="maintenance_after_scanned" value="<?= $maintenanceNext['after_scanned'] ?>">
                <button type="submit"><?= $fleetMaintenance === null ? 'Retry next page' : 'Scan next page' ?></button>
              </form>
              <?php if ($fleetMaintenance !== null): ?>
                <form method="post">
                  <input type="hidden" name="orm_action" value="fleet.maintenance.cancel">
                  <input type="hidden" name="maintenance_job_id" value="<?= htmlspecialchars($fleetMaintenance['job_id'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                  <button type="submit">Cancel scan</button>
                </form>
              <?php endif; ?>
            </div>
          <?php endif; ?>
        </section>
        <section class="orm-fleet-history" aria-labelledby="orm-fleet-history-title">
          <h3 id="orm-fleet-history-title">Fleet usage history</h3>
          <p>Stored hourly samples for verified ORM-managed direct Redis and Valkey instances. EA Podman containers and unmanaged caches are separate. Missing samples remain unknown; this view does not query live services.</p>
          <form method="post" class="orm-fleet-history-actions">
            <input type="hidden" name="orm_action" value="fleet.history">
            <div><label for="orm-fleet-history-range">Time range</label>
              <select id="orm-fleet-history-range" name="history_range">
                <option value="24h"<?= $fleetHistoryRange === '24h' ? ' selected' : '' ?>>Last 24 hours</option>
                <option value="7d"<?= $fleetHistoryRange === '7d' ? ' selected' : '' ?>>Last 7 days</option>
              </select>
            </div>
            <button type="submit">Load history</button>
          </form>
          <?php if ($fleetHistoryMessage !== null): ?><p class="orm-fleet-history-message" role="<?= $fleetHistoryMessage['type'] === 'error' ? 'alert' : 'status' ?>"><?= htmlspecialchars($fleetHistoryMessage['text'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p><?php endif; ?>
          <?php if ($fleetHistory !== null): ?>
            <?php
              $historyBuckets = $fleetHistory['buckets'];
              $memorySeries = $fleetHistorySeries($historyBuckets, 'memory_used_bytes');
              $clientSeries = $fleetHistorySeries($historyBuckets, 'connected_clients');
              $historyStart = $historyBuckets[0]['bucket_start_at'];
              $historyEnd = $historyBuckets[count($historyBuckets) - 1]['bucket_start_at'];
            ?>
            <div role="status" class="orm-fleet-history-coverage<?= $fleetHistory['coverage'] === 'complete' ? ' is-complete' : '' ?>"><?= htmlspecialchars($fleetHistory['coverage'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?> coverage</div>
            <p><?= number_format($fleetHistory['scanned_count']) ?> verified account histories checked; <?= number_format($fleetHistory['unverified_count']) ?> entries could not be verified and <?= number_format($fleetHistory['unscanned_count']) ?> were beyond the bounded scan. Each point sums only measured accounts. A partial point is an observed subtotal, not a full-fleet total.</p>
            <div class="orm-fleet-history-charts">
              <figure class="orm-fleet-history-figure">
                <figcaption>Observed memory used · MiB</figcaption>
                <svg viewBox="0 0 720 160" aria-hidden="true" focusable="false">
                  <path d="M20,20H700 M20,80H700 M20,140H700" fill="none" stroke="#e2e8f0" stroke-width="1"/>
                  <?php foreach ($memorySeries['paths'] as $path): ?><path d="<?= htmlspecialchars($path, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>" fill="none" stroke="#c42b24" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round"/><?php endforeach; ?>
                  <?php foreach ($memorySeries['dots'] as $dot): ?><circle cx="<?= $dot[0] ?>" cy="<?= $dot[1] ?>" r="3.5" fill="#c42b24"/><?php endforeach; ?>
                </svg>
                <?php if ($memorySeries['paths'] === [] && $memorySeries['dots'] === []): ?><p>No measured memory samples in this range.</p><?php endif; ?>
                <div class="orm-fleet-history-axis"><span>0</span><span>Scale <?= number_format($memorySeries['maximum'] / 1048576, 1) ?> MiB</span></div>
              </figure>
              <figure class="orm-fleet-history-figure">
                <figcaption>Observed connected clients</figcaption>
                <svg viewBox="0 0 720 160" aria-hidden="true" focusable="false">
                  <path d="M20,20H700 M20,80H700 M20,140H700" fill="none" stroke="#e2e8f0" stroke-width="1"/>
                  <?php foreach ($clientSeries['paths'] as $path): ?><path d="<?= htmlspecialchars($path, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>" fill="none" stroke="#2864b4" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round"/><?php endforeach; ?>
                  <?php foreach ($clientSeries['dots'] as $dot): ?><circle cx="<?= $dot[0] ?>" cy="<?= $dot[1] ?>" r="3.5" fill="#2864b4"/><?php endforeach; ?>
                </svg>
                <?php if ($clientSeries['paths'] === [] && $clientSeries['dots'] === []): ?><p>No measured client samples in this range.</p><?php endif; ?>
                <div class="orm-fleet-history-axis"><span>0</span><span>Scale <?= number_format($clientSeries['maximum']) ?> clients</span></div>
              </figure>
            </div>
            <p>UTC bucket start: <time datetime="<?= gmdate('Y-m-d\TH:i:s\Z', $historyStart) ?>"><?= gmdate('Y-m-d H:i\Z', $historyStart) ?></time> to <time datetime="<?= gmdate('Y-m-d\TH:i:s\Z', $historyEnd) ?>"><?= gmdate('Y-m-d H:i\Z', $historyEnd) ?></time>. Gaps mark hours with no verified measurements. The table gives the values and coverage behind both charts.</p>
            <details><summary>View hourly values and coverage (<?= count($historyBuckets) ?> rows)</summary>
              <div class="orm-fleet-history-table-wrap"><table>
                <thead><tr><th scope="col">Hour (UTC)</th><th scope="col">Memory (MiB)</th><th scope="col">Clients</th><th scope="col">Measured</th><th scope="col">Missing</th><th scope="col">Coverage</th><th scope="col">Latest sample (UTC)</th></tr></thead>
                <tbody><?php foreach ($historyBuckets as $bucket): ?><tr>
                  <th scope="row"><time datetime="<?= gmdate('Y-m-d\TH:i:s\Z', $bucket['bucket_start_at']) ?>"><?= gmdate('Y-m-d H:i', $bucket['bucket_start_at']) ?></time></th>
                  <?php if ($bucket['memory_used_bytes'] === null): ?><td class="is-unknown">Unknown</td><?php else: ?><td><?= number_format($bucket['memory_used_bytes'] / 1048576, 2) ?></td><?php endif; ?>
                  <?php if ($bucket['connected_clients'] === null): ?><td class="is-unknown">Unknown</td><?php else: ?><td><?= number_format($bucket['connected_clients']) ?></td><?php endif; ?>
                  <td><?= number_format($bucket['measured_count']) ?></td><td><?= number_format($bucket['missing_count']) ?></td>
                  <td><?= htmlspecialchars($bucket['coverage'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></td>
                  <?php if ($bucket['sampled_at'] === null): ?><td class="is-unknown">Unknown</td><?php else: ?><td><time datetime="<?= gmdate('Y-m-d\TH:i:s\Z', $bucket['sampled_at']) ?>"><?= gmdate('Y-m-d H:i', $bucket['sampled_at']) ?></time></td><?php endif; ?>
                </tr><?php endforeach; ?></tbody>
              </table></div>
            </details>
          <?php endif; ?>
        </section>
        <section class="orm-security-report" aria-labelledby="orm-security-report-title">
          <div class="orm-report-header">
            <div><p class="orm-report-kicker">Read-only · Report-only</p><h3 id="orm-security-report-title">Security and abuse review</h3></div>
            <svg class="orm-report-shield" aria-hidden="true" viewBox="0 0 24 24"><path d="M12 3 20 6v5c0 5-3.2 8.5-8 10-4.8-1.5-8-5-8-10V6l8-3Zm-3.5 9 2.2 2.2 4.8-5" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"/></svg>
          </div>
          <p class="orm-report-intro">Review fresh fleet metrics, verified counter changes from bounded sample windows, and normalized ORM AUTH management events. Where supported, authentication-failure counters are anonymous aggregates; they do not identify clients or distinguish mistakes from attacks. Missing fields and resets stay unknown. Thresholds only change report severity; they do not enforce or remediate or change provider capacity policy. The report does not inspect passwords or read Redis keys.</p>
          <?php if ($securityReportPolicyMessage !== null): ?><p class="orm-report-message" role="<?= $securityReportPolicyMessage['type'] === 'error' ? 'alert' : 'status' ?>"><?= htmlspecialchars($securityReportPolicyMessage['text'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p><?php endif; ?>
          <?php if ($rootAuthorized): ?>
          <form method="post" class="orm-report-threshold-form" aria-label="Configure report-only thresholds">
            <input type="hidden" name="orm_action" value="security.policy.update">
            <div class="orm-report-threshold-grid">
              <div class="orm-report-threshold-field">
            <label for="orm-security-evictions">Evictions per sampled interval (0 disables)</label>
            <input id="orm-security-evictions" name="security_evictions_threshold" type="number" min="0" max="9000000000000000" step="1" value="<?= (int) ($securityReportPolicy['thresholds']['evictions_per_window'] ?? 0) ?>" required>
              </div>
              <div class="orm-report-threshold-field">
            <label for="orm-security-operations">Average operations per second (0 disables)</label>
            <input id="orm-security-operations" name="security_operations_threshold" type="number" min="0" max="9000000000000000" step="1" value="<?= (int) ($securityReportPolicy['thresholds']['operations_per_second'] ?? 0) ?>" required>
              </div>
              <div class="orm-report-threshold-field">
            <label for="orm-security-auth">Authentication failures per sampled interval (0 disables)</label>
            <input id="orm-security-auth" name="security_auth_failures_threshold" type="number" min="0" max="9000000000000000" step="1" value="<?= (int) ($securityReportPolicy['thresholds']['auth_failures_per_window'] ?? 0) ?>" required>
              </div>
            </div>
            <p class="orm-report-note">Intervals vary by the actual collected samples (up to 26 hours). Thresholds are disabled by default and are advisory only.</p>
            <button type="submit" class="orm-report-button orm-report-button-secondary">Save report thresholds</button>
          </form>
          <?php endif; ?>
          <?php if ($securityReportMessage !== null): ?><p class="orm-report-message" role="<?= $securityReportMessage['type'] === 'error' ? 'alert' : 'status' ?>"><?= htmlspecialchars($securityReportMessage['text'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p><?php endif; ?>
          <form method="post" class="orm-report-generate-form">
            <input type="hidden" name="orm_action" value="security.report">
            <button type="submit" class="orm-report-button"><svg aria-hidden="true" viewBox="0 0 20 20" width="16" height="16"><path d="M10 2.5 17 5v4.5c0 4-2.7 6.8-7 8-4.3-1.2-7-4-7-8V5zM7 10l2 2 4-4" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"/></svg> Generate report-only review</button>
          </form>
          <?php if (is_array($securityReport)): ?>
            <p class="orm-report-result-status" role="status">Generated <?= htmlspecialchars($securityReport['generated_at_utc'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?><?= $securityReport['partial'] ? ' · partial evidence' : '' ?>. Metrics are fresh for 15 minutes; counter windows use actual sample times up to 26 hours; AUTH management events cover 24 hours.</p>
            <?php if ($securityReport['findings'] === []): ?><p class="orm-report-empty">No reportable findings were observed in the available inputs.</p><?php endif; ?>
            <?php if ($securityReport['findings'] !== []): ?>
              <ul class="orm-report-findings">
                <?php foreach ($securityReport['findings'] as $finding): ?>
                  <?php $findingSubject = str_starts_with($finding['category'], 'podman_') ? ' process(es)' : ((str_starts_with($finding['category'], 'redis_') || str_starts_with($finding['category'], 'valkey_')) ? ($finding['count'] === 1 ? ' backend instance' : ' backend instances') : ($finding['category'] === 'managed_backend_coverage' ? ($finding['count'] === 1 ? ' managed instance' : ' managed instances') : ' account/event(s)')); ?>
                  <li><strong><?= htmlspecialchars(ucwords(str_replace('_', ' ', $finding['category'])), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></strong> (<?= htmlspecialchars($finding['severity'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>): <?= $finding['count'] === null ? 'unknown count' : (int) $finding['count'] . $findingSubject ?>. <?= htmlspecialchars($finding['evidence'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?> <?php if (is_string($finding['window_start_utc']) && is_string($finding['window_end_utc'])): ?>Evidence window: <time datetime="<?= htmlspecialchars($finding['window_start_utc'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>"><?= htmlspecialchars($finding['window_start_utc'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></time> through <time datetime="<?= htmlspecialchars($finding['window_end_utc'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>"><?= htmlspecialchars($finding['window_end_utc'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></time> UTC. <?php endif; ?><?= htmlspecialchars($finding['recommendation'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?><?= is_string($finding['sampled_at_utc']) ? ' Sampled at ' . htmlspecialchars($finding['sampled_at_utc'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') . '.' : '' ?></li>
                <?php endforeach; ?>
              </ul>
            <?php endif; ?>
            <details><summary>Signals not evaluated</summary><ul><?php foreach ($securityReport['unmeasured'] as $signal => $reason): ?><li><?= htmlspecialchars(ucwords(str_replace('_', ' ', $signal)), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>: <?= htmlspecialchars($reason, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></li><?php endforeach; ?></ul></details>
          <?php endif; ?>
        </section>
      <?php if ($rootAuthorized): ?>
      <section class="orm-fleet-backup-jobs" aria-labelledby="orm-fleet-backup-jobs-title">
        <div class="orm-job-head">
          <img class="orm-job-logo" src="/addon_plugins/orm-whm.png" alt="">
          <div><p class="orm-job-kicker">Root-only · ORM-managed direct instances</p><h3 id="orm-fleet-backup-jobs-title">Whole-fleet backup jobs</h3></div>
        </div>
        <p>A queued job checks a sealed account inventory and processes eligible Redis and Valkey instances one at a time. It does not back up cPanel EA Podman containers and does not restore accounts. Discovery, validation, stopped services, account changes, or interrupted work can make coverage partial or unknown. An accepted request is not a completed backup.</p>
        <p class="orm-job-warning" role="note">A job runs only when the root worker schedule is installed and verified. This control stays unavailable until the broker confirms that readiness. Do not retry an uncertain submission with a new request ID.</p>
        <?php if ($fleetJobMessage !== null): ?><p class="orm-job-message<?= $fleetJobMessage['type'] === 'error' ? ' is-error' : '' ?>" role="<?= $fleetJobMessage['type'] === 'error' ? 'alert' : 'status' ?>"><?= htmlspecialchars($fleetJobMessage['text'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p><?php endif; ?>
        <div class="orm-job-actions">
          <form method="post">
            <input type="hidden" name="orm_action" value="fleet.backup.jobs.history">
            <button type="submit">Check readiness and recent jobs</button>
          </form>
          <?php if (($fleetJobCapabilities['success'] ?? false) === true): ?>
            <span class="orm-job-state<?= $fleetJobCapabilities['submit_ready'] ? ' is-complete' : '' ?>"><?= $fleetJobCapabilities['submit_ready'] ? 'Worker ready' : 'Worker unavailable' ?></span>
          <?php else: ?><span class="orm-job-state">Readiness unverified</span><?php endif; ?>
        </div>
        <?php if (($fleetJobHistory['success'] ?? false) === true): ?>
          <h4>Recent job receipts</h4>
          <?php if ($fleetJobBlocker !== null): ?>
            <p class="orm-job-warning" role="status"><?= htmlspecialchars($fleetJobBlocker, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p>
          <?php endif; ?>
          <?php if ($fleetJobHistory['jobs'] === []): ?><p>No retained jobs were found in this initialized queue. This does not cover earlier releases or another host.</p><?php else: ?>
            <div class="orm-job-table-wrap"><table><thead><tr><th scope="col">Job</th><th scope="col">State</th><th scope="col">Coverage</th><th scope="col">Updated (UTC)</th><th scope="col">Details</th></tr></thead><tbody>
              <?php foreach ($fleetJobHistory['jobs'] as $job): ?>
              <tr><th scope="row"><code><?= htmlspecialchars(substr($job['job_id'], 0, 12), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>…</code></th>
                <td><span class="orm-job-state<?= $job['state'] === 'complete' ? ' is-complete' : '' ?>"><?= htmlspecialchars(ucfirst($job['state']), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></span></td>
                <td><?= (int) $job['counts']['completed'] ?> completed, <?= (int) $job['counts']['skipped'] ?> skipped, <?= (int) $job['counts']['failed'] ?> failed, <?= (int) $job['counts']['unknown'] ?> unknown</td>
                <td><time datetime="<?= gmdate('c', $job['updated']) ?>"><?= gmdate('Y-m-d H:i:s', $job['updated']) ?></time></td>
                <td><form method="post"><input type="hidden" name="orm_action" value="fleet.backup.jobs.status"><input type="hidden" name="job_id" value="<?= htmlspecialchars($job['job_id'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>"><input type="hidden" name="job_offset" value="0"><button type="submit">View status</button></form></td></tr>
              <?php endforeach; ?>
            </tbody></table></div>
          <?php endif; ?>
          <?php if ($fleetJobHistory['truncated']): ?><p role="note">Only the newest 16 retained job summaries are shown. Older coverage is not established by this view.</p><?php endif; ?>
        <?php endif; ?>
        <?php if (($fleetJobCapabilities['submit_ready'] ?? false) === true && $fleetJobRequestId !== null
            && $fleetJobIssuedAt !== null && ($fleetJobSubmit['success'] ?? false) !== true): ?>
          <form method="post" class="orm-job-submit">
            <input type="hidden" name="orm_action" value="fleet.backup.jobs.submit">
            <input type="hidden" name="request_id" value="<?= htmlspecialchars($fleetJobRequestId, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
            <input type="hidden" name="issued_at" value="<?= (int) $fleetJobIssuedAt ?>">
            <label class="orm-job-confirm"><input type="checkbox" name="partial_results_possible" value="1" required> I understand that this may produce partial or unknown results and that a queued receipt does not prove a backup completed.</label>
            <div class="orm-job-actions"><button type="submit">Queue whole-fleet backup</button></div>
          </form>
        <?php else: ?>
          <div class="orm-job-actions"><button type="button" disabled>Queue whole-fleet backup</button></div>
        <?php endif; ?>
        <?php if (($fleetJobSubmit['success'] ?? false) === true): ?>
          <p role="status">Job <code><?= htmlspecialchars($fleetJobSubmit['job_id'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code> is <?= htmlspecialchars($fleetJobSubmit['state'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>. Check its status before treating any account as backed up.</p>
          <form method="post" class="orm-job-actions"><input type="hidden" name="orm_action" value="fleet.backup.jobs.status"><input type="hidden" name="job_id" value="<?= htmlspecialchars($fleetJobSubmit['job_id'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>"><input type="hidden" name="job_offset" value="0"><button type="submit">Check this job</button></form>
        <?php endif; ?>
        <?php if (($fleetJobStatus['success'] ?? false) === true && isset($fleetJobStatus['job_id'])): ?>
          <h4>Job <code><?= htmlspecialchars(substr($fleetJobStatus['job_id'], 0, 12), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>…</code> · <?= htmlspecialchars(ucfirst($fleetJobStatus['state']), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></h4>
          <?php $jobCounts = $fleetJobStatus['counts']; ?>
          <dl class="orm-job-counts">
            <?php foreach (['discovered' => 'Discovered', 'eligible' => 'Eligible', 'completed' => 'Completed', 'skipped' => 'Skipped', 'failed' => 'Failed', 'unknown' => 'Unknown', 'pending' => 'Pending', 'in_progress' => 'In progress', 'malformed' => 'Malformed', 'cap_exceeded' => 'Cap exceeded'] as $countKey => $countLabel): ?>
              <div><dt><?= $countLabel ?></dt><dd><?= (int) $jobCounts[$countKey] ?></dd></div>
            <?php endforeach; ?>
          </dl>
          <?php if ($fleetJobStatus['state'] === 'complete' && $jobCounts['discovered'] === 0): ?>
            <p role="status">The sealed inventory was empty. This job produced no account backups.</p>
          <?php elseif ($fleetJobStatus['state'] !== 'complete' || $jobCounts['skipped'] > 0
              || $jobCounts['failed'] > 0 || $jobCounts['unknown'] > 0
              || $jobCounts['pending'] > 0 || $jobCounts['in_progress'] > 0
              || $jobCounts['malformed'] > 0 || $jobCounts['cap_exceeded'] > 0
              || $jobCounts['completed'] < $jobCounts['eligible']): ?><p class="orm-job-warning" role="alert">Coverage is not complete. Skipped, failed, unknown, pending, or unscanned accounts must not be counted as backed up. Review each account outcome before relying on this job.</p><?php else: ?><p role="status">Every sealed eligible account has a verified retained snapshot receipt. Accounts added later are outside this job.</p><?php endif; ?>
          <?php if ($fleetJobStatus['entries'] !== []): ?>
            <?php $jobReasonLabels = ['none' => 'No issue recorded', 'unmanaged' => 'Not ORM-managed', 'podman' => 'EA Podman instance', 'missing' => 'Account missing', 'stopped' => 'Service stopped', 'identity_changed' => 'Account identity changed', 'invalid_manifest' => 'Manifest invalid', 'policy_unavailable' => 'Policy unavailable', 'metadata_unsafe' => 'Metadata unsafe', 'probe_unavailable' => 'Probe unavailable', 'inventory_unavailable' => 'Inventory unavailable', 'target_changed' => 'Target changed', 'not_running' => 'Service not running', 'policy_changed' => 'Policy changed', 'backup_unavailable' => 'Backup unavailable', 'backup_failed' => 'Backup failed', 'backup_invalid' => 'Snapshot invalid', 'validation_unavailable' => 'Validator unavailable', 'interrupted' => 'Interrupted', 'outcome_unverified' => 'Outcome unverified']; ?>
            <div class="orm-job-table-wrap"><table><thead><tr><th scope="col">Account</th><th scope="col">Outcome</th><th scope="col">Reason</th></tr></thead><tbody>
              <?php foreach ($fleetJobStatus['entries'] as $jobEntry): ?><tr><th scope="row"><code><?= htmlspecialchars($jobEntry['name'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code></th><td><?= htmlspecialchars(ucfirst(str_replace('_', ' ', $jobEntry['state'])), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></td><td><?= htmlspecialchars($jobReasonLabels[$jobEntry['reason']] ?? 'Reason unavailable', ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></td></tr><?php endforeach; ?>
            </tbody></table></div>
          <?php endif; ?>
          <?php
            $outcomeOffset = $fleetJobStatus['offset'];
            $outcomeTotal = $fleetJobStatus['total_rows'];
            $outcomeCount = count($fleetJobStatus['entries']);
            $outcomePages = [];
            if ($outcomeOffset > 16 || ($outcomeOffset > 0 && $outcomeCount === 0)) {
                $outcomePages['First account outcomes'] = 0;
            }
            if ($outcomeOffset > 0 && $outcomeCount > 0) {
                $outcomePages['Previous account outcomes'] = max(0, $outcomeOffset - 16);
            }
            $outcomePages['Refresh job status'] = $outcomeOffset;
            if ($fleetJobStatus['next_offset'] !== null) {
                $outcomePages['Next account outcomes'] = $fleetJobStatus['next_offset'];
            }
          ?>
          <?php if ($outcomeCount > 0): ?>
            <p>Showing account outcomes <?= $outcomeOffset + 1 ?>–<?= $outcomeOffset + $outcomeCount ?> of <?= $outcomeTotal ?>.</p>
          <?php elseif ($outcomeTotal > 0): ?>
            <p role="status">This page is past the last account. Return to the first page to review the job.</p>
          <?php else: ?>
            <p role="status">No sealed account outcomes are available for this job.</p>
          <?php endif; ?>
          <nav class="orm-job-actions" aria-label="Fleet backup account outcomes">
            <?php foreach ($outcomePages as $label => $pageOffset): ?>
              <form method="post">
                <input type="hidden" name="orm_action" value="fleet.backup.jobs.status">
                <input type="hidden" name="job_id" value="<?= htmlspecialchars($fleetJobStatus['job_id'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                <input type="hidden" name="job_offset" value="<?= (int) $pageOffset ?>">
                <button type="submit"><?= htmlspecialchars($label, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></button>
              </form>
            <?php endforeach; ?>
          </nav>
        <?php endif; ?>
      </section>
      <?php endif; ?>
      <form method="get" class="orm-fleet-search">
        <label for="orm-fleet-search">Search ORM account directories</label>
        <input id="orm-fleet-search" name="fleet_query" type="search" maxlength="16" pattern="[A-Za-z0-9_-]*" value="<?= htmlspecialchars($fleetQuery, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>" autocomplete="off">
        <label for="orm-fleet-state">Filter by state</label>
        <select id="orm-fleet-state" name="fleet_state">
          <?php foreach (['all' => 'All states', 'running' => 'Running', 'starting' => 'Starting', 'stopping' => 'Stopping', 'stopped' => 'Stopped', 'failed' => 'Failed', 'unhealthy' => 'Unverifiable'] as $value => $label): ?>
            <option value="<?= $value ?>"<?= $fleetState === $value ? ' selected' : '' ?>><?= $label ?></option>
          <?php endforeach; ?>
        </select>
        <button type="submit">Search</button>
      </form>
      <?php if ($fleetPage === null): ?>
        <p role="status"><?= !$fleetSearchValid ? 'Enter up to 16 account-name letters, digits, underscores, or hyphens and choose a valid state.' : 'The managed-instance inventory or requested page could not be verified. Search again to return to the first page.' ?></p>
      <?php else: ?>
        <?php $fleetPageCount = count($fleetPage['entries']); $fleetScanned = $fleetSearchMode ? $fleetPage['scanned'] : $fleetPageCount; $fleetFirstAccount = $fleetScanned > 0 ? $fleetOffset + 1 : 0; $fleetLastAccount = $fleetOffset + $fleetScanned; ?>
        <?php if ($fleetSearchMode): ?>
          <p><strong><?= (int) $fleetPage['total'] ?></strong> ORM account directories with verified cPanel identities match the name. Checked <?= $fleetScanned > 0 ? $fleetFirstAccount . '–' . $fleetLastAccount : 'none' ?> for this page; <?= $fleetPageCount ?> <?= $fleetState === 'all' ? 'shown' : 'match or have an unverifiable state' ?>. State matches across other pages are not counted.</p>
          <?php if ($fleetPage['unverified'] > 0): ?><p role="status"><?= (int) $fleetPage['unverified'] ?> inventory entries could not be verified and were not searched. Review the fleet summary for coverage.</p><?php endif; ?>
          <?php if ($fleetState !== 'all'): ?><p>Unverifiable states remain visible so unknown accounts are not hidden by the state filter. If no rows appear, use Next page to continue checking.</p><?php endif; ?>
        <?php else: ?>
          <p><strong><?= (int) $fleetPage['total'] ?></strong> ORM account directories have verified cPanel identities. Showing <?= $fleetPageCount > 0 ? $fleetFirstAccount . '–' . $fleetLastAccount : 'no directories' ?> of <?= (int) $fleetPage['total'] ?>. Other inventory entries may be unverified; use search or the fleet summary to see coverage.</p>
        <?php endif; ?>
        <p>Directory identity does not establish a valid instance. Each displayed row is checked separately; its manifest, ownership, or service state may be unverifiable. State counts for displayed rows only (<?= $fleetPageCount ?> accounts): running <?= $fleetPageStateCounts['running'] ?>, stopped <?= $fleetPageStateCounts['stopped'] ?>, starting <?= $fleetPageStateCounts['starting'] ?>, stopping <?= $fleetPageStateCounts['stopping'] ?>, failed <?= $fleetPageStateCounts['failed'] ?>, unverifiable <?= $fleetPageStateCounts['unhealthy'] ?>.</p>
        <?php if ($fleetPage['total'] > 0): ?>
        <?php if ($fleetPageCount > 0): ?>
        <p>Each row shows snapshots retained for that account. Migration is available for running Redis instances only. Stop all application writers before using it; service connections will be interrupted while the snapshot is validated and the backend is switched.</p>
        <p>Per-account usage comes from the last root-owned metrics snapshot. Fresh means sampled within 15 minutes. A score requires a running service, a fresh sample that matches the current service invocation and configuration file, and at least three verified checks. Missing or invalid samples are unknown and are never treated as zero.</p>
        <p>WHM uses the same four checks as cPanel. The hit ratio requires at least 100 lookups. If an older broker omits the counters or there are too few lookups, the hit ratio stays unknown. The service, memory and client checks can still provide 3/4 coverage. EA Podman containers and application connectivity are not scored.</p>
        <?php endif; ?>
        <?php if ($fleetBatchMessage !== null): ?><p role="<?= $fleetBatchMessage['type'] === 'error' ? 'alert' : 'status' ?>"><?= htmlspecialchars($fleetBatchMessage['text'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p><?php endif; ?>
        <?php if ($fleetPageCount > 0): ?>
        <div class="orm-fleet-batch-controls">
          <form method="post" id="orm-fleet-batch-create">
            <input type="hidden" name="orm_action" value="fleet.backup.batch">
            <input type="hidden" name="fleet_batch_action" value="create">
            <button type="submit" onclick="return confirm('Create snapshots for the selected running accounts? Select no more than two accounts. Each account is processed separately, so one failure will not stop the other.')"><svg aria-hidden="true" viewBox="0 0 20 20" width="14" height="14"><path d="M10 3v14M3 10h14" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"/></svg> Create snapshots for selected accounts</button>
          </form>
          <form method="post" id="orm-fleet-batch-restore">
            <input type="hidden" name="orm_action" value="fleet.backup.batch">
            <input type="hidden" name="fleet_batch_action" value="restore">
            <button type="submit" onclick="return confirm('Restore snapshots for the selected running accounts? Newer writes may be lost. ORM creates a per-account safety snapshot and uses rollback if restore fails. Select no more than two accounts.')"><svg aria-hidden="true" viewBox="0 0 20 20" width="14" height="14"><path d="M4 8a6.5 6.5 0 1 1-.3 4M4 3v5h5" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/></svg> Restore selected snapshots</button>
          </form>
          <p>Batch operations apply only to this visible page and at most two running accounts per request. Each outcome is reported independently and recorded in the system authentication log.</p>
        </div>
        <?php endif; ?>
        <table>
            <thead><tr><th scope="col">cPanel account</th><th scope="col">Backend</th><th scope="col">Instance state</th><th scope="col">Usage from snapshot</th><th scope="col">Service actions</th><th scope="col">Diagnostics and command console</th><th scope="col">Recovery and AUTH</th><th scope="col">Migration</th><th scope="col">Backups and restore</th></tr></thead>
          <tbody id="orm-fleet-rows">
            <?php if ($fleetSearchMode && $fleetState !== 'all' && $fleetPageCount === 0): ?>
              <tr><td colspan="9"><p role="status">No displayed accounts match the selected state on this scanned page. Check another page or change the filter.</p></td></tr>
            <?php endif; ?>
            <?php foreach ($fleetPage['entries'] as $entry): ?>
              <?php
              $healthGuidance = \Orm\Cpanel\HealthGuidance::buildForFleetEntry($entry);
              if ($healthGuidance['sample_age_seconds'] === null) {
                  $metricEvidence = 'unavailable';
              } elseif ($entry['state'] !== 'running') {
                  $metricEvidence = 'historical sample only';
              } else {
                  $metricEvidence = $entry['usage']['state'] === 'fresh' && $healthGuidance['sample_age_seconds'] <= 900
                      && ($entry['usage']['generation'] ?? null) === 'verified' ? 'recent verified sample (up to 15 min)' : 'stale or unverified';
              }
              ?>
              <tr data-account="<?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>" data-state="<?= htmlspecialchars($entry['state'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                <th scope="row"><label><input type="checkbox" name="accounts[]" value="<?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>" form="orm-fleet-batch-create"<?= $entry['state'] === 'running' ? '' : ' disabled' ?>> <?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?> <span class="orm-visually-hidden">for batch snapshot</span></label><br><label><input type="checkbox" name="accounts[]" value="<?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>" form="orm-fleet-batch-restore"<?= $entry['state'] === 'running' && $entry['backups_available'] && $entry['backups'] !== [] ? '' : ' disabled' ?>> Select for batch restore</label></th>
                <td><?= htmlspecialchars(ucfirst($entry['backend']), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></td>
                <td><?= htmlspecialchars($entry['state'] === 'unhealthy' ? 'Unverifiable' : ucfirst($entry['state']), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></td>
                <td>
                  <strong><?= htmlspecialchars(ucfirst($entry['usage']['state']), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></strong>
                  <?php if ($entry['usage']['state'] === 'unknown'): ?><p>No valid metrics snapshot is available.</p><?php endif; ?>
                  <p>Memory:
                    <?php if ($entry['usage']['memory_used_bytes'] !== null): ?>
                      <?= number_format($entry['usage']['memory_used_bytes'] / 1048576, 1) ?> MiB
                    <?php else: ?>Unknown<?php endif; ?>
                    / <?= $entry['usage']['memory_limit_bytes'] !== null ? number_format($entry['usage']['memory_limit_bytes'] / 1048576, 0) . ' MiB' : 'unknown limit' ?>
                  </p>
                  <p>Clients:
                    <?= $entry['usage']['connected_clients'] !== null ? number_format($entry['usage']['connected_clients']) : 'Unknown' ?>
                    / <?= $entry['usage']['client_limit'] !== null ? number_format($entry['usage']['client_limit']) : 'unknown limit' ?>
                  </p>
                  <?php if ($entry['usage']['sampled_at'] !== null): ?>
                    <p>Sampled <time datetime="<?= gmdate('c', $entry['usage']['sampled_at']) ?>"><?= gmdate('Y-m-d H:i:s', $entry['usage']['sampled_at']) ?> UTC</time></p>
                  <?php endif; ?>
                  <div class="orm-fleet-health">
                    <p><strong>Recent-sample advisory:</strong>
                      <?php if ($healthGuidance['score']['value'] !== null): ?>
                        <?= (int) $healthGuidance['score']['value'] ?>/100 · <?= (int) $healthGuidance['score']['evaluated_checks'] ?>/<?= (int) $healthGuidance['score']['total_checks'] ?> checks evaluated
                      <?php else: ?>Unavailable — service or current metric evidence is insufficient<?php endif; ?>
                    </p>
                    <p>Service: <?= htmlspecialchars($entry['state'] === 'unhealthy' ? 'unverifiable' : $entry['state'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>.
                      Cache metrics: <?= $metricEvidence ?>.
                      Application connectivity: not checked.</p>
                    <p>Service and configuration generation:
                      <?php if (($entry['usage']['generation'] ?? null) === 'verified'): ?>matched to this sample<?php elseif (($entry['usage']['generation'] ?? null) === 'changed'): ?>changed since this sample<?php else: ?>unverified<?php endif; ?>.
                      A match does not verify live Redis settings or application connectivity.</p>
                    <details><summary>Evidence: <?= (int) $healthGuidance['score']['evaluated_checks'] ?>/<?= (int) $healthGuidance['score']['total_checks'] ?> checks
                      <?php if ($healthGuidance['sample_age_seconds'] !== null): ?>· sample age <?= (int) $healthGuidance['sample_age_seconds'] ?> seconds<?php endif; ?>
                    </summary>
                      <ul>
                        <?php foreach (['service' => 'Verified running service', 'memory' => 'Memory below 85% of configured limit', 'clients' => 'Clients below 85% of configured limit', 'hit_ratio' => 'Cumulative hit ratio at least 50% after 100 lookups'] as $checkKey => $checkLabel): ?>
                          <li><?= htmlspecialchars($checkLabel, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>: <?= htmlspecialchars($healthGuidance['checks'][$checkKey], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></li>
                        <?php endforeach; ?>
                      </ul>
                      <?php if ($healthGuidance['findings'] !== []): ?>
                        <ul aria-label="Health recommendations">
                          <?php foreach ($healthGuidance['findings'] as $finding): ?>
                            <li>
                              <strong><?= htmlspecialchars($finding['title'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></strong>
                              <p><?= htmlspecialchars($finding['detail'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p>
                              <p><?= htmlspecialchars($finding['recommendation'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p>
                            </li>
                          <?php endforeach; ?>
                        </ul>
                      <?php endif; ?>
                      <p>Unknown checks are excluded, never passes. This advisory does not test the application's cache connection.</p>
                    </details>
                  </div>
                  <?php $packagePolicy = $entry['package_policy'] ?? null; ?>
                  <?php if (!is_array($packagePolicy)): ?>
                    <p><strong>Package policy:</strong> Unknown; the root-owned policy could not be verified.</p>
                  <?php else: ?>
                    <p><strong>Package policy:</strong> <?= htmlspecialchars($packagePolicy['package_name'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?> (<?= $packagePolicy['source'] === 'package' ? 'package rule' : 'default rule' ?>)</p>
                    <p>Caps: <?= (int) $packagePolicy['max_memory_mib'] ?> MiB memory, <?= (int) $packagePolicy['max_clients'] ?> clients, <?= (int) $packagePolicy['max_databases'] ?> databases, <?= (int) $packagePolicy['backup_retention'] ?> snapshots. New provisioning <?= $packagePolicy['enabled'] ? 'allowed' : 'disabled' ?>.</p>
                  <?php endif; ?>
                </td>
                <td>
                  <form method="post" class="orm-fleet-actions">
                    <input type="hidden" name="orm_action" value="fleet.control">
                    <input type="hidden" name="username" value="<?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                    <button type="submit" name="fleet_action" value="start"><svg aria-hidden="true" viewBox="0 0 20 20" width="14" height="14"><path d="M5 3.5v13l11-6.5z" fill="currentColor"/></svg> Start</button>
                    <button type="submit" name="fleet_action" value="stop" onclick="return confirm('Stop the cache for <?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>? Connected applications may fail until it is started again.')"><svg aria-hidden="true" viewBox="0 0 20 20" width="14" height="14"><rect x="4.5" y="4.5" width="11" height="11" rx="1" fill="currentColor"/></svg> Stop</button>
                    <button type="submit" name="fleet_action" value="restart" onclick="return confirm('Restart the cache for <?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>? Connected applications may briefly lose access.')"><svg aria-hidden="true" viewBox="0 0 20 20" width="14" height="14"><path d="M15.7 7.5A6 6 0 0 0 5.3 5.7L3.5 7.5M3.5 4v3.5H7M4.3 12.5a6 6 0 0 0 10.4 1.8l1.8-1.8m0 3.5v-3.5H13" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"/></svg> Restart</button>
                  </form>
                  <?php if (in_array($entry['backend'], ['redis', 'valkey'], true) && in_array($entry['state'], ['running', 'stopped', 'failed'], true)): ?>
                  <details class="orm-fleet-settings"<?= $fleetSettingsPreview !== null && $fleetSettingsPreview['username'] === $entry['username'] ? ' open' : '' ?>>
                    <summary>Account settings</summary>
                    <form method="post" class="orm-fleet-actions">
                      <input type="hidden" name="orm_action" value="fleet.settings.preview">
                      <input type="hidden" name="username" value="<?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                      <button type="submit">Inspect current settings</button>
                    </form>
                    <?php if ($fleetSettingsPreview !== null && $fleetSettingsPreview['username'] === $entry['username']): ?>
                      <?php $accountSettings = $fleetSettingsPreview['config']; $accountLimits = $fleetSettingsPreview['limits']; ?>
                      <p><strong><?= htmlspecialchars(ucfirst($fleetSettingsPreview['backend']), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></strong> is <?= htmlspecialchars($fleetSettingsPreview['state'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>. Package ceiling: <?= (int) $accountLimits['max_memory_mib'] ?> MiB and <?= (int) $accountLimits['max_clients'] ?> clients (<?= htmlspecialchars($accountLimits['mode'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?> policy). <?= $accountLimits['enabled'] ? '' : 'New provisioning is disabled for this package; existing account settings remain subject to these ceilings.' ?></p>
                      <form method="post" class="orm-fleet-actions">
                        <input type="hidden" name="orm_action" value="fleet.settings.apply">
                        <input type="hidden" name="username" value="<?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                        <input type="hidden" name="revision" value="<?= htmlspecialchars($fleetSettingsPreview['revision'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                        <label>Memory (MiB) <input type="number" name="memory_mib" min="8" max="<?= (int) $accountLimits['max_memory_mib'] ?>" value="<?= (int) $accountSettings['memory_mib'] ?>" required></label>
                        <label>Eviction policy <select name="maxmemory_policy" required>
                          <?php foreach (['allkeys-lru','allkeys-lfu','allkeys-random','volatile-lru','volatile-lfu','volatile-random','volatile-ttl','noeviction'] as $evictionPolicy): ?>
                            <option value="<?= $evictionPolicy ?>"<?= $accountSettings['maxmemory_policy'] === $evictionPolicy ? ' selected' : '' ?>><?= $evictionPolicy ?></option>
                          <?php endforeach; ?>
                        </select></label>
                        <label>Client limit <input type="number" name="maxclients" min="10" max="<?= (int) $accountLimits['max_clients'] ?>" value="<?= (int) $accountSettings['maxclients'] ?>" required></label>
                        <label>Idle timeout (seconds) <input type="number" name="timeout" min="0" max="300" value="<?= (int) $accountSettings['timeout'] ?>" required></label>
                        <p class="orm-fleet-settings-warning"><?= $fleetSettingsPreview['state'] === 'running'
                            ? 'Changes apply to the running service immediately. Reducing memory can evict cached keys; changing client or timeout settings can interrupt application work.'
                            : 'The service is not running. Saved changes apply on its next start.' ?></p>
                        <label class="orm-fleet-settings-confirm"><input type="checkbox" name="confirm_settings" value="1" required> I reviewed this account, its current values, and the effect of this change.</label>
                        <button type="submit">Save verified settings</button>
                      </form>
                    <?php endif; ?>
                  </details>
                  <?php endif; ?>
                </td>
                <td>
                  <form method="post" class="orm-fleet-actions">
                    <input type="hidden" name="orm_action" value="fleet.diagnostics">
                    <input type="hidden" name="username" value="<?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                    <label><span class="orm-visually-hidden">Read-only command for <?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></span>
                      <select name="command_class" aria-label="Read-only command for <?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                        <?php foreach ($diagnosticCommands as $commandClass => $definition): ?>
                          <option value="<?= htmlspecialchars($commandClass, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>"><?= htmlspecialchars($definition['label'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></option>
                        <?php endforeach; ?>
                      </select>
                    </label>
                    <button type="submit"<?= $entry['state'] === 'running' ? '' : ' disabled' ?>>Run read-only probe</button>
                  </form>
                  <form method="post" class="orm-fleet-actions">
                    <input type="hidden" name="orm_action" value="fleet.support_export">
                    <input type="hidden" name="username" value="<?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                    <button type="submit" name="support_export_mode" value="preview">Preview support JSON</button>
                    <button type="submit" name="support_export_mode" value="download">Download support JSON</button>
                  </form>
                  <details class="orm-command-console">
                    <summary><svg aria-hidden="true" viewBox="0 0 20 20" width="14" height="14"><path d="m4 5 4 5-4 5m6 0h6" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"/></svg> Redis/Valkey command console</summary>
                    <p>Run one command against this ORM-managed instance. Commands may expose, change, or delete cache data. This console does not target cPanel EA Podman containers or run operating-system commands.</p>
                    <form method="post" class="orm-fleet-actions">
                      <input type="hidden" name="orm_action" value="fleet.command">
                      <input type="hidden" name="username" value="<?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                      <label for="orm-command-<?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">Redis/Valkey command</label>
                      <textarea id="orm-command-<?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>" name="redis_command" rows="2" maxlength="4096" spellcheck="false" autocomplete="off" placeholder="INFO server or GET cache:key" required></textarea>
                      <label><input type="checkbox" name="confirm_command" value="1" required> I confirm this command may expose, change, or delete data in this account’s cache.</label>
                      <button type="submit"<?= $entry['state'] === 'running' ? '' : ' disabled' ?>><svg aria-hidden="true" viewBox="0 0 20 20" width="14" height="14"><path d="m4 5 4 5-4 5m6 0h6" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"/></svg> Run command</button>
                    </form>
                  </details>
                </td>
                <td>
                  <form method="post" class="orm-fleet-actions">
                    <input type="hidden" name="orm_action" value="fleet.recovery.scan">
                    <input type="hidden" name="username" value="<?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                    <button type="submit">Read-only scan</button>
                  </form>
                  <?php if ($fleetRecoveryResult !== null && $fleetRecoveryResult['username'] === $entry['username'] && in_array($fleetRecoveryResult['repair'] ?? null, ['start', 'config_rebuild', 'config_reset', 'ownership_fix'], true)): ?>
                    <form method="post" class="orm-fleet-actions">
                      <input type="hidden" name="orm_action" value="fleet.recovery.repair">
                      <input type="hidden" name="username" value="<?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                      <input type="hidden" name="repair" value="<?= htmlspecialchars($fleetRecoveryResult['repair'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                      <label><input type="checkbox" name="confirm_repair" value="1" required> I reviewed the fresh recovery scan for <code><?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code> and confirm this one-account repair.
                        <?php if ($fleetRecoveryResult['repair'] === 'config_reset'): ?> The config and AUTH password will be replaced; the old password is lost and the service stays stopped.
                        <?php elseif ($fleetRecoveryResult['repair'] === 'config_rebuild'): ?> Noncanonical config directives will be replaced while validated settings and AUTH are preserved.
                        <?php elseif ($fleetRecoveryResult['repair'] === 'ownership_fix'): ?> Supported data-tree ownership and private modes will be changed; the service stays stopped.
                        <?php else: ?> The verified stopped or failed ORM service will be started.
                        <?php endif; ?>
                      </label>
                      <?php if ($fleetRecoveryResult['repair'] === 'config_rebuild'): ?>
                        <button type="submit" onclick="return confirm('Replace the noncanonical config for <?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?> with ORM’s canonical config, preserving the validated settings and AUTH secret? ORM will not start the service.')">Rebuild config</button>
                      <?php elseif ($fleetRecoveryResult['repair'] === 'config_reset'): ?>
                        <button type="submit" onclick="return confirm('Reset the malformed or missing config for <?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?> to an 8 MiB safe profile and a new AUTH password? Existing Redis data will remain, the old password will be lost, and the service will stay stopped. Update applications with the one-time password before starting it.')">Reset config and replace AUTH</button>
                      <?php elseif ($fleetRecoveryResult['repair'] === 'ownership_fix'): ?>
                        <button type="submit" onclick="return confirm('Restore ownership and private modes for supported directories, regular files, and the canonical Redis socket under <?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>? File contents will be preserved and the service will stay stopped. Symlinks, hard-linked files, and special files will block repair.')">Repair data tree ownership</button>
                      <?php else: ?>
                        <button type="submit" onclick="return confirm('Start the verified stopped or failed ORM service for <?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>?')">Start service</button>
                      <?php endif; ?>
                    </form>
                  <?php endif; ?>
                  <form method="post" class="orm-fleet-actions">
                    <input type="hidden" name="orm_action" value="fleet.auth.rotate">
                    <input type="hidden" name="username" value="<?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                    <button type="submit"<?= $entry['state'] === 'running' ? '' : ' disabled' ?> onclick="return confirm('Enable or rotate AUTH for <?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>? The service will restart briefly, the previous password will be revoked, and the new password will be shown once on the next page.')">Enable / rotate AUTH password</button>
                  </form>
                </td>
                <td>
                  <?php if ($entry['backend'] === 'redis'): ?>
                    <?php if ($fleetMigrationPreflightResult !== null && $fleetMigrationPreflightResult['username'] === $entry['username']): ?>
                      <?php
                        $preflightReasons = [
                            'checks_passed' => 'The service is running, the source Redis version and installed Valkey version are supported, and the Redis keyspace response is valid.',
                            'not_configured' => 'No verified ORM-managed instance is configured for this account.',
                            'source_backend_unsupported' => 'The configured instance does not use Redis.',
                            'target_unavailable' => 'The Valkey server binary is not available.',
                            'service_not_running' => 'The Redis service is not active.',
                            'source_state_unavailable' => 'The source Redis version could not be verified.',
                            'source_version_unsupported' => 'The Redis source version is outside the supported migration range.',
                            'target_version_unavailable' => 'The installed Valkey version could not be verified.',
                            'target_version_unsupported' => 'The installed Valkey version is below the supported minimum.',
                            'keyspace_unavailable' => 'The Redis keyspace response could not be verified.',
                        ];
                        $preflightReady = $fleetMigrationPreflightResult['readiness'] === 'ready';
                      ?>
                      <section class="orm-migration-preflight" aria-label="Migration eligibility result">
                        <strong><?= $preflightReady ? 'Eligible at check time' : ($fleetMigrationPreflightResult['readiness'] === 'blocked' ? 'Not eligible now' : 'Eligibility unknown') ?></strong>
                        <p><?= htmlspecialchars($preflightReasons[$fleetMigrationPreflightResult['reason']] ?? 'The required state could not be verified.', ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p>
                        <?php if ($fleetMigrationPreflightResult['source_version'] !== null): ?><p>Redis <?= htmlspecialchars($fleetMigrationPreflightResult['source_version'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?><?php if ($fleetMigrationPreflightResult['target_version'] !== null): ?> → Valkey <?= htmlspecialchars($fleetMigrationPreflightResult['target_version'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?><?php endif; ?></p><?php endif; ?>
                      </section>
                    <?php endif; ?>
                    <form method="post" class="orm-fleet-actions">
                      <input type="hidden" name="orm_action" value="fleet.migration.preflight">
                      <input type="hidden" name="username" value="<?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                      <button type="submit">Check migration eligibility</button>
                    </form>
                    <p>This read-only check does not pause application writers, create a snapshot, verify available snapshot space, or guarantee rollback. Eligibility can change; the migration rechecks its safety conditions and still requires application writers to be stopped or paused.</p>
                    <form method="post" class="orm-fleet-actions">
                      <input type="hidden" name="orm_action" value="fleet.migrate">
                      <input type="hidden" name="username" value="<?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                      <input type="hidden" name="target_backend" value="valkey">
                      <label><input type="checkbox" name="writes_quiesced" value="1" required> Application writers are stopped or paused</label>
                      <button type="submit"<?= $entry['state'] === 'running' ? '' : ' disabled' ?> onclick="return confirm('Migrate <?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?> from Redis to Valkey? The cache will be interrupted. ORM will save and validate a safety snapshot, and will attempt to roll back automatically if the switch fails.')">Migrate to Valkey</button>
                    </form>
                  <?php else: ?>
                    <span><?= $entry['backend'] === 'valkey' ? 'Already using Valkey' : 'Unavailable' ?></span>
                  <?php endif; ?>
                </td>
                <td>
                  <form method="post" class="orm-fleet-actions">
                    <input type="hidden" name="orm_action" value="fleet.backup">
                    <input type="hidden" name="username" value="<?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                    <button type="submit" name="fleet_action" value="create"<?= $entry['state'] === 'running' ? '' : ' disabled' ?>>Create snapshot</button>
                  </form>
                  <?php if (!$entry['backups_available']): ?>
                    <p>Snapshot list unavailable.</p>
                  <?php elseif ($entry['backups'] === []): ?>
                    <p>No retained snapshots for this account.</p>
                  <?php else: ?>
                    <form method="post" class="orm-fleet-actions">
                      <input type="hidden" name="orm_action" value="fleet.backup">
                      <input type="hidden" name="fleet_action" value="restore">
                      <input type="hidden" name="username" value="<?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                      <label for="orm-backup-<?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">Snapshot</label>
                      <select id="orm-backup-<?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>" name="backup_id" required>
                        <?php foreach ($entry['backups'] as $backup): ?>
                          <option value="<?= htmlspecialchars($backup['id'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>"><?= htmlspecialchars(gmdate('Y-m-d H:i:s', $backup['created_at']), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?> UTC · <?= number_format($backup['size_bytes']) ?> bytes</option>
                        <?php endforeach; ?>
                      </select>
                      <label for="orm-batch-backup-<?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">Batch restore snapshot</label>
                      <select id="orm-batch-backup-<?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>" name="backup_ids[<?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>]" form="orm-fleet-batch-restore">
                        <?php foreach ($entry['backups'] as $backup): ?>
                          <option value="<?= htmlspecialchars($backup['id'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>"><?= htmlspecialchars(gmdate('Y-m-d H:i:s', $backup['created_at']), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?> UTC</option>
                        <?php endforeach; ?>
                      </select>
                      <button type="submit"<?= $entry['state'] === 'running' ? '' : ' disabled' ?> onclick="return confirm('Restore this snapshot for <?= htmlspecialchars($entry['username'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>? The cache will stop briefly, writes newer than the snapshot may be lost, and ORM will create a safety snapshot first.')">Restore snapshot</button>
                    </form>
                  <?php endif; ?>
                </td>
              </tr>
            <?php endforeach; ?>
          </tbody>
        </table>
        <nav aria-label="Managed account pages">
          <?php if ($fleetOffset > 0): ?><a href="<?= htmlspecialchars($fleetPageUrl(max(0, $fleetOffset - 4)), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">Previous page</a><?php endif; ?>
          <?php if ($fleetOffset + $fleetScanned < $fleetPage['total']): ?><a href="<?= htmlspecialchars($fleetPageUrl($fleetOffset + $fleetScanned), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">Next page</a><?php endif; ?>
        </nav>
        <script>
          (() => {
            for (const formId of ['orm-fleet-batch-create', 'orm-fleet-batch-restore']) {
              const form = document.getElementById(formId);
              form?.addEventListener('submit', event => {
                const selected = document.querySelectorAll(`input[form="${formId}"]:checked`).length;
                if (selected < 1 || selected > 2) {
                  event.preventDefault();
                  window.alert('Select one or two running accounts on this page.');
                }
              });
            }
          })();
        </script>
        <?php else: ?>
          <p>No ORM account directories with verified cPanel identities matched this view. Unverified inventory entries may exist.</p>
        <?php endif; ?>
      <?php endif; ?>
      <p>This root-only view lists verified account names, normalized states, and bounded snapshot metadata. Every service and backup action is validated against trusted cPanel identity by the broker; restores use a per-account safety snapshot and rollback path. Batch operations affect at most two running accounts on the visible page and report each outcome separately. Diagnostic and summary probes use fixed reads and validated counters only. Actions are audited and do not expose service paths, credentials, Redis keys, or values.</p>
    </section>
    <?php endif; ?>
    <section aria-labelledby="orm-backends-title">
      <h2 id="orm-backends-title">Redis-compatible backends</h2>
      <table>
        <thead><tr><th scope="col">Backend</th><th scope="col">Binary</th><th scope="col">Version</th><th scope="col">Service state</th><th scope="col">Managed ORM accounts</th></tr></thead>
        <tbody>
          <?php foreach ($report['backends'] as $backend): ?>
            <tr>
              <th scope="row"><?= htmlspecialchars($backend['label'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></th>
              <td><?= htmlspecialchars($backend['server_binary'] !== null
                ? (string)$backend['server_binary'] . ($backend['client_binary'] === null ? ' · matching CLI unavailable' : '')
                : ($backend['client_binary'] !== null ? 'CLI found · server unavailable' : 'No verified executable found'), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></td>
              <td><?= htmlspecialchars($backend['version'] ?? 'Unknown', ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></td>
              <td><?= htmlspecialchars($backend['service']['status'] . ($backend['service']['unit'] ? ' · ' . $backend['service']['unit'] : ''), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></td>
              <td><?php if (!$rootAuthorized): ?>Root-only aggregate<?php elseif ($fleetSummary === null): ?>Load root fleet summary<?php elseif (!is_array($fleetSummary['backend_counts'] ?? null)): ?>Not reported by this broker<?php else: ?><?= number_format($fleetSummary['backend_counts'][$backend['id']] ?? 0) ?><?php endif; ?></td>
            </tr>
          <?php endforeach; ?>
        </tbody>
      </table>
      <p>ORM checks fixed paths for a server and matching CLI. Both files and their parent directories must be root-owned, free of symlinks, and protected against group and public writes. Check the package installation and permissions if either file is unavailable.</p>
      <?php if ($rootAuthorized): ?>
      <section aria-labelledby="orm-native-install-title">
        <h3 id="orm-native-install-title">Install the native Valkey package</h3>
        <p>This experimental action is limited to AlmaLinux 10.3 x86-64 and the fixed Valkey package. ORM does not provide a package transaction preview. The package manager resolves current dependencies at execution time. Server settings and repositories can make this action unavailable.</p>
        <p>In an isolated AlmaLinux 10 package probe, the Valkey scripts created the <code>valkey</code> system user and group and invoked systemd presets for <code>valkey.service</code> and <code>valkey-sentinel.service</code>. DNF also installed the <code>logrotate</code> dependency, whose scriptlet created a <code>logrotate.timer</code> enablement link. Actual dependency and service effects depend on the host's repositories and installed packages.</p>
        <p>The job uses the host RPM trust database, which can include keys beyond AlmaLinux, and configured DNF plugins. ORM requests that DNF not import repository signing keys. Review your repository and signing-key policies before continuing.</p>
        <?php if (is_array($nativeInstallResult)): ?>
          <?php $nativeState = $nativeInstallResult['state']; ?>
          <p role="status"><?php if ($nativeState === 'none'): ?>No native-install job is recorded, and the fixed Valkey package is not detected. <?php if ($nativeInstallEnabled): ?>Confirm below to request installation; eligibility is checked again by the worker.<?php else: ?>Native installation is disabled by default pending installed package transaction validation. Read-only status remains available.<?php endif; ?>
          <?php elseif ($nativeState === 'already_installed'): ?>The fixed Valkey package is already installed. No package job was created. Check backend discovery and select a backend separately.
          <?php elseif ($nativeState === 'succeeded'): ?>The package job reported a verified result at completion. Refresh backend discovery before separately selecting a backend.
          <?php elseif ($nativeState === 'unavailable'): ?>The native installer or supported host prerequisites could not be verified. No installation was confirmed.
          <?php elseif ($nativeState === 'denied'): ?>The request was not accepted.
          <?php elseif ($nativeState === 'prepared' || $nativeState === 'running'): ?>A native package job was prepared; it may be pending, running, or interrupted. Check status and do not start another installation.
          <?php elseif ($nativeState === 'recovery_required'): ?>The package job needs reconciliation. Do not retry automatically. ORM will mark it successful only after it verifies the matching DNF receipt, installed Valkey package, required binaries, and both service states. If those checks do not agree, the job remains unresolved.
          <?php else: ?>The job outcome is uncertain or requires recovery. Do not retry until an administrator has checked the package manager and any running work.
          <?php endif; ?></p>
        <?php endif; ?>
        <form method="post"><input type="hidden" name="orm_action" value="native.status"><button type="submit">Check native install status</button></form>
        <?php if (($nativeInstallResult['state'] ?? null) === 'recovery_required'): ?>
          <form method="post">
            <input type="hidden" name="orm_action" value="native.reconcile">
            <label><input type="checkbox" name="native_confirm" value="1" required> I have checked that no DNF or RPM transaction is still running and authorize ORM to verify the recorded transaction before marking it successful.</label>
            <button type="submit">Reconcile verified package result</button>
          </form>
        <?php endif; ?>
        <?php if ($nativeInstallEnabled && ($nativeInstallResult['state'] ?? null) === 'none'): ?>
          <form method="post">
            <input type="hidden" name="orm_action" value="native.install">
            <label><input type="checkbox" name="native_confirm" value="1" required> I understand this can add dependency packages, create the <code>valkey</code> system user and group, and change systemd enablement for Valkey, Sentinel, or package timers.</label>
            <button type="submit">Install native Valkey</button>
          </form>
        <?php endif; ?>
        <p>Installation does not select the backend or provision an account. If the job is interrupted or its result is unknown, check DNF and systemd activity before retrying; use reconciliation only for a matching verified completion.</p>
      </section>
      <?php endif; ?>
      <p>Discovery queries fixed binary version output and systemd service state. It does not change services or read account data, Redis configuration, credentials, or Redis data.</p>
      <p>Managed-account counts come from the separate root-only fleet summary, which counts only accounts with validated ORM manifests. Load that summary to display counts; older brokers may not report them. The counts do not include unmanaged services or containers.</p>
    </section>
    <section aria-labelledby="orm-provider-events-title">
      <h2 id="orm-provider-events-title">Provider event delivery</h2>
      <?php if (!$rootAuthorized): ?>
        <p role="status">Only the root WHM administrator can configure provider event delivery.</p>
      <?php else: ?>
        <?php if ($providerEventMessage !== null): ?><p role="status"><?= htmlspecialchars($providerEventMessage, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p><?php endif; ?>
        <?php if (!is_array($providerEventStatus) || ($providerEventStatus['success'] ?? false) !== true): ?>
          <p role="status">Provider event configuration could not be verified. No changes are available until the broker and root-owned settings pass validation.</p>
        <?php else: ?>
          <dl>
            <dt>Delivery</dt><dd><?= $providerEventStatus['enabled'] ? 'Enabled' : 'Disabled' ?></dd>
            <dt>Signing key</dt><dd><?= $providerEventStatus['key_configured'] ? 'Configured; secret hidden' : 'Not configured' ?></dd>
          </dl>
          <form method="post">
            <input type="hidden" name="orm_action" value="provider.events.configure">
            <label for="orm-provider-event-destination">HTTPS endpoint (port 443)</label>
            <input id="orm-provider-event-destination" name="provider_event_destination" type="url" maxlength="2048"
              value="<?= htmlspecialchars($providerEventStatus['destination'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>"
              placeholder="https://hooks.example.net/orm" autocomplete="url">
            <label for="orm-provider-event-enabled">Event delivery</label>
            <select id="orm-provider-event-enabled" name="provider_event_enabled" required>
              <option value="0"<?= !$providerEventStatus['enabled'] ? ' selected' : '' ?>>Disabled</option>
              <option value="1"<?= $providerEventStatus['enabled'] ? ' selected' : '' ?>>Enabled</option>
            </select>
            <label><input type="checkbox" name="provider_event_rotate_key" value="1"> Rotate signing key</label>
            <button type="submit">Save provider event settings</button>
          </form>
          <p>ORM sends only fixed event types and allowlisted metadata. The endpoint must use HTTPS on port 443; every delivery re-resolves and pins public DNS answers. ORM never sends a test POST. Rotating the key invalidates the receiver’s previous key, and the new key is not displayed.</p>
        <?php endif; ?>
        <?php if (is_array($providerEventQueue) && ($providerEventQueue['success'] ?? false) === true): ?>
          <h3>Delivery queue</h3>
          <ul>
            <?php foreach (['pending', 'sending', 'delivered', 'failed', 'expired'] as $eventState): ?>
              <li><?= htmlspecialchars(ucfirst($eventState), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>: <?= (int) $providerEventQueue['counts'][$eventState] ?></li>
            <?php endforeach; ?>
          </ul>
          <?php if ($providerEventQueue['records'] !== []): ?>
            <h4>Recent event outcomes</h4>
            <ul>
              <?php foreach ($providerEventQueue['records'] as $eventRecord): ?>
                <li><?= htmlspecialchars(ucfirst($eventRecord['state']), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>, <?= (int) $eventRecord['age_seconds'] ?> seconds old, <?= (int) $eventRecord['attempts'] ?> attempts<?= isset($eventRecord['outcome']) ? ', last outcome ' . htmlspecialchars($eventRecord['outcome'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') : '' ?></li>
              <?php endforeach; ?>
            </ul>
          <?php endif; ?>
        <?php else: ?>
          <p role="status">Delivery queue status is unavailable.</p>
        <?php endif; ?>
      <?php endif; ?>
    </section>
    <section aria-labelledby="orm-policy-title">
      <h2 id="orm-policy-title">Default backend for new instances</h2>
      <?php if (!$rootAuthorized): ?>
        <p role="status">Only the root WHM administrator can change the server-wide backend choice.</p>
      <?php else: ?>
      <?php if ($policyMessage !== null): ?><p role="status"><?= htmlspecialchars($policyMessage, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p><?php endif; ?>
      <?php if ($policy === null): ?>
        <p>No backend is selected yet. Choose an installed backend before users initialize instances. Existing services are never changed by this setting.</p>
      <?php elseif ($policy === 'auto'): ?>
        <p role="alert">Auto-detect is selected, but no host/package row has been validated for automatic provisioning. New native instances are blocked until root selects an explicit installed backend. Existing services are unchanged.</p>
      <?php else: ?>
        <p>New ORM instances will use <strong><?= htmlspecialchars(ucfirst($policy), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></strong>. Existing services are unchanged.</p>
      <?php endif; ?>
      <?php if ($selectableBackends === []): ?>
        <p role="status">No complete native Redis/Valkey server and matching CLI pair was detected. Install both from a trusted operating-system repository, then reload discovery. Missing matches do not prove the host has no compatible package.</p>
      <?php else: ?>
      <form method="post">
        <input type="hidden" name="orm_action" value="backend.select">
        <label for="orm-backend">Backend</label>
        <select id="orm-backend" name="backend" required>
          <?php foreach ($selectableBackends as $backend): ?>
            <option value="<?= htmlspecialchars($backend['id'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>"<?= $policy === $backend['id'] ? ' selected' : '' ?>><?= htmlspecialchars($backend['label'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></option>
          <?php endforeach; ?>
        </select>
        <button type="submit">Save backend choice</button>
      </form>
      <?php endif; ?>
      <p>Auto-detect is not selectable yet: ORM has no reviewed host/package compatibility row. The broker fails closed if a version-2 Auto-detect policy is present.</p>
      <form method="post">
        <input type="hidden" name="orm_action" value="backend.auto.inspect">
        <button type="submit">Inspect Auto-detect prerequisites</button>
      </form>
      <?php if ($autoBackendStatus !== null): ?>
        <?php if (isset($autoBackendStatus['unavailable'])): ?>
          <p role="status">Package evidence is unavailable. Check the host package manager and ORM installation.</p>
        <?php else: ?>
          <p role="status">Auto-detect resolution: <?= htmlspecialchars($autoBackendStatus['resolution'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>.</p>
          <ul>
            <?php foreach ($autoBackendStatus['backends'] as $backendId => $evidence): ?>
              <li><?= htmlspecialchars(ucfirst($backendId), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?> · <?= htmlspecialchars($evidence['state'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?><?= $evidence['version'] !== null ? ' · ' . htmlspecialchars($evidence['version'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') : '' ?></li>
            <?php endforeach; ?>
          </ul>
          <p>Evidence is a point-in-time diagnostic. It does not authorize provisioning or change existing services.</p>
        <?php endif; ?>
      <?php endif; ?>
      <p>This setting selects the backend for future instances only. It does not install packages or migrate existing data.</p>
      <?php endif; ?>
    </section>
    <section aria-labelledby="orm-provider-policy-title">
      <h2 id="orm-provider-policy-title">Provider policy and new instance defaults</h2>
      <?php if (!$rootAuthorized): ?>
        <p role="status">Only the root WHM administrator can view or change provider package limits.</p>
      <?php elseif ($providerPolicy === null): ?>
        <p role="alert">The root-owned provider policy could not be verified. No provider limits are being changed.</p>
      <?php else: ?>
        <?php if ($providerPolicyMessage !== null): ?><p role="status"><?= htmlspecialchars($providerPolicyMessage, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p><?php endif; ?>
        <p>Mode: <strong><?= htmlspecialchars($providerPolicy['mode'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></strong>. Report-only logs policy violations without blocking. Warn allows the operation and shows a fixed notice in cPanel. Enforce blocks new provisions that exceed package or reseller limits and memory or client increases above package caps. New instances use the lower of the global database default and package database ceiling. Existing instances are not rewritten by a policy change; a configured client value above a newly lowered ceiling may stay unchanged or be reduced.</p>
        <h3>Global defaults for new instances</h3>
        <form method="post">
          <input type="hidden" name="orm_action" value="provider.policy.update">
          <input type="hidden" name="provider_rule_action" value="default">
          <label for="orm-provider-mode">Policy mode</label>
          <select id="orm-provider-mode" name="provider_mode" required>
            <option value="report-only"<?= $providerPolicy['mode'] === 'report-only' ? ' selected' : '' ?>>Report-only</option>
            <option value="warn"<?= $providerPolicy['mode'] === 'warn' ? ' selected' : '' ?>>Warn</option>
            <option value="enforce"<?= $providerPolicy['mode'] === 'enforce' ? ' selected' : '' ?>>Enforce</option>
          </select>
          <label for="orm-provider-exposure">cPanel feature exposure</label>
          <select id="orm-provider-exposure" name="provider_exposure" required>
            <option value="simple"<?= $providerPolicy['exposure'] === 'simple' ? ' selected' : '' ?>>Simple · status, setup, lifecycle, endpoint and PHP</option>
            <option value="developer"<?= $providerPolicy['exposure'] === 'developer' ? ' selected' : '' ?>>Developer · metrics, presets, configuration, app helpers and diagnostics</option>
            <option value="advanced"<?= $providerPolicy['exposure'] === 'advanced' ? ' selected' : '' ?>>Advanced · developer features plus backups and restore</option>
          </select>
          <p>Exposure only changes which controls are shown. It does not grant access or change broker permissions. If the exposure setting cannot be verified, cPanel uses Simple.</p>
          <p>ORM does not provide an account terminal or a user CLI access switch. An account process can connect to its private Redis/Valkey socket with the same permissions as its application processes, so ORM cannot disable raw client access without also breaking application connectivity. The command console is a separate root-only WHM operation for ORM-managed instances; cPanel EA Podman sockets remain under cPanel ownership.</p>
          <label for="orm-provider-instance-memory">Default instance memory (MiB)</label>
          <input id="orm-provider-instance-memory" name="instance_default_memory_mib" type="number" min="8" max="64" step="1" required value="<?= (int) $providerPolicy['instance_defaults']['memory_mib'] ?>">
          <label for="orm-provider-instance-eviction">Default eviction policy</label>
          <select id="orm-provider-instance-eviction" name="instance_default_eviction" required>
            <?php foreach (['allkeys-lru', 'allkeys-lfu', 'allkeys-random', 'volatile-lru', 'volatile-lfu', 'volatile-random', 'volatile-ttl', 'noeviction'] as $evictionPolicy): ?>
              <option value="<?= $evictionPolicy ?>"<?= $providerPolicy['instance_defaults']['maxmemory_policy'] === $evictionPolicy ? ' selected' : '' ?>><?= htmlspecialchars($evictionPolicy, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></option>
            <?php endforeach; ?>
          </select>
          <label for="orm-provider-instance-databases">Default database count</label>
          <input id="orm-provider-instance-databases" name="instance_default_databases" type="number" min="1" max="16" step="1" required value="<?= (int) $providerPolicy['instance_defaults']['databases'] ?>">
          <label for="orm-provider-instance-history">Metrics history retention (days)</label>
          <input id="orm-provider-instance-history" name="instance_default_history_days" type="number" min="7" max="90" step="1" required value="<?= (int) $providerPolicy['instance_defaults']['metrics_history_retention_days'] ?>">
          <p>These values are recorded for each new ORM instance. Saving them does not rewrite an existing instance, its Redis configuration, snapshots, or history.</p>
          <h3>Default package rule</h3>
          <label><input type="checkbox" name="default_enabled" value="1"<?= $providerPolicy['default']['enabled'] ? ' checked' : '' ?>> Allow new instances for packages without a specific rule</label>
          <label for="orm-provider-default-memory">Default package memory ceiling (MiB)</label>
          <input id="orm-provider-default-memory" name="default_memory_mib" type="number" min="8" max="64" step="1" required value="<?= (int) $providerPolicy['default']['max_memory_mib'] ?>">
          <label for="orm-provider-default-retention">Default snapshot retention for this package rule</label>
          <input id="orm-provider-default-retention" name="default_backup_retention" type="number" min="2" max="3" step="1" required value="<?= (int) $providerPolicy['default']['backup_retention'] ?>">
          <label for="orm-provider-default-clients">Default package client ceiling</label>
          <input id="orm-provider-default-clients" name="default_max_clients" type="number" min="10" max="100" step="1" required value="<?= (int) $providerPolicy['default']['max_clients'] ?>">
          <label for="orm-provider-default-databases">Default package database ceiling</label>
          <input id="orm-provider-default-databases" name="default_max_databases" type="number" min="1" max="16" step="1" required value="<?= (int) $providerPolicy['default']['max_databases'] ?>">
          <button type="submit">Save default policy</button>
        </form>
        <h3>Provider branding</h3>
        <p>White-label the cPanel screen with a product name, PNG logo, HTTPS support link, four clearly labelled theme colors, and accessible color palettes. The preview updates as you edit; cPanel receives only these display settings.</p>
        <form method="post" enctype="multipart/form-data" id="orm-branding-form">
          <input type="hidden" name="orm_action" value="provider.policy.update">
          <input type="hidden" name="provider_rule_action" value="save-branding">
          <input type="hidden" name="provider_mode" value="<?= htmlspecialchars($providerPolicy['mode'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
          <input type="hidden" name="default_memory_mib" value="<?= (int) $providerPolicy['default']['max_memory_mib'] ?>">
          <input type="hidden" name="default_backup_retention" value="<?= (int) $providerPolicy['default']['backup_retention'] ?>">
          <?php if ($providerPolicy['default']['enabled']): ?><input type="hidden" name="default_enabled" value="1"><?php endif; ?>
          <label for="orm-branding-name">Product name</label>
          <input id="orm-branding-name" name="branding_product_name" type="text" maxlength="48" pattern="[A-Za-z0-9][A-Za-z0-9 .&amp;()+/_-]{0,47}" required value="<?= htmlspecialchars($providerPolicy['branding']['product_name'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
          <label for="orm-branding-support">Support URL (HTTPS)</label>
          <input id="orm-branding-support" name="branding_support_url" type="url" maxlength="200" placeholder="https://support.example.com/redis" value="<?= htmlspecialchars($providerPolicy['branding']['support_url'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
          <label for="orm-branding-preset">Brand color preset</label>
          <select id="orm-branding-preset" name="branding_preset">
            <?php foreach (['custom' => 'Custom', 'underhost' => 'UnderHost-inspired', 'redis' => 'Redis-inspired', 'valkey' => 'Valkey-inspired', 'orm' => 'ORM red'] as $value => $label): ?>
              <option value="<?= $value ?>"<?= $providerPolicy['branding']['preset'] === $value ? ' selected' : '' ?>><?= $label ?></option>
            <?php endforeach; ?>
          </select>
          <label for="orm-branding-primary">Primary action color</label>
          <input id="orm-branding-primary" name="branding_primary_color" type="color" required value="<?= htmlspecialchars($providerPolicy['branding']['primary_color'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
          <label for="orm-branding-secondary">Link color</label>
          <input id="orm-branding-secondary" name="branding_secondary_color" type="color" required value="<?= htmlspecialchars($providerPolicy['branding']['secondary_color'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
          <label for="orm-branding-surface">Panel background color</label>
          <input id="orm-branding-surface" name="branding_surface_color" type="color" required value="<?= htmlspecialchars($providerPolicy['branding']['surface_color'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
          <label for="orm-branding-text">Text color</label>
          <input id="orm-branding-text" name="branding_text_color" type="color" required value="<?= htmlspecialchars($providerPolicy['branding']['text_color'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
          <p>Each preset changes colors only. Choose your own logo and product name separately. Foreground colors must keep at least 4.5:1 contrast against the panel background; action text must also contrast against white.</p>
          <label for="orm-branding-logo">Logo (PNG, 16–512 px wide × 16–256 px high, up to 32 KiB)</label>
          <input id="orm-branding-logo" name="branding_logo" type="file" accept="image/png" aria-describedby="orm-branding-logo-help">
          <p id="orm-branding-logo-help">SVG and other active image formats are not accepted. A transparent PNG works best.</p>
          <?php if ($providerPolicy['branding']['logo_png_base64'] !== ''): ?>
            <label><input type="checkbox" name="branding_clear_logo" value="1"> Remove the current logo</label>
          <?php endif; ?>
          <label><input type="checkbox" name="branding_footer_visible" value="1"<?= $providerPolicy['branding']['footer_visible'] ? ' checked' : '' ?>> Show product name and support link in the cPanel footer</label>
          <div class="orm-branding-preview" id="orm-branding-preview" style="--orm-preview-primary: <?= htmlspecialchars($providerPolicy['branding']['primary_color'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>; --orm-preview-secondary: <?= htmlspecialchars($providerPolicy['branding']['secondary_color'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>; --orm-preview-surface: <?= htmlspecialchars($providerPolicy['branding']['surface_color'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>; --orm-preview-text: <?= htmlspecialchars($providerPolicy['branding']['text_color'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
            <div class="orm-branding-preview-title"><img id="orm-branding-preview-logo" alt=""<?= $providerPolicy['branding']['logo_png_base64'] !== '' ? ' src="data:image/png;base64,' . htmlspecialchars($providerPolicy['branding']['logo_png_base64'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') . '"' : ' hidden' ?>><strong id="orm-branding-preview-name"><?= htmlspecialchars($providerPolicy['branding']['product_name'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></strong></div>
            <div class="orm-branding-preview-body"><span>Cache status</span><strong>Online</strong><button type="button" tabindex="-1">Manage cache</button></div>
            <div class="orm-branding-preview-footer" id="orm-branding-preview-footer"><span id="orm-branding-preview-footer-name"><?= htmlspecialchars($providerPolicy['branding']['product_name'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></span><a id="orm-branding-preview-support"<?= $providerPolicy['branding']['support_url'] !== '' ? ' href="' . htmlspecialchars($providerPolicy['branding']['support_url'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') . '"' : ' hidden' ?>>Support</a></div>
          </div>
          <button type="submit">Save branding</button>
        </form>
        <script>
          (() => {
            const form = document.getElementById('orm-branding-form');
            if (!form) return;
            const name = form.querySelector('#orm-branding-name');
            const support = form.querySelector('#orm-branding-support');
            const primary = form.querySelector('#orm-branding-primary');
            const secondary = form.querySelector('#orm-branding-secondary');
            const surface = form.querySelector('#orm-branding-surface');
            const text = form.querySelector('#orm-branding-text');
            const preset = form.querySelector('#orm-branding-preset');
            const preview = form.querySelector('#orm-branding-preview');
            const previewName = form.querySelector('#orm-branding-preview-name');
            const footerName = form.querySelector('#orm-branding-preview-footer-name');
            const previewSupport = form.querySelector('#orm-branding-preview-support');
            const logoInput = form.querySelector('#orm-branding-logo');
            const previewLogo = form.querySelector('#orm-branding-preview-logo');
            const refresh = () => {
              const productName = name.value || 'Open Redis Manager';
              previewName.textContent = productName;
              footerName.textContent = productName;
              preview.style.setProperty('--orm-preview-primary', primary.value);
              preview.style.setProperty('--orm-preview-secondary', secondary.value);
              preview.style.setProperty('--orm-preview-surface', surface.value);
              preview.style.setProperty('--orm-preview-text', text.value);
              previewSupport.hidden = support.value === '';
              if (support.value !== '') previewSupport.href = support.value;
              const footer = form.querySelector('[name="branding_footer_visible"]');
              form.querySelector('#orm-branding-preview-footer').hidden = !footer.checked;
            };
            form.addEventListener('input', refresh);
            const palettes = {
              orm: { primary: '#C92319', secondary: '#A91F18', surface: '#FFFFFF', text: '#172536' },
              underhost: { primary: '#173F55', secondary: '#1E6580', surface: '#F4F8FA', text: '#173042' },
              redis: { primary: '#C4281F', secondary: '#9F211A', surface: '#FFF9F8', text: '#302625' },
              valkey: { primary: '#24489D', secondary: '#1D5BA8', surface: '#F5F8FF', text: '#172B45' },
            };
            preset.addEventListener('change', () => {
              const palette = palettes[preset.value];
              if (palette) {
                primary.value = palette.primary;
                secondary.value = palette.secondary;
                surface.value = palette.surface;
                text.value = palette.text;
              }
              refresh();
            });
            [primary, secondary, surface, text].forEach((input) => input.addEventListener('input', () => {
              preset.value = 'custom';
              refresh();
            }));
            logoInput.addEventListener('change', () => {
              const file = logoInput.files && logoInput.files[0];
              if (!file) return;
              const reader = new FileReader();
              reader.addEventListener('load', () => {
                if (typeof reader.result === 'string' && reader.result.startsWith('data:image/png;base64,')) {
                  previewLogo.src = reader.result;
                  previewLogo.hidden = false;
                }
              });
              reader.readAsDataURL(file);
            });
            refresh();
          })();
        </script>
        <style>
          .orm-branding-preview { max-width: 520px; margin: 18px 0; padding: 18px; border: 1px solid #dce3ec; border-radius: 10px; background: var(--orm-preview-surface); color: var(--orm-preview-text); }
          .orm-branding-preview-title { display: flex; align-items: center; gap: 10px; color: var(--orm-preview-primary); font-size: 20px; }
          .orm-branding-preview-title img { width: 40px; height: 40px; object-fit: contain; }
          .orm-branding-preview-body { display: flex; align-items: center; gap: 12px; margin-top: 16px; padding: 14px; border-radius: 8px; background: var(--orm-preview-surface); color: var(--orm-preview-text); }
          .orm-branding-preview-body strong { color: #176b3a; }
          .orm-branding-preview-body button { margin-left: auto; border: 0; border-radius: 6px; padding: 8px 12px; background: var(--orm-preview-primary); color: #fff; }
          .orm-branding-preview-footer { display: flex; justify-content: space-between; gap: 12px; margin-top: 14px; padding: 12px 10px; border-radius: 7px; background: var(--orm-preview-surface); color: var(--orm-preview-text); font-size: 12px; }
          .orm-branding-preview-footer a { color: var(--orm-preview-secondary); }
          #orm-branding-logo { display: block; margin: 8px 0; }
        </style>
        <h3>Package-specific rule</h3>
        <p>Use the exact package name from cPanel. A package-specific rule replaces the default values for that package.</p>
        <form method="post">
          <input type="hidden" name="orm_action" value="provider.policy.update">
          <input type="hidden" name="provider_rule_action" value="save-package">
          <input type="hidden" name="provider_mode" value="<?= htmlspecialchars($providerPolicy['mode'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
          <input type="hidden" name="default_memory_mib" value="<?= (int) $providerPolicy['default']['max_memory_mib'] ?>">
          <input type="hidden" name="default_backup_retention" value="<?= (int) $providerPolicy['default']['backup_retention'] ?>">
          <?php if ($providerPolicy['default']['enabled']): ?><input type="hidden" name="default_enabled" value="1"><?php endif; ?>
          <label for="orm-provider-package">cPanel package</label>
          <input id="orm-provider-package" name="package_name" type="text" maxlength="64" pattern="[A-Za-z0-9_.-]+" required>
          <label><input type="checkbox" name="package_enabled" value="1" checked> Allow new instances for this package</label>
          <label><input type="checkbox" name="package_auto_provision" value="1"> Automatically provision a Generic Redis/Valkey instance for newly created accounts in this package</label>
          <label for="orm-provider-package-memory">Memory ceiling (MiB)</label>
          <input id="orm-provider-package-memory" name="package_memory_mib" type="number" min="8" max="64" step="1" required value="64">
          <label for="orm-provider-package-retention">Snapshot retention</label>
          <input id="orm-provider-package-retention" name="package_backup_retention" type="number" min="2" max="3" step="1" required value="3">
          <label for="orm-provider-package-clients">Maximum clients (10–100)</label>
          <input id="orm-provider-package-clients" name="package_max_clients" type="number" min="10" max="100" step="1" required value="100">
          <label for="orm-provider-package-databases">Maximum databases (1–16)</label>
          <input id="orm-provider-package-databases" name="package_max_databases" type="number" min="1" max="16" step="1" required value="16">
          <button type="submit">Save package rule</button>
        </form>
        <?php if ($providerPolicy['packages'] !== []): ?>
          <h3>Configured package rules</h3>
          <table>
            <thead><tr><th scope="col">Package</th><th scope="col">New instances</th><th scope="col">Auto-provision</th><th scope="col">Memory ceiling</th><th scope="col">Snapshot retention</th><th scope="col">Client ceiling</th><th scope="col">Database ceiling</th><th scope="col">Action</th></tr></thead>
            <tbody>
              <?php foreach ($providerPolicy['packages'] as $packageName => $limits): ?>
                <tr>
                  <th scope="row"><?= htmlspecialchars($packageName, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></th>
                  <td><?= $limits['enabled'] ? 'Allowed' : 'Disabled' ?></td>
                  <td><?= $limits['auto_provision'] ? 'Enabled' : 'Off' ?></td>
                  <td><?= (int) $limits['max_memory_mib'] ?> MiB</td>
                  <td><?= (int) $limits['backup_retention'] ?></td>
                  <td><?= (int) $limits['max_clients'] ?></td>
                  <td><?= (int) $limits['max_databases'] ?></td>
                  <td>
                    <form method="post">
                      <input type="hidden" name="orm_action" value="provider.policy.update">
                      <input type="hidden" name="provider_rule_action" value="remove-package">
                      <input type="hidden" name="provider_mode" value="<?= htmlspecialchars($providerPolicy['mode'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                      <input type="hidden" name="package_name" value="<?= htmlspecialchars($packageName, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                      <input type="hidden" name="default_memory_mib" value="<?= (int) $providerPolicy['default']['max_memory_mib'] ?>">
                      <input type="hidden" name="default_backup_retention" value="<?= (int) $providerPolicy['default']['backup_retention'] ?>">
                      <?php if ($providerPolicy['default']['enabled']): ?><input type="hidden" name="default_enabled" value="1"><?php endif; ?>
                      <button type="submit">Remove rule</button>
                    </form>
                  </td>
                </tr>
              <?php endforeach; ?>
            </tbody>
          </table>
        <?php else: ?>
          <p>No package-specific rules are configured.</p>
        <?php endif; ?>
        <h3>Reseller quotas</h3>
        <p>Set maximum configured instances and aggregate configured memory for a trusted cPanel <code>OWNER</code>. Stopped instances count. Enter <code>0</code> for no cap. Quotas apply to new provisioning only; existing accounts remain unchanged.</p>
        <form method="post">
          <input type="hidden" name="orm_action" value="provider.policy.update">
          <input type="hidden" name="provider_rule_action" value="save-reseller">
          <input type="hidden" name="provider_mode" value="<?= htmlspecialchars($providerPolicy['mode'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
          <input type="hidden" name="default_memory_mib" value="<?= (int) $providerPolicy['default']['max_memory_mib'] ?>">
          <input type="hidden" name="default_backup_retention" value="<?= (int) $providerPolicy['default']['backup_retention'] ?>">
          <?php if ($providerPolicy['default']['enabled']): ?><input type="hidden" name="default_enabled" value="1"><?php endif; ?>
          <label for="orm-provider-reseller-owner">Trusted reseller OWNER name</label>
          <input id="orm-provider-reseller-owner" name="reseller_owner" type="text" maxlength="16" pattern="[A-Za-z0-9_-]{1,16}" autocomplete="off" required>
          <label for="orm-provider-reseller-instances">Maximum configured instances</label>
          <input id="orm-provider-reseller-instances" name="reseller_max_instances" type="number" min="0" max="100000" step="1" required value="0">
          <label for="orm-provider-reseller-memory">Maximum aggregate memory (MiB)</label>
          <input id="orm-provider-reseller-memory" name="reseller_max_memory_mib" type="number" min="0" max="1000000" step="1" required value="0">
          <button type="submit">Save reseller quota</button>
        </form>
        <?php if (!is_array($resellerSummary) || ($resellerSummary['success'] ?? false) !== true): ?>
          <p role="status">Current reseller usage is unavailable. Quota changes still apply only when the broker can verify usage safely.</p>
        <?php elseif ($resellerSummary['resellers'] === []): ?>
          <p>No managed reseller accounts or reseller quota rules are currently present.</p>
        <?php else: ?>
          <table>
            <thead><tr><th scope="col">Reseller OWNER</th><th scope="col">Configured instances</th><th scope="col">Active instances</th><th scope="col">Memory in use</th><th scope="col">Instance cap</th><th scope="col">Memory cap</th><th scope="col">Action</th></tr></thead>
            <tbody>
              <?php foreach ($resellerSummary['resellers'] as $reseller): ?>
                <tr>
                  <th scope="row"><code><?= htmlspecialchars($reseller['owner'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code></th>
                  <td><?= (int) $reseller['account_count'] ?></td>
                  <td><?= (int) $reseller['active_instances'] ?></td>
                  <td><?= (int) $reseller['memory_mib'] ?> MiB</td>
                  <td><?= (int) $reseller['max_instances'] === 0 ? 'Unlimited' : (int) $reseller['max_instances'] ?></td>
                  <td><?= (int) $reseller['max_memory_mib'] === 0 ? 'Unlimited' : (int) $reseller['max_memory_mib'] . ' MiB' ?></td>
                  <td>
                    <?php if (isset($providerPolicy['resellers'][$reseller['owner']])): ?>
                      <form method="post">
                        <input type="hidden" name="orm_action" value="provider.policy.update">
                        <input type="hidden" name="provider_rule_action" value="remove-reseller">
                        <input type="hidden" name="provider_mode" value="<?= htmlspecialchars($providerPolicy['mode'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                        <input type="hidden" name="reseller_owner" value="<?= htmlspecialchars($reseller['owner'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
                        <input type="hidden" name="default_memory_mib" value="<?= (int) $providerPolicy['default']['max_memory_mib'] ?>">
                        <input type="hidden" name="default_backup_retention" value="<?= (int) $providerPolicy['default']['backup_retention'] ?>">
                        <?php if ($providerPolicy['default']['enabled']): ?><input type="hidden" name="default_enabled" value="1"><?php endif; ?>
                        <button type="submit">Remove quota</button>
                      </form>
                    <?php else: ?>
                      <span>—</span>
                    <?php endif; ?>
                  </td>
                </tr>
              <?php endforeach; ?>
            </tbody>
          </table>
        <?php endif; ?>
        <p>Provider policy is stored in a private root-owned file. Changes are recorded in the server log. Reseller identity and usage come from trusted account records and root-owned instance manifests; no account list or provider limits are sent to cPanel users.</p>
      <?php endif; ?>
    </section>
    <section aria-labelledby="orm-audit-title">
      <h2 id="orm-audit-title">ORM audit log</h2>
      <p>Search retained, recognized ORM events from the host journal. Filters and exports are limited to seven UTC days. An empty result does not prove that no activity occurred.</p>
      <?php if ($auditMessage !== null): ?><p role="alert"><?= htmlspecialchars($auditMessage, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></p><?php endif; ?>
      <form method="post">
        <input type="hidden" name="orm_audit_action" value="search">
        <label for="orm-audit-from">From (UTC)</label>
        <input id="orm-audit-from" name="audit_from" type="date" value="<?= htmlspecialchars($auditForm['from'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>" required>
        <label for="orm-audit-to">Through (UTC)</label>
        <input id="orm-audit-to" name="audit_to" type="date" value="<?= htmlspecialchars($auditForm['to'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>" required>
        <label for="orm-audit-account">Account</label>
        <input id="orm-audit-account" name="audit_account" type="text" maxlength="16" pattern="[A-Za-z0-9_-]{1,16}" value="<?= htmlspecialchars($auditForm['account'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>" placeholder="Any account or global">
        <label for="orm-audit-action">Action</label>
        <select id="orm-audit-action" name="audit_action">
          <option value="">All actions</option>
          <?php foreach (['start','stop','restart','instance.provision','instance.configure','instance.start','instance.stop','instance.restart','backup.create','backup.restore','migration.to-valkey','migration.preflight','cli.execute','diagnostics.read','diagnostics.ping','diagnostics.info_server','diagnostics.info_memory','diagnostics.info_clients','diagnostics.info_stats','diagnostics.info_commandstats','diagnostics.slowlog','diagnostics.dbsize','diagnostics.export','maintenance.scan','recovery.scan','recovery.start','recovery.config_rebuild','recovery.config_reset','recovery.ownership_fix','auth.rotate','auth.disable','provider.default','provider.package.save','provider.package.remove','provider.reseller.save','provider.reseller.remove','provider.branding.save','backend.select','policy.violation','security.report','security.thresholds.update','update.discovery','update.preview','update.apply','update.status.reconcile'] as $action): ?>
            <option value="<?= htmlspecialchars($action, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>"<?= $auditForm['action'] === $action ? ' selected' : '' ?>><?= htmlspecialchars($action, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></option>
          <?php endforeach; ?>
        </select>
        <label for="orm-audit-result">Result</label>
        <input id="orm-audit-result" name="audit_result" type="text" maxlength="48" pattern="[a-z][a-z0-9_-]{0,47}" value="<?= htmlspecialchars($auditForm['result'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>" placeholder="Any result">
        <button type="submit">Search audit log</button>
      </form>
      <?php if (is_array($auditResult) && ($auditResult['success'] ?? false) === true): ?>
        <p role="status"><?= (int) $auditResult['record_count'] ?> records in range<?= $auditResult['partial'] ? '; coverage is partial' : '' ?>.</p>
        <ul>
          <?php foreach ($auditResult['sources'] as $source): ?>
            <li><code><?= htmlspecialchars($source['identifier'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code>: <?= htmlspecialchars($source['status'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>; <?= (int) $source['parsed_events'] ?> recognized events; <?= (int) $source['unrecognized_rows'] ?> unrecognized rows<?= $source['reason'] !== null ? '; ' . htmlspecialchars($source['reason'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') : '' ?>.</li>
          <?php endforeach; ?>
        </ul>
        <?php if ($auditResult['partial']): ?><p role="alert">Some source data was unavailable, truncated, or unrecognized. Treat these results as incomplete.</p><?php endif; ?>
        <form method="post">
          <input type="hidden" name="orm_audit_action" value="export">
          <input type="hidden" name="audit_from" value="<?= htmlspecialchars($auditForm['from'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
          <input type="hidden" name="audit_to" value="<?= htmlspecialchars($auditForm['to'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
          <input type="hidden" name="audit_account" value="<?= htmlspecialchars($auditForm['account'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
          <input type="hidden" name="audit_action" value="<?= htmlspecialchars($auditForm['action'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
          <input type="hidden" name="audit_result" value="<?= htmlspecialchars($auditForm['result'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
          <button type="submit">Download normalized JSON</button>
        </form>
        <?php $auditRows = array_slice($auditResult['records'], $auditPage * 50, 50); ?>
        <?php if ($auditRows === []): ?>
          <p>No retained recognized ORM events match these filters.</p>
        <?php else: ?>
          <table>
            <thead><tr><th scope="col">Time (UTC)</th><th scope="col">Source</th><th scope="col">Actor UID</th><th scope="col">Account</th><th scope="col">Action</th><th scope="col">Result</th><th scope="col">State</th></tr></thead>
            <tbody>
              <?php foreach ($auditRows as $event): ?>
                <tr>
                  <td><time datetime="<?= htmlspecialchars($event['timestamp_utc'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>"><?= htmlspecialchars($event['timestamp_utc'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></time></td>
                  <td><code><?= htmlspecialchars($event['source'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code></td>
                  <td><?= htmlspecialchars($event['actor'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></td>
                  <td><?= htmlspecialchars($event['account'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></td>
                  <td><code><?= htmlspecialchars($event['action'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></code></td>
                  <td><?= htmlspecialchars($event['result'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></td>
                  <td><?= htmlspecialchars($event['state'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?></td>
                </tr>
              <?php endforeach; ?>
            </tbody>
          </table>
          <?php if ($auditPage > 0 || count($auditResult['records']) > ($auditPage + 1) * 50): ?>
            <form method="post">
              <input type="hidden" name="orm_audit_action" value="search">
              <input type="hidden" name="audit_from" value="<?= htmlspecialchars($auditForm['from'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
              <input type="hidden" name="audit_to" value="<?= htmlspecialchars($auditForm['to'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
              <input type="hidden" name="audit_account" value="<?= htmlspecialchars($auditForm['account'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
              <input type="hidden" name="audit_action" value="<?= htmlspecialchars($auditForm['action'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
              <input type="hidden" name="audit_result" value="<?= htmlspecialchars($auditForm['result'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') ?>">
              <button name="audit_page" value="<?= max(0, $auditPage - 1) ?>"<?= $auditPage === 0 ? ' disabled' : '' ?>>Previous</button>
              <span>Page <?= $auditPage + 1 ?> of <?= max(1, (int) ceil(count($auditResult['records']) / 50)) ?></span>
              <button name="audit_page" value="<?= $auditPage + 1 ?>"<?= count($auditResult['records']) <= ($auditPage + 1) * 50 ? ' disabled' : '' ?>>Next</button>
            </form>
          <?php endif; ?>
        <?php endif; ?>
        <h3>Coverage and retention</h3>
        <p>Recognized events from <code>orm-broker</code>, <code>orm-whm</code>, and the protected updater audit file are shown. ORM-managed cPanel provisioning, configuration, start, and stop requests are included from the version that introduced account-operation auditing; signed updater outcomes are normalized to omit release versions, artifact digests, transaction IDs, and other private metadata. cPanel EA Podman commands and other host activity are not included. Host journal retention and forwarding determine how far back journal records exist. Raw messages, command output, Redis keys/values, passwords, host paths, and other journal identifiers are never shown or exported.</p>
      <?php endif; ?>
    </section>
  <?php endif; ?>
</main>
<?php WHM::footer(); ?>
