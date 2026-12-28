<?php
declare(strict_types=1);

require dirname(__DIR__) . '/src/Orm/Security/WhmAuditLog.php';
require dirname(__DIR__) . '/src/Orm/Security/WhmAuditEventWriter.php';

use Orm\Security\WhmAuditEventWriter;
use Orm\Security\WhmAuditLog;

$checks = 0;
$assert = static function (bool $condition, string $message) use (&$checks): void {
    ++$checks;
    if (!$condition) {
        fwrite(STDERR, "FAIL: {$message}\n");
        exit(1);
    }
};
$now = time();
$journal = static function (string $identifier, string $message, int $timestamp) use ($assert): string {
    $encoded = json_encode([
        'SYSLOG_IDENTIFIER' => $identifier,
        'MESSAGE' => $message,
        '__REALTIME_TIMESTAMP' => (string) ($timestamp * 1_000_000),
    ], JSON_THROW_ON_ERROR);
    $assert(is_string($encoded), 'Encode journal fixtures as JSON.');
    return $encoded;
};
$brokerLines = [
    $journal('orm-broker', 'fleet_operation actor_uid=0 account=acct01 action=diagnostics.read result=success state=running', $now - 30),
    $journal('orm-broker', 'account_auth actor_uid=1000 account=acct01 action=auth.rotate result=success state=running', $now - 20),
    $journal('orm-broker', 'account_auth actor_uid=1000 account=acct01 action=auth.enable result=success state=running', $now - 22),
    $journal('orm-broker', 'provider_policy actor_uid=43210 account=acct01 action=policy.violation result=warn state=memory_limit_exceeded', $now - 18),
    $journal('orm-broker', 'fleet_operation actor_uid=0 account=acct01 action=diagnostics.info_memory result=success state=running', $now - 25),
    $journal('orm-broker', 'provider_policy actor_uid=43210 account=acct01 action=policy.violation result=warn state=client_limit_exceeded', $now - 17),
    $journal('orm-broker', 'provider_policy actor_uid=43210 account=acct01 action=policy.violation result=warn state=database_limit_exceeded', $now - 16),
    $journal('orm-broker', 'fleet_operation actor_uid=0 account=acct07 action=recovery.config_reset result=success state=stopped', $now - 3),
    $journal('orm-broker', 'account_operation actor_uid=1000 account=acct01 action=instance.provision result=success state=running', $now - 53),
    $journal('orm-broker', 'account_operation actor_uid=1000 account=acct01 action=instance.configure result=failure state=running', $now - 52),
    $journal('orm-broker', 'account_operation actor_uid=1000 account=acct01 action=instance.start result=success state=starting', $now - 51),
    $journal('orm-broker', 'account_operation actor_uid=1000 account=acct01 action=instance.stop result=success state=stopped', $now - 50),
    $journal('orm-broker', 'fleet_operation actor_uid=0 account=acct01 action=diagnostics.info_commandstats result=success state=running', $now - 70),
    $journal('orm-broker', 'fleet_operation actor_uid=0 account=acct01 action=migration.preflight result=success state=running', $now - 100),
    $journal('orm-broker', 'backup_restore actor_uid=1000 account=acct01 backup=snapshot-1794760000-a1b2c3d4.rdb safety=snapshot-1794760001-b2c3d4e5.rdb result=success state=running', $now - 200),
    $journal('orm-broker', 'ORM raw message password=do-not-export', $now - 10),
    json_encode(['SYSLOG_IDENTIFIER' => 'other-service', 'MESSAGE' => 'fleet_operation actor_uid=0 account=acct01 action=start result=success state=running', '__REALTIME_TIMESTAMP' => (string) ($now * 1_000_000)], JSON_THROW_ON_ERROR),
];
$whmLines = [
    $journal('orm-whm', 'provider_events actor_uid=0 account=global action=provider.events.configure result=success state=enabled,key_rotated', $now - 1),
    $journal('orm-whm', 'backend_policy actor_uid=0 account=global action=backend.select result=success state=valkey', $now - 15),
    $journal('orm-whm', 'provider_policy actor_uid=0 account=global action=provider.package.save result=success state=updated', $now - 5),
    $journal('orm-whm', 'security_report actor_uid=0 account=global action=security.report result=success state=generated', $now - 2),
    $journal('orm-whm', 'security_report_policy actor_uid=0 account=global action=security.thresholds.update result=success state=updated', $now - 40),
    $journal('orm-whm', 'update_operation actor_uid=0 account=global action=update.preview result=success state=verified', $now - 400),
    $journal('orm-whm', 'update_operation actor_uid=0 account=global action=update.apply result=failure state=rejected', $now - 401),
    $journal('orm-whm', 'update_operation actor_uid=0 account=global action=update.status.reconcile result=success state=interrupted', $now - 402),
    $journal('orm-whm', 'update_operation actor_uid=0 account=global action=update.preview result=success state=rejected', $now - 403),
];
$updaterLine = static function (int $timestamp, string $outcome, ?string $transactionId = null): string {
    $row = [
        'actor' => 'root', 'artifactSha256' => str_repeat('d', 64), 'event' => 'release.update',
        'fromVersion' => '1.2.3', 'outcome' => $outcome,
        'timestamp' => gmdate('Y-m-d\TH:i:s\Z', $timestamp), 'toVersion' => '1.2.4',
    ];
    if ($transactionId !== null) {
        $row['transactionId'] = $transactionId;
    }
    return json_encode($row, JSON_THROW_ON_ERROR);
};
$updaterLines = [
    $updaterLine($now - 500, 'success', 'transaction.private123'),
    $updaterLine($now - 501, 'rolled_back', 'transaction.a1b2c3d4'),
    $updaterLine($now - 502, 'rejected'),
    $updaterLine($now - 503, 'recovery_required'),
    json_encode(['actor' => 'root', 'artifactSha256' => str_repeat('e', 64), 'event' => 'release.update',
        'fromVersion' => '1.2.3', 'outcome' => 'success', 'rawError' => 'do-not-export',
        'timestamp' => gmdate('Y-m-d\TH:i:s\Z', $now - 504), 'toVersion' => '1.2.4'], JSON_THROW_ON_ERROR),
];
$reader = new WhmAuditLog(static fn (string $identifier): array => [
    'status' => 'ok', 'lines' => match ($identifier) {
        'orm-broker' => $brokerLines,
        'orm-whm' => $whmLines,
        'orm-updater' => $updaterLines,
    },
]);
$result = $reader->read($now - 3600, $now, []);
$assert($result['success'] && $result['record_count'] === 26, 'Parse fixed WHM, broker, and updater audit records while omitting malformed rows.');
$assert($result['records'][0]['action'] === 'provider.events.configure' && $result['records'][0]['account'] === 'global'
    && $result['records'][0]['state'] === 'enabled,key_rotated', 'Recognize fixed metadata-only provider event configuration audits.');
