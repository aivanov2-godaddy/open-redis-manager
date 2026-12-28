<?php
declare(strict_types=1);

require __DIR__ . '/../integrations/whmcs/modules/addons/orm_events/lib/EventReceiver.php';

use OpenRedisManager\Whmcs\EventReceiver;

$checks = 0;
function check(bool $condition, string $message): void
{
    global $checks;
    ++$checks;
    if (!$condition) {
        fwrite(STDERR, "FAIL: $message\n");
        exit(1);
    }
}

$now = 1795220000;
$keyHex = str_repeat('6b', 32);
$event = [
    'event_id' => '0123456789abcdef0123456789abcdef',
    'event_type' => 'instance.started',
    'metadata' => ['backend' => 'redis'],
    'occurred_at' => '2026-11-21T00:13:20Z',
    'schema_version' => 1,
];
$body = json_encode($event, JSON_THROW_ON_ERROR);
check($body === '{"event_id":"0123456789abcdef0123456789abcdef","event_type":"instance.started","metadata":{"backend":"redis"},"occurred_at":"2026-11-21T00:13:20Z","schema_version":1}', 'matches ORM Perl canonical bytes');
$headers = [
    'content-type' => 'application/json',
    'x-orm-schema-version' => '1',
    'x-orm-event-id' => $event['event_id'],
    'x-orm-event-timestamp' => $event['occurred_at'],
    'x-orm-signature' => hash_hmac('sha256', $body, hex2bin($keyHex)),
];
$settings = [
    'enabled' => 'on',
    'signing_key' => $keyHex,
    'map' => [
        'backend.selected' => 'Ignore', 'policy.denied' => 'Ignore',
        'quota.reached' => 'Ignore', 'instance.provisioned' => 'Ignore',
        'instance.started' => 'Record', 'instance.stopped' => 'Ignore',
        'instance.restarted' => 'Ignore', 'instance.failed' => 'Ignore',
    ],
];
$seen = [];
$calls = [];
$record = static function (string $id, string $type, string $action, int $receivedAt) use (&$seen, &$calls): string {
    $calls[] = [$id, $type, $action, $receivedAt];
    if (isset($seen[$id])) {
        return 'duplicate';
    }
    $seen[$id] = true;
    return 'inserted';
};
$run = static function ($method = 'POST', $h = null, $b = null, $s = null, $time = null, $sink = null)
    use ($headers, $body, $settings, $now, $record): array {
    return EventReceiver::handle($method, $h ?? $headers, $b ?? $body, $s ?? $settings, $sink ?? $record, $time ?? $now);
};
$signed = static function (string $raw, array $originalHeaders = []) use ($headers, $keyHex): array {
    $signedHeaders = $originalHeaders ?: $headers;
    $signedHeaders['x-orm-signature'] = hash_hmac('sha256', $raw, hex2bin($keyHex));
    return $signedHeaders;
};

check($run('GET') === [405, 'method_not_allowed'], 'rejects non-POST requests');
check($run('POST', null, null, array_replace($settings, ['enabled' => ''])) === [503, 'unavailable'], 'disabled by default');
check($run('POST', null, null, array_replace($settings, ['signing_key' => ''])) === [503, 'unavailable'], 'missing signing key fails closed');
check($run('POST', array_replace($headers, ['content-type' => 'text/plain'])) === [400, 'invalid_request'], 'requires JSON content type');
check($run('POST', null, str_repeat('x', 16385)) === [400, 'invalid_request'], 'bounds request bytes');
check($run('POST', array_replace($headers, ['x-orm-signature' => str_repeat('0', 64)])) === [401, 'unauthorized'], 'rejects incorrect HMAC');
check($run('POST', array_replace($headers, ['x-orm-schema-version' => '2'])) === [400, 'invalid_request'], 'rejects unsupported header schema');
check($run('POST', array_replace($headers, ['x-orm-event-id' => 'missing'])) === [400, 'invalid_request'], 'validates event ID header');
check($run('POST', array_replace($headers, ['x-orm-event-timestamp' => 'bad'])) === [400, 'invalid_request'], 'validates timestamp header');
check($calls === [], 'unauthorized and malformed requests never reach storage');

check($run() === [202, 'recorded'], 'records a verified event');
check($calls[0] === [$event['event_id'], 'instance.started', 'record', $now], 'passes only fixed metadata to storage');
check($run() === [200, 'duplicate'], 'idempotently accepts duplicate delivery');

