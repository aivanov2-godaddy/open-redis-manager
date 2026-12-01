<?php
declare(strict_types=1);

namespace Orm\Cpanel {
    function fsync($stream): bool
    {
        $GLOBALS['orm_test_sync_count'] = ($GLOBALS['orm_test_sync_count'] ?? 0) + 1;
        if (isset($GLOBALS['orm_test_sync_hook']) && is_callable($GLOBALS['orm_test_sync_hook'])) {
            ($GLOBALS['orm_test_sync_hook'])($GLOBALS['orm_test_sync_count']);
        }
        if (($GLOBALS['orm_test_sync_fail_at'] ?? 0) === $GLOBALS['orm_test_sync_count']) return false;
        return \fsync($stream);
    }
}
namespace {
require_once dirname(__DIR__) . '/src/Orm/Cpanel/HookRecoveryQueue.php';

if (PHP_OS_FAMILY !== 'Linux' || !function_exists('posix_geteuid') || posix_geteuid() !== 0) {
    fwrite(STDOUT, "Hook recovery queue requires Linux root; skipped.\n");
    exit(0);
}
$root = realpath(sys_get_temp_dir()) . '/orm-hook-recovery-test-' . bin2hex(random_bytes(8));
if (!mkdir($root, 0700) || !chmod($root, 0700)) throw new RuntimeException('fixture directory unavailable');
$queue = new \Orm\Cpanel\HookRecoveryQueue($root . '/queue');
$checks = 0;
$assert = static function (bool $ok, string $message) use (&$checks): void {
    if (!$ok) throw new RuntimeException($message);
    ++$checks;
};
try {
    $assert($queue->pending() === [], 'empty queue');
    $assert($queue->enqueue('invalid', 'validuser') === null, 'invalid action');
    $assert($queue->enqueue('auto_provision', '../invalid') === null, 'invalid account');
    $id = $queue->enqueue('auto_provision', 'ormtest');
    $assert(is_string($id) && preg_match('/\A[a-f0-9]{32}\z/', $id) === 1, 'durable enqueue');
    $record = $queue->pending();
    $assert(is_array($record) && count($record) === 1 && ($record[$id]['username'] ?? null) === 'ormtest', 'record read');
    $assert((fileperms($root . '/queue/' . $id . '.json') & 0777) === 0600, 'private record');
    $assert(!$queue->complete('../bad'), 'invalid resolution');
    $lock = fopen($root . '/queue/.lock', 'c+');
    $assert(is_resource($lock) && flock($lock, LOCK_EX | LOCK_NB), 'fixture acquired queue lock');
    $assert($queue->enqueue('auto_provision', 'ormtest') === null, 'lock contention fails closed');
    $assert($queue->pending() === null && !$queue->recoverInterrupted(), 'read and recovery fail on lock contention');
    flock($lock, LOCK_UN);
    fclose($lock);
    $assert($queue->complete($id), 'explicit resolution');
    $assert($queue->pending() === [], 'record removed');
    $id = $queue->enqueue('account.remove.cleanup', 'ormtest');
    $assert(is_string($id), 'removal request retained');
    file_put_contents($root . '/queue/' . $id . '.json', '{broken');
    $assert($queue->pending() === null, 'corrupt record blocks inspection');
    $assert(!$queue->complete($id), 'corrupt record not deleted');
    $assert($queue->enqueue('auto_provision', 'ormtest') === null, 'corrupt record blocks new writes');
    unlink($root . '/queue/' . $id . '.json');
    file_put_contents($root . '/queue/.unexpected', '');
    $assert($queue->pending() === null, 'unexpected file fails closed');
    unlink($root . '/queue/.unexpected');
    $id = $queue->enqueue('account.remove.cleanup', 'ormtest');
    $assert(is_string($id), 'queue usable after manual correction');
    chmod($root . '/queue/' . $id . '.json', 0644);
    $assert($queue->pending() === null && !$queue->complete($id), 'unsafe mode fails closed');
    chmod($root . '/queue/' . $id . '.json', 0600);
    $assert($queue->complete($id), 'safe mode allows explicit resolution');

    $foreignId = str_repeat('b', 32);
    $foreignPath = $root . '/queue/' . $foreignId . '.json';
    if (function_exists('posix_mkfifo')) {
        $assert(posix_mkfifo($foreignPath, 0600), 'create special-file fixture');
        $assert($queue->pending() === null && !$queue->complete($foreignId), 'special file is rejected without opening');
        unlink($foreignPath);
    }
    $assert(symlink('/dev/null', $foreignPath), 'create symlink fixture');
    $assert($queue->pending() === null && !$queue->complete($foreignId), 'record symlink rejected');
    unlink($foreignPath);

    $id = $queue->enqueue('account.remove.cleanup', 'ormtest');
    $path = $root . '/queue/' . $id . '.json';
    $tmp = $root . '/queue/.' . $id . '.tmp';
    $assert(is_string($id) && rename($path, $tmp), 'simulate interrupted pre-link write');
    $assert($queue->pending() === null && $queue->recoverInterrupted(), 'preserve complete unlinked record');
    $assert(isset($queue->pending()[$id]), 'recovered record remains pending');
    $assert(link($path, $tmp), 'simulate interruption after hard link');
    $assert($queue->pending() === null && $queue->recoverInterrupted(), 'remove redundant temporary link');
    $assert(isset($queue->pending()[$id]) && !file_exists($tmp), 'linked record remains pending');
    $assert($queue->complete($id), 'resolve recovered record');

    $id = $queue->enqueue('auto_provision', 'ormtest');
    $path = $root . '/queue/' . $id . '.json';
    $tmp = $root . '/queue/.' . $id . '.tmp';
    $assert(is_string($id) && rename($path, $tmp), 'prepare incomplete-write fixture');
    file_put_contents($tmp, '{broken');
    $assert(!$queue->recoverInterrupted() && file_exists($tmp), 'malformed temporary record preserved');
    unlink($tmp);

    $GLOBALS['orm_test_sync_count'] = 0;
    $GLOBALS['orm_test_sync_fail_at'] = 1;
    $assert($queue->enqueue('auto_provision', 'ormtest') === null, 'file sync failure reported');
    $GLOBALS['orm_test_sync_fail_at'] = 0;
    $assert($queue->pending() === [], 'failed file sync does not publish record');
    $GLOBALS['orm_test_sync_count'] = 0;
    $GLOBALS['orm_test_sync_fail_at'] = 2;
    $assert($queue->enqueue('auto_provision', 'ormtest') === null, 'pre-unlink directory sync failure reported as uncertain');
    $GLOBALS['orm_test_sync_fail_at'] = 0;
    $assert($queue->pending() === null && $queue->recoverInterrupted(), 'pre-unlink uncertainty retains both names for recovery');
    $entries = $queue->pending();
    $assert(is_array($entries) && count($entries) === 1, 'recovered uncertain record remains visible');
    $assert($queue->complete((string) array_key_first($entries)), 'resolve uncertain record');
    $GLOBALS['orm_test_sync_count'] = 0;
    $GLOBALS['orm_test_sync_fail_at'] = 3;
    $assert($queue->enqueue('auto_provision', 'ormtest') === null, 'post-unlink directory sync failure reported as uncertain');
    $GLOBALS['orm_test_sync_fail_at'] = 0;
    $entries = $queue->pending();
    $assert(is_array($entries) && count($entries) === 1 && $queue->recoverInterrupted(), 'post-unlink record remains recoverable');
    $assert($queue->complete((string) array_key_first($entries)), 'resolve post-unlink uncertain record');

    foreach ([false, true] as $alreadyLinked) {
        $id = $queue->enqueue('account.remove.cleanup', 'ormtest');
        $path = $root . '/queue/' . $id . '.json';
        $tmp = $root . '/queue/.' . $id . '.tmp';
        $assert(is_string($id) && rename($path, $tmp), 'prepare interrupted record for sync failure');
        if ($alreadyLinked) $assert(link($tmp, $path), 'prepare already-linked record');
        $GLOBALS['orm_test_sync_count'] = 0;
        $GLOBALS['orm_test_sync_fail_at'] = 2;
        $assert(!$queue->recoverInterrupted() && file_exists($tmp) && file_exists($path),
            'recovery sync failure preserves both links');
        $GLOBALS['orm_test_sync_fail_at'] = 0;
        $queue = new \Orm\Cpanel\HookRecoveryQueue($root . '/queue');
        $assert($queue->recoverInterrupted() && isset($queue->pending()[$id]),
            'fresh queue object recovers interrupted sync');
        $assert($queue->complete($id), 'resolve sync-recovered record');

        $id = $queue->enqueue('account.remove.cleanup', 'ormtest');
        $path = $root . '/queue/' . $id . '.json';
        $tmp = $root . '/queue/.' . $id . '.tmp';
        $assert(is_string($id) && rename($path, $tmp), 'prepare post-unlink sync failure');
        if ($alreadyLinked) $assert(link($tmp, $path), 'prepare already-linked post-unlink fixture');
        $GLOBALS['orm_test_sync_count'] = 0;
        $GLOBALS['orm_test_sync_fail_at'] = 3;
        $assert(!$queue->recoverInterrupted() && !file_exists($tmp) && file_exists($path),
            'post-unlink sync failure preserves final record');
        $GLOBALS['orm_test_sync_fail_at'] = 0;
        $queue = new \Orm\Cpanel\HookRecoveryQueue($root . '/queue');
        $assert($queue->recoverInterrupted() && isset($queue->pending()[$id]),
            'fresh queue object resyncs post-unlink record');
        $assert($queue->complete($id), 'resolve post-unlink recovered record');
    }

    $firstId = $queue->enqueue('account.remove.cleanup', 'ormtest');
    $secondId = $queue->enqueue('auto_provision', 'ormtest');
    $firstPath = $root . '/queue/' . $firstId . '.json';
    $firstTmp = $root . '/queue/.' . $firstId . '.tmp';
    $secondPath = $root . '/queue/' . $secondId . '.json';
    $assert(is_string($firstId) && is_string($secondId) && rename($firstPath, $firstTmp), 'prepare mixed inventory');
    file_put_contents($secondPath, '{broken');
    $assert(!$queue->recoverInterrupted() && file_exists($firstTmp) && !file_exists($firstPath),
        'invalid inventory is rejected before recovering any record');
    unlink($secondPath);
    $assert($queue->recoverInterrupted() && $queue->complete($firstId), 'recover valid record after manual correction');

    $GLOBALS['orm_test_sync_count'] = 0;
    $GLOBALS['orm_test_sync_hook'] = static function (int $count) use ($root): void {
        if ($count !== 1) return;
        unset($GLOBALS['orm_test_sync_hook']);
        if (!rename($root . '/queue', $root . '/queue-original') || !mkdir($root . '/queue', 0700)
            || file_put_contents($root . '/queue/.lock', '') !== 0 || !chmod($root . '/queue/.lock', 0600)) {
            throw new RuntimeException('could not replace directory fixture');
        }
    };
    $assert($queue->enqueue('auto_provision', 'ormtest') === null, 'directory replacement prevents publication');
    unset($GLOBALS['orm_test_sync_hook']);
    $assert(count(scandir($root . '/queue')) === 3, 'replacement directory received no record');
    unlink($root . '/queue/.lock');
    rmdir($root . '/queue');
    $assert(rename($root . '/queue-original', $root . '/queue'), 'restore original directory fixture');
    $queue = new \Orm\Cpanel\HookRecoveryQueue($root . '/queue');
    $assert($queue->recoverInterrupted(), 'recover original directory after replacement');
    $entries = $queue->pending();
    $assert(is_array($entries) && count($entries) === 1 && $queue->complete((string) array_key_first($entries)),
        'resolve record from original directory');

    $created = [];
    for ($i = 0; $i < 256; ++$i) {
        $newId = $queue->enqueue('auto_provision', 'ormtest');
        if (!is_string($newId)) throw new RuntimeException('queue did not accept bounded capacity');
        $created[] = $newId;
    }
    $assert(count($queue->pending() ?? []) === 256, 'queue retains 256 pending records');
    $assert($queue->enqueue('auto_provision', 'ormtest') === null, 'queue rejects beyond capacity');
    foreach ($created as $createdId) unlink($root . '/queue/' . $createdId . '.json');
    $assert($queue->pending() === [], 'fixture removed capacity records');
    unlink($root . '/queue/.lock');
    symlink('/dev/null', $root . '/queue/.lock');
    $assert($queue->pending() === null, 'lock symlink rejected');
    unlink($root . '/queue/.lock');
} finally {
    foreach (glob($root . '/queue/*') ?: [] as $path) @unlink($path);
    foreach (glob($root . '/queue/.*') ?: [] as $path) {
        if (!in_array(basename($path), ['.', '..'], true)) @unlink($path);
    }
    @rmdir($root . '/queue');
    @rmdir($root);
}
fwrite(STDOUT, "Hook recovery queue checks passed: $checks.\n");
}