$assert($result['records'][11]['action'] === 'security.thresholds.update' && $result['records'][11]['result'] === 'success',
    'Recognize fixed metadata-only security threshold policy updates.');
$assert($result['records'][3]['action'] === 'provider.package.save' && $result['records'][3]['source'] === 'orm-whm', 'Sort newest first and normalize WHM policy events.');
$assert($result['records'][2]['action'] === 'recovery.config_reset' && $result['records'][2]['state'] === 'stopped',
    'Recognize the fixed metadata-only config reset recovery audit event.');
$assert($result['records'][5]['action'] === 'policy.violation' && $result['records'][5]['actor'] === '43210', 'Normalize broker provider policy events using their trusted account actor.');
$assert($result['records'][8]['action'] === 'auth.enable', 'Recognize fixed metadata-only AUTH enable events.');
$assert($result['records'][9]['action'] === 'diagnostics.info_memory' && $result['records'][9]['actor'] === '0'
    && $result['records'][9]['account'] === 'acct01', 'Expose the exact selected diagnostics command class in audit history.');
$assert($result['records'][16]['action'] === 'diagnostics.info_commandstats'
    && $result['records'][16]['account'] === 'acct01', 'Recognize the fixed command-stat diagnostics audit action.');
$assert($result['records'][17]['action'] === 'migration.preflight'
    && $result['records'][17]['result'] === 'success', 'Recognize metadata-only migration eligibility audits.');