$later = $event;
$later['event_id'] = '1123456789abcdef0123456789abcdef';
$later['event_type'] = 'instance.stopped';
$laterBody = json_encode($later, JSON_THROW_ON_ERROR);
$laterHeaders = $signed($laterBody, array_replace($headers, ['x-orm-event-id' => $later['event_id']]));
check($run('POST', $laterHeaders, $laterBody) === [202, 'ignored'], 'configured Ignore is a durable receipt');
check($run('POST', $laterHeaders, $laterBody) === [200, 'duplicate'], 'ignored delivery also deduplicates');

$wrongId = array_replace($event, ['event_id' => '2123456789abcdef0123456789abcdef']);
$wrongBody = json_encode($wrongId, JSON_THROW_ON_ERROR);
check($run('POST', $signed($wrongBody), $wrongBody) === [422, 'invalid_event'], 'binds body ID to header');
$extra = $event;
$extra['metadata']['account'] = 'forbidden';
$extraBody = json_encode($extra, JSON_THROW_ON_ERROR);
check($run('POST', $signed($extraBody), $extraBody) === [422, 'invalid_event'], 'rejects account identifiers');
$extra = $event;
$extra['unexpected'] = 'data';
$extraBody = json_encode($extra, JSON_THROW_ON_ERROR);
check($run('POST', $signed($extraBody), $extraBody) === [422, 'invalid_event'], 'rejects unknown envelope fields');
$unknown = array_replace($event, ['event_type' => 'billing.charge']);
$unknownBody = json_encode($unknown, JSON_THROW_ON_ERROR);
check($run('POST', $signed($unknownBody), $unknownBody) === [422, 'invalid_event'], 'rejects billing action outside catalog');
$stringVersion = array_replace($event, ['schema_version' => '1']);
$stringBody = json_encode($stringVersion, JSON_THROW_ON_ERROR);
check($run('POST', $signed($stringBody), $stringBody) === [422, 'invalid_event'], 'requires integer schema version');
$uncanonical = '{ "event_id": "0123456789abcdef0123456789abcdef", "event_type":"instance.started","metadata":{"backend":"redis"},"occurred_at":"2026-11-21T00:13:20Z","schema_version":1}';
check($run('POST', $signed($uncanonical), $uncanonical) === [422, 'invalid_event'], 'rejects noncanonical signed JSON');
$duplicateKey = str_replace('"schema_version":1', '"schema_version":1,"schema_version":1', $body);
check($run('POST', $signed($duplicateKey), $duplicateKey) === [422, 'invalid_event'], 'rejects duplicate JSON keys');

$stale = array_replace($event, ['occurred_at' => '2026-11-19T00:13:20Z']);
$staleBody = json_encode($stale, JSON_THROW_ON_ERROR);
$staleHeaders = $signed($staleBody, array_replace($headers, ['x-orm-event-timestamp' => $stale['occurred_at']]));
check($run('POST', $staleHeaders, $staleBody) === [422, 'invalid_event'], 'rejects expired event');
$future = array_replace($event, ['occurred_at' => '2026-11-21T00:14:21Z']);
$futureBody = json_encode($future, JSON_THROW_ON_ERROR);
$futureHeaders = $signed($futureBody, array_replace($headers, ['x-orm-event-timestamp' => $future['occurred_at']]));
check($run('POST', $futureHeaders, $futureBody) === [422, 'invalid_event'], 'rejects event more than 60 seconds ahead');
$invalidDate = array_replace($event, ['occurred_at' => '2026-02-31T00:00:00Z']);
$invalidBody = json_encode($invalidDate, JSON_THROW_ON_ERROR);
$invalidHeaders = $signed($invalidBody, array_replace($headers, ['x-orm-event-timestamp' => $invalidDate['occurred_at']]));
check($run('POST', $invalidHeaders, $invalidBody) === [422, 'invalid_event'], 'rejects impossible UTC dates');

$badMap = $settings;
$badMap['map']['instance.started'] = 'Bill';
check($run('POST', null, null, $badMap) === [503, 'unavailable'], 'refuses unknown action mapping');
check($run('POST', null, null, null, null, static function (): void { throw new RuntimeException('database down'); }) === [503, 'unavailable'], 'storage failure requests a bounded upstream retry');
check($run('POST', null, null, null, null, static function (): string { return 'full'; }) === [503, 'unavailable'], 'full receipt store refuses acceptance');

echo "WHMCS adapter receiver checks passed ($checks).\n";
