<?php
declare(strict_types=1);

$sourceRoot = dirname(__DIR__);
$installJob = file_get_contents($sourceRoot . '/src/Orm/Cpanel/PodmanInstallJob.php');
$worker = file_get_contents($sourceRoot . '/bin/orm-podman-install-worker.php');
if (!is_string($installJob) || !is_string($worker)) {
    fwrite(STDERR, "FAIL: Podman worker launcher sources are unavailable\n");
    exit(1);
}

$expectedPhp = '/usr/local/cpanel/3rdparty/bin/php';
$podmanClass = \Orm\Cpanel\PodmanInstallJob::class;
require_once $sourceRoot . '/src/Orm/Cpanel/PodmanInstallJob.php';
$stateTransition = new ReflectionMethod($podmanClass, 'reconcileState');
$now = time();
$job = static function (string $state, ?int $createdAt = null, ?int $pid = null) use ($now): array {
    return [
        'state' => $state,
        'createdAt' => gmdate('Y-m-d\TH:i:s\Z', $createdAt ?? $now - 120),
        'pid' => $pid,
        'package' => 'ea-redis62',
    ];
};
$emptyInventory = ['status' => 'not-installed', 'caches' => []];
$unknownInventory = ['status' => 'unavailable', 'caches' => []];
$installedInventory = ['status' => 'installed', 'caches' => [['container' => 'ea-redis62.ormtest.01']]];
$reconcile = static fn (array $record, array $inventory, ?bool $workerAlive): array =>
    $stateTransition->invoke(null, $record, $inventory, $workerAlive, $now);