$assert($result['records'][19]['action'] === 'update.preview' && $result['records'][19]['state'] === 'verified'
    && $result['records'][20]['action'] === 'update.apply' && $result['records'][20]['state'] === 'rejected'
    && $result['records'][21]['action'] === 'update.status.reconcile',
    'Recognize fixed WHM updater preview, queue, and persisted reconciliation events.');
$assert($result['records'][22]['source'] === 'orm-updater' && $result['records'][22]['action'] === 'update.apply'
    && $result['records'][22]['result'] === 'success' && $result['records'][22]['state'] === 'succeeded'
    && $result['records'][23]['state'] === 'rolled_back' && $result['records'][23]['actor'] === '0'
    && $result['records'][23]['account'] === 'global'
    && $result['records'][24]['result'] === 'failure' && $result['records'][24]['state'] === 'rejected'
    && $result['records'][25]['state'] === 'recovery_required',
    'Normalize protected updater outcomes without exposing their version, digest, or transaction metadata.');
$terminalReconciliation = new WhmAuditLog(static fn (string $identifier, int $from, int $to, int $limit): array => [
    'status' => 'ok',
    'lines' => $identifier === 'orm-whm' ? [
        $journal('orm-whm', 'update_operation actor_uid=0 account=global action=update.status.reconcile result=success state=succeeded', $now - 20),
        $journal('orm-whm', 'update_operation actor_uid=0 account=global action=update.status.reconcile result=success state=failed', $now - 10),
    ] : [],
]);
$terminalAudit = $terminalReconciliation->read($now - 3600, $now, ['action' => 'update.status.reconcile']);
$assert($terminalAudit['record_count'] === 2
    && $terminalAudit['records'][0]['state'] === 'failed'
    && $terminalAudit['records'][1]['state'] === 'succeeded',
    'Read success and verified-rollback terminal outcomes from WHM reconciliation audit events.');
$maintenanceAudit = new WhmAuditLog(static fn (string $identifier): array => [
    'status' => 'ok', 'lines' => $identifier === 'orm-broker' ? [
        $journal('orm-broker', 'fleet_operation actor_uid=0 account=global action=maintenance.scan result=partial state=unavailable', $now - 8),
    ] : [],
]);
$maintenanceRecords = $maintenanceAudit->read($now - 3600, $now, ['action' => 'maintenance.scan']);
$assert($maintenanceRecords['record_count'] === 1
    && $maintenanceRecords['records'][0]['account'] === 'global'
    && $maintenanceRecords['records'][0]['result'] === 'partial',
    'Recognize metadata-only global fleet maintenance outcome.');
$assert($result['sources'][2]['status'] === 'partial' && $result['sources'][2]['unrecognized_rows'] === 1,
    'Mark the updater source partial when its protected file contains an unexpected schema.');
$assert($result['records'][12]['action'] === 'instance.stop' && $result['records'][12]['actor'] === '1000'
    && $result['records'][12]['account'] === 'acct01' && $result['records'][12]['state'] === 'stopped'
    && $result['records'][13]['action'] === 'instance.start'
    && $result['records'][14]['action'] === 'instance.configure' && $result['records'][14]['result'] === 'failure'
    && $result['records'][15]['action'] === 'instance.provision',
    'Normalize metadata-only cPanel lifecycle and configuration events from the authenticated account UID.');
$restartReader = new WhmAuditLog(static fn (string $identifier): array => [
    'status' => 'ok', 'lines' => $identifier === 'orm-broker'
        ? [$journal('orm-broker', 'account_operation actor_uid=1000 account=acct01 action=instance.restart result=success state=starting', $now - 1)] : [],
]);
$restartAudit = $restartReader->read($now - 60, $now, ['account' => 'acct01', 'action' => 'instance.restart']);
$assert($restartAudit['success'] && $restartAudit['record_count'] === 1
    && $restartAudit['records'][0]['actor'] === '1000' && $restartAudit['records'][0]['state'] === 'starting',
    'Recognize a metadata-only accepted account restart and observed state.');
