<?php
declare(strict_types=1);

namespace Orm\Update {
    function curl_init($url) {
        $GLOBALS['url'] = $url;
        return (object) [];
    }
    function curl_setopt_array($handle, $options) {
        $GLOBALS['options'] = $options;
        return $GLOBALS['optionsOk'] ?? true;
    }
    function curl_exec($handle) {
        foreach ($GLOBALS['chunks'] as $chunk) {
            if ($GLOBALS['options'][CURLOPT_WRITEFUNCTION]($handle, $chunk) !== strlen($chunk)) {
                return false;
            }
        }
        return $GLOBALS['execOk'] ?? true;
    }
    function curl_getinfo($handle, $option) { return $GLOBALS['status'] ?? 200; }
}

namespace {
    use Orm\Update\LocalReleaseDiscovery;
    use Orm\Update\RemoteReleaseFeed;

    require dirname(__DIR__) . '/src/Orm/Update/SignedReleaseIndex.php';
    require dirname(__DIR__) . '/src/Orm/Update/RemoteReleaseFeed.php';
    require dirname(__DIR__) . '/src/Orm/Update/ReleasePreview.php';

    $rootFixture = ($argv[1] ?? '') === '--root-fixture';
    if ($argc > 1 && (!$rootFixture || $argc !== 2)) {
        throw new RuntimeException('Unexpected fixture arguments.');
    }
    if ($rootFixture) {
        $attestation = '/run/orm-qa-disposable.json';
        $stat = @lstat($attestation);
        $bytes = is_array($stat) && ($stat['mode'] & 0177777) === 0100600
            && $stat['uid'] === 0 && $stat['nlink'] === 1 && $stat['size'] <= 4096
            ? file_get_contents($attestation) : false;
        $record = is_string($bytes) ? json_decode($bytes, true) : null;
        $boot = @file_get_contents('/proc/sys/kernel/random/boot_id');
        if (getenv('ORM_ISOLATED_LINUX_QA') !== '1' || PHP_OS_FAMILY !== 'Linux'
            || !function_exists('posix_geteuid') || posix_geteuid() !== 0
            || !function_exists('posix_getegid') || posix_getegid() !== 0 || !is_dir('/root')
            || !is_executable('/usr/bin/fallocate') || !is_executable('/usr/bin/timeout')
            || !is_array($record) || ($record['purpose'] ?? null) !== 'open-redis-manager-disposable-linux-quality'
            || !is_string($boot) || ($record['boot_id'] ?? null) !== trim($boot)
            || !is_int($record['issued_at'] ?? null) || !is_int($record['expires_at'] ?? null)
            || $record['issued_at'] > time() || $record['expires_at'] <= time()
            || $record['expires_at'] > $record['issued_at'] + 86400) {
            throw new RuntimeException('Root staging fixture requires an attested disposable Linux guest.');
        }
    }
    if (!extension_loaded('curl')) {
        if ($rootFixture) {
            throw new RuntimeException('Root staging fixture requires cURL.');
        }
        echo "Remote staging checks skipped (cURL unavailable).\n";
        exit(0);
    }
    $checks = 0;
    $assert = static function (bool $ok, string $message) use (&$checks): void {
        if (!$ok) {
            throw new RuntimeException($message);
        }
        ++$checks;
    };
    $feed = ['host' => 'releases.example.org', 'ipv4' => '8.8.8.8'];
    $bytes = 'signed-archive-bytes';
    $digest = hash('sha256', $bytes);
    $GLOBALS['chunks'] = ['signed-', 'archive-bytes'];
    $file = tmpfile();
    try {
        $assert(RemoteReleaseFeed::downloadCandidateArchive($feed, $file, strlen($bytes), $digest), 'Valid stream rejected.');
        rewind($file);
        $assert(stream_get_contents($file) === $bytes, 'Unexpected stream bytes.');
        $options = $GLOBALS['options'];
        $assert($GLOBALS['url'] === 'https://releases.example.org/orm/release.tar.gz'
            && $options[CURLOPT_RESOLVE] === ['releases.example.org:443:8.8.8.8']
            && $options[CURLOPT_PROXY] === '' && $options[CURLOPT_FOLLOWLOCATION] === false
            && $options[CURLOPT_SSL_VERIFYPEER] === true && $options[CURLOPT_SSL_VERIFYHOST] === 2
            && $options[CURLOPT_PROTOCOLS] === CURLPROTO_HTTPS
            && $options[CURLOPT_TIMEOUT] === 300 && $options[CURLOPT_CONNECTTIMEOUT] === 5,
            'Unsafe archive transport.');
        $assert(!RemoteReleaseFeed::downloadCandidateArchive($feed, $file, strlen($bytes), $digest), 'Nonempty target accepted.');
    } finally {
        fclose($file);
    }
    foreach ([
        ['chunks' => [$bytes . 'x']],
        ['chunks' => [substr($bytes, 0, -1)]],
        ['chunks' => [str_repeat('x', strlen($bytes))]],
        ['chunks' => [$bytes], 'status' => 302],
        ['chunks' => [$bytes], 'execOk' => false],
        ['chunks' => [$bytes], 'optionsOk' => false],
    ] as $fixture) {
        $GLOBALS['chunks'] = $fixture['chunks'];
        $GLOBALS['status'] = $fixture['status'] ?? 200;
        $GLOBALS['execOk'] = $fixture['execOk'] ?? true;
        $GLOBALS['optionsOk'] = $fixture['optionsOk'] ?? true;
        $file = tmpfile();
        try {
            $assert(!RemoteReleaseFeed::downloadCandidateArchive($feed, $file, strlen($bytes), $digest), 'Bad stream accepted.');
            $assert(fstat($file)['size'] <= strlen($bytes), 'Stream exceeded signed size.');
        } finally {
            fclose($file);
        }
    }
    $file = tmpfile();
    try {
        foreach ([[0, $digest], [134217729, $digest], [1, 'bad']] as [$size, $hash]) {
            $assert(!RemoteReleaseFeed::downloadCandidateArchive($feed, $file, $size, $hash), 'Invalid signed bounds accepted.');
        }
        $assert(!RemoteReleaseFeed::downloadCandidateArchive(['host' => 'localhost', 'ipv4' => '127.0.0.1'],
            $file, 1, $digest), 'Private origin accepted.');
    } finally {
        fclose($file);
    }
    $idMethod = new ReflectionMethod(LocalReleaseDiscovery::class, 'candidateId');
    $binding = ['ok' => true, 'metadataSignatureVerified' => true, 'artifactSize' => 1,
        'indexSha256' => str_repeat('a', 64), 'metadataSha256' => str_repeat('b', 64),
        'signatureSha256' => str_repeat('c', 64), 'artifactSha256' => str_repeat('d', 64)];
    $id = $idMethod->invoke(null, $binding);
    $assert(is_string($id) && preg_match('/\A[a-f0-9]{64}\z/D', $id) === 1, 'Invalid candidate identifier.');
    $assert($idMethod->invoke(null, array_replace($binding, ['metadataSha256' => str_repeat('e', 64)])) !== $id,
        'Candidate identifier did not bind metadata.');
    foreach ([['ok' => false], ['metadataSignatureVerified' => false], ['artifactSize' => 134217729],
        ['artifactSha256' => '../bad']] as $change) {
        $assert($idMethod->invoke(null, array_replace($binding, $change)) === null, 'Invalid binding accepted.');
    }
    $publish = new ReflectionMethod(LocalReleaseDiscovery::class, 'publishCandidateDirectory');
    foreach (['exists', 'sync-source', 'rename', 'sync-parent', 'success'] as $failure) {
        $calls = [];
        $sync = static function (string $path) use (&$calls, $failure): bool {
            $calls[] = 'sync:' . $path;
            return !($failure === 'sync-source' && $path === '/private/incoming')
                && !($failure === 'sync-parent' && $path === '/private');
        };
        $rename = static function (string $from, string $to) use (&$calls, $failure): bool {
            $calls[] = 'rename:' . $from . ':' . $to;
            return $failure !== 'rename';
        };
        $exists = static fn (string $path): bool => $failure === 'exists';
        $result = $publish->invoke(null, '/private/incoming', '/private/candidate', $sync, $rename, $exists);
        $assert($result === ($failure === 'success'), 'Incorrect publication outcome.');
        $assert(count($calls) === match ($failure) {
            'exists' => 0, 'sync-source' => 1, 'rename' => 2, default => 3,
        }, 'Incorrect publication ordering.');
    }
    // Exercise actual protected directories and directory rename only in an
    // isolated root-owned Linux fixture. No installed ORM paths are accessed.
    if ($rootFixture) {
        $root = '/root/orm-stage-fixture-' . bin2hex(random_bytes(12));
        if (!mkdir($root, 0700)) {
            throw new RuntimeException('Cannot create isolated staging fixture.');
        }
        $incoming = $root . '/incoming';
        $destination = $root . '/candidate';
        try {
            mkdir($incoming, 0700);
            $metadata = 'fixture metadata';
            $signature = 'fixture signature';
            $archive = 'fixture archive';
            $index = 'fixture index';
            $indexSignature = 'fixture index signature';
            foreach (['release-index' => $index, 'release-index.sig' => $indexSignature,
                'release.metadata' => $metadata, 'release.sig' => $signature, 'release.tar.gz' => $archive] as $name => $data) {
                file_put_contents($incoming . '/' . $name, $data);
                chmod($incoming . '/' . $name, 0600);
            }
            $binding = ['artifactSize' => strlen($archive), 'artifactSha256' => hash('sha256', $archive)];
            $matches = new ReflectionMethod(LocalReleaseDiscovery::class, 'candidateMatches');
            $sync = new ReflectionMethod(LocalReleaseDiscovery::class, 'syncDirectory');
            $assert($matches->invoke(null, $incoming, $index, $indexSignature, $metadata, $signature, $binding), 'Protected fixture rejected.');
            $assert(!$matches->invoke(null, $incoming, $index, 'changed', $metadata, $signature, $binding), 'Changed index signature accepted.');
            file_put_contents($incoming . '/release.tar.gz', 'changed');
            $assert(!$matches->invoke(null, $incoming, $index, $indexSignature, $metadata, $signature, $binding), 'Tampered archive accepted.');
            file_put_contents($incoming . '/release.tar.gz', $archive);
            symlink($incoming . '/release.metadata', $incoming . '/extra');
            $assert(!$matches->invoke(null, $incoming, $index, $indexSignature, $metadata, $signature, $binding), 'Unexpected entry accepted.');
            unlink($incoming . '/extra');
            $assert($publish->invoke(null, $incoming, $destination,
                static fn (string $path): bool => $sync->invoke(null, $path),
                static fn (string $from, string $to): bool => rename($from, $to),
                static fn (string $path): bool => @lstat($path) !== false
            ) === true, 'Atomic fixture publication failed.');
            $assert($matches->invoke(null, $destination, $index, $indexSignature, $metadata, $signature, $binding), 'Published fixture rejected.');
            $inventory = $root . '/inventory';
            mkdir($inventory, 0700);
            $allows = new ReflectionMethod(LocalReleaseDiscovery::class, 'candidateInventoryAllows');
            $assert($allows->invoke(null, $id, $inventory), 'Empty inventory rejected.');
            for ($i = 1; $i <= 8; ++$i) {
                mkdir($inventory . '/' . sprintf('%064x', $i), 0700);
            }
            $assert(!$allows->invoke(null, $id, $inventory)
                && $allows->invoke(null, sprintf('%064x', 1), $inventory), 'Inventory cap failed.');
            mkdir($inventory . '/.incoming-orphan', 0700);
            $assert(!$allows->invoke(null, sprintf('%064x', 1), $inventory), 'Orphan inventory accepted.');
            rmdir($inventory . '/.incoming-orphan');
            for ($i = 1; $i <= 8; ++$i) {
                rmdir($inventory . '/' . sprintf('%064x', $i));
            }
            rmdir($inventory);
            {
                $reservation = $root . '/reservation';
                $file = fopen($reservation, 'xb');
                chmod($reservation, 0600);
                try {
                    $reserve = new ReflectionMethod(LocalReleaseDiscovery::class, 'reserveArchiveSpace');
                    $assert($reserve->invoke(null, $file, $reservation, 1048576), 'Space reservation failed.');
                    $stat = fstat($file);
                    $assert($stat['size'] === 0 && ($stat['blocks'] ?? 0) >= 2048,
                        'Reservation did not allocate the expected blocks.');
                    $content = str_repeat('r', 1048576);
                    $GLOBALS['chunks'] = str_split($content, 65536);
                    $GLOBALS['status'] = 200;
                    $GLOBALS['execOk'] = $GLOBALS['optionsOk'] = true;
                    $assert(RemoteReleaseFeed::downloadCandidateArchive(
                        $feed, $file, strlen($content), hash('sha256', $content)
                    ) && fflush($file), 'Reserved stream failed.');
                    $assert(file_get_contents($reservation) === $content, 'Reserved stream readback failed.');
                } finally {
                    fclose($file);
                    unlink($reservation);
                }
            }
        } finally {
            foreach ([$incoming, $destination] as $directory) {
                foreach (['release-index', 'release-index.sig', 'release.metadata', 'release.sig', 'release.tar.gz', 'extra'] as $name) {
                    if (is_file($directory . '/' . $name) || is_link($directory . '/' . $name)) {
                        unlink($directory . '/' . $name);
                    }
                }
                if (is_dir($directory)) {
                    rmdir($directory);
                }
            }
            if (isset($inventory) && is_dir($inventory)) {
                foreach (array_merge(['.incoming-orphan'], array_map(
                    static fn (int $i): string => sprintf('%064x', $i), range(1, 8)
                )) as $name) {
                    if (is_dir($inventory . '/' . $name)) {
                        rmdir($inventory . '/' . $name);
                    }
                }
                rmdir($inventory);
            }
            rmdir($root);
        }
    }
    echo "Remote staging checks passed ($checks).\n";
}
