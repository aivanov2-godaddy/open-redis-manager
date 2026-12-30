<?php
declare(strict_types=1);

namespace Orm\Update;

use Orm\Security\SessionRequestGuard;


/** Root-only durable queue and sanitized status API for signed WHM updates. */
final class ReleaseApplyJob
{
    private const STATE_ROOT = '/var/cpanel/orm/updates';
    private const JOB_ROOT = self::STATE_ROOT . '/jobs';
    private const INSTALL_MANIFEST = '/usr/local/cpanel/3rdparty/orm/install-manifest';
    private const MAINTENANCE_FILES = [
        'release_maintenance_shell' => ['/usr/local/cpanel/3rdparty/orm/packaging/maintain-release.sh', '755'],
        'release_maintenance_coordinator' => ['/usr/local/cpanel/3rdparty/orm/bin/orm-maintenance-coordinator.pl', '755'],
        'release_maintenance_journal' => ['/usr/local/cpanel/3rdparty/orm/bin/orm-maintenance-journal.pl', '755'],
        'release_maintenance_recovery' => ['/usr/local/cpanel/3rdparty/orm/bin/orm-maintenance-recovery.pl', '755'],
        'release_recover_maintenance' => ['/usr/local/cpanel/3rdparty/orm/packaging/recover-maintenance.sh', '755'],
    ];
    private const LOCK_PATH = self::JOB_ROOT . '/queue.lock';
    private const WORKER = '/usr/local/cpanel/3rdparty/orm/bin/orm-update-worker.pl';
    private const MAX_RECORD_BYTES = 8192;
    private const MAX_OUTPUT_BYTES = 4096;
    private const MAX_SYSTEMD_OUTPUT_BYTES = 65536;
    private const MAX_JOB_RECORDS = 100;

    /**
     * Hold the existing queue lock while publishing a candidate. The caller
     * must release the returned handle. Never creates or changes a job record.
     * @return resource|false
     */
    public static function acquireIdlePromotionQueueLock()
    {
        if (PHP_SAPI !== 'cli' || !function_exists('posix_geteuid') || posix_geteuid() !== 0
            || !self::prepareDirectories()) {
            return false;
        }
        $lock = self::openQueueLock(true);
        if (!is_resource($lock)) {
            return false;
        }
        foreach (self::listJobs() as $job) {
            if (in_array($job['state'] ?? 'invalid', ['invalid', 'queued', 'running', 'recovery_required'], true)) {
                fclose($lock);
                return false;
            }
        }
        return $lock;
    }

    /** @param array<string,mixed> $preview */
    public static function previewRequiresMaintenance(array $preview): bool
    {
        $actions = $preview['fileActions'] ?? null;
        if (!is_array($actions) || count($actions) > ReleasePreview::MAX_FILE_ACTIONS) {
            return true;
        }
        foreach ($actions as $action) {
            if (!is_array($action) || !is_string($action['key'] ?? null)
                || !preg_match('/\A[a-z_]{1,64}\z/D', $action['key'])
                || !is_string($action['action'] ?? null)
                || !is_string($action['target'] ?? null) || !self::isSafeTarget($action['target'])) {
                return true;
            }
            $key = $action['key'];
            $changed = !in_array($action['action'], ['unchanged', 'adopt'], true);
            if ($changed && (str_starts_with($key, 'broker_') || str_starts_with($key, 'native_install_')
                || in_array($key, ['fleet_backup_step_bin', 'instance_unit', 'metrics_service', 'metrics_timer'], true)
                || self::targetRequiresMaintenance($action['target']))) {
                return true;
            }
        }
        return false;
    }

    /** @param array<string,mixed> $preview @return array{required:bool,ready:bool,state:string,message:string} */
    public static function maintenancePreflight(array $preview, ?callable $runner = null): array
    {
        if (!self::previewIsConflictFree($preview)) {
            return [
                'required' => false,
                'ready' => false,
                'state' => 'invalid',
                'message' => 'A valid, conflict-free preview is required before checking maintenance readiness.',
            ];
        }
        // The coordinator also requires a window for an enabled or active fleet
        // timer, even when the signed plan changes only display files.
        $fleetTimer = self::fleetTimerMaintenanceState($runner);
        if ($fleetTimer === 'unavailable') {
            return [
                'required' => true,
                'ready' => false,
                'state' => 'unavailable',
                'message' => 'ORM could not verify the fleet timer state. The update was not queued.',
            ];
        }
        if (!self::previewRequiresMaintenance($preview) && $fleetTimer === 'not_required') {
            return [
                'required' => false,
                'ready' => true,
                'state' => 'not_required',
                'message' => 'The file plan and fleet timer state do not require a maintenance window.',
            ];
        }

        if ($runner === null && !self::maintenanceCoordinatorReady()) {
            return [
                'required' => true,
                'ready' => false,
                'state' => 'coordinator_unavailable',
                'message' => 'This installation does not yet have the verified maintenance coordinator. Apply the reviewed bootstrap release through the documented root-only procedure before queueing changes that require maintenance.',
            ];
        }

        $state = self::brokerServiceState($runner);
        if ($state === 'inactive') {
            $systemdState = self::maintenanceSystemdState($runner);
            if ($systemdState !== 'idle') {
                return [
                    'required' => true,
                    'ready' => false,
                    'state' => $systemdState,
                    'message' => $systemdState === 'busy'
                        ? 'ORM systemd jobs or transitional units are still present. Wait for them to settle and run a fresh preview.'
                        : 'ORM could not verify systemd jobs and transitional units. The update was not queued.',
                ];
            }
            return [
                'required' => true,
                'ready' => true,
                'state' => $state,
                'message' => 'The broker is inactive and no ORM systemd jobs or transitions were observed. The update worker will check again before applying.',
            ];
        }
        if ($state === 'active') {
            return [
                'required' => true,
                'ready' => true,
                'state' => $state,
                'message' => 'The broker is active. The installed coordinator will close new admissions, drain current work, stop active ORM timers and any services required by the signed change, and restore their original state. It will recheck the signed plan before making changes.',
            ];
        }
        return [
            'required' => true,
            'ready' => false,
            'state' => $state,
            'message' => 'ORM could not verify that the broker is safely inactive. The update was not queued and service state was not changed. Check the broker state and systemd access, then run a fresh preview.',
        ];
    }

