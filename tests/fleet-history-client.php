<?php
declare(strict_types=1);

require_once __DIR__ . '/../src/Orm/Cpanel/BrokerClient.php';

use Orm\Cpanel\BrokerClient;

function expectHistory(bool $condition, string $message): void
{
    if (!$condition) {
        throw new RuntimeException($message);
    }
}

function fixtureHistory(string $range): array
{
    $count = $range === '24h' ? 24 : 168;
    $first = intdiv(time(), 3600) * 3600 - ($count - 1) * 3600;
    $buckets = [];
    for ($index = 0; $index < $count; ++$index) {
        $start = $first + $index * 3600;
        $measured = $index === $count - 1;
        $buckets[] = [
            'bucket_start_at' => $start,
            'connected_clients' => $measured ? 2 : null,
            'coverage' => $measured ? 'partial' : 'unavailable',
            'measured_count' => $measured ? 1 : 0,
            'memory_used_bytes' => $measured ? 1024 : null,
            'missing_count' => $measured ? 1 : 2,
            'sampled_at' => $measured ? $start + 10 : null,
        ];
    }
    return [
        'bucket_seconds' => 3600,
        'buckets' => $buckets,
        'coverage' => 'partial',
        'partial' => true,
        'range' => $range,
        'scanned_count' => 2,
        'source' => 'orm_managed_direct',
        'success' => true,
        'unscanned_count' => 3,
        'unverified_count' => 1,
        'version' => 1,
    ];
}

function clientFor(array $reply, array &$requests): BrokerClient
{
    return new BrokerClient(static function (string $request) use ($reply, &$requests): string {
        $requests[] = $request;
        return json_encode($reply, JSON_THROW_ON_ERROR) . "\n";
    });
}

$requests = [];
$valid = fixtureHistory('24h');
$client = clientFor($valid, $requests);
expectHistory($client->requestFleetHistory('24h') === $valid, 'Rejecting a valid 24-hour history');
expectHistory($requests === ["{\"operation\":\"fleet.history\",\"range\":\"24h\",\"version\":1}\n"],
    'Fleet history request is not canonical');
expectHistory($client->requestFleetHistory('30d') === null && count($requests) === 1,
    'Unsupported range reached the broker');

$week = fixtureHistory('7d');
$weekRequests = [];
expectHistory(clientFor($week, $weekRequests)->requestFleetHistory('7d') === $week,
    'Rejecting a valid 7-day history');

$bad = $valid;
$bad['buckets'][0]['memory_used_bytes'] = 0;
$cases = [$bad];
$bad = $valid;
$bad['buckets'][1]['bucket_start_at'] += 3600;
$cases[] = $bad;
$bad = $valid;
$bad['buckets'][23]['missing_count'] = 0;
$cases[] = $bad;
$bad = $valid;
$bad['buckets'][23]['coverage'] = 'complete';
$cases[] = $bad;
$bad = $valid;
$bad['unscanned_count'] = 10000;
$cases[] = $bad;
$bad = $valid;
$bad['buckets'][23]['account_name'] = 'private';
$cases[] = $bad;
$bad = $valid;
foreach ($bad['buckets'] as &$bucket) {
    $bucket['bucket_start_at'] -= 24 * 3600;
    if ($bucket['sampled_at'] !== null) { $bucket['sampled_at'] -= 24 * 3600; }
}
unset($bucket);
$cases[] = $bad;
$bad = $valid;
foreach ($bad['buckets'] as &$bucket) {
    $bucket['bucket_start_at'] += 2 * 3600;
    if ($bucket['sampled_at'] !== null) { $bucket['sampled_at'] += 2 * 3600; }
}
unset($bucket);
$cases[] = $bad;
foreach ($cases as $index => $reply) {
    $discarded = [];
    expectHistory(clientFor($reply, $discarded)->requestFleetHistory('24h') === null,
        "Malformed fleet history case {$index} was accepted");
}

$oldBroker = new BrokerClient(static fn (string $request): string =>
    "{\"error\":\"invalid_request\",\"success\":false,\"version\":1}\n");
expectHistory($oldBroker->requestFleetHistory('24h') === null,
    'Older brokers must safely report history as unavailable');

echo "Fleet history client contract checks passed.\n";
