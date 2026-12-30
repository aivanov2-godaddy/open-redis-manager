<?php
declare(strict_types=1);

require dirname(__DIR__) . '/src/Orm/Cpanel/BrokerClient.php';

$checks = 0;
$assert = static function (bool $ok, string $message) use (&$checks): void {
    ++$checks;
    if (!$ok) {
        throw new RuntimeException($message);
    }
};
$counts = array_fill_keys([
    'identity_unavailable', 'manifest_unavailable', 'service_unavailable',
    'service_failed', 'service_stopped', 'service_transitioning',
    'metrics_stale', 'metrics_unavailable', 'service_running', 'scan_unavailable',
], 0);
$counts['service_running'] = 1;
$jobId = str_repeat('a', 32);
$valid = [
    'audit_logged' => true,
    'counts' => $counts,
    'coverage' => 'complete',
    'entries' => [[
        'username' => 'fixture1', 'backend' => 'redis', 'state' => 'running',
        'metrics_coverage' => 'fresh', 'finding' => 'service_running',
    ]],
    'job_id' => $jobId,
    'remaining' => 0,
    'scanned' => 1,
    'success' => true,
    'total' => 1,
    'version' => 1,
];
$wire = static fn (array $value): string => json_encode($value, JSON_THROW_ON_ERROR) . "\n";
$reply = $wire($valid);
$requests = [];
$client = new \Orm\Cpanel\BrokerClient(static function (string $request) use (&$reply, &$requests): string {
    $requests[] = $request;
    return $reply;
});

$assert($client->requestFleetMaintenance('start') === $valid, 'accept a strict bounded result');
$assert($requests[0] === "{\"operation\":\"fleet.maintenance.start\",\"version\":1}\n",
    'send only the fixed start operation');
$nextValid = $valid;
$nextValid['scanned'] = 2;
$nextValid['total'] = 2;
$nextValid['counts']['service_running'] = 2;
$nextValid['entries'][0]['username'] = 'fixture2';
$reply = $wire($nextValid);
$assert($client->requestFleetMaintenance('next', $jobId, 1) === $nextValid,
    'resume is bound to the returned job ID and previous scanned count');
$assert($requests[1] === '{"after_scanned":1,"job_id":"' . $jobId
    . '","operation":"fleet.maintenance.next","version":1}' . "\n",
    'send only the fixed next operation and canonical cursor');
$assert($client->requestFleetMaintenance('next', $jobId) === null,
    'reject cursorless Next before the socket');
$assert($client->requestFleetMaintenance('next', '../bad', 1) === null,
    'reject a malformed job ID before the socket');
$assert($client->requestFleetMaintenance('next', $jobId, 10001) === null,
    'reject an out-of-range cursor before the socket');
$assert($client->requestFleetMaintenance('start', null, 1) === null,
    'Start cannot carry a cursor');
$assert(count($requests) === 2, 'invalid input never reaches the broker');
foreach (['operation_in_progress', 'rate_limited'] as $error) {
    $failure = ['error' => $error, 'success' => false, 'version' => 1];
    $reply = $wire($failure);
    $assert($client->requestFleetMaintenance('next', $jobId, 1) === $failure,
        'preserve a bounded transient error so WHM can offer an explicit retry');
    $reply = $wire($failure + ['detail' => 'private']);
    $assert($client->requestFleetMaintenance('next', $jobId, 1) === null,
        'reject extra fields on a transient error');
}
$reply = $wire($nextValid);
$assert($client->requestFleetMaintenance('next', $jobId, 1) === $nextValid
    && count(array_unique(array_slice($requests, 1))) === 1,
    'each explicit retry sends the original Next frame with the same job and cursor');
$oversizedPage = $nextValid;
$oversizedPage['scanned'] = 18;
$oversizedPage['total'] = 18;
$oversizedPage['counts']['service_running'] = 18;
$reply = $wire($oversizedPage);
$assert($client->requestFleetMaintenance('next', $jobId, 0) === null,
    'reject a page more than 16 candidates ahead of the requested cursor');
$reply = $wire($nextValid);
$assert($client->requestFleetMaintenance('next', $jobId, 2) === null,
    'reject a Next response without cursor progress');
$extraRow = $nextValid;
array_unshift($extraRow['entries'], [
    'username' => 'fixture1', 'backend' => 'redis', 'state' => 'running',
    'metrics_coverage' => 'fresh', 'finding' => 'service_running',
]);
$reply = $wire($extraRow);
$assert($client->requestFleetMaintenance('next', $jobId, 1) === null,
    'reject more visible rows than the page cursor advanced');

$changed = $valid;
$changed['coverage'] = 'partial';
$reply = $wire($changed);
$assert($client->requestFleetMaintenance('start') === null, 'reject false partial coverage');
$changed = $valid;
$changed['counts']['service_running'] = 0;
$reply = $wire($changed);
$assert($client->requestFleetMaintenance('start') === null, 'reject counts that do not sum to scanned');
$changed = $valid;
$changed['entries'][0]['finding'] = 'identity_unavailable';
$reply = $wire($changed);
$assert($client->requestFleetMaintenance('start') === null, 'never accept unverified identity in a row');
$changed = $valid;
$changed['entries'][0]['state'] = 'stopped';
$reply = $wire($changed);
$assert($client->requestFleetMaintenance('start') === null, 'reject contradictory row evidence');
$changed = $valid;
$changed['secret'] = 'must-not-appear';
$reply = $wire($changed);
$assert($client->requestFleetMaintenance('start') === null, 'reject unknown sensitive fields');
$reply = $wire($valid) . $wire($valid);
$assert($client->requestFleetMaintenance('start') === null, 'reject multiple broker frames');
$reply = str_repeat('x', 32769) . "\n";
$assert($client->requestFleetMaintenance('start') === null, 'reject oversized broker output');
$reply = $wire(['error' => 'invalid_request', 'success' => false, 'version' => 1]);
$assert(($client->requestFleetMaintenance('start')['error'] ?? null) === 'invalid_request',
    'accept an older broker rejection without treating it as success');
$reply = '';
$assert($client->requestFleetMaintenance('start') === null, 'older or unavailable broker produces no fabricated result');
$reply = $wire(['cancelled' => true, 'success' => true, 'version' => 1]);
$assert(($client->requestFleetMaintenance('cancel', $jobId)['cancelled'] ?? false) === true,
    'accept a strict cancellation acknowledgement');
$assert($client->requestFleetMaintenance('start') === null, 'cancellation cannot masquerade as a scan result');

echo "WHM fleet maintenance client checks passed: {$checks}\n";
