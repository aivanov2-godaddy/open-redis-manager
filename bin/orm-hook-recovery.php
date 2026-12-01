#!/usr/local/cpanel/3rdparty/bin/php -q
<?php
declare(strict_types=1);

require_once '/usr/local/cpanel/3rdparty/orm/src/Orm/Cpanel/HookRecoveryQueue.php';

if (PHP_SAPI !== 'cli' || !function_exists('posix_geteuid') || posix_geteuid() !== 0) {
    fwrite(STDERR, "This command requires root.\n");
    exit(2);
}
$queue = new \Orm\Cpanel\HookRecoveryQueue();
if ($argc === 2 && $argv[1] === '--list') {
    $pending = $queue->pending();
    if (!is_array($pending)) {
        fwrite(STDERR, "Hook recovery storage is unavailable or requires administrator inspection.\n");
        exit(1);
    }
    foreach ($pending as $record) {
        fwrite(STDOUT, implode("\t", [$record['id'], $record['action'], $record['username'],
            gmdate('c', $record['created_at'])]) . "\n");
    }
    exit(0);
}
if ($argc === 4 && $argv[1] === '--resolve' && $argv[3] === '--confirm-resolved') {
    if (!$queue->complete($argv[2])) {
        fwrite(STDERR, "The recovery record could not be resolved safely.\n");
        exit(1);
    }
    fwrite(STDOUT, "Recovery record resolved.\n");
    exit(0);
}
if ($argc === 3 && $argv[1] === '--recover-interrupted' && $argv[2] === '--confirm-recovery') {
    if (!$queue->recoverInterrupted()) {
        fwrite(STDERR, "Interrupted recovery records could not be reconciled safely.\n");
        exit(1);
    }
    fwrite(STDOUT, "Complete interrupted records retained for review.\n");
    exit(0);
}
fwrite(STDERR, "Usage: orm-hook-recovery.php --list | --resolve RECORD_ID --confirm-resolved | --recover-interrupted --confirm-recovery\n");
exit(2);
