<?php
declare(strict_types=1);

require dirname(__DIR__) . '/src/Orm/Cpanel/BrokerClient.php';

use Orm\Cpanel\BrokerClient;

$checks = 0;
$assert = static function (bool $ok, string $message) use (&$checks): void {
    ++$checks;
    if (!$ok) {
        throw new RuntimeException($message);
    }
};
$line = static fn (array $reply): string => json_encode($reply, JSON_THROW_ON_ERROR) . "\n";
$captured = [];
$reply = [];
$client = new BrokerClient(static function (string $request) use (&$captured, &$reply, $line): string {
    $captured[] = $request;
    return $line($reply);
});

$reply = ['reason' => 'worker_unavailable', 'submit_ready' => false, 'success' => true, 'version' => 1];
$assert($client->fleetBackupJobCapabilities() === $reply
    && end($captured) === "{\"operation\":\"fleet.backup.job.capabilities\",\"version\":1}\n",
    'read-only capabilities use one exact frame and a fixed unavailable result');
$reply['private_path'] = '/private';
$assert($client->fleetBackupJobCapabilities() === null, 'capabilities reject extra private fields');
$reply = ['reason' => 'ready', 'submit_ready' => true, 'success' => true, 'version' => 1];
$assert($client->fleetBackupJobCapabilities() === $reply,
    'client can validate a future ready response only with the fixed ready reason');
$reply['reason'] = 'worker_unavailable';
$assert($client->fleetBackupJobCapabilities() === null, 'readiness and reason must agree');
$reply = ['error' => 'invalid_request', 'success' => false, 'version' => 1];
$assert($client->fleetBackupJobCapabilities() === $reply,
    'an older broker response is a fixed unavailable result');

$requestId = str_repeat('a', 32);
$jobId = str_repeat('b', 32);
$issuedAt = 1_798_000_000;
$reply = ['job_id' => $jobId, 'state' => 'queued', 'success' => true, 'version' => 1];
$assert($client->submitFleetBackupJob($requestId, $issuedAt) === $reply
    && end($captured) === '{"confirmation":"partial_results_possible","issued_at":1798000000,'
        . '"operation":"fleet.backup.job.submit","request_id":"' . $requestId . '","version":1}' . "\n",
    'submit sends only fixed confirmation and replay fields');
$before = count($captured);
$assert($client->submitFleetBackupJob(strtoupper($requestId), $issuedAt) === null
    && count($captured) === $before, 'invalid nonce never reaches broker');
$reply['private_path'] = '/private';
$assert($client->submitFleetBackupJob($requestId, $issuedAt) === null,
    'submit rejects extra response fields');
$reply = ['error' => 'job_active', 'success' => false, 'version' => 1];
$assert($client->submitFleetBackupJob($requestId, $issuedAt) === $reply,
    'active-job denial stays explicit');
$reply = ['error' => 'worker_unavailable', 'success' => false, 'version' => 1];
$assert($client->submitFleetBackupJob($requestId, $issuedAt) === $reply,
    'worker admission denial stays explicit');
$reply = ['error' => 'unrecognized', 'success' => false, 'version' => 1];
$assert($client->submitFleetBackupJob($requestId, $issuedAt) === null,
    'unknown broker error is not trusted');

$reply = ['active' => false, 'success' => true, 'version' => 1];
$assert($client->fleetBackupJobStatus() === $reply
    && end($captured) === "{\"offset\":0,\"operation\":\"fleet.backup.job.status\",\"version\":1}\n",
    'empty initialized queue has no invented job');
$counts = array_fill_keys(['discovered', 'eligible', 'skipped', 'unknown', 'pending', 'completed',
    'failed', 'in_progress', 'malformed', 'cap_exceeded'], 0);
$counts['discovered'] = 1;
$counts['skipped'] = 1;
$reply = [
    'active' => false, 'job_id' => $jobId, 'state' => 'partial', 'created' => $issuedAt,
    'updated' => $issuedAt + 1, 'counts' => $counts,
    'entries' => [['name' => 'ormfixture', 'state' => 'skipped', 'reason' => 'stopped']],
    'offset' => 0, 'next_offset' => null, 'total_rows' => 1,
    'success' => true, 'version' => 1,
];
$assert($client->fleetBackupJobStatus($jobId) === $reply
    && end($captured) === '{"job_id":"' . $jobId
        . '","offset":0,"operation":"fleet.backup.job.status","version":1}' . "\n",
    'status validates a fixed result and sends only opaque ID and offset');
