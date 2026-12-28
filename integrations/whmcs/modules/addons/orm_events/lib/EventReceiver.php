<?php
declare(strict_types=1);

namespace OpenRedisManager\Whmcs;

use DateTimeImmutable;
use DateTimeZone;
use JsonException;
use Throwable;

/** The intentionally account-neutral ORM provider event v1 receiver. */
final class EventReceiver
{
    private const MAX_BODY_BYTES = 16384;
    private const MAX_AGE_SECONDS = 86400;

    private const BACKENDS = ['redis', 'valkey'];
    private const OPERATIONS = [
        'instance.provision', 'instance.start', 'instance.stop', 'instance.restart',
        'instance.configure', 'backup.create', 'backup.restore', 'backend.select',
    ];
    private const REASONS = [
        'not_authorized', 'quota_exceeded', 'policy_disabled', 'invalid_state',
        'unsupported_backend', 'service_failed',
    ];
    private const METADATA = [
        'backend.selected' => ['backend' => self::BACKENDS],
        'policy.denied' => ['operation' => self::OPERATIONS, 'reason_code' => self::REASONS],
        'quota.reached' => ['quota_kind' => ['instances', 'memory_mib']],
        'instance.provisioned' => ['backend' => self::BACKENDS],
        'instance.started' => ['backend' => self::BACKENDS],
        'instance.stopped' => ['backend' => self::BACKENDS],
        'instance.restarted' => ['backend' => self::BACKENDS],
        'instance.failed' => [
            'backend' => self::BACKENDS,
            'operation' => self::OPERATIONS,
            'reason_code' => self::REASONS,
        ],
    ];

    /** @return array{int, string} HTTP status and fixed response code. */
    public static function handle(
        string $method,
        array $headers,
        string $body,
        array $settings,
        callable $record,
        ?int $now = null
    ): array {
        if ($method !== 'POST') {
            return [405, 'method_not_allowed'];
        }
        $currentTime = $now ?? time();
        if (($settings['enabled'] ?? null) !== 'on') {
            return [503, 'unavailable'];
        }
        $keyHex = $settings['signing_key'] ?? null;
        if (!is_string($keyHex) || !preg_match('/\A[a-f0-9]{64}\z/D', $keyHex)) {
            return [503, 'unavailable'];
        }
        if (strlen($body) < 1 || strlen($body) > self::MAX_BODY_BYTES
            || ($headers['content-type'] ?? null) !== 'application/json') {
            return [400, 'invalid_request'];
        }

        $schema = $headers['x-orm-schema-version'] ?? null;
        $id = $headers['x-orm-event-id'] ?? null;
        $timestamp = $headers['x-orm-event-timestamp'] ?? null;
        $signature = $headers['x-orm-signature'] ?? null;
        if ($schema !== '1' || !is_string($id) || !preg_match('/\A[a-f0-9]{32}\z/D', $id)
            || !is_string($timestamp) || !preg_match('/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\z/D', $timestamp)
            || !is_string($signature) || !preg_match('/\A[a-f0-9]{64}\z/D', $signature)) {
            return [400, 'invalid_request'];
        }
        $key = hex2bin($keyHex);
        if ($key === false || !hash_equals(hash_hmac('sha256', $body, $key), $signature)) {
            return [401, 'unauthorized'];
        }

        try {
            $event = json_decode($body, true, 8, JSON_THROW_ON_ERROR);
        } catch (JsonException $error) {
            return [422, 'invalid_event'];
        }
        if (!self::validEvent($event, $id, $timestamp, $currentTime)
            || self::canonicalJson($event) !== $body) {
            return [422, 'invalid_event'];
        }

        $type = $event['event_type'];
        $map = $settings['map'] ?? null;
        if (!is_array($map) || !array_key_exists($type, $map)
            || !in_array($map[$type], ['Ignore', 'Record'], true)) {
            return [503, 'unavailable'];
        }
        $action = $map[$type] === 'Record' ? 'record' : 'ignore';
        try {
            $result = $record($id, $type, $action, $currentTime);
        } catch (Throwable $error) {
            return [503, 'unavailable'];
        }
        if ($result === 'duplicate') {
            return [200, 'duplicate'];
        }
        if ($result !== 'inserted') {
            return [503, 'unavailable'];
        }
        return [202, $action === 'record' ? 'recorded' : 'ignored'];
    }

    /** @param mixed $event */
    private static function validEvent($event, string $id, string $timestamp, int $now): bool
    {
        if (!is_array($event) || !self::exactKeys($event, [
            'event_id', 'event_type', 'metadata', 'occurred_at', 'schema_version',
        ]) || !isset($event['schema_version']) || $event['schema_version'] !== 1
            || $event['event_id'] !== $id || $event['occurred_at'] !== $timestamp
            || !is_string($event['event_type'])
            || !array_key_exists($event['event_type'], self::METADATA)) {
            return false;
        }
        $date = DateTimeImmutable::createFromFormat(
            '!Y-m-d\TH:i:s\Z', $timestamp, new DateTimeZone('UTC')
        );
        if ($date === false || $date->format('Y-m-d\TH:i:s\Z') !== $timestamp) {
            return false;
        }
        $epoch = $date->getTimestamp();
        if ($epoch < $now - self::MAX_AGE_SECONDS || $epoch > $now + 60) {
            return false;
        }
        $metadata = $event['metadata'];
        $fields = self::METADATA[$event['event_type']];
        if (!is_array($metadata) || !self::exactKeys($metadata, array_keys($fields))) {
            return false;
        }
        foreach ($fields as $field => $choices) {
            if (!is_string($metadata[$field]) || !in_array($metadata[$field], $choices, true)) {
                return false;
            }
        }
        return true;
    }

    private static function exactKeys(array $value, array $allowed): bool
    {
        $keys = array_keys($value);
        sort($keys, SORT_STRING);
        sort($allowed, SORT_STRING);
        return $keys === $allowed;
    }

    /** @param mixed $value */
    private static function canonicalJson($value): ?string
    {
        if (!is_array($value)) {
            return null;
        }
        $sorted = self::sortObject($value);
        try {
            return json_encode($sorted, JSON_THROW_ON_ERROR | JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE);
        } catch (JsonException $error) {
            return null;
        }
    }

    private static function sortObject(array $value): array
    {
        ksort($value, SORT_STRING);
        foreach ($value as $key => $child) {
            if (is_array($child)) {
                $value[$key] = self::sortObject($child);
            }
        }
        return $value;
    }
}
