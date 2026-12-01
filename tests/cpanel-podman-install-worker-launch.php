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
$assertions = [
    str_contains($installJob, "private const CPANEL_PHP = '{$expectedPhp}';"),
    str_contains($installJob, "['/usr/bin/setsid', '--fork', self::CPANEL_PHP, self::WORKER, \$id]"),
    preg_match('/\A#!' . preg_quote($expectedPhp, '/') . "\\r?\\n/", $worker) === 1,
];
if (in_array(false, $assertions, true)) {
    fwrite(STDERR, "FAIL: detached worker must use the cPanel PHP runtime declared by its shebang\n");
    exit(1);
}

fwrite(STDOUT, "cPanel Podman worker launcher checks passed: " . count($assertions) . "\n");