$partialPage = $reply;
$reply['entries'] = [];
$reply['next_offset'] = 0;
$assert($client->fleetBackupJobStatus($jobId) === null, 'reject a continuation that never advances');
$reply = $partialPage;
$reply['total_rows'] = 2;
$reply['next_offset'] = 1;
$assert($client->fleetBackupJobStatus($jobId) === null, 'reject a short nonfinal page');
$reply['entries'][] = $reply['entries'][0];
$reply['next_offset'] = null;
$assert($client->fleetBackupJobStatus($jobId) === null, 'reject duplicate account outcomes');
$reply = $partialPage;
$reply['state'] = 'complete';
$assert($client->fleetBackupJobStatus($jobId) === null, 'reject complete status with missing receipts');
$reply['counts']['skipped'] = 0;
$reply['counts']['eligible'] = $reply['counts']['completed'] = 1;
$assert($client->fleetBackupJobStatus($jobId) === null, 'reject a skipped account marked complete');
$reply['entries'][0] = ['name' => 'ormfixture', 'state' => 'completed', 'reason' => 'none'];
$assert($client->fleetBackupJobStatus($jobId) === $reply, 'accept reconciled completed coverage');
$reply['counts']['unknown'] = 1;
$assert($client->fleetBackupJobStatus($jobId) === null, 'reject complete status with unknown coverage');
$reply = $partialPage;
$reply['entries'][0]['private_path'] = '/private';
$assert($client->fleetBackupJobStatus($jobId) === null,
    'status rejects extra account fields');
unset($reply['entries'][0]['private_path']);
$reply['entries'][0]['name'] = '<script>';
$assert($client->fleetBackupJobStatus($jobId) === null,
    'status rejects malformed account name');
$reply['entries'][0]['name'] = 'ormfixture';
$reply['active'] = true;
$assert($client->fleetBackupJobStatus($jobId) === null,
    'terminal status cannot claim an active job');
$reply['active'] = false;
$reply['next_offset'] = 1;
$assert($client->fleetBackupJobStatus($jobId) === null,
    'status rejects a false continuation offset');
$reply['next_offset'] = null;
$assert($client->fleetBackupJobStatus(str_repeat('c', 32)) === null,
    'status cannot substitute a different job ID');
$reply['offset'] = 10000;
$reply['entries'] = [];
$assert($client->fleetBackupJobStatus($jobId, 10000) === $reply,
    'a bounded offset past the last account accepts the broker empty page');
$reply['entries'] = (object) [];
$assert($client->fleetBackupJobStatus($jobId, 10000) === null, 'reject an empty object as a status list');
$reply = $partialPage;
$reply['entries'] = (object) $reply['entries'];
$assert($client->fleetBackupJobStatus($jobId) === null, 'reject numeric property names as status rows');
$reply = $partialPage;
$reply['offset'] = 0;
$reply['entries'] = [['name' => 'ormfixture', 'state' => 'skipped', 'reason' => 'stopped']];
$reply = ['error' => 'job_not_found', 'success' => false, 'version' => 1];
$assert($client->fleetBackupJobStatus($jobId) === $reply,
    'missing job remains an explicit fixed error');

$reply = [
    'jobs' => [[
        'job_id' => $jobId, 'state' => 'partial', 'created' => $issuedAt,
        'updated' => $issuedAt + 1, 'counts' => $counts,
    ]],
    'total_jobs' => 1, 'truncated' => false, 'success' => true, 'version' => 1,
];
$assert($client->fleetBackupJobHistory() === $reply
    && end($captured) === "{\"operation\":\"fleet.backup.job.history\",\"version\":1}\n",
    'history accepts one bounded fixed summary');
$oneReceipt = $reply;
$reply['jobs'] = (object) $reply['jobs'];
$assert($client->fleetBackupJobHistory() === null, 'history rejects a numeric-keyed object as a list');
$reply['total_jobs'] = 0;
$reply['jobs'] = (object) [];
$assert($client->fleetBackupJobHistory() === null, 'history rejects an empty object as an empty queue');
$reply['jobs'] = [];
$assert($client->fleetBackupJobHistory() === $reply, 'initialized empty queue uses a real JSON list');
$reply['truncated'] = true;
$assert($client->fleetBackupJobHistory() === null, 'empty history cannot be truncated');
$reply = $oneReceipt;
$reply['jobs'][0]['state'] = 'complete';
$assert($client->fleetBackupJobHistory() === null, 'reject complete history with skipped accounts');
$reply['jobs'][0]['state'] = 'partial';
$reply['jobs'][0]['request_id'] = $requestId;
$assert($client->fleetBackupJobHistory() === null,
    'history rejects a leaked replay ID');
unset($reply['jobs'][0]['request_id']);
$reply['total_jobs'] = 2;
$assert($client->fleetBackupJobHistory() === null,
    'history rejects inconsistent totals');
$reply = ['error' => 'invalid_request', 'success' => false, 'version' => 1];
$assert($client->fleetBackupJobHistory() === $reply,
    'old broker history denial cannot become an empty history claim');

fwrite(STDOUT, "Fleet backup job client checks passed: {$checks}\n");