$staleQueue = $job('queued');
$freshQueue = $job('queued', $now - 59);
$staleFailed = $reconcile($staleQueue, $emptyInventory, false);
$staleSucceeded = $reconcile($staleQueue, $installedInventory, false);
$stateAssertions = [
    ($staleFailed['state'] ?? null) === 'failed'
        && ($staleFailed['finishedAt'] ?? null) === ($staleFailed['updatedAt'] ?? null),
    $reconcile($freshQueue, $emptyInventory, false) === $freshQueue,
    $reconcile($staleQueue, $emptyInventory, true) === $staleQueue,
    $reconcile($staleQueue, $emptyInventory, null) === $staleQueue,
    ($staleSucceeded['state'] ?? null) === 'succeeded'
        && ($staleSucceeded['finishedAt'] ?? null) === ($staleSucceeded['updatedAt'] ?? null),
    ($reconcile($staleQueue, $unknownInventory, false)['state'] ?? null) === 'unknown',
    ($reconcile($job('running'), $emptyInventory, false)['state'] ?? null) === 'failed',
    ($reconcile($job('running'), $unknownInventory, false)['state'] ?? null) === 'unknown',
    ($reconcile($job('succeeded'), $emptyInventory, false)['state'] ?? null) === 'succeeded',
];
$runtimeAssertions = [];
if (function_exists('posix_geteuid') && function_exists('posix_getpwuid')) {
    $readJob = new ReflectionMethod($podmanClass, 'read');
    $queueLock = new ReflectionMethod($podmanClass, 'acquireQueueLock');
    $testDirectory = sys_get_temp_dir() . DIRECTORY_SEPARATOR . 'orm-podman-install-' . bin2hex(random_bytes(8));
    if (!@mkdir($testDirectory, 0700) || !@chmod($testDirectory, 0700)) {
        fwrite(STDERR, "FAIL: Podman job test directory could not be created\n");
        exit(1);
    }
    $jobId = bin2hex(random_bytes(16));
    $createdAt = gmdate('Y-m-d\TH:i:s\Z');
    $fixture = [
        'schema' => 'orm-podman-install-v1',
        'id' => $jobId,
        'username' => 'ormtest',
        'uid' => posix_geteuid(),
        'home' => '/home/ormtest',
        'package' => 'ea-valkey72',
        'state' => 'succeeded',
        'createdAt' => $createdAt,
        'updatedAt' => $createdAt,
        'pid' => null,
    ];
    $jobPath = $testDirectory . DIRECTORY_SEPARATOR . $jobId . '.json';
    $identity = ['username' => 'ormtest', 'uid' => posix_geteuid(), 'home' => '/home/ormtest'];
    $firstLock = false;
    $thirdLock = false;
    try {
        $written = file_put_contents($jobPath, json_encode($fixture, JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR) . "\n");
        $modeSet = @chmod($jobPath, 0600);
        $validRead = $written !== false && $modeSet
            && is_array($readJob->invoke(null, $jobPath, $identity));
        $wrongUid = $readJob->invoke(null, $jobPath, [...$identity, 'uid' => $identity['uid'] + 1]) === null;
        $wrongHome = $readJob->invoke(null, $jobPath, [...$identity, 'home' => '/home/other']) === null;
        $modeSet = @chmod($jobPath, 0644);
        clearstatcache(true, $jobPath);
        $unsafeModeRejected = $modeSet && $readJob->invoke(null, $jobPath, $identity) === null;
        @chmod($jobPath, 0600);
        clearstatcache(true, $jobPath);

        $symlinkPath = $testDirectory . DIRECTORY_SEPARATOR . 'linked.json';
        $symlinkRejected = @symlink($jobPath, $symlinkPath)
            && $readJob->invoke(null, $symlinkPath, $identity) === null;
        if (is_link($symlinkPath)) { @unlink($symlinkPath); }
        $hardlinkPath = $testDirectory . DIRECTORY_SEPARATOR . 'hardlinked.json';
        $hardlinkRejected = @link($jobPath, $hardlinkPath)
            && $readJob->invoke(null, $hardlinkPath, $identity) === null;
        if (is_file($hardlinkPath)) { @unlink($hardlinkPath); }

        $firstLock = $queueLock->invoke(null, $testDirectory, false);
        $concurrentLockRejected = is_resource($firstLock)
            && $queueLock->invoke(null, $testDirectory, true) === false;
        if (is_resource($firstLock)) { flock($firstLock, LOCK_UN); fclose($firstLock); $firstLock = false; }
        $thirdLock = $queueLock->invoke(null, $testDirectory, true);
        $lockAvailableAfterRelease = is_resource($thirdLock);
        if (is_resource($thirdLock)) { flock($thirdLock, LOCK_UN); fclose($thirdLock); $thirdLock = false; }

        $runtimeAssertions = [
            'valid-private-job-record' => $validRead,
            'uid-mismatch-rejected' => $wrongUid,
            'home-mismatch-rejected' => $wrongHome,
            'unsafe-mode-rejected' => $unsafeModeRejected,
            'symlink-job-record-rejected' => $symlinkRejected,
            'hardlinked-job-record-rejected' => $hardlinkRejected,
            'concurrent-queue-lock-rejected' => $concurrentLockRejected,
            'queue-lock-released' => $lockAvailableAfterRelease,
        ];
    } finally {
        foreach ([$firstLock, $thirdLock] as $lock) {
            if (is_resource($lock)) { flock($lock, LOCK_UN); fclose($lock); }
        }
        foreach (glob($testDirectory . DIRECTORY_SEPARATOR . '*') ?: [] as $path) {
            if (is_file($path) || is_link($path)) { @unlink($path); }
        }
        @rmdir($testDirectory);
    }
}
$submitStart = strpos($installJob, 'public static function submit');
$statusStart = strpos($installJob, 'public static function status');
$runStart = strpos($installJob, 'public static function run');
$identityStart = strpos($installJob, 'private static function identity(string $username)');
$identityFromCurrentStart = strpos($installJob, 'private static function identityFromCurrent()');
$submitBody = is_int($submitStart) && is_int($statusStart) ? substr($installJob, $submitStart, $statusStart - $submitStart) : '';
$statusBody = is_int($statusStart) && is_int($runStart) ? substr($installJob, $statusStart, $runStart - $statusStart) : '';
$identityBody = is_int($identityStart) && is_int($identityFromCurrentStart)
    ? substr($installJob, $identityStart, $identityFromCurrentStart - $identityStart) : '';
$assertions = [
    str_contains($installJob, "private const CPANEL_PHP = '{$expectedPhp}';"),
    str_contains($installJob, "['/usr/bin/setsid', '--fork', self::CPANEL_PHP, self::WORKER, \$id]"),
    preg_match('/\A#!' . preg_quote($expectedPhp, '/') . "\\r?\\n/", $worker) === 1,
    ...$stateAssertions,
    ...array_values($runtimeAssertions),
    str_contains($submitBody, 'self::reconcileRecord($job, $file, $identity)'),
    str_contains($statusBody, 'self::reconcileRecord($job, $path, $identity)'),
    str_contains($statusBody, "\$job['username'] !== \$username"),
    str_contains($identityBody, "\$identity['username'] === \$username"),
];
if (in_array(false, $assertions, true)) {
    foreach ($runtimeAssertions as $name => $passed) {
        if (!$passed) { fwrite(STDERR, "FAIL: Podman job runtime assertion: {$name}\n"); }
    }
    fwrite(STDERR, "FAIL: Podman worker launch, isolation, locking, and recovery checks failed\n");
    exit(1);
}

fwrite(STDOUT, "cPanel Podman worker launch, isolation, locking, and recovery checks passed: " . count($assertions) . "\n");