$restoreAudit = $reader->read($now - 3600, $now, ['account' => 'acct01', 'action' => 'backup.restore', 'result' => 'success']);
$assert($restoreAudit['record_count'] === 1 && $restoreAudit['records'][0]['source'] === 'orm-broker'
    && $restoreAudit['records'][0]['state'] === 'running',
    'Recognize and filter successful cPanel backup restore audit events.');
$backupCreateReader = new WhmAuditLog(static fn (string $identifier): array => [
    'status' => 'ok',
    'lines' => $identifier === 'orm-broker' ? [
        $journal('orm-broker', 'account_operation actor_uid=1000 account=acct01 action=backup.create result=success state=running', $now - 4),
        $journal('orm-broker', 'account_operation actor_uid=1000 account=acct01 action=backup.create result=failure state=running', $now - 5),
    ] : [],
]);
$backupCreateAudit = $backupCreateReader->read($now - 60, $now, ['account' => 'acct01', 'action' => 'backup.create']);
$assert($backupCreateAudit['record_count'] === 2 && $backupCreateAudit['records'][0]['result'] === 'success'
    && $backupCreateAudit['records'][1]['result'] === 'failure'
    && $backupCreateAudit['records'][0]['actor'] === '1000',
    'Recognize successful and failed metadata-only cPanel backup creation events.');
$assert($result['sources'][0]['status'] === 'partial' && $result['sources'][0]['unrecognized_rows'] === 3, 'Mark sources partial when rows cannot be safely recognized.');
$filtered = $reader->read($now - 3600, $now, ['account' => 'acct01', 'action' => 'auth.rotate', 'result' => 'success']);
$assert($filtered['record_count'] === 1 && $filtered['records'][0]['actor'] === '1000', 'Filter normalized records by account, action, and result.');
$accountOperations = $reader->read($now - 3600, $now, ['account' => 'acct01', 'action' => 'instance.configure', 'result' => 'failure']);
$assert($accountOperations['record_count'] === 1 && $accountOperations['records'][0]['state'] === 'running',
    'Filter account lifecycle audit events by fixed action and normalized result.');
$autoProvisionReader = new WhmAuditLog(static fn (): array => [
    'status' => 'ok',
    'lines' => [$journal('orm-broker', 'fleet_operation actor_uid=0 account=acct02 action=auto_provision result=success state=running', $now - 1)],
]);
$autoProvisionAudit = $autoProvisionReader->read($now - 60, $now, ['account' => 'acct02', 'action' => 'auto_provision']);
$assert($autoProvisionAudit['record_count'] === 1 && $autoProvisionAudit['records'][0]['action'] === 'auto_provision',
    'Recognize and filter metadata-only automatic provisioning audit events.');
$removalAuditReader = new WhmAuditLog(static fn (): array => [
    'status' => 'ok',
    'lines' => [$journal('orm-broker', 'fleet_operation actor_uid=0 account=acct02 action=account.remove.cleanup result=success state=stopped', $now - 1)],
]);
$removalAudit = $removalAuditReader->read($now - 60, $now, ['action' => 'account.remove.cleanup']);
$assert($removalAudit['record_count'] === 1 && $removalAudit['records'][0]['action'] === 'account.remove.cleanup'
    && $removalAudit['records'][0]['account'] === 'acct02',
    'Recognize and filter account-removal cleanup audit events without exporting raw hook data.');