    /** @param array<string,mixed> $preview @param array<string,mixed> $request @return array<string,mixed> */
    public static function submit(
        string $authenticatedUser,
        array $server,
        array $request,
        array $preview,
        ?callable $runner = null,
        ?callable $auditLogger = null
    ): array {
        if (!self::authorized($authenticatedUser, $server)) {
            return ['ok' => false, 'message' => 'Only root may start a signed update through the WHM session.'];
        }
        if (!self::submissionMatchesPreview($request, $preview)) {
            return ['ok' => false, 'message' => 'The confirmation does not match a current, conflict-free signed preview. Verify the staged release again.'];
        }
        if (!self::prepareDirectories()) {
            return ['ok' => false, 'message' => 'The protected update job directory is unavailable or unsafe.'];
        }
        if (($runner === null && (!is_file('/usr/bin/timeout') || !is_executable('/usr/bin/timeout')
            || !is_file('/usr/bin/systemd-run') || !is_executable('/usr/bin/systemd-run')
            || !is_file('/usr/bin/perl') || !is_executable('/usr/bin/perl')))
            || !self::protectedFile(self::WORKER)) {
            return ['ok' => false, 'message' => 'This host is missing the installed asynchronous update toolchain.'];
        }

        $lock = self::openQueueLock();
        if (!is_resource($lock)) {
            return ['ok' => false, 'message' => 'The update queue could not be locked safely.'];
        }
        try {
            $jobs = self::listJobs();
            foreach ($jobs as $job) {
                if (($job['state'] ?? null) === 'invalid') {
                    return ['ok' => false, 'message' => 'The update queue contains an invalid or unsafe job record.'];
                }
            }
            if (!self::pruneJobHistory($jobs)) {
                return ['ok' => false, 'message' => 'The protected update history is full of active or recovery-required jobs. Review updater state before queueing another release.'];
            }
            foreach (self::listJobs() as $job) {
                if (($job['state'] ?? null) === 'invalid') {
                    return ['ok' => false, 'message' => 'The update queue contains an invalid or unsafe job record.'];
                }
                if (in_array($job['state'], ['queued', 'running', 'recovery_required'], true)) {
                    return [
                        'ok' => false,
                        'jobId' => $job['id'],
                        'candidateVersion' => $job['candidateVersion'],
                        'state' => $job['state'],
                        'message' => 'An update job is already active or needs recovery review. Check its status before starting another update.',
                    ];
                }
            }

            $maintenance = self::maintenancePreflight($preview, $runner);
            if ($maintenance['required'] && !$maintenance['ready']) {
                return [
                    'ok' => false,
                    'requiresMaintenance' => true,
                    'brokerState' => $maintenance['state'],
                    'message' => $maintenance['message'],
                ];
            }

            try {
                $jobId = bin2hex(random_bytes(16));
            } catch (\Throwable) {
                return ['ok' => false, 'message' => 'A secure update job identifier could not be generated.'];
            }
            $record = [
                'schema' => 'orm-update-job-v2',
                'id' => $jobId,
                'state' => 'queued',
                'createdAt' => gmdate('Y-m-d\TH:i:s\Z'),
                'installedVersion' => $preview['installedVersion'],
                'candidateVersion' => $preview['candidateVersion'],
                'artifactSha256' => $preview['release']['artifactSha256'],
                'previewPlanSha256' => self::previewPlanDigest($preview),
            ];
            if (!self::writeRecord($jobId, $record)) {
                return ['ok' => false, 'message' => 'The update job could not be persisted safely.'];
            }

            $unit = 'orm-release-apply-' . $jobId . '.service';
            $argv = [
                '/usr/bin/timeout', '--signal=KILL', '10s', '/usr/bin/systemd-run',
                '--quiet', '--no-block', '--collect', '--unit=' . $unit,
                '/usr/bin/perl', self::WORKER, $jobId,
            ];
            $environment = [
                'HOME' => '/root',
                'LANG' => 'C',
                'LC_ALL' => 'C',
                'PATH' => '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin',
            ];
            try {
                $launched = $runner === null ? self::execute($argv, $environment) : $runner($argv, $environment);
            } catch (\Throwable) {
                $launched = null;
            }
            if (!is_array($launched) || !isset($launched['exit_code'], $launched['stdout'])
                || !is_int($launched['exit_code']) || !is_string($launched['stdout'])
                || strlen($launched['stdout']) > self::MAX_OUTPUT_BYTES) {
                return ['ok' => false, 'jobId' => $jobId, 'message' => 'The update launch could not be confirmed. Check this job status before retrying.'];
            }
            if ($launched['exit_code'] !== 0) {
                return ['ok' => false, 'jobId' => $jobId, 'message' => 'The update worker launch failed or could not be confirmed. Check this job status before retrying.'];
            }
            return [
                'ok' => true,
                'jobId' => $jobId,
                'candidateVersion' => $record['candidateVersion'],
                'state' => 'queued',
                'message' => 'The signed update was queued. You can check its status from this page.',
            ];
        } finally {
            flock($lock, LOCK_UN);
            fclose($lock);
        }
    }

