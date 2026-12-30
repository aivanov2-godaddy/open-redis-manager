<?php
declare(strict_types=1);

namespace Orm\Backend;

/** Advisory only. This class never authorizes or applies a configuration change. */
final class PersistenceChangePreview
{
    /** @return array{current:int,proposed:int,direction:string,consequence:string,occupancy:?string,policy:array{ceiling:int,mode:string,exceeds:bool}|null}|null */
    public static function databaseCount(array $status, string $requested, int $now): ?array
    {
        $count = $status['saved_databases'] ?? null;
        $sampled = $status['sampled_at'] ?? null;
        if (($status['success'] ?? false) !== true
            || !in_array($status['backend'] ?? null, ['redis', 'valkey'], true)
            || ($status['service_state'] ?? null) !== 'running'
            || ($status['live_databases'] ?? null) !== 'matched'
            || ($status['live_scheduled_rdb'] ?? null) !== 'matched'
            || ($status['live_aof'] ?? null) !== 'matched'
            || !is_int($count) || $count < 1 || $count > 16
            || !is_int($sampled) || $sampled < $now - 60 || $sampled > $now + 5
            || preg_match('/\\A(?:[1-9]|1[0-6])\\z/', $requested) !== 1) {
            return null;
        }
        $proposed = (int) $requested;
        $direction = $proposed <=> $count;
        $ceiling = $status['policy_max_databases'] ?? null;
        $mode = $status['policy_mode'] ?? null;
        $policy = is_int($ceiling) && $ceiling >= 1 && $ceiling <= 16
            && in_array($mode, ['report-only', 'warn', 'enforce'], true)
            ? ['ceiling' => $ceiling, 'mode' => $mode, 'exceeds' => $proposed > $ceiling] : null;
        $highest = $status['highest_populated_database'] ?? null;
        $occupancy = $direction >= 0 ? null : (!is_int($highest) || $highest < -1 || $highest >= $count
            ? 'unknown' : ($highest >= $proposed ? 'populated' : 'none_observed'));
        return [
            'occupancy' => $occupancy,
            'policy' => $policy,
            'current' => $count,
            'proposed' => $proposed,
            'direction' => $direction < 0 ? 'decrease' : ($direction > 0 ? 'increase' : 'unchanged'),
            'consequence' => match ($direction) {
                -1 => 'Removing database indexes can discard data. Every removed index must be proven empty while writers are paused, with a verified safety snapshot.',
                1 => 'Adding database indexes may require a service restart and client interruption. Package ceilings and backend support must be verified before any change.',
                default => 'The proposed count matches the saved count. No database-count change is needed.',
            },
        ];
    }

    /** @return array{mode:string,consequence:string}|null */
    public static function persistenceMode(array $status, string $mode, int $now): ?array
    {
        $count = $status['saved_databases'] ?? null;
        if (!is_int($count) || self::databaseCount($status, (string) $count, $now) === null) {
            return null;
        }
        $consequence = match ($mode) {
            'none' => 'Scheduled RDB and AOF remain disabled. A restart can lose writes since the last independently verified snapshot.',
            'rdb' => 'Scheduled RDB requires an approved save schedule, disk and fork-memory headroom, and a verified completed snapshot. Failed saves can affect writes.',
            'aof' => 'AOF requires an explicit fsync policy and version-specific file handling. Initial conversion can consume disk and memory. Verify rewrite completion and recovery.',
            'both' => 'RDB and AOF require separate disk and memory preflights, a save schedule, an fsync policy, and verified recovery. Preserve prior persistence artifacts.',
            default => null,
        };
        return $consequence === null ? null : ['mode' => $mode, 'consequence' => $consequence];
    }

}