$hookJournal = static fn (string $message, int $timestamp, string $uid): string => json_encode([
    'SYSLOG_IDENTIFIER' => 'orm-whm', 'MESSAGE' => $message, '_UID' => $uid,
    '__REALTIME_TIMESTAMP' => (string) ($timestamp * 1000000),
], JSON_THROW_ON_ERROR);
$hookDeliveryReader = new WhmAuditLog(static fn (string $identifier): array => [
    'status' => 'ok',
    'lines' => $identifier === 'orm-whm' ? [
        $hookJournal('account_hook actor_uid=0 account=global action=account.remove.cleanup result=unknown state=delivery_unconfirmed', $now - 1, '0'),
        $hookJournal('account_hook actor_uid=0 account=global action=auto_provision result=unknown state=delivery_unconfirmed', $now - 2, '0'),
        $hookJournal('account_hook actor_uid=0 account=global action=auto_provision result=unknown state=audit_unconfirmed', $now - 2, '0'),
        $hookJournal('account_hook actor_uid=0 account=global action=auto_provision result=unknown state=outcome_unconfirmed', $now - 2, '0'),
        $hookJournal('account_hook actor_uid=0 account=global action=auto_provision result=failure state=broker_rejected', $now - 2, '0'),
        $hookJournal('account_hook actor_uid=0 account=global action=account.remove.cleanup result=success state=delivery_unconfirmed', $now - 3, '0'),
        $hookJournal('account_hook actor_uid=0 account=global action=auto_provision result=failure state=delivery_unconfirmed', $now - 3, '0'),
        $hookJournal('account_hook actor_uid=0 account=../root action=auto_provision result=unknown state=delivery_unconfirmed', $now - 4, '0'),
        $hookJournal('account_hook actor_uid=0 account=global action=auto_provision result=unknown state=delivery_unconfirmed', $now - 5, '1000'),
    ] : [],
]);
$hookDeliveryAudit = $hookDeliveryReader->read($now - 60, $now, ['account' => 'global']);
$assert($hookDeliveryAudit['record_count'] === 5 && $hookDeliveryAudit['records'][0]['result'] === 'unknown'
    && $hookDeliveryAudit['records'][0]['state'] === 'delivery_unconfirmed'
    && $hookDeliveryAudit['sources'][1]['unrecognized_rows'] === 4,
    'Report only fixed root hook-delivery events and reject malformed, spoofed, or falsely successful rows.');
$ownershipRecoveryReader = new WhmAuditLog(static fn (): array => [
    'status' => 'ok',
    'lines' => [$journal('orm-broker', 'fleet_operation actor_uid=0 account=acct02 action=recovery.ownership_fix result=success state=stopped', $now - 1)],
]);
$ownershipRecoveryAudit = $ownershipRecoveryReader->read($now - 60, $now, ['action' => 'recovery.ownership_fix']);
$assert($ownershipRecoveryAudit['record_count'] === 1
    && $ownershipRecoveryAudit['records'][0]['state'] === 'stopped',
    'Recognize and filter metadata-only ownership repair audit events.');
$slowlogAuditReader = new WhmAuditLog(static fn (): array => [
    'status' => 'ok',
    'lines' => [$journal('orm-broker', 'fleet_operation actor_uid=0 account=acct01 action=diagnostics.slowlog result=success state=running', $now - 1)],
]);
$slowlogAudit = $slowlogAuditReader->read($now - 60, $now, ['action' => 'diagnostics.slowlog']);
$assert($slowlogAudit['record_count'] === 1
    && $slowlogAudit['records'][0]['action'] === 'diagnostics.slowlog'
    && $slowlogAudit['records'][0]['account'] === 'acct01',
    'Recognize slow-log diagnostics as fixed metadata-only audit events.');
$updateAudit = $reader->read($now - 3600, $now, ['action' => 'update.apply']);
$assert($updateAudit['record_count'] === 5 && $updateAudit['records'][0]['source'] === 'orm-whm'
    && $updateAudit['records'][1]['source'] === 'orm-updater',
    'Filter update request and signed release outcome records through the same fixed action.');
$optionalUpdaterReader = new WhmAuditLog(static fn (string $identifier): array => [
    'status' => $identifier === 'orm-updater' ? 'unavailable' : 'ok', 'lines' => [],
]);
$policyOnlyAudit = $optionalUpdaterReader->read($now - 60, $now, ['action' => 'security.thresholds.update']);
$accountOnlyAudit = $optionalUpdaterReader->read($now - 60, $now, ['account' => 'acct01']);
$applyAuditWithoutFile = $optionalUpdaterReader->read($now - 60, $now, ['action' => 'update.apply']);
$assert(!$policyOnlyAudit['partial'] && array_column($policyOnlyAudit['sources'], 'identifier') === ['orm-broker', 'orm-whm']
    && !$accountOnlyAudit['partial'] && array_column($accountOnlyAudit['sources'], 'identifier') === ['orm-broker', 'orm-whm']
    && $applyAuditWithoutFile['partial'] && array_column($applyAuditWithoutFile['sources'], 'identifier') === ['orm-broker', 'orm-whm', 'orm-updater'],
    'Skip the updater file for unrelated action or account filters while reporting its absence for apply searches.');
