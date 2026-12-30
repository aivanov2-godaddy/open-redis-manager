<?php
declare(strict_types=1);

// Loaded only inside the private, mount-free test chroot. No network calls.
namespace Orm\Update {
    function curl_init($url) {
        return (object) ['url' => $url];
    }
    function curl_setopt_array($handle, $options): bool {
        if ($handle->url !== 'https://releases.example.org/orm/release.tar.gz'
            || $options[CURLOPT_RESOLVE] !== ['releases.example.org:443:8.8.8.8']
            || $options[CURLOPT_PROXY] !== '' || $options[CURLOPT_FOLLOWLOCATION] !== false
            || $options[CURLOPT_SSL_VERIFYPEER] !== true || $options[CURLOPT_SSL_VERIFYHOST] !== 2) {
            throw new \RuntimeException('Unexpected fixture transport.');
        }
        $GLOBALS['fixtureOptions'] = $options;
        return true;
    }
    function curl_exec($handle): bool {
        ++$GLOBALS['fixtureRequests'];
        $file = fopen('/fixture/release.tar.gz', 'rb');
        try {
            $first = true;
            while (!feof($file)) {
                $chunk = fread($file, 65536);
                if ($chunk === false) { return false; }
                if ($chunk === '') { break; }
                if ($first && $GLOBALS['fixtureTamper']) {
                    $chunk[0] = $chunk[0] === 'x' ? 'y' : 'x';
                }
                $first = false;
                if ($GLOBALS['fixtureOptions'][CURLOPT_WRITEFUNCTION]($handle, $chunk) !== strlen($chunk)) {
                    return false;
                }
            }
            return true;
        } finally {
            fclose($file);
        }
    }
    function curl_getinfo($handle, $option): int { return 200; }
}

namespace {
    use Orm\Update\LocalReleaseDiscovery;

    // The launcher creates this marker inside its private chroot. This driver
    // never runs against an installed cPanel tree on the host.
    if (PHP_SAPI !== 'cli' || PHP_OS_FAMILY !== 'Linux' || file_exists('/proc/self/status')
        || !function_exists('posix_geteuid')
        || posix_geteuid() !== 0 || !is_file('/fixture/chroot-only')
        || file_get_contents('/fixture/chroot-only') !== 'orm-staging-fixture-v1') {
        exit(2);
    }
    require '/usr/local/cpanel/3rdparty/orm/src/Orm/Security/SessionRequestGuard.php';
    require '/usr/local/cpanel/3rdparty/orm/src/Orm/Update/SignedReleaseIndex.php';
    require '/usr/local/cpanel/3rdparty/orm/src/Orm/Update/RemoteReleaseFeed.php';
    require '/usr/local/cpanel/3rdparty/orm/src/Orm/Update/ReleasePreview.php';
    require '/usr/local/cpanel/3rdparty/orm/src/Orm/Update/ReleaseApplyJob.php';