    /** @param array<string,mixed> $request @return array<string,mixed> */
    public static function status(
        string $authenticatedUser,
        array $server,
        array $request,
        ?callable $runner = null,
        ?callable $auditLogger = null
    ): array
    {
        if (!self::authorized($authenticatedUser, $server)) {
            return ['ok' => false, 'message' => 'Only root may view signed update status through the WHM session.'];
        }
        $jobId = $request['job_id'] ?? null;
        if (!is_string($jobId) || !preg_match('/\A[a-f0-9]{32}\z/D', $jobId)) {
            return ['ok' => false, 'message' => 'The update job identifier is invalid.'];
        }
        foreach (['/', '/var', '/var/cpanel', '/var/cpanel/orm', self::STATE_ROOT, self::JOB_ROOT] as $directory) {
            $requiredMode = in_array($directory, [self::STATE_ROOT, self::JOB_ROOT], true) ? 0700 : null;
            if (!self::protectedDirectory($directory, $requiredMode)) {
                return ['ok' => false, 'message' => 'The protected update job directory is unavailable or unsafe.'];
            }
        }
        $lock = self::openQueueLock();
        if (!is_resource($lock)) {
            return ['ok' => false, 'message' => 'The update queue could not be locked safely.'];
        }
        try {
            $record = self::readRecord($jobId);
        } finally {
            flock($lock, LOCK_UN);
            fclose($lock);
        }
        if ($record === null) {
            return ['ok' => false, 'message' => 'That update job is unavailable.'];
        }

        $reconciled = false;
        $auditWarning = false;
        $reconciliationWarning = false;
        if ($record['state'] === 'recovery_required') {
            $terminalState = self::verifiedRecoveryOutcome($record, $runner);
            if ($terminalState !== null) {
                $reconcileLock = self::openQueueLock();
                if (is_resource($reconcileLock)) {
                    try {
                        $current = self::readRecord($jobId);
                        if ($current === null) {
                            return ['ok' => false, 'message' => 'That update job is unavailable.'];
                        }
                        if ($current['state'] === 'recovery_required' && self::sameRecordSnapshot($record, $current)) {
                            $current['state'] = $terminalState;
                            $current['finishedAt'] = gmdate('Y-m-d\TH:i:s\Z');
                            if (self::writeRecord($jobId, $current)) {
                                $record = $current;
                                $reconciled = true;
                            } else {
                                $record = self::readRecord($jobId) ?? $current;
                                $reconciliationWarning = true;
                            }
                        } else {
                            $record = $current;
                        }
                    } finally {
                        flock($reconcileLock, LOCK_UN);
                        fclose($reconcileLock);
                    }
                } else {
                    $reconciliationWarning = true;
                }

                if ($reconciled) {
                    try {
                        $auditWarning = $auditLogger !== null
                            ? $auditLogger($terminalState) !== true
                            : (!class_exists(\Orm\Security\WhmAuditEventWriter::class)
                                || !\Orm\Security\WhmAuditEventWriter::updateStatusReconciled($terminalState));
                    } catch (\Throwable) {
                        $auditWarning = true;
                    }
                }
            }
        }

        $result = [
            'ok' => true,
            'jobId' => $record['id'],
            'state' => $record['state'],
            'candidateVersion' => $record['candidateVersion'],
            'createdAt' => $record['createdAt'],
            'startedAt' => $record['startedAt'] ?? null,
            'finishedAt' => $record['finishedAt'] ?? null,
        ];
        if ($reconciled) {
            $result['reconciled'] = true;
            $result['message'] = $terminalState === 'succeeded'
                ? 'The candidate release and restored service state were verified; the update history was reconciled without retrying.'
                : 'The original release and restored service state were verified after rollback; the update history was reconciled as failed.';
        } elseif ($record['state'] === 'recovery_required') {
            $result['message'] = 'Maintenance recovery is not fully verified for this job. The recovery-required record remains and new update jobs stay blocked.';
        }
        if ($auditWarning) {
            $result['auditWarning'] = true;
        }
        if ($reconciliationWarning) {
            $result['message'] = 'The verified recovery result could not be saved to the protected job history. The record remains unresolved.';
        }
        return $result;
    }

    /** @param array<string,mixed> $record */
    private static function verifiedRecoveryOutcome(array $record, ?callable $runner): ?string
    {
        if (($record['schema'] ?? null) !== 'orm-update-job-v2'
            || ($record['state'] ?? null) !== 'recovery_required'
            || !is_string($record['previewPlanSha256'] ?? null)
            || !preg_match('/\A[a-f0-9]{64}\z/D', $record['previewPlanSha256'])
            || ($runner === null && !self::protectedFile(self::MAINTENANCE_FILES['release_maintenance_recovery'][0]))) {
            return null;
        }
        $argv = ['/usr/bin/timeout', '--signal=TERM', '--kill-after=2s', '20s', '/usr/bin/perl',
            self::MAINTENANCE_FILES['release_maintenance_recovery'][0], '--verify-complete', $record['id'],
            $record['installedVersion'], $record['candidateVersion'], $record['artifactSha256'], $record['previewPlanSha256']];
        $environment = ['HOME' => '/root', 'LANG' => 'C', 'LC_ALL' => 'C', 'PATH' => '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'];
        try {
            $result = $runner === null ? self::execute($argv, $environment, 256) : $runner($argv, $environment);
        } catch (\Throwable) {
            return null;
        }
        if (!is_array($result) || ($result['exit_code'] ?? null) !== 0
            || !is_string($result['stdout'] ?? null) || strlen($result['stdout']) > 256) {
            return null;
        }
        return match ($result['stdout']) {
            "success\n" => 'succeeded',
            "rolled_back\n" => 'failed',
            default => null,
        };
    }

