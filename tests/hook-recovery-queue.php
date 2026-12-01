<?php
declare(strict_types=1);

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