$assert(WhmAuditLog::normalizeFilters(['account' => '../root']) === null
    && WhmAuditLog::normalizeFilters(['action' => 'redis-cli']) === null
    && WhmAuditLog::normalizeFilters(['arbitrary' => 'value']) === null, 'Reject unsafe and unknown filters.');
$assert(!$reader->read($now - 604800, $now, [])['success'], 'Reject ranges of seven full days or more.');
$unavailable = new WhmAuditLog(static fn (): array => ['status' => 'unavailable', 'lines' => []]);
$missing = $unavailable->read($now - 60, $now, []);
$assert($missing['partial'] && $missing['sources'][0]['status'] === 'unavailable', 'Expose missing journal sources as incomplete coverage.');
$truncated = new WhmAuditLog(static fn (string $identifier): array => [
    'status' => $identifier === 'orm-broker' ? 'timed_out' : 'truncated', 'lines' => [],
]);
$limited = $truncated->read($now - 60, $now, []);
$assert($limited['partial'] && $limited['sources'][0]['reason'] === 'journal query timed out'
    && $limited['sources'][1]['truncated'], 'Report timeouts and bounded/truncated reads.');
$json = WhmAuditLog::toJson($result);
$assert(is_string($json) && str_contains($json, 'schema_version') && !str_contains($json, 'do-not-export')
    && !str_contains($json, 'transaction.private123')
    && !str_contains($json, 'raw message') && !str_contains($json, 'other-service')
    && !str_contains($json, str_repeat('d', 64)) && !str_contains($json, 'transaction.a1b2c3d4')
    && !str_contains($json, '1.2.3'), 'Export normalized records without raw journal or private updater metadata.');
$tampered = $result;
$tampered['records'][0]['raw_message'] = 'secret-value';
$tampered['sources'][0]['host_path'] = '/private/path';
$safeJson = WhmAuditLog::toJson($tampered);
$assert(is_string($safeJson) && !str_contains($safeJson, 'raw_message') && !str_contains($safeJson, 'secret-value')
    && !str_contains($safeJson, 'host_path'), 'Project exports onto fixed schemas even if internal rows contain extra fields.');
$assert(WhmAuditLog::toJson(['success' => false]) === null, 'Refuse exporting failed query results.');

$capturedUpdateEvents = [];
$capturedHookEvents = [];
$captureHookEvent = static function (string $identifier, string $message) use (&$capturedHookEvents): bool {
    $capturedHookEvents[] = [$identifier, $message];
    return true;
};
$assert(WhmAuditEventWriter::accountHookEvent('auto_provision', 'delivery_unconfirmed', $captureHookEvent)
    && WhmAuditEventWriter::accountHookEvent('account.remove.cleanup', 'broker_rejected', $captureHookEvent)
    && WhmAuditEventWriter::accountHookEvent('auto_provision', 'audit_unconfirmed', $captureHookEvent)
    && WhmAuditEventWriter::accountHookEvent('auto_provision', 'outcome_unconfirmed', $captureHookEvent)
    && !WhmAuditEventWriter::accountHookEvent('unknown', 'delivery_unconfirmed', $captureHookEvent)
    && !WhmAuditEventWriter::accountHookEvent('auto_provision', 'unknown', $captureHookEvent)
    && count($capturedHookEvents) === 4
    && $capturedHookEvents[0] === ['orm-whm', 'account_hook actor_uid=0 account=global action=auto_provision result=unknown state=delivery_unconfirmed'],
    'Write only validated fixed hook delivery events.');
$assert(WhmAuditEventWriter::accountHookEvent('auto_provision', 'recovery_unavailable', $captureHookEvent)
    && WhmAuditEventWriter::accountHookEvent('account.remove.cleanup', 'recovery_completion_unconfirmed', $captureHookEvent)
    && $capturedHookEvents[4] === ['orm-whm', 'account_hook actor_uid=0 account=global action=auto_provision result=unknown state=recovery_unavailable']
    && $capturedHookEvents[5] === ['orm-whm', 'account_hook actor_uid=0 account=global action=account.remove.cleanup result=unknown state=recovery_completion_unconfirmed'],
    'Write fixed account-free recovery coverage events.');