    /** @param array<string,mixed> $expected @param array<string,mixed> $actual */
    private static function sameRecordSnapshot(array $expected, array $actual): bool
    {
        foreach (['schema', 'id', 'state', 'createdAt', 'startedAt', 'finishedAt', 'installedVersion',
            'candidateVersion', 'artifactSha256', 'previewPlanSha256'] as $field) {
            if (($expected[$field] ?? null) !== ($actual[$field] ?? null)) {
                return false;
            }
        }
        return true;
    }

    /** @param array<string,mixed> $request @param array<string,mixed> $preview */
    public static function submissionMatchesPreview(array $request, array $preview): bool
    {
        if (($preview['ok'] ?? null) !== true
            || !self::previewIsConflictFree($preview)
            || !in_array($request['confirm_update'] ?? null, ['1', 1, true], true)
            || !is_string($request['candidate_version'] ?? null)
            || strlen($request['candidate_version']) > 128
            || !is_string($request['artifact_sha256'] ?? null)
            || !preg_match('/\A[a-f0-9]{64}\z/D', $request['artifact_sha256'])
            || !is_string($request['preview_plan_sha256'] ?? null)
            || !preg_match('/\A[a-f0-9]{64}\z/D', $request['preview_plan_sha256'])) {
            return false;
        }
        $planDigest = self::previewPlanDigest($preview);
        return is_string($planDigest)
            && hash_equals($preview['candidateVersion'], $request['candidate_version'])
            && hash_equals($preview['release']['artifactSha256'], $request['artifact_sha256'])
            && hash_equals($planDigest, $request['preview_plan_sha256']);
    }

    /** @param array<string,mixed> $preview */
    public static function previewPlanDigest(array $preview): ?string
    {
        if (($preview['ok'] ?? null) !== true || !self::previewIsConflictFree($preview)
            || !is_array($preview['release'] ?? null)) {
            return null;
        }
        $plan = $preview['previewPlan'] ?? [
            'installedVersion' => $preview['installedVersion'],
            'candidateVersion' => $preview['candidateVersion'],
            'release' => $preview['release'],
            'summary' => $preview['summary'],
            'fileActions' => $preview['fileActions'],
        ];
        if (array_key_exists('previewPlan', $preview)) {
            if (!is_array($plan) || ($plan['installedVersion'] ?? null) !== $preview['installedVersion']
                || ($plan['candidateVersion'] ?? null) !== $preview['candidateVersion']
                || !is_array($plan['release'] ?? null) || !is_array($plan['summary'] ?? null)
                || !is_array($plan['fileActions'] ?? null)
                || ($plan['summary'] ?? null) !== $preview['summary']) {
                return null;
            }
            $release = $plan['release'];
            $projectedRelease = [
                'channel' => $release['channel'] ?? null,
                'stateMigrations' => $release['stateMigrations'] ?? null,
                'sourceCommit' => $release['sourceCommit'] ?? null,
                'keyId' => $release['keyId'] ?? null,
                'artifactSha256' => $release['artifactSha256'] ?? null,
            ];
            if ($projectedRelease !== $preview['release'] || !is_string($release['artifactSha256'] ?? null)
                || !hash_equals($release['artifactSha256'], $preview['release']['artifactSha256'])) {
                return null;
            }
            $projectedActions = [];
            foreach ($plan['fileActions'] as $action) {
                if (!is_array($action) || !is_string($action['key'] ?? null)
                    || !is_string($action['action'] ?? null) || !is_string($action['target'] ?? null)) {
                    return null;
                }
                $projectedActions[] = [
                    'key' => $action['key'],
                    'action' => $action['action'],
                    'target' => $action['target'],
                    'requiresReview' => ($action['requiresReview'] ?? false) === true,
                    'observedSha256' => ($action['action'] ?? null) === 'normalize' ? ($action['observedSha256'] ?? null) : null,
                ];
            }
            if ($projectedActions !== $preview['fileActions']) {
                return null;
            }
        } elseif (isset($preview['previewPlanSha256'])) {
            return null;
        }
        $canonicalize = static function (mixed $value) use (&$canonicalize): mixed {
            if (!is_array($value)) {
                return $value;
            }
            if (array_is_list($value)) {
                return array_map($canonicalize, $value);
            }
            ksort($value, SORT_STRING);
            foreach ($value as $key => $entry) {
                $value[$key] = $canonicalize($entry);
            }
            return $value;
        };
        try {
            $encoded = json_encode($canonicalize($plan), JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE | JSON_THROW_ON_ERROR);
            $digest = hash('sha256', $encoded);
            if (isset($preview['previewPlanSha256'])
                && (!is_string($preview['previewPlanSha256']) || !hash_equals($digest, $preview['previewPlanSha256']))) {
                return null;
            }
            return $digest;
        } catch (\Throwable) {
            return null;
        }
    }

