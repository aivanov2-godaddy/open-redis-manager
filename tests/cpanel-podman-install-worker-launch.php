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
$submitStart = strpos($installJob, 'public static function submit');
$statusStart = strpos($installJob, 'public static function status');
$runStart = strpos($installJob, 'public static function run');
$submitBody = is_int($submitStart) && is_int($statusStart) ? substr($installJob, $submitStart, $statusStart - $submitStart) : '';
$statusBody = is_int($statusStart) && is_int($runStart) ? substr($installJob, $statusStart, $runStart - $statusStart) : '';
$assertions = [
    str_contains($installJob, "private const CPANEL_PHP = '{$expectedPhp}';"),
    str_contains($installJob, "['/usr/bin/setsid', '--fork', self::CPANEL_PHP, self::WORKER, \$id]"),
    preg_match('/\A#!' . preg_quote($expectedPhp, '/') . "\\r?\\n/", $worker) === 1,
    ...$stateAssertions,
    str_contains($submitBody, 'self::reconcileRecord($job, $file, $identity)'),
    str_contains($statusBody, 'self::reconcileRecord($job, $path, $identity)'),
];
if (in_array(false, $assertions, true)) {
    fwrite(STDERR, "FAIL: Podman worker launch and job recovery checks failed\n");
    exit(1);
}

fwrite(STDOUT, "cPanel Podman worker launch and job recovery checks passed: " . count($assertions) . "\n");
