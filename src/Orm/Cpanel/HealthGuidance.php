<?php
declare(strict_types=1);

namespace Orm\Cpanel;

/** Turns validated account metrics into bounded, advisory-only health findings and a score. */
final class HealthGuidance
{
    private const STATES = ['not_configured', 'stopped', 'starting', 'running', 'stopping', 'failed'];
    private const SCORE_CHECKS = 4;
    private const FRESH_SECONDS = 900;
    private const SAVED_SECONDS = 30 * 86400;

    /** Recheck a validated broker sample against one clock for the whole response. */
    public static function usableSample(?array $metrics, int $now): ?array
    {
        $captured = $metrics['sampled_at'] ?? null;
        if (($metrics['success'] ?? null) !== true || !is_bool($metrics['stale'] ?? null)
            || !is_bool($metrics['retained'] ?? null) || !is_int($captured) || $captured < 1 || $captured > $now
            || $now - $captured > self::SAVED_SECONDS) {
            return null;
        }

        // A saved fallback remains historical even if captured seconds ago.
        if ($metrics['stale'] || $now - $captured > self::FRESH_SECONDS) {
            if (!$metrics['retained']) {
                return null;
            }
            $metrics['stale'] = true;
        }
        return $metrics;
    }

    /** @return array{state:string,score:array{value:int|null,coverage_percent:int,evaluated_checks:int,total_checks:int,label:string},checks:array<string,string>,findings:list<array{severity:string,title:string,detail:string,recommendation:string}>} */
    public static function build(?array $instanceStatus, ?array $metrics, ?int $now = null): array
    {
        $findings = [];
        $statusKnown = ($instanceStatus['success'] ?? null) === true
            && in_array($instanceStatus['state'] ?? null, self::STATES, true);
        if (!$statusKnown) {
            return self::result('unavailable', [[
                'severity' => 'info',
                'title' => 'Cache state could not be verified',
                'detail' => 'The broker did not return a verified instance state.',
                'recommendation' => 'Reload later. Contact your hosting provider if the status remains unavailable.',
            ]]);
        }

        $serviceState = $instanceStatus['state'];
        if ($serviceState === 'not_configured') {
            return self::result('setup', [[
                'severity' => 'info',
                'title' => 'No cache instance is configured',
                'detail' => 'Performance guidance is available after an instance has been initialized.',
                'recommendation' => 'Choose a setup preset to initialize your account cache.',
            ]]);
        }
        if ($serviceState === 'stopped' || $serviceState === 'failed') {
            $failed = $serviceState === 'failed';
            return self::result('attention', [[
                'severity' => $failed ? 'warning' : 'info',
                'title' => $failed ? 'Cache service needs attention' : 'Cache service is stopped',
                'detail' => $failed
                    ? 'The broker reports that the cache service failed.'
                    : 'A stopped cache cannot serve application requests.',
                'recommendation' => $failed
                    ? 'Check the service status and contact your hosting provider before retrying.'
                    : 'Start the cache when your application is ready to use it.',
            ]]);
        }
        if ($serviceState !== 'running') {
            return self::result('pending', [[
                'severity' => 'info',
                'title' => 'Cache service is changing state',
                'detail' => 'Performance findings are paused while the service is starting or stopping.',
                'recommendation' => 'Refresh the page after the service reaches a stable state.',
            ]]);
        }

        $metrics = self::usableSample($metrics, $now ?? time());
        if ($metrics === null) {
            return self::result('unavailable', [[
                'severity' => 'info',
                'title' => 'Current metrics are unavailable',
                'detail' => 'ORM could not verify current cache metrics, so it is not evaluating performance thresholds.',
                'recommendation' => 'Refresh later. Treat any saved sample as historical until a current sample is available.',
            ]]);
        }
        if ($metrics['stale']) {
            return self::result('stale', [[
                'severity' => 'info',
                'title' => 'Performance guidance is paused for stale metrics',
                'detail' => 'The displayed values are a saved sample, not a current reading.',
                'recommendation' => 'Wait for a current sample before acting on memory, client, or hit-ratio guidance.',
            ]]);
        }

        $configuration = $instanceStatus['config'] ?? null;
        $memoryLimitBytes = is_array($configuration) && is_int($configuration['memory_mib'] ?? null)
            && $configuration['memory_mib'] >= 8 && $configuration['memory_mib'] <= 64
            ? $configuration['memory_mib'] * 1024 * 1024
            : null;
        $checks = self::unknownChecks();
        $checks['service'] = 'pass';
        $evaluatedChecks = 1;
        $earnedChecks = 1; // A running state is verified by the account-scoped broker.
        if ($memoryLimitBytes !== null && is_int($metrics['memory_used_bytes'] ?? null)
            && $metrics['memory_used_bytes'] >= 0) {
            ++$evaluatedChecks;
            $memoryPercent = ($metrics['memory_used_bytes'] / $memoryLimitBytes) * 100;
            if ($memoryPercent >= 85) {
                $checks['memory'] = 'fail';
                $shownPercent = (string) (int) round($memoryPercent);
                $findings[] = [
                    'severity' => 'warning',
                    'title' => 'Memory use is approaching the configured limit',
                    'detail' => 'The current cache used-memory counter is about ' . $shownPercent . '% of the configured memory ceiling.',
                    'recommendation' => 'Review cache growth and eviction behavior. If the workload needs more capacity, ask your provider about the package limit before raising the setting.',
                ];
            } else {
                $checks['memory'] = 'pass';
                ++$earnedChecks;
            }
        }

        $clientLimit = is_array($configuration) && is_int($configuration['maxclients'] ?? null)
            && $configuration['maxclients'] >= 10 && $configuration['maxclients'] <= 100
            ? $configuration['maxclients']
            : null;
        if ($clientLimit !== null && is_int($metrics['connected_clients'] ?? null)
            && $metrics['connected_clients'] >= 0) {
            ++$evaluatedChecks;
            if (($metrics['connected_clients'] / $clientLimit) >= 0.85) {
                $checks['clients'] = 'fail';
                $findings[] = [
                    'severity' => 'warning',
                    'title' => 'Connected clients are near the configured limit',
                    'detail' => 'The current client count is at least 85% of the configured client ceiling.',
                    'recommendation' => 'Review application connection pooling and ask your provider before increasing the client ceiling.',
                ];
            } else {
                $checks['clients'] = 'pass';
                ++$earnedChecks;
            }
        }

        $hits = $metrics['keyspace_hits'] ?? null;
        $misses = $metrics['keyspace_misses'] ?? null;
        if (is_int($hits) && $hits >= 0 && is_int($misses) && $misses >= 0 && ($hits + $misses) >= 100) {
            ++$evaluatedChecks;
            $hitRatio = $hits / ($hits + $misses);
            if ($hitRatio < 0.5) {
                $checks['hit_ratio'] = 'fail';
                $findings[] = [
                    'severity' => 'review',
                    'title' => 'The cumulative cache hit ratio is below 50%',
                    'detail' => 'Fewer than half of the lookups in the current counters were cache hits.',
                    'recommendation' => 'Review whether the application is storing and reusing the intended cache entries. This cumulative ratio can change with workload and resets when the service restarts.',
                ];
            } else {
                $checks['hit_ratio'] = 'pass';
                ++$earnedChecks;
            }
        }

        $score = self::score($earnedChecks, $evaluatedChecks);

        if ($findings === []) {
            if ($score['value'] === null) {
                return self::result('unavailable', [[
                    'severity' => 'info',
                    'title' => 'There is not enough current data to score the cache',
                    'detail' => 'Fewer than three of the four account-scoped health checks could be verified from current metrics and settings.',
                    'recommendation' => 'Refresh after a current metrics sample is available. Ask your provider if settings or metrics remain unavailable.',
                ]], $score, $checks);
            }
            $findings[] = [
                'severity' => 'info',
                'title' => 'No current advisory thresholds were crossed',
                'detail' => 'This check covers configured memory, connected clients, and the cumulative hit ratio when enough lookups are available.',
                'recommendation' => 'Continue to review metrics over time. This result does not verify application connectivity or guarantee performance.',
            ];
            return self::result('clear', $findings, $score, $checks);
        }

        return self::result('review', $findings, $score, $checks);
    }