    /** @param array<string,mixed> $preview */
    public static function previewIsConflictFree(array $preview): bool
    {
        if (($preview['ok'] ?? null) !== true || !is_array($preview['summary'] ?? null)
            || !is_array($preview['release'] ?? null)
            || !is_string($preview['installedVersion'] ?? null)
            || !is_string($preview['candidateVersion'] ?? null)
            || !self::isVersion($preview['installedVersion'] ?? null)
            || !self::isVersion($preview['candidateVersion'] ?? null)
            || !is_string($preview['release']['artifactSha256'] ?? null)
            || !preg_match('/\A[a-f0-9]{64}\z/D', $preview['release']['artifactSha256'])
            || !is_array($preview['fileActions'] ?? null) || count($preview['fileActions']) > ReleasePreview::MAX_FILE_ACTIONS) {
            return false;
        }
        foreach (['add', 'adopt', 'normalize', 'replace', 'unchanged', 'move', 'conflict', 'retire'] as $field) {
            if (!is_int($preview['summary'][$field] ?? null) || $preview['summary'][$field] < 0) {
                return false;
            }
        }
        foreach (['move', 'conflict', 'retire'] as $blocked) {
            if (($preview['summary'][$blocked] ?? null) !== 0) {
                return false;
            }
        }
        foreach ($preview['fileActions'] as $action) {
            if (!is_array($action) || !in_array($action['action'] ?? null, ['add', 'adopt', 'normalize', 'replace', 'unchanged'], true)
                || !is_string($action['key'] ?? null) || !preg_match('/\A[a-z_]{1,64}\z/D', $action['key'])
                || !is_string($action['target'] ?? null) || !self::isSafeTarget($action['target'])
                || (in_array(($action['action'] ?? null), ['adopt', 'normalize'], true) && ($action['requiresReview'] ?? null) !== true)) {
                return false;
            }
        }
        return true;
    }

    /** @return array<string,mixed>|null */
    public static function normalizeRecord(mixed $record, string $expectedId): ?array
    {
        if (!is_array($record) || array_is_list($record)
            || !in_array($record['schema'] ?? null, ['orm-update-job-v1', 'orm-update-job-v2'], true)
            || ($record['id'] ?? null) !== $expectedId
            || !in_array($record['state'] ?? null, ['queued', 'running', 'succeeded', 'failed', 'recovery_required', 'interrupted'], true)
            || !self::isVersion($record['installedVersion'] ?? null)
            || !self::isVersion($record['candidateVersion'] ?? null)
            || !is_string($record['artifactSha256'] ?? null)
            || !preg_match('/\A[a-f0-9]{64}\z/D', $record['artifactSha256'])
            || !self::isTimestamp($record['createdAt'] ?? null)
            || (isset($record['startedAt']) && !self::isTimestamp($record['startedAt']))
            || (isset($record['finishedAt']) && !self::isTimestamp($record['finishedAt']))) {
            return null;
        }
        $allowed = ['schema', 'id', 'state', 'createdAt', 'startedAt', 'finishedAt', 'installedVersion', 'candidateVersion', 'artifactSha256'];
        if ($record['schema'] === 'orm-update-job-v2') {
            if (!is_string($record['previewPlanSha256'] ?? null)
                || !preg_match('/\A[a-f0-9]{64}\z/D', $record['previewPlanSha256'])) {
                return null;
            }
            $allowed[] = 'previewPlanSha256';
        }
        if (array_diff(array_keys($record), $allowed) !== []) {
            return null;
        }
        return $record;
    }

    private static function maintenanceCoordinatorReady(): bool
    {
        $manifestStat = @lstat(self::INSTALL_MANIFEST);
        if (!is_array($manifestStat) || (($manifestStat['mode'] & 0170000) !== 0100000)
            || $manifestStat['uid'] !== 0 || $manifestStat['nlink'] !== 1
            || ($manifestStat['mode'] & 0777) !== 0600 || $manifestStat['size'] > 1048576) {
            return false;
        }
        $manifest = @fopen(self::INSTALL_MANIFEST, 'rb');
        if (!is_resource($manifest)) {
            return false;
        }
        $opened = fstat($manifest);
        $contents = stream_get_contents($manifest, 1048577);
        fclose($manifest);
        if (!is_array($opened) || $opened['dev'] !== $manifestStat['dev'] || $opened['ino'] !== $manifestStat['ino']
            || !is_string($contents) || strlen($contents) > 1048576) {
            return false;
        }
        $lines = explode("\n", rtrim($contents, "\r\n"));
        if (count($lines) < 3 || $lines[0] !== 'orm-install-manifest-v3'
            || preg_match('/\Aversion\|(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?\z/D', $lines[1]) !== 1) {
            return false;
        }
        $records = [];
        $targets = [];
        foreach (array_slice($lines, 2) as $line) {
            $fields = explode('|', $line);
            if (count($fields) !== 4 || !preg_match('/\A[a-z_]+\z/D', $fields[0])
                || !in_array($fields[1], ['600', '644', '755'], true)
                || !preg_match('/\A[a-f0-9]{64}\z/D', $fields[2])
                || !self::isSafeTarget($fields[3]) || isset($records[$fields[0]]) || isset($targets[$fields[3]])) {
                return false;
            }
            $records[$fields[0]] = [$fields[1], $fields[2], $fields[3]];
            $targets[$fields[3]] = true;
        }
        foreach (self::MAINTENANCE_FILES as $key => [$target, $mode]) {
            $record = $records[$key] ?? null;
            if (!is_array($record) || $record[0] !== $mode || $record[2] !== $target) {
                return false;
            }
            $stat = @lstat($target);
            if (!is_array($stat) || (($stat['mode'] & 0170000) !== 0100000)
                || $stat['uid'] !== 0 || $stat['nlink'] !== 1 || ($stat['mode'] & 0777) !== octdec($mode)
                || !hash_equals($record[1], (string) @hash_file('sha256', $target))) {
                return false;
            }
        }
        return true;
    }

    private static function authorized(string $user, array $server): bool
    {
        return $user === 'root' && SessionRequestGuard::allowsMutation($server);
    }

    private static function isVersion(mixed $value): bool
    {
        return is_string($value) && preg_match(
            '/\A(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:-(?:0|[1-9][0-9]*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*)(?:\.(?:0|[1-9][0-9]*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*))*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?\z/D',
            $value
        ) === 1;
    }