$recoveryCoverageReader = new WhmAuditLog(static fn (string $identifier): array => [
    'status' => 'ok',
    'lines' => $identifier === 'orm-whm' ? [
        $hookJournal('account_hook actor_uid=0 account=global action=auto_provision result=unknown state=recovery_unavailable', $now - 1, '0'),
        $hookJournal('account_hook actor_uid=0 account=global action=account.remove.cleanup result=unknown state=recovery_completion_unconfirmed', $now - 2, '0'),
        $hookJournal('account_hook actor_uid=0 account=global action=auto_provision result=unknown state=recovery_unavailable', $now - 3, '1000'),
    ] : [],
]);
$recoveryCoverageAudit = $recoveryCoverageReader->read($now - 60, $now, ['account' => 'global']);
$assert(count($recoveryCoverageAudit['records']) === 2, 'Read root-only hook recovery coverage events.');
$captureUpdateEvent = static function (string $identifier, string $message) use (&$capturedUpdateEvents): bool {
    $capturedUpdateEvents[] = [$identifier, $message];
    return true;
};
$assert(WhmAuditEventWriter::updatePreview(true, $captureUpdateEvent)
    && WhmAuditEventWriter::updatePreview(false, $captureUpdateEvent)
    && WhmAuditEventWriter::updateApplyRequest(true, $captureUpdateEvent)
    && WhmAuditEventWriter::updateApplyRequest(false, $captureUpdateEvent)
    && WhmAuditEventWriter::updateStatusReconciled('interrupted', $captureUpdateEvent)
    && WhmAuditEventWriter::updateStatusReconciled('recovery_required', $captureUpdateEvent)
    && WhmAuditEventWriter::updateStatusReconciled('succeeded', $captureUpdateEvent)
    && WhmAuditEventWriter::updateStatusReconciled('failed', $captureUpdateEvent),
    'Write the fixed metadata-only updater event schemas.');
$assert(!WhmAuditEventWriter::updateStatusReconciled('queued', $captureUpdateEvent)
    && count($capturedUpdateEvents) === 8
    && $capturedUpdateEvents[0] === ['orm-whm', 'update_operation actor_uid=0 account=global action=update.preview result=success state=verified']
    && $capturedUpdateEvents[3][1] === 'update_operation actor_uid=0 account=global action=update.apply result=failure state=rejected'
    && $capturedUpdateEvents[6][1] === 'update_operation actor_uid=0 account=global action=update.status.reconcile result=success state=succeeded'
    && $capturedUpdateEvents[7][1] === 'update_operation actor_uid=0 account=global action=update.status.reconcile result=success state=failed',
    'Reject unrecognized updater states and emit only fixed root/global messages.');
$whmPage = file_get_contents(dirname(__DIR__) . '/packaging/whm/cgi/addon_open_redis_manager.php');
$assert(is_string($whmPage) && str_contains($whmPage, 'WhmAuditEventWriter::updatePreview')
    && str_contains($whmPage, 'WhmAuditEventWriter::updateApplyRequest')
    && str_contains($whmPage, "'update.status.reconcile'")
    && str_contains($whmPage, 'The updater action completed with the result shown above'),
    'Wire preview and queue audit events into the root-only WHM updater flow and expose missing audit writes.');

