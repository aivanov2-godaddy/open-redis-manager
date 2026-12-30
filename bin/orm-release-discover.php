#!/usr/bin/env php
<?php
declare(strict_types=1);

if (PHP_SAPI !== 'cli' || ($argc !== 1
    && !($argc === 2 && in_array($argv[1], ['--candidate-metadata', '--stage-candidate'], true)))) {
    exit(2);
}
require_once __DIR__ . '/../src/Orm/Update/SignedReleaseIndex.php';
require_once __DIR__ . '/../src/Orm/Update/RemoteReleaseFeed.php';
require_once __DIR__ . '/../src/Orm/Update/ReleasePreview.php';

$result = ($argv[1] ?? '') === '--stage-candidate'
    ? \Orm\Update\LocalReleaseDiscovery::stageConfiguredCandidate()
    : \Orm\Update\LocalReleaseDiscovery::fetchConfiguredIndex($argc === 2);
fwrite(STDOUT, json_encode($result, JSON_UNESCAPED_SLASHES) . "\n");
exit($result['ok'] ? 0 : 1);
