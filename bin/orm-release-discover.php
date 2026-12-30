#!/usr/bin/env php
<?php
declare(strict_types=1);

if (PHP_SAPI !== 'cli' || ($argc !== 1
    && !($argc === 2 && in_array($argv[1], ['--candidate-metadata', '--stage-candidate'], true))
    && !($argc === 3 && $argv[1] === '--promote-candidate' && preg_match('/\A[a-f0-9]{64}\z/D', $argv[2])))) {
    exit(2);
}
require_once __DIR__ . '/../src/Orm/Update/SignedReleaseIndex.php';
require_once __DIR__ . '/../src/Orm/Update/RemoteReleaseFeed.php';
require_once __DIR__ . '/../src/Orm/Update/ReleasePreview.php';
require_once __DIR__ . '/../src/Orm/Update/ReleaseApplyJob.php';

$result = match ($argv[1] ?? '') {
    '--stage-candidate' => \Orm\Update\LocalReleaseDiscovery::stageConfiguredCandidate(),
    '--promote-candidate' => \Orm\Update\LocalReleaseDiscovery::promoteCandidate($argv[2]),
    default => \Orm\Update\LocalReleaseDiscovery::fetchConfiguredIndex($argc === 2),
};
fwrite(STDOUT, json_encode($result, JSON_UNESCAPED_SLASHES) . "\n");
exit($result['ok'] ? 0 : 1);
