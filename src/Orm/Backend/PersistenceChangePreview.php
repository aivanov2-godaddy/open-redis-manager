<?php
declare(strict_types=1);

namespace Orm\Backend;

/** Advisory only. This class never authorizes or applies a configuration change. */
final class PersistenceChangePreview
{
    /** @return array{current:int,proposed:int,direction:string,consequence:string}|null */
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
        return [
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
}
