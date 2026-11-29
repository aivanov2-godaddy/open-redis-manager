#!/usr/bin/env php
<?php
declare(strict_types=1);

/**
 * Live backup/restore smoke for a disposable, ORM-managed cPanel instance.
 * Run as the cPanel account whose instance is being tested. This script writes
 * synthetic keys and restore replaces that instance's complete dataset.
 */

function smokeAssert(bool $condition, string $message): void
{
    if (!$condition) {
        throw new RuntimeException($message);
    }
}

function smokeValidBackupId(mixed $id): bool
{
    return is_string($id)
        && preg_match('/\\Asnapshot-[0-9]{10}-[a-f0-9]{8}[.]rdb\\z/', $id) === 1;
}

function smokeRestoreMatches(mixed $result, string $selectedBackup): bool
{
    return is_array($result)
        && ($result['success'] ?? false) === true
        && ($result['state'] ?? null) === 'running'
        && ($result['backup_id'] ?? null) === $selectedBackup
        && smokeValidBackupId($result['safety_backup_id'] ?? null);
}

function smokeListContains(mixed $result, array $ids): bool
{
    if (!is_array($result) || ($result['success'] ?? false) !== true
        || !is_array($result['backups'] ?? null)) {
        return false;
    }

    $found = [];
    foreach ($result['backups'] as $backup) {
        if (is_array($backup) && smokeValidBackupId($backup['id'] ?? null)) {
            $found[$backup['id']] = true;
        }
    }

    foreach ($ids as $id) {
        if (!isset($found[$id])) {
            return false;
        }
    }

    return true;
}

function smokeSelfTest(): void
{
    $selected = 'snapshot-0000000001-a1b2c3d4.rdb';
    $safety = 'snapshot-0000000002-b2c3d4e5.rdb';
    smokeAssert(smokeValidBackupId($selected), 'accept a valid snapshot identifier');
    smokeAssert(!smokeValidBackupId('../dump.rdb'), 'reject a path-like snapshot identifier');
    smokeAssert(smokeRestoreMatches([
        'backup_id' => $selected,
        'safety_backup_id' => $safety,
        'state' => 'running',
        'success' => true,
    ], $selected), 'accept a successful restore with a safety snapshot');
    smokeAssert(!smokeRestoreMatches([
        'backup_id' => $selected,
        'state' => 'unavailable',
        'success' => false,
    ], $selected), 'reject an unsuccessful restore');
    smokeAssert(smokeListContains([
        'backups' => [['id' => $selected], ['id' => $safety]],
        'success' => true,
    ], [$selected, $safety]), 'verify selected and safety snapshots are listed');
    smokeAssert(!smokeListContains([
        'backups' => [['id' => $selected]],
        'success' => true,
    ], [$selected, $safety]), 'reject a missing safety snapshot');
    echo "PASS: offline backup/restore contract assertions\n";
}