    $assert = static function (bool $ok, string $step): void {
        if (!$ok) { throw new RuntimeException('Fixture failed at ' . $step . '.'); }
    };
    file_put_contents('/fixture/openssl.cnf', "[req]\ndistinguished_name=dn\n[dn]\n");
    $key = openssl_pkey_new(['config' => '/fixture/openssl.cnf', 'private_key_bits' => 3072,
        'private_key_type' => OPENSSL_KEYTYPE_RSA]);
    $public = $key === false ? null : (openssl_pkey_get_details($key)['key'] ?? null);
    $assert(is_string($public), 'key creation');
    $sign = static function (string $bytes) use ($key): string {
        if (!openssl_sign($bytes, $signature, $key, OPENSSL_ALGO_SHA256)) {
            throw new RuntimeException('Fixture signing failed.');
        }
        return $signature;
    };
    $archive = file_get_contents('/fixture/release.tar.gz');
    $assert(is_string($archive) && strlen($archive) > 0, 'archive creation');
    $source = str_repeat('a', 40);
    $created = gmdate('Y-m-d\TH:i:s\Z', time() - 60);
    $expires = gmdate('Y-m-d\TH:i:s\Z', time() + 3600);
    $artifactHash = hash('sha256', $archive);
    $metadata = implode("\n", ['orm-release-metadata-v2', 'product|orm', 'key_id|fixture', 'version|0.2.0',
        'channel|stable', 'source_commit|' . $source, 'state_migrations|none', 'artifact|orm-0.2.0.tar.gz',
        'artifact_size|' . strlen($archive), 'artifact_sha256|' . $artifactHash, 'min_from_version|0.1.0',
        'max_from_version|0.1.9', 'created_at|' . $created, 'expires_at|' . $expires]) . "\n";
    $signature = $sign($metadata);
    $index = implode("\n", ['orm-release-index-v1', 'product|orm', 'key_id|fixture', 'generation|7',
        'created_at|' . $created, 'expires_at|' . $expires, 'release_count|1',
        implode('|', ['release', '0.2.0', 'stable', 'fixture', $source, 'none', hash('sha256', $metadata),
            hash('sha256', $signature), $artifactHash, (string) strlen($archive), '0.1.0', '0.1.9'])]) . "\n";
    $discovery = '/var/cpanel/orm/updates/discovery';
    foreach ([$discovery . '/release-index' => $index, $discovery . '/release-index.sig' => $sign($index),
        $discovery . '/release.metadata' => $metadata, $discovery . '/release.sig' => $signature,
        $discovery . '/state' => json_encode(['schema' => 'orm-index-state-v1', 'generation' => 7,
            'sha256' => hash('sha256', $index)], JSON_UNESCAPED_SLASHES) . "\n",
        '/etc/orm/release-keys/fixture.pem' => $public] as $path => $bytes) {
        $assert(file_put_contents($path, $bytes) === strlen($bytes), 'fixture provisioning');
        chmod($path, 0600);
    }
    $GLOBALS['fixtureRequests'] = 0;
    $post = ['REQUEST_METHOD' => 'POST', 'REQUEST_URI' => '/cpsess1234567890/cgi/addon_open_redis_manager.php'];
    $indexOnly = LocalReleaseDiscovery::run('root', $post);
    $assert($indexOnly['ok'] && $indexOnly['installedVersion'] === '0.1.0'
        && $indexOnly['latestAdvertisedCompatible']['version'] === '0.2.0'
        && !isset($indexOnly['candidatePresence']) && !isset($indexOnly['metadataBinding']), 'index-only check');
    $assert(file_put_contents($discovery . '/release.sig', 'invalid') === 7, 'mixed metadata setup');
    try {
        $mixed = LocalReleaseDiscovery::run('root', $post, true);
        $assert(!$mixed['ok'] && $mixed['verifiedIndex'] === $indexOnly
            && !isset($mixed['candidateId']) && !isset($mixed['metadataBinding']), 'retain only verified index');
    } finally {
        $assert(file_put_contents($discovery . '/release.sig', $signature) === strlen($signature), 'restore signature');
    }
    $absent = LocalReleaseDiscovery::run('root', $post, true);
    $assert($absent['ok'] && $absent['candidatePresence'] === 'absent'
        && !isset($absent['candidateId']) && $GLOBALS['fixtureRequests'] === 0, 'offline empty inventory');
    $GLOBALS['fixtureTamper'] = true;
    $assert(!LocalReleaseDiscovery::stageConfiguredCandidate()['ok'], 'tampered download rejection');
    $assert(array_values(array_diff(scandir('/var/cpanel/orm/updates/candidates'), ['.', '..'])) === [],
        'failed download cleanup');
    $GLOBALS['fixtureTamper'] = false;
    $result = LocalReleaseDiscovery::stageConfiguredCandidate();
    $assert($result['ok'] && is_string($result['candidateId'] ?? null), 'signed archive and installed preview');
    $candidate = '/var/cpanel/orm/updates/candidates/' . $result['candidateId'];
    $assert(hash_file('sha256', $candidate . '/release.tar.gz') === $artifactHash, 'published archive');
    $requests = $GLOBALS['fixtureRequests'];
    $again = LocalReleaseDiscovery::stageConfiguredCandidate();
    $assert($again['ok'] && $again['candidateId'] === $result['candidateId']
        && $GLOBALS['fixtureRequests'] === $requests, 'idempotent staging');
    // Exercise the same read-only WHM entry points used by the CGI. The
    // authenticated identity and session URI are synthetic fixture inputs.
    $list = ['orm_action' => 'update.candidate.list'];
    $preview = ['orm_action' => 'update.candidate.preview', 'candidate_id' => $result['candidateId']];
    $updates = '/var/cpanel/orm/updates';
    $updateEntries = scandir($updates);
    $installedVersion = file_get_contents('/usr/local/cpanel/3rdparty/orm/VERSION');
    $present = LocalReleaseDiscovery::run('root', $post, true);
    $assert($present['ok'] && $present['candidatePresence'] === 'present'
        && $present['candidateId'] === $result['candidateId'] && !$present['bundleVerified']
        && !$present['metadataBinding']['archiveVerified'], 'matching directory is only a preview hint');
    $orphan = $updates . '/candidates/.incoming-orphan';
    $assert(mkdir($orphan, 0700), 'unsafe inventory setup');
    try {
        $unknown = LocalReleaseDiscovery::run('root', $post, true);
        $assert($unknown['ok'] && $unknown['candidatePresence'] === 'unknown'
            && !isset($unknown['candidateId']), 'unsafe inventory withholds preview hint');
    } finally {
        rmdir($orphan);
    }
    $listed = LocalReleaseDiscovery::listCandidates('root', $post, $list);
    $assert($listed['ok'] && $listed['candidateIds'] === [$result['candidateId']], 'WHM candidate listing');
    // Only expected-success previews get a latency marker. The signed verifier
    // stays unmodified and a slow failure must never be treated as a pass.
    $checkedPreview = static function (string $stage) use ($post, $preview): array {
        $started = hrtime(true);
        $reply = LocalReleaseDiscovery::previewCandidate('root', $post, $preview);
        if (!$reply['ok']) {
            $bucket = hrtime(true) - $started >= 10_000_000_000 ? 'at-least-10s' : 'under-10s';
            fwrite(STDERR, "ORM_STAGE_FAILURE $stage $bucket\n");
        }
        return $reply;
    };
    $previewed = $checkedPreview('initial-preview');
    $assert($previewed['ok'] && $previewed['candidateId'] === $result['candidateId']
        && $previewed['installedVersion'] === '0.1.0' && $previewed['candidateVersion'] === '0.2.0'
        && $previewed['release']['artifactSha256'] === $artifactHash
        && is_string($previewed['previewPlanSha256'] ?? null), 'WHM signed candidate preview');
    foreach ([['root', ['REQUEST_METHOD' => 'GET']],
        ['root', ['REQUEST_METHOD' => 'POST', 'REQUEST_URI' => '/bad']], ['other', $post]] as [$user, $server]) {
        $assert(!LocalReleaseDiscovery::listCandidates($user, $server, $list)['ok'], 'WHM listing authorization');
        $assert(!LocalReleaseDiscovery::previewCandidate($user, $server, $preview)['ok'], 'WHM preview authorization');
    }
    foreach (['../candidate', str_repeat('A', 64), str_repeat('b', 64)] as $invalidId) {
        $invalid = $preview;
        $invalid['candidate_id'] = $invalidId;
        $assert(!LocalReleaseDiscovery::previewCandidate('root', $post, $invalid)['ok'], 'WHM candidate ID rejection');
    }
    $extra = $preview + ['extra' => 'unexpected'];
    $assert(!LocalReleaseDiscovery::previewCandidate('root', $post, $extra)['ok'], 'WHM extra field rejection');
    // Tamper with the private fixture archive after publication. The actual
    // installed preview verifier must reject it and leave no apply state.
    $archivePath = $candidate . '/release.tar.gz';
    $assert(file_put_contents($archivePath, $archive . "tampered") !== false, 'candidate tamper setup');
    try {
        $assert(!LocalReleaseDiscovery::previewCandidate('root', $post, $preview)['ok'], 'WHM tampered candidate rejection');
    } finally {
        $assert(file_put_contents($archivePath, $archive) === strlen($archive), 'candidate tamper cleanup');
    }
    // Preserve the length so the real verifier must reject the digest rather
    // than relying on the candidate inventory's size check.
    $corrupted = $archive;
    $corrupted[0] = $corrupted[0] ^ "\x01";
    $assert(file_put_contents($archivePath, $corrupted) === strlen($archive), 'same-length corruption setup');
    try {
        $assert(!LocalReleaseDiscovery::previewCandidate('root', $post, $preview)['ok'], 'same-length preview rejection');
        $assert(!LocalReleaseDiscovery::stageConfiguredCandidate()['ok'], 'same-length restaging rejection');
    } finally {
        $assert(file_put_contents($archivePath, $archive) === strlen($archive), 'same-length corruption cleanup');
    }
    // Separate open file descriptions contend for the same nonblocking locks.
    foreach ([$discovery . '/lock', '/run/lock/orm-lifecycle.lock'] as $lockPath) {
        $held = fopen($lockPath, 'rb');
        $assert(is_resource($held) && flock($held, LOCK_EX | LOCK_NB), 'fixture lock acquisition');
        try {
            if ($lockPath === $discovery . '/lock') {
                $assert(!LocalReleaseDiscovery::listCandidates('root', $post, $list)['ok'], 'discovery lock listing rejection');
            }
            $assert(!LocalReleaseDiscovery::run('root', $post, true)['ok'], 'contended discovery rejection');
            $assert(!LocalReleaseDiscovery::previewCandidate('root', $post, $preview)['ok'], 'contended preview rejection');
            $assert(!LocalReleaseDiscovery::stageConfiguredCandidate()['ok'], 'contended staging rejection');
        } finally {
            fclose($held);
        }
    }
    // Revoking the only trusted fixture key must invalidate an already staged candidate.
    $keyPath = '/etc/orm/release-keys/fixture.pem';
    $revokedPath = '/fixture/revoked.pem';
    $assert(rename($keyPath, $revokedPath), 'fixture key revocation');
    try {
        $assert(!LocalReleaseDiscovery::previewCandidate('root', $post, $preview)['ok'], 'revoked key preview rejection');
        $assert(!LocalReleaseDiscovery::stageConfiguredCandidate()['ok'], 'revoked key staging rejection');
    } finally {
        $assert(rename($revokedPath, $keyPath), 'fixture key restoration');
    }
    $assert($checkedPreview('recovery-preview')['ok'], 'preview after fixture recovery');
    $assert(LocalReleaseDiscovery::stageConfiguredCandidate()['ok'], 'staging after fixture recovery');
    $assert(scandir($updates) === $updateEntries
        && file_get_contents('/usr/local/cpanel/3rdparty/orm/VERSION') === $installedVersion
        && $GLOBALS['fixtureRequests'] === $requests, 'WHM preview remains read-only');
    $tool = '/usr/local/cpanel/3rdparty/orm/packaging/preview-release.sh';
    $original = file_get_contents($tool);
    file_put_contents($tool, $original . "\n");
    try {
        $assert(!LocalReleaseDiscovery::stageConfiguredCandidate()['ok'], 'modified preview toolchain rejection');
    } finally {
        file_put_contents($tool, $original);
    }
    $assert(!file_exists('/var/cpanel/orm/updates/staged'), 'manual staging untouched');
    // Promotion is confined to this private chroot. Its fixed parent must be
    // private just as it is after installation on a supported host.
    $assert(chmod($updates, 0700), 'private promotion parent');
    $id = $result['candidateId'];
    $staged = $updates . '/staged';
    $assert(mkdir($staged, 0700), 'existing staging fixture');
    $assert(file_put_contents($staged . '/sentinel', 'fixture') === 7, 'existing staging sentinel');
    try {
        $assert(!LocalReleaseDiscovery::promoteCandidate($id)['ok']
            && file_get_contents($staged . '/sentinel') === 'fixture', 'existing staging not overwritten');
    } finally {
        unlink($staged . '/sentinel');
        rmdir($staged);
    }
    // A changed installed file produces a real comparison conflict.
    $installedFile = '/usr/local/cpanel/3rdparty/orm/src/Orm/Security/SessionRequestGuard.php';
    $installedBytes = file_get_contents($installedFile);
    $assert(is_string($installedBytes) && file_put_contents($installedFile, $installedBytes . "\nfixture conflict\n") !== false,
        'conflicting installed file setup');
    try {
        $conflict = $checkedPreview('conflict-preview');
        $assert($conflict['ok'], 'installed drift preview availability');
        if (($conflict['summary']['conflict'] ?? 0) < 1) {
            fwrite(STDERR, "ORM_STAGE_FAILURE missing-conflict\n");
        }
        $assert($conflict['summary']['conflict'] > 0, 'real preview conflict');
        $assert(!LocalReleaseDiscovery::promoteCandidate($id)['ok'], 'conflicting promotion rejected');
    } finally {
        $assert(file_put_contents($installedFile, $installedBytes) === strlen($installedBytes), 'installed file restoration');
    }
    foreach ([$discovery . '/lock', '/run/lock/orm-lifecycle.lock'] as $lockPath) {
        $held = fopen($lockPath, 'rb');
        $assert(is_resource($held) && flock($held, LOCK_EX | LOCK_NB), 'promotion lock setup');
        try {
            $assert(!LocalReleaseDiscovery::promoteCandidate($id)['ok'], 'contended promotion rejected');
        } finally {
            fclose($held);
        }
    }
    $queue = \Orm\Update\ReleaseApplyJob::acquireIdlePromotionQueueLock();
    $assert(is_resource($queue), 'promotion queue lock setup');
    try {
        $assert(!LocalReleaseDiscovery::promoteCandidate($id)['ok'], 'contended queue promotion rejected');
    } finally {
        fclose($queue);
    }
    $assert(rename($keyPath, $revokedPath), 'promotion key revocation');
    try {
        $assert(!LocalReleaseDiscovery::promoteCandidate($id)['ok'], 'revoked key promotion rejected');
    } finally {
        $assert(rename($revokedPath, $keyPath), 'promotion key restoration');
    }
    $assert(!file_exists($staged) && glob($updates . '/.promotion-*') === [], 'failed promotions cleaned up');
    // Run the installed root CLI as well as the direct method rejection paths.
    // All arguments and extension paths come from this private fixture.
    $promoteCli = static function (string $candidateId) use ($assert): array {
        $assert(PHP_BINARY === '/usr/bin/php' && preg_match('/\A[a-f0-9]{64}\z/D', $candidateId) === 1,
            'promotion CLI arguments');
        $extensions = json_decode(file_get_contents('/fixture/php-extensions.json'), true, 8, JSON_THROW_ON_ERROR);
        $argv = ['/usr/bin/timeout', '--signal=KILL', '60s', '/usr/bin/php', '-n'];
        foreach ($extensions as $extension) {
            $argv[] = '-d';
            $argv[] = 'extension=' . $extension;
        }
        array_push($argv, '/usr/local/cpanel/3rdparty/orm/bin/orm-release-discover.php', '--promote-candidate', $candidateId);
        $process = proc_open($argv, [0 => ['file', '/dev/null', 'r'], 1 => ['pipe', 'w'],
            2 => ['file', '/dev/null', 'w']], $pipes, '/', ['PATH' => '/usr/bin:/bin', 'LC_ALL' => 'C']);
        $assert(is_resource($process), 'promotion CLI launch');
        $output = stream_get_contents($pipes[1], 1048577);
        fclose($pipes[1]);
        $status = proc_close($process);
        $assert(is_string($output) && strlen($output) <= 1048576, 'bounded promotion CLI output');
        return [$status, json_decode($output, true, 8, JSON_THROW_ON_ERROR)];
    };
    [$status, $promoted] = $promoteCli($id);
    $assert($status === 0, 'promotion CLI success exit');
    $assert($promoted['ok'] && $promoted['candidateId'] === $id && $promoted['artifactSha256'] === $artifactHash
        && $promoted['previewPlanSha256'] === $previewed['previewPlanSha256'], 'verified candidate promotion');
    $assert(scandir($staged) === ['.', '..', 'release.metadata', 'release.sig', 'release.tar.gz']
        && file_get_contents($staged . '/release.metadata') === $metadata
        && file_get_contents($staged . '/release.sig') === $signature
        && hash_file('sha256', $staged . '/release.tar.gz') === $artifactHash, 'promoted bundle content');
    $assert(!LocalReleaseDiscovery::promoteCandidate($id)['ok']
        && hash_file('sha256', $staged . '/release.tar.gz') === $artifactHash, 'repeat promotion refused');
    [$status, $refused] = $promoteCli($id);
    $assert($status !== 0 && !$refused['ok'] && hash_file('sha256', $staged . '/release.tar.gz') === $artifactHash,
        'promotion CLI refuses existing staging');
    $assert(glob($updates . '/jobs/*.json') === []
        && file_get_contents('/usr/local/cpanel/3rdparty/orm/VERSION') === $installedVersion
        && $GLOBALS['fixtureRequests'] === $requests, 'promotion does not apply or queue');
    echo "Isolated staging driver passed.\n";
}