    private static function targetRequiresMaintenance(string $target): bool
    {
        return $target === '/usr/local/cpanel/3rdparty/orm/bin/orm-broker.pl'
            || (str_starts_with($target, '/usr/local/cpanel/3rdparty/orm/bin/native_package_')
                && str_ends_with($target, '.py'))
            || str_starts_with($target, '/usr/local/cpanel/3rdparty/orm/lib/Orm/Broker/')
            || str_starts_with($target, '/usr/local/cpanel/3rdparty/orm/src/Orm/Cpanel/Broker')
            || str_starts_with($target, '/etc/systemd/system/orm-');
    }

    private static function isSafeTarget(string $target): bool
    {
        if (strlen($target) > 512 || preg_match('/\A\/(?:[A-Za-z0-9._@-]+\/)*[A-Za-z0-9._@-]+\z/D', $target) !== 1) {
            return false;
        }
        foreach (explode('/', substr($target, 1)) as $component) {
            if ($component === '.' || $component === '..') {
                return false;
            }
        }
        return true;
    }

    private static function isTimestamp(mixed $value): bool
    {
        return is_string($value) && preg_match('/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\z/D', $value) === 1;
    }

    private static function prepareDirectories(): bool
    {
        $base = '/var/cpanel';
        $orm = '/var/cpanel/orm';
        if (!self::protectedDirectory('/', null) || !self::protectedDirectory('/var', null)
            || !self::protectedDirectory($base, null)) {
            return false;
        }
        if (!file_exists($orm) && !is_link($orm) && !@mkdir($orm, 0711)) {
            return false;
        }
        if (!self::protectedDirectory($orm, null)) {
            return false;
        }
        if (!file_exists(self::STATE_ROOT) && !is_link(self::STATE_ROOT) && !@mkdir(self::STATE_ROOT, 0700)) {
            return false;
        }
        if (!self::protectedDirectory(self::STATE_ROOT, 0700)) {
            return false;
        }
        if (!file_exists(self::JOB_ROOT) && !is_link(self::JOB_ROOT) && !@mkdir(self::JOB_ROOT, 0700)) {
            return false;
        }
        return self::protectedDirectory(self::JOB_ROOT, 0700);
    }

    private static function protectedDirectory(string $path, ?int $exactMode): bool
    {
        $stat = @lstat($path);
        return is_array($stat) && (($stat['mode'] & 0170000) === 0040000)
            && $stat['uid'] === 0 && (($stat['mode'] & 0022) === 0)
            && ($exactMode === null || ($stat['mode'] & 07777) === $exactMode);
    }

    private static function protectedFile(string $path): bool
    {
        $stat = @lstat($path);
        return is_array($stat) && (($stat['mode'] & 0170000) === 0100000)
            && $stat['uid'] === 0 && $stat['nlink'] === 1 && (($stat['mode'] & 0022) === 0);
    }

    /** @return resource|false */
    private static function openQueueLock(bool $nonblocking = false)
    {
        $existing = @lstat(self::LOCK_PATH);
        if ($existing !== false && (!is_array($existing) || (($existing['mode'] & 0170000) !== 0100000)
            || $existing['uid'] !== 0 || $existing['nlink'] !== 1 || ($existing['mode'] & 0777) !== 0600)) {
            return false;
        }
        $previousUmask = umask(0077);
        $handle = @fopen(self::LOCK_PATH, 'c+b');
        umask($previousUmask);
        if (!is_resource($handle)) {
            return false;
        }
        $opened = fstat($handle);
        $path = @lstat(self::LOCK_PATH);
        if (!is_array($opened) || !is_array($path) || $opened['dev'] !== $path['dev'] || $opened['ino'] !== $path['ino']
            || $path['uid'] !== 0 || $path['nlink'] !== 1 || ($path['mode'] & 0777) !== 0600
            || !flock($handle, LOCK_EX | ($nonblocking ? LOCK_NB : 0))) {
            fclose($handle);
            return false;
        }
        @chmod(self::LOCK_PATH, 0600);
        return $handle;
    }

    /** @return list<array<string,mixed>> */
    private static function listJobs(): array
    {
        $jobs = [];
        $paths = glob(self::JOB_ROOT . '/*.json') ?: [];
        if (count($paths) > self::MAX_JOB_RECORDS + 1) {
            return [['state' => 'invalid']];
        }
        foreach ($paths as $path) {
            $id = basename($path, '.json');
            if (!preg_match('/\A[a-f0-9]{32}\z/D', $id)) {
                return [['state' => 'invalid']];
            }
            $record = self::readRecord($id);
            if ($record === null) {
                return [['state' => 'invalid']];
            }
            $jobs[] = $record;
        }
        return $jobs;
    }

    /** @param list<array<string,mixed>> $jobs */
    private static function pruneJobHistory(array $jobs): bool
    {
        if (count($jobs) < self::MAX_JOB_RECORDS) {
            return true;
        }
        usort($jobs, static fn (array $left, array $right): int => strcmp($left['createdAt'], $right['createdAt']));
        $remaining = count($jobs);
        foreach ($jobs as $job) {
            if (in_array($job['state'], ['succeeded', 'failed', 'interrupted'], true)) {
                $path = self::JOB_ROOT . '/' . $job['id'] . '.json';
                if (self::readRecord($job['id']) === null || !@unlink($path)) {
                    return false;
                }
                --$remaining;
                if ($remaining < self::MAX_JOB_RECORDS) {
                    return self::syncDirectory(self::JOB_ROOT);
                }
            }
        }
        return $remaining < self::MAX_JOB_RECORDS;
    }