function smokeRedisCommand(string $redisCli, string $socket, string ...$args): string
{
    $command = array_merge([$redisCli, '-s', $socket, '--raw'], $args);
    $pipes = [];
    $process = proc_open($command, [0 => ['pipe', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']], $pipes);
    if (!is_resource($process)) {
        throw new RuntimeException('could not start the Redis CLI');
    }

    fclose($pipes[0]);
    $stdout = stream_get_contents($pipes[1]);
    fclose($pipes[1]);
    fclose($pipes[2]);
    $status = proc_close($process);
    if ($status !== 0 || !is_string($stdout)) {
        throw new RuntimeException('the Redis CLI command failed');
    }

    return trim($stdout);
}

function smokePreflight(): array
{
    smokeAssert(getenv('ORM_DISPOSABLE_INSTANCE_ACK') === 'I_UNDERSTAND_RESTORE_REPLACES_DATA',
        'set ORM_DISPOSABLE_INSTANCE_ACK to the exact disposable-instance confirmation');

    $socket = getenv('ORM_TEST_REDIS_SOCKET');
    smokeAssert(is_string($socket) && str_starts_with($socket, '/')
        && !str_contains($socket, "\0") && !preg_match('~(?:^|/)\\.\\.(?:/|$)~', $socket),
        'set ORM_TEST_REDIS_SOCKET to an absolute Unix socket path');
    smokeAssert(@filetype($socket) === 'socket', 'ORM_TEST_REDIS_SOCKET must identify a Unix domain socket');

    $clientPath = getenv('ORM_BROKER_CLIENT_PHP') ?: '/usr/local/cpanel/3rdparty/orm/src/Orm/Cpanel/BrokerClient.php';
    smokeAssert(is_file($clientPath) && is_readable($clientPath),
        'set ORM_BROKER_CLIENT_PHP to the installed ORM BrokerClient.php');

    $redisCli = getenv('ORM_REDIS_CLI') ?: '/usr/bin/redis-cli';
    smokeAssert(str_starts_with($redisCli, '/') && is_executable($redisCli),
        'set ORM_REDIS_CLI to the absolute path of an executable redis-cli');

    return [$socket, $clientPath, $redisCli];
}

try {
    $mode = $argv[1] ?? '';
    if ($mode === '--self-test') {
        smokeSelfTest();
        exit(0);
    }
    if ($mode === '--help') {
        echo "Usage: php scripts/live-cpanel-backup-restore-smoke.php --self-test\n";
        echo "       ORM_DISPOSABLE_INSTANCE_ACK=I_UNDERSTAND_RESTORE_REPLACES_DATA ORM_TEST_REDIS_SOCKET=/absolute/path/to/redis.sock ORM_REDIS_CLI=/absolute/path/to/redis-cli php scripts/live-cpanel-backup-restore-smoke.php --preflight|--run\n";
        echo "Run --run only as the owner of a disposable ORM-managed cPanel instance. Restore replaces its complete dataset.\n";
        exit(0);
    }
    smokeAssert(in_array($mode, ['--preflight', '--run'], true), 'choose --self-test, --preflight, --run, or --help');
    [$socket, $clientPath, $redisCli] = smokePreflight();
    if ($mode === '--preflight') {
        echo "PASS: required local paths and disposable-instance acknowledgement are present; no service request was sent\n";
        exit(0);
    }

    require_once $clientPath;
    $client = new \Orm\Cpanel\BrokerClient();
    $status = $client->request('instance.status');
    smokeAssert(is_array($status) && ($status['success'] ?? false) === true
        && ($status['state'] ?? null) === 'running', 'the account instance must be running before the smoke');

    $prefix = 'orm:live-smoke:' . bin2hex(random_bytes(8));
    $markerKey = $prefix . ':marker';
    $lateKey = $prefix . ':late';
    $markerValue = bin2hex(random_bytes(12));
    $lateValue = bin2hex(random_bytes(12));
    $snapshotId = null;
    $restoreSucceeded = false;

    try {
        smokeAssert(smokeRedisCommand($redisCli, $socket, 'EXISTS', $markerKey) === '0'
            && smokeRedisCommand($redisCli, $socket, 'EXISTS', $lateKey) === '0',
            'generated smoke keys unexpectedly exist');
        smokeAssert(smokeRedisCommand($redisCli, $socket, 'SET', $markerKey, $markerValue) === 'OK',
            'could not write the baseline marker');

        $created = $client->request('backup.create');
        $snapshotId = is_array($created) && is_array($created['backup'] ?? null)
            ? ($created['backup']['id'] ?? null) : null;
        smokeAssert(is_array($created) && ($created['success'] ?? false) === true
            && smokeValidBackupId($snapshotId), 'backup creation did not return a valid receipt');
        smokeAssert(smokeListContains($client->request('backup.list'), [$snapshotId]),
            'the newly created snapshot is missing from the account backup list');

        smokeAssert(smokeRedisCommand($redisCli, $socket, 'SET', $markerKey, 'after-snapshot') === 'OK'
            && smokeRedisCommand($redisCli, $socket, 'SET', $lateKey, $lateValue) === 'OK',
            'could not write post-snapshot smoke values');

        $restored = $client->request('backup.restore', null, null, $snapshotId);
        smokeAssert(smokeRestoreMatches($restored, $snapshotId), 'restore did not return a running service and safety snapshot');
        $restoreSucceeded = true;
        smokeAssert(smokeRedisCommand($redisCli, $socket, 'PING') === 'PONG',
            'the cache did not answer PING after restore');
        smokeAssert(smokeRedisCommand($redisCli, $socket, 'GET', $markerKey) === $markerValue,
            'the baseline marker was not restored');
        smokeAssert(smokeRedisCommand($redisCli, $socket, 'EXISTS', $lateKey) === '0',
            'the post-snapshot key remained after restore');
        smokeAssert(smokeListContains($client->request('backup.list'), [$snapshotId, $restored['safety_backup_id']]),
            'the selected or pre-restore safety snapshot is missing from the list');
    } finally {
        try {
            smokeRedisCommand($redisCli, $socket, 'DEL', $markerKey, $lateKey);
        } catch (Throwable) {
            // Preserve the primary failure and do not disclose synthetic key names.
            fwrite(STDERR, "WARN: cache unavailable for synthetic-key cleanup; inspect only this disposable instance\n");
        }
    }

    if ($restoreSucceeded) {
        echo "PASS: backup receipt/list, restore, safety snapshot, running state, marker rollback, and post-snapshot key removal verified\n";
    }
} catch (Throwable $error) {
    fwrite(STDERR, 'FAIL: ' . $error->getMessage() . "\n");
    exit(1);
}
