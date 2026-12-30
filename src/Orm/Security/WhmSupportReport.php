<?php
declare(strict_types=1);

namespace Orm\Security;

/** Rebuilds an account-neutral support report from a validated, root-only broker response. */
final class WhmSupportReport
{
    private const MAX_JSON_BYTES = 16384;
    private const USAGE_FRESH_SECONDS = 900;
    private const DIAGNOSTICS_FRESH_SECONDS = 60;
    private const DIAGNOSTIC_NUMBERS = [
        'blocked_clients', 'commands_per_second', 'connected_clients', 'database_keys',
        'evicted_keys', 'expired_keys', 'keyspace_hits', 'keyspace_misses', 'maxclients',
        'maxmemory_bytes', 'memory_peak_bytes', 'memory_used_bytes', 'uptime_seconds',
    ];

    /** @return array<string,mixed>|null */
    public static function build(?array $source, ?int $generatedAt = null): ?array
    {
        if (($source['success'] ?? null) !== true || ($source['audit_logged'] ?? null) !== true
            || ($source['action'] ?? null) !== 'diagnostics.export'
            || !in_array($source['backend'] ?? null, ['redis', 'valkey'], true)
            || !in_array($source['status_coverage'] ?? null, ['verified', 'unavailable'], true)
            || !in_array($source['state'] ?? null,
                ['running', 'stopped', 'starting', 'stopping', 'failed', 'unavailable'], true)
            || !in_array($source['diagnostics_coverage'] ?? null,
                ['fresh', 'not_running', 'unavailable'], true)) {
            return null;
        }
        $now = $generatedAt ?? time();
        if ($now < 1 || $now > 9_999_999_999) {
            return null;
        }
        $configuration = null;
        $preset = null;
        if ($source['status_coverage'] === 'verified') {
            $raw = $source['configuration'] ?? null;
            if ($source['state'] === 'unavailable' || !is_array($raw)
                || !in_array($source['preset'] ?? null,
                    ['wordpress', 'laravel', 'magento', 'session', 'generic'], true)
                || !is_int($raw['memory_mib'] ?? null) || !is_int($raw['maxclients'] ?? null)
                || !is_int($raw['timeout'] ?? null)
                || $raw['memory_mib'] < 8 || $raw['memory_mib'] > 64
                || $raw['maxclients'] < 10 || $raw['maxclients'] > 100
                || $raw['timeout'] < 0 || $raw['timeout'] > 300
                || !in_array($raw['maxmemory_policy'] ?? null, [
                    'allkeys-lru', 'allkeys-lfu', 'allkeys-random', 'volatile-lru',
                    'volatile-lfu', 'volatile-random', 'volatile-ttl', 'noeviction',
                ], true)) {
                return null;
            }
            $preset = $source['preset'];
            $configuration = [
                'memory_mib' => $raw['memory_mib'],
                'maxmemory_policy' => $raw['maxmemory_policy'],
                'maxclients' => $raw['maxclients'],
                'timeout' => $raw['timeout'],
            ];
        } elseif ($source['state'] !== 'unavailable') {
            return null;
        }

        $usage = $source['usage'] ?? null;
        if (!is_array($usage) || !in_array($usage['state'] ?? null, ['fresh', 'stale', 'unknown'], true)) {
            return null;
        }
        foreach (['connected_clients', 'client_limit', 'memory_limit_bytes', 'memory_used_bytes', 'sampled_at'] as $field) {
            if (!array_key_exists($field, $usage)) {
                return null;
            }
            if (($usage[$field] ?? null) !== null && !is_int($usage[$field])) {
                return null;
            }
        }
        foreach (['connected_clients', 'memory_used_bytes'] as $field) {
            if ($usage[$field] !== null && ($usage[$field] < 0 || $usage[$field] > 9_000_000_000_000_000)) {
                return null;
            }
        }
        if (($usage['client_limit'] !== null && ($usage['client_limit'] < 10 || $usage['client_limit'] > 100))
            || ($usage['memory_limit_bytes'] !== null && ($usage['memory_limit_bytes'] < 8_388_608
                || $usage['memory_limit_bytes'] > 67_108_864 || $usage['memory_limit_bytes'] % 1_048_576 !== 0))) {
            return null;
        }
        if ($usage['state'] === 'unknown') {
            if ($usage['connected_clients'] !== null || $usage['memory_used_bytes'] !== null
                || $usage['sampled_at'] !== null) {
                return null;
            }
        } elseif ($usage['connected_clients'] === null || $usage['memory_used_bytes'] === null
            || $usage['sampled_at'] === null || $usage['client_limit'] === null
            || $usage['memory_limit_bytes'] === null) {
            return null;
        }
        $capturedAt = $usage['sampled_at'];
        if ($capturedAt !== null && ($capturedAt < 1 || $capturedAt > $now)) {
            return null;
        }
        if (array_key_exists('generation', $usage)
            && !in_array($usage['generation'], ['verified', 'changed', 'unknown'], true)) {
            return null;
        }

        // Older brokers may omit generation or send a recent sample from a previous service.
        // Keep current manifest limits separate from the unverified measurements.
        if (($usage['generation'] ?? null) !== 'verified') {
            $usage['state'] = 'unknown';
            $usage['connected_clients'] = null;
            $usage['memory_used_bytes'] = null;
            $capturedAt = null;
        } elseif ($usage['state'] === 'fresh' && $capturedAt !== null
            && $now - $capturedAt > self::USAGE_FRESH_SECONDS) {
            $usage['state'] = 'stale';
        }

        $diagnostics = null;
        $diagnosticsAt = $source['diagnostics_captured_at'] ?? null;
        if ($source['diagnostics_coverage'] === 'fresh') {
            $raw = $source['diagnostics'] ?? null;
            if ($source['state'] !== 'running' || !is_array($raw)
                || !is_int($diagnosticsAt) || $diagnosticsAt < 1 || $diagnosticsAt > $now
                || !is_string($raw['server_version'] ?? null)
                || preg_match('/\A[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}(?:[-+][A-Za-z0-9.-]{1,24})?\z/', $raw['server_version']) !== 1) {
                return null;
            }
            $diagnostics = ['server_version' => $raw['server_version']];
            foreach (self::DIAGNOSTIC_NUMBERS as $field) {
                if (!is_int($raw[$field] ?? null) || $raw[$field] < 0
                    || $raw[$field] > 9_000_000_000_000_000) {
                    return null;
                }
                $diagnostics[$field] = $raw[$field];
            }
            if (($raw['backend'] ?? null) !== $source['backend']
                || $raw['memory_peak_bytes'] < $raw['memory_used_bytes']
                || $raw['connected_clients'] > $raw['maxclients']
                || $raw['maxclients'] < 1 || $raw['maxclients'] > 100_000) {
                return null;
            }
        } elseif (($source['diagnostics'] ?? null) !== null || $diagnosticsAt !== null
            || ($source['diagnostics_coverage'] === 'not_running' && $source['state'] === 'running')) {
            return null;
        }
        $diagnosticsCoverage = $source['diagnostics_coverage'];
        if ($diagnosticsCoverage === 'fresh' && $now - $diagnosticsAt > self::DIAGNOSTICS_FRESH_SECONDS) {
            $diagnosticsCoverage = 'unavailable';
            $diagnostics = null;
            $diagnosticsAt = null;
        }
        $partial = $source['status_coverage'] !== 'verified' || $usage['state'] !== 'fresh'
            || $diagnosticsCoverage !== 'fresh';
        return [
            'schema_version' => 1,
            'generated_at_utc' => gmdate('Y-m-d\TH:i:s\Z', $now),
            'partial' => $partial,
            'source' => 'orm_managed_direct',
            'instance' => [
                'coverage' => $source['status_coverage'],
                'backend' => $source['backend'],
                'state' => $source['state'],
                'preset' => $preset,
                'configuration' => $configuration,
            ],
            'usage' => [
                'source' => 'root_owned_snapshot',
                'coverage' => $usage['state'],
                'sampled_at_utc' => $capturedAt === null ? null : gmdate('Y-m-d\TH:i:s\Z', $capturedAt),
                'connected_clients' => $usage['connected_clients'],
                'client_limit' => $usage['client_limit'],
                'memory_limit_bytes' => $usage['memory_limit_bytes'],
                'memory_used_bytes' => $usage['memory_used_bytes'],
            ],
            'diagnostics' => [
                'coverage' => $diagnosticsCoverage,
                'sampled_at_utc' => $diagnosticsAt === null ? null : gmdate('Y-m-d\TH:i:s\Z', $diagnosticsAt),
                'values' => $diagnostics,
            ],
            'excluded_data' => [
                'account identifiers and filesystem paths',
                'credentials, tokens and connection secrets',
                'Redis keys, values and application sessions',
                'client addresses, logs, raw errors and command output',
            ],
        ];
    }

    public static function toJson(array $report): ?string
    {
        try {
            $json = json_encode($report, JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR) . "\n";
        } catch (\Throwable) {
            return null;
        }
        return strlen($json) <= self::MAX_JSON_BYTES ? $json : null;
    }
}