    private static function syncDirectory(string $path): bool
    {
        if ($path !== self::JOB_ROOT || !is_file('/usr/bin/perl') || !is_executable('/usr/bin/perl')
            || !is_file('/usr/bin/timeout') || !is_executable('/usr/bin/timeout')) {
            return false;
        }
        $argv = ['/usr/bin/timeout', '--signal=TERM', '--kill-after=1s', '5s', '/usr/bin/perl',
            '-MFcntl=:DEFAULT', '-e',
            'sysopen(my $d, $ARGV[0], O_RDONLY|O_DIRECTORY|O_NOFOLLOW) or exit 1; $d->sync or exit 1; close $d or exit 1;',
            $path];
        $environment = ['HOME' => '/root', 'LANG' => 'C', 'LC_ALL' => 'C', 'PATH' => '/usr/bin:/bin'];
        $result = self::execute($argv, $environment);
        return is_array($result) && ($result['exit_code'] ?? null) === 0 && ($result['stdout'] ?? null) === '';
    }

    /** @return array<string,mixed>|null */
    private static function readRecord(string $id): ?array
    {
        $path = self::JOB_ROOT . '/' . $id . '.json';
        $stat = @lstat($path);
        if (!is_array($stat) || (($stat['mode'] & 0170000) !== 0100000) || $stat['uid'] !== 0
            || $stat['nlink'] !== 1 || ($stat['mode'] & 0777) !== 0600 || $stat['size'] > self::MAX_RECORD_BYTES) {
            return null;
        }
        $handle = @fopen($path, 'rb');
        if (!is_resource($handle)) {
            return null;
        }
        $opened = fstat($handle);
        $content = stream_get_contents($handle, self::MAX_RECORD_BYTES + 1);
        fclose($handle);
        if (!is_array($opened) || $opened['dev'] !== $stat['dev'] || $opened['ino'] !== $stat['ino']
            || !is_string($content) || strlen($content) > self::MAX_RECORD_BYTES) {
            return null;
        }
        try {
            $decoded = json_decode($content, true, 8, JSON_THROW_ON_ERROR);
        } catch (\Throwable) {
            return null;
        }
        return self::normalizeRecord($decoded, $id);
    }

    /** @param array<string,mixed> $record */
    private static function writeRecord(string $id, array $record): bool
    {
        if (!preg_match('/\A[a-f0-9]{32}\z/D', $id) || self::normalizeRecord($record, $id) === null) {
            return false;
        }
        $existing = @lstat(self::JOB_ROOT . '/' . $id . '.json');
        if ($existing !== false && (!is_array($existing) || (($existing['mode'] & 0170000) !== 0100000)
            || $existing['uid'] !== 0 || $existing['nlink'] !== 1 || ($existing['mode'] & 0777) !== 0600)) {
            return false;
        }
        try {
            $temporary = self::JOB_ROOT . '/.' . $id . '.' . bin2hex(random_bytes(12)) . '.tmp';
            $handle = @fopen($temporary, 'xb');
            if (!is_resource($handle)) {
                return false;
            }
            $content = json_encode($record, JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR) . "\n";
            $written = fwrite($handle, $content);
            $flushed = fflush($handle);
            $synced = function_exists('fsync') && @fsync($handle);
            $opened = fstat($handle);
            fclose($handle);
            if ($written !== strlen($content) || !$flushed || !$synced || !is_array($opened)
                || $opened['uid'] !== 0 || !@chmod($temporary, 0600)) {
                @unlink($temporary);
                return false;
            }
            if (!@rename($temporary, self::JOB_ROOT . '/' . $id . '.json')) {
                @unlink($temporary);
                return false;
            }
            return self::syncDirectory(self::JOB_ROOT);
        } catch (\Throwable) {
            return false;
        }
    }

    /**
     * Match the coordinator's fleet routing using bounded, read-only systemd
     * inventories. A partial or malformed inventory cannot establish absence.
     */
    private static function fleetTimerMaintenanceState(?callable $runner): string
    {
        if ($runner === null && (!is_file('/usr/bin/timeout') || !is_executable('/usr/bin/timeout')
            || !is_file('/usr/bin/systemctl') || !is_executable('/usr/bin/systemctl')
            || !function_exists('proc_open'))) {
            return 'unavailable';
        }
        $environment = ['HOME' => '/root', 'LANG' => 'C', 'LC_ALL' => 'C', 'SYSTEMD_COLORS' => '0',
            'PATH' => '/usr/sbin:/usr/bin:/sbin:/bin'];
        $base = ['/usr/bin/timeout', '--signal=KILL', '5s', '/usr/bin/systemctl'];
        $unit = 'orm-fleet-backup-step.timer';
        $commands = [
            array_merge($base, ['list-unit-files', '--type=timer', '--no-legend', '--no-pager', $unit]),
            array_merge($base, ['list-units', '--all', '--type=timer', '--no-legend', '--no-pager', '--plain', $unit]),
        ];
        $states = [];
        foreach ($commands as $index => $argv) {
            $result = $runner === null ? self::execute($argv, $environment, self::MAX_SYSTEMD_OUTPUT_BYTES)
                : $runner($argv, $environment);
            if (!is_array($result) || ($result['exit_code'] ?? null) !== 0 || !is_string($result['stdout'] ?? null)
                || strlen($result['stdout']) > self::MAX_SYSTEMD_OUTPUT_BYTES) {
                return 'unavailable';
            }
            $lines = array_values(array_filter(explode("\n", $result['stdout']),
                static fn (string $line): bool => preg_match('/\A[ \t]*\z/D', $line) !== 1));
            if (count($lines) > 1) {
                return 'unavailable';
            }
            if ($lines === []) {
                $states[$index] = null;
                continue;
            }
            if ($index === 0) {
                if (preg_match('/\A[ \t]*orm-fleet-backup-step\.timer[ \t]+(enabled|enabled-runtime|disabled)(?:[ \t]+[A-Za-z0-9_-]+)?[ \t]*\z/D',
                    $lines[0], $match) !== 1) {
                    return 'unavailable';
                }
            } elseif (preg_match('/\A[ \t]*orm-fleet-backup-step\.timer[ \t]+loaded[ \t]+(active|inactive)[ \t]+[A-Za-z0-9_-]+(?:[ \t]+[^\r\n]*)?\z/D',
                $lines[0], $match) !== 1) {
                return 'unavailable';
            }
            $states[$index] = $match[1];
        }
        if ($states[0] === null && $states[1] === null) {
            return 'not_required';
        }
        if ($states[0] === null || $states[1] === null) {
            return 'unavailable';
        }
        return $states[0] !== 'disabled' || $states[1] === 'active' ? 'required' : 'not_required';
    }

