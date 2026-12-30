#!/usr/bin/env php
<?php
declare(strict_types=1);

if (PHP_SAPI !== 'cli' || ($argc !== 1 && !($argc === 2 && $argv[1] === '--candidate-metadata'))) {
    exit(2);
}
require_once __DIR__ . '/../src/Orm/Update/SignedReleaseIndex.php';
require_once __DIR__ . '/../src/Orm/Update/RemoteReleaseFeed.php';
require_once __DIR__ . '/../src/Orm/Update/ReleasePreview.php';

$result = \Orm\Update\LocalReleaseDiscovery::fetchConfiguredIndex($argc === 2);
fwrite(STDOUT, json_encode($result, JSON_UNESCAPED_SLASHES) . "\n");
exit($result['ok'] ? 0 : 1);