    /**
     * Adapt a broker-validated WHM direct-instance row to the same four-check
     * heuristic as cPanel. Legacy snapshots without hit/miss counters leave
     * that check unknown; no extra per-row Redis probe is made.
     *
     * @return array{state:string,score:array<string,int|string|null>,checks:array<string,string>,findings:list<array<string,string>>,sample_age_seconds:?int}
     */
    public static function buildForFleetEntry(array $entry, ?int $now = null): array
    {
        $now ??= time();
        $backend = $entry['backend'] ?? null;
        $state = $entry['state'] ?? null;
        if (!in_array($backend, ['redis', 'valkey'], true)
            || !is_string($state) || !in_array($state, self::STATES, true)) {
            return self::result('unavailable', [[
                'severity' => 'info', 'title' => 'Cache state could not be verified',
                'detail' => 'This row does not identify a verified ORM-managed direct instance.',
                'recommendation' => 'Review the account inventory before relying on health guidance.',
            ]]) + ['sample_age_seconds' => null];
        }

        $usage = $entry['usage'] ?? null;
        $usage = is_array($usage) ? $usage : [];
        $sampledAt = $usage['sampled_at'] ?? null;
        $age = is_int($sampledAt) && $sampledAt > 0 && $sampledAt <= $now
            ? $now - $sampledAt : null;
        $memoryLimit = $usage['memory_limit_bytes'] ?? null;
        $memoryMib = is_int($memoryLimit) && $memoryLimit >= 8 * 1048576
            && $memoryLimit <= 64 * 1048576 && $memoryLimit % 1048576 === 0
            ? intdiv($memoryLimit, 1048576) : null;
        $clientLimit = $usage['client_limit'] ?? null;
        $clientLimit = is_int($clientLimit) && $clientLimit >= 10 && $clientLimit <= 100
            ? $clientLimit : null;
        $metricState = $usage['state'] ?? null;
        $metricsAvailable = in_array($metricState, ['fresh', 'stale'], true)
            && $age !== null && is_int($usage['memory_used_bytes'] ?? null)
            && $usage['memory_used_bytes'] >= 0 && is_int($usage['connected_clients'] ?? null)
            && $usage['connected_clients'] >= 0;
        $fresh = $metricState === 'fresh' && $age !== null && $age <= self::FRESH_SECONDS;
        if ($state === 'running' && $fresh && $metricsAvailable
            && ($usage['generation'] ?? null) !== 'verified') {
            $changed = ($usage['generation'] ?? null) === 'changed';
            $checks = self::unknownChecks();
            $checks['service'] = 'pass';
            return self::result('unavailable', [[
                'severity' => 'info',
                'title' => 'Sample generation is not current',
                'detail' => $changed
                    ? 'The saved metrics no longer match the current service invocation or configuration file.'
                    : 'This sample has no verified service invocation and configuration file generation.',
                'recommendation' => 'Wait for a new verified metrics sample before using memory or client guidance.',
            ]], self::score(1, 1), $checks) + ['sample_age_seconds' => $age];
        }
        $guidance = self::build(
            ['success' => true, 'state' => $state,
                'config' => ['memory_mib' => $memoryMib, 'maxclients' => $clientLimit]],
            ['success' => $metricsAvailable, 'stale' => !$fresh, 'sampled_at' => $sampledAt, 'retained' => true,
                'memory_used_bytes' => $usage['memory_used_bytes'] ?? null,
                'connected_clients' => $usage['connected_clients'] ?? null,
                'keyspace_hits' => $usage['keyspace_hits'] ?? null,
                'keyspace_misses' => $usage['keyspace_misses'] ?? null],
            $now
        );
        $guidance['sample_age_seconds'] = $age;
        return $guidance;
    }