if (PHP_OS_FAMILY !== 'Windows' && function_exists('posix_geteuid')) {
    $auditRoot = sys_get_temp_dir() . '/orm-audit-file-' . bin2hex(random_bytes(8));
    $auditDirectory = $auditRoot . '/updates';
    $auditFile = $auditDirectory . '/update-audit.jsonl';
    $directoriesReady = mkdir($auditRoot, 0700) && chmod($auditRoot, 0711)
        && mkdir($auditDirectory, 0700);
    $fileReady = $directoriesReady && file_put_contents($auditFile, $updaterLine($now - 10, 'success') . "\n") !== false
        && chmod($auditFile, 0600);
    if ($fileReady) {
        $readProtectedFile = new ReflectionMethod(WhmAuditLog::class, 'readProtectedJsonlFile');
        $modeMap = [$auditRoot => 0711, $auditDirectory => 0700];
        $uid = posix_geteuid();
        $safeRead = $readProtectedFile->invoke(null, $auditFile, $modeMap, $uid);
        $wrongOwnerRead = $readProtectedFile->invoke(null, $auditFile, $modeMap, $uid + 1);
        $unsafeParentModeChanged = chmod($auditRoot, 0777);
        $unsafeParentRead = $readProtectedFile->invoke(null, $auditFile, $modeMap, $uid);
        $unsafeParentMode = fileperms($auditRoot);
        chmod($auditRoot, 0711);
        chmod($auditFile, 0644);
        $unsafeFileRead = $readProtectedFile->invoke(null, $auditFile, $modeMap, $uid);
        chmod($auditFile, 0600);
        $hardLink = $auditDirectory . '/linked-audit.jsonl';
        $hardLinkCreated = link($auditFile, $hardLink);
        $linkedFileRead = $hardLinkCreated ? $readProtectedFile->invoke(null, $hardLink, $modeMap, $uid) : ['status' => 'unavailable'];
        if ($hardLinkCreated) {
            unlink($hardLink);
        }
        $symbolicLink = $auditDirectory . '/symbolic-audit.jsonl';
        $symbolicLinkCreated = symlink($auditFile, $symbolicLink);
        $symbolicLinkRead = $symbolicLinkCreated
            ? $readProtectedFile->invoke(null, $symbolicLink, $modeMap, $uid)
            : ['status' => 'unavailable'];
        if ($symbolicLinkCreated) {
            unlink($symbolicLink);
        }
        file_put_contents($auditFile, str_repeat('x', 1048577));
        chmod($auditFile, 0600);
        $oversizedRead = $readProtectedFile->invoke(null, $auditFile, $modeMap, $uid);
        unlink($auditFile);
        rmdir($auditDirectory);
        rmdir($auditRoot);
        $assert($safeRead['status'] === 'ok' && count($safeRead['lines']) === 1
            && $unsafeParentModeChanged && is_int($unsafeParentMode) && ($unsafeParentMode & 0777) === 0777
            && $unsafeParentRead['status'] === 'unavailable' && $unsafeFileRead['status'] === 'unavailable'
            && $hardLinkCreated && $linkedFileRead['status'] === 'unavailable'
            && $wrongOwnerRead['status'] === 'unavailable'
            && $symbolicLinkCreated && $symbolicLinkRead['status'] === 'unavailable'
            && $oversizedRead['status'] === 'truncated' && $oversizedRead['lines'] === [],
            'Enforce updater file safety: ' . json_encode([
                'safe' => $safeRead['status'] ?? null,
                'parent_mode_changed' => $unsafeParentModeChanged,
                'parent_mode' => is_int($unsafeParentMode) ? sprintf('%04o', $unsafeParentMode & 07777) : null,
                'parent' => $unsafeParentRead['status'] ?? null,
                'file_mode' => $unsafeFileRead['status'] ?? null,
                'hard_link_created' => $hardLinkCreated,
                'hard_link' => $linkedFileRead['status'] ?? null,
                'owner' => $wrongOwnerRead['status'] ?? null,
                'symlink_created' => $symbolicLinkCreated,
                'symlink' => $symbolicLinkRead['status'] ?? null,
                'oversized' => $oversizedRead['status'] ?? null,
                'oversized_rows' => count($oversizedRead['lines'] ?? []),
            ], JSON_UNESCAPED_SLASHES));
    } else {
        if (is_file($auditFile)) {
            unlink($auditFile);
        }
        if (is_dir($auditDirectory)) {
            rmdir($auditDirectory);
        }
        if (is_dir($auditRoot)) {
            rmdir($auditRoot);
        }
        $assert(false, 'Create the isolated updater audit-file security fixture.');
    }
}

fwrite(STDOUT, "WHM audit log checks passed: {$checks}\n");