    private static function brokerServiceState(?callable $runner): string
    {
        if ($runner === null && (!is_file('/usr/bin/timeout') || !is_executable('/usr/bin/timeout')
            || !is_file('/usr/bin/systemctl') || !is_executable('/usr/bin/systemctl')
            || !function_exists('proc_open'))) {
            return 'unavailable';
        }
        $argv = ['/usr/bin/timeout', '--signal=KILL', '5s', '/usr/bin/systemctl', 'is-active', 'orm-broker.service'];
        $environment = ['HOME' => '/root', 'LANG' => 'C', 'LC_ALL' => 'C', 'PATH' => '/usr/sbin:/usr/bin:/sbin:/bin'];
        $result = $runner === null ? self::execute($argv, $environment) : $runner($argv, $environment);
        if (!is_array($result) || !isset($result['exit_code'], $result['stdout'])
            || !is_int($result['exit_code']) || !is_string($result['stdout']) || strlen($result['stdout']) > 128) {
            return 'unavailable';
        }
        $state = trim($result['stdout']);
        if (!in_array($state, ['active', 'inactive', 'failed', 'activating', 'deactivating', 'reloading'], true)) {
            return 'unavailable';
        }
        if ($state === 'active' && $result['exit_code'] === 0) {
            return 'active';
        }
        if ($state !== 'active' && $result['exit_code'] === 3) {
            return $state;
        }
        return 'unavailable';
    }

    private static function maintenanceSystemdState(?callable $runner): string
    {
        $environment = ['HOME' => '/root', 'LANG' => 'C', 'LC_ALL' => 'C', 'SYSTEMD_COLORS' => '0',
            'PATH' => '/usr/sbin:/usr/bin:/sbin:/bin'];
        $commands = [
            ['/usr/bin/timeout', '--signal=KILL', '5s', '/usr/bin/systemctl', 'list-jobs', '--no-legend', '--no-pager', '--plain'],
            ['/usr/bin/timeout', '--signal=KILL', '5s', '/usr/bin/systemctl', 'list-units', '--all',
                '--type=service,timer', '--no-legend', '--no-pager', '--plain', 'orm-*'],
        ];
        foreach ($commands as $index => $argv) {
            $result = $runner === null ? self::execute($argv, $environment, self::MAX_SYSTEMD_OUTPUT_BYTES) : $runner($argv, $environment);
            if (!is_array($result) || ($result['exit_code'] ?? null) !== 0 || !is_string($result['stdout'] ?? null)
                || strlen($result['stdout']) > self::MAX_SYSTEMD_OUTPUT_BYTES) {
                return 'unavailable';
            }
            $busy = false;
            foreach (explode("\n", $result['stdout']) as $line) {
                if (preg_match('/\A[ \t]*\z/D', $line) === 1) {
                    continue;
                }
                if ($index === 0) {
                    if (preg_match('/\A[ \t]*[0-9]+[ \t]+([!-~]+)[ \t]+[A-Za-z0-9_-]+[ \t]+(?:running|waiting)[ \t]*\z/D', $line, $match) !== 1) {
                        return 'unavailable';
                    }
                    $busy = $busy || str_starts_with($match[1], 'orm-');
                } else {
                    if (preg_match('/\A[ \t]*orm-[!-~]+[ \t]+([A-Za-z0-9_-]+)[ \t]+([A-Za-z0-9_-]+)[ \t]+[A-Za-z0-9_-]+(?:[ \t]+[^\r\n]*)?\z/D', $line, $match) !== 1
                        || $match[1] !== 'loaded') {
                        return 'unavailable';
                    }
                    if (!in_array($match[2], ['active', 'inactive', 'failed', 'activating', 'deactivating',
                        'reloading', 'maintenance', 'refreshing'], true)) {
                        return 'unavailable';
                    }
                    $busy = $busy || !in_array($match[2], ['active', 'inactive', 'failed'], true);
                }
            }
            if ($busy) {
                return 'busy';
            }
        }
        return 'idle';
    }

    /** @param list<string> $argv @param array<string,string> $environment @return array{exit_code:int,stdout:string} */
    private static function execute(array $argv, array $environment, int $maxOutputBytes = self::MAX_OUTPUT_BYTES): array
    {
        $process = @proc_open($argv, [
            0 => ['file', '/dev/null', 'r'],
            1 => ['pipe', 'w'],
            2 => ['file', '/dev/null', 'a'],
        ], $pipes, '/', $environment);
        if (!is_resource($process)) {
            return ['exit_code' => 1, 'stdout' => ''];
        }
        $stdout = stream_get_contents($pipes[1], $maxOutputBytes + 1);
        fclose($pipes[1]);
        $status = proc_close($process);
        return ['exit_code' => is_int($status) ? $status : 1, 'stdout' => is_string($stdout) ? $stdout : ''];
    }
}