    /** @param list<array{severity:string,title:string,detail:string,recommendation:string}> $findings
     *  @param array{value:int|null,coverage_percent:int,evaluated_checks:int,total_checks:int,label:string}|null $score
     *  @param array<string,string>|null $checks
     *  @return array{state:string,score:array{value:int|null,coverage_percent:int,evaluated_checks:int,total_checks:int,label:string},checks:array<string,string>,findings:list<array{severity:string,title:string,detail:string,recommendation:string}>}
     */
    private static function result(string $state, array $findings, ?array $score = null, ?array $checks = null): array
    {
        return ['state' => $state, 'score' => $score ?? self::score(0, 0),
            'checks' => $checks ?? self::unknownChecks(), 'findings' => $findings];
    }

    /** @return array{service:string,memory:string,clients:string,hit_ratio:string} */
    private static function unknownChecks(): array
    {
        return ['service' => 'unknown', 'memory' => 'unknown',
            'clients' => 'unknown', 'hit_ratio' => 'unknown'];
    }

    /** @return array{value:int|null,coverage_percent:int,evaluated_checks:int,total_checks:int,label:string} */
    private static function score(int $earnedChecks, int $evaluatedChecks): array
    {
        $value = $evaluatedChecks >= 3
            ? (int) round(($earnedChecks / $evaluatedChecks) * 100)
            : null;
        $label = $value === null
            ? 'Not enough current data'
            : ($value >= 90 ? 'Strong signals' : ($value >= 70 ? 'Review suggested' : 'Needs attention'));

        return [
            'value' => $value,
            'coverage_percent' => (int) round(($evaluatedChecks / self::SCORE_CHECKS) * 100),
            'evaluated_checks' => $evaluatedChecks,
            'total_checks' => self::SCORE_CHECKS,
            'label' => $label,
        ];
    }
}
