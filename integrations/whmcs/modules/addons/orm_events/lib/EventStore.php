<?php
declare(strict_types=1);

namespace OpenRedisManager\Whmcs;

use PDOException;
use Throwable;
use WHMCS\Database\Capsule;

/** Deduplicated, bounded WHMCS-local operator activity; no customer linkage or payloads. */
final class EventStore
{
    private const MAX_RECEIPTS = 10000;
    private const RETENTION_SECONDS = 86520;

    public function record(string $id, string $type, string $action, int $now): string
    {
        try {
            $pdo = Capsule::connection()->getPdo();
            // ORM's sender has a ten-second total request budget.
            if ($pdo->exec('SET SESSION innodb_lock_wait_timeout = 2') === false) {
                return 'unavailable';
            }
            if (!$pdo->beginTransaction()) {
                return 'unavailable';
            }
            // A singleton row serializes quota and replay checks across concurrent requests.
            $lock = $pdo->query('SELECT id FROM mod_orm_events_control WHERE id = 1 FOR UPDATE');
            if ($lock === false || $lock->fetchColumn() != 1) {
                $pdo->rollBack();
                return 'unavailable';
            }
            $purge = $pdo->prepare('DELETE FROM mod_orm_events_receipts WHERE received_at < ?');
            if ($purge === false || !$purge->execute([$now - self::RETENTION_SECONDS])) {
                $pdo->rollBack();
                return 'unavailable';
            }
            $existing = $pdo->prepare('SELECT event_id FROM mod_orm_events_receipts WHERE event_id = ?');
            if ($existing === false || !$existing->execute([$id])) {
                $pdo->rollBack();
                return 'unavailable';
            }
            if ($existing->fetchColumn() === $id) {
                $pdo->commit();
                return 'duplicate';
            }
            $count = $pdo->query('SELECT COUNT(*) FROM mod_orm_events_receipts');
            if ($count === false || (int)$count->fetchColumn() >= self::MAX_RECEIPTS) {
                $pdo->rollBack();
                return 'full';
            }
            $insert = $pdo->prepare(
                'INSERT INTO mod_orm_events_receipts (event_id, received_at, event_type, action) VALUES (?, ?, ?, ?)'
            );
            if ($insert === false || !$insert->execute([$id, $now, $type, $action])) {
                $pdo->rollBack();
                return 'unavailable';
            }
            if (!$pdo->commit()) {
                return 'unavailable';
            }
            return 'inserted';
        } catch (PDOException $error) {
            if (isset($pdo) && $pdo->inTransaction()) {
                $pdo->rollBack();
            }
            $sqlState = (string)($error->errorInfo[0] ?? $error->getCode());
            if ($sqlState === '23000') {
                try {
                    $check = Capsule::connection()->getPdo()->prepare(
                        'SELECT event_id FROM mod_orm_events_receipts WHERE event_id = ?'
                    );
                    $check->execute([$id]);
                    if ($check->fetchColumn() === $id) {
                        return 'duplicate';
                    }
                } catch (Throwable $ignored) {
                    return 'unavailable';
                }
            }
            return 'unavailable';
        } catch (Throwable $error) {
            if (isset($pdo) && $pdo->inTransaction()) {
                $pdo->rollBack();
            }
            return 'unavailable';
        }
    }
}
