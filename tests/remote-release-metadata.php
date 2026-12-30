<?php
declare(strict_types=1);

// Exercise the real transport policy and verifier without a network or root files.
namespace Orm\Update {
    function curl_init($url) {
        $GLOBALS['requests'][] = $url;
        return (object) ['url' => $url];
    }
    function curl_setopt_array($handle, $options) {
        $GLOBALS['options'] = $options;
        return true;
    }
    function curl_exec($handle) {
        $body = $GLOBALS['responses'][$handle->url] ?? null;
        return is_string($body)
            && $GLOBALS['options'][CURLOPT_WRITEFUNCTION]($handle, $body) === strlen($body);
    }
    function curl_getinfo($handle, $option) { return 200; }
}

namespace {
    use Orm\Update\LocalReleaseDiscovery;
    use Orm\Update\RemoteReleaseFeed;
    use Orm\Update\SignedReleaseIndex;

    require dirname(__DIR__) . '/src/Orm/Update/SignedReleaseIndex.php';
    require dirname(__DIR__) . '/src/Orm/Update/RemoteReleaseFeed.php';
    require dirname(__DIR__) . '/src/Orm/Update/ReleasePreview.php';

    if (!extension_loaded('curl')) {
        echo "Remote release metadata checks skipped (cURL unavailable).\n";
        exit(0);
    }
    if (!extension_loaded('openssl')) {
        fwrite(STDERR, "Metadata fixture requires OpenSSL.\n");
        exit(2);
    }
    $checks = 0;
    $assert = static function (bool $ok, string $message) use (&$checks): void {
        if (!$ok) {
            throw new RuntimeException($message);
        }
        ++$checks;
    };
    $config = tempnam(sys_get_temp_dir(), 'orm-key-');
    if ($config === false || file_put_contents($config, "[req]\ndistinguished_name=dn\n[dn]\n") === false) {
        throw new RuntimeException('Cannot create fixture config.');
    }
    try {
        $key = openssl_pkey_new(['config' => $config, 'private_key_bits' => 3072, 'private_key_type' => OPENSSL_KEYTYPE_RSA]);
    } finally {
        unlink($config);
    }
    if ($key === false || !is_string($public = openssl_pkey_get_details($key)['key'] ?? null)) {
        throw new RuntimeException('Cannot create fixture key.');
    }
    $sign = static function (string $bytes) use ($key): string {
        if (!openssl_sign($bytes, $signature, $key, OPENSSL_ALGO_SHA256)) {
            throw new RuntimeException('Cannot sign fixture.');
        }
        return $signature;
    };
    $created = gmdate('Y-m-d\TH:i:s\Z', time() - 60);
    $expires = gmdate('Y-m-d\TH:i:s\Z', time() + 3600);
    $source = str_repeat('d', 40);
    $artifact = str_repeat('c', 64);
    $metadata = implode("\n", [
        'orm-release-metadata-v2', 'product|orm', 'key_id|fixture', 'version|0.2.0',
        'channel|stable', 'source_commit|' . $source, 'state_migrations|none',
        'artifact|orm-0.2.0.tar.gz', 'artifact_size|1024', 'artifact_sha256|' . $artifact,
        'min_from_version|0.1.0', 'max_from_version|0.1.9', 'created_at|' . $created, 'expires_at|' . $expires,
    ]) . "\n";
    $metadataSignature = $sign($metadata);
    $index = implode("\n", [
        'orm-release-index-v1', 'product|orm', 'key_id|fixture', 'generation|7',
        'created_at|' . $created, 'expires_at|' . $expires, 'release_count|1',
        implode('|', ['release', '0.2.0', 'stable', 'fixture', $source, 'none',
            hash('sha256', $metadata), hash('sha256', $metadataSignature), $artifact, '1024', '0.1.0', '0.1.9']),
    ]) . "\n";
    $indexSignature = $sign($index);
    $keys = ['fixture' => $public];
    $verified = SignedReleaseIndex::verify($index, $indexSignature, $keys, '0.1.0', 3);
    $assert($verified['ok'], 'Index verification failed.');
    $boundMethod = new ReflectionMethod(LocalReleaseDiscovery::class, 'boundCandidate');
    $idMethod = new ReflectionMethod(LocalReleaseDiscovery::class, 'candidateId');
    $binding = SignedReleaseIndex::verifyCandidateMetadata(
        $index, $indexSignature, $metadata, $metadataSignature, $keys, '0.1.0', 3, 7, hash('sha256', $index)
    );
    $id = $idMethod->invoke(null, $binding);
    $state = ['generation' => 7, 'sha256' => hash('sha256', $index)];
    $bound = static fn (string $candidateId, array $trusted, string $version, array $saved): ?array =>
        $boundMethod->invoke(null, $candidateId, $index, $indexSignature, $metadata, $metadataSignature,
            $trusted, $version, $saved);
    $assert(is_string($id) && $bound($id, $keys, '0.1.0', $state) !== null, 'Current candidate not bound.');
    $assert($bound(str_repeat('0', 64), $keys, '0.1.0', $state) === null, 'Wrong candidate ID accepted.');
    $assert($bound($id, [], '0.1.0', $state) === null, 'Revoked signing key accepted.');
    $assert($bound($id, $keys, '0.2.0', $state) === null, 'Incompatible installed version accepted.');
    $assert($bound($id, $keys, '0.1.0', ['generation' => 8, 'sha256' => str_repeat('a', 64)]) === null,
        'Older index generation accepted.');
    $assert($bound($id, $keys, '0.1.0', ['generation' => 6, 'sha256' => str_repeat('a', 64)]) === null,
        'Unrecorded index generation accepted.');
    $feed = ['host' => 'releases.example.org', 'ipv4' => '8.8.8.8'];
    $base = 'https://releases.example.org/orm/';
    $GLOBALS['responses'] = [$base . 'release.metadata' => $metadata, $base . 'release.sig' => $metadataSignature];
    $method = new ReflectionMethod(LocalReleaseDiscovery::class, 'retrieveCandidateMetadata');
    $fetch = RemoteReleaseFeed::fetchCandidateMetadata(...);
    $writes = [];
    $fail = null;
    $replace = static function (string $name, string $bytes) use (&$writes, &$fail): bool {
        $writes[$name] = $bytes;
        return $name !== $fail;
    };
    $invoke = static fn (array $candidate): bool => $method->invoke(
        null, $feed, $index, $indexSignature, $keys, '0.1.0', $candidate, $fetch, $replace
    );
    $GLOBALS['requests'] = [];
    $assert($invoke($verified), 'Valid metadata not published.');
    $assert($GLOBALS['requests'] === [$base . 'release.metadata', $base . 'release.sig'], 'Unexpected resource URLs.');
    $assert($GLOBALS['options'][CURLOPT_RESOLVE] === ['releases.example.org:443:8.8.8.8']
        && $GLOBALS['options'][CURLOPT_FOLLOWLOCATION] === false
        && $GLOBALS['options'][CURLOPT_SSL_VERIFYPEER] === true
        && $GLOBALS['options'][CURLOPT_SSL_VERIFYHOST] === 2, 'Unsafe transport policy.');
    $assert($writes === ['release.sig' => $metadataSignature, 'release.metadata' => $metadata], 'Unexpected publication.');
    foreach (['release.sig', 'release.metadata'] as $name) {
        $writes = [];
        $fail = $name;
        $assert(!$invoke($verified) && array_key_last($writes) === $name, 'Publication failure not reported.');
    }
    // Model an interruption between the two atomic renames, then a retry.
    // The local reader must reject any mixed pair against the accepted index.
    $publish = new ReflectionMethod(LocalReleaseDiscovery::class, 'publishVerifiedMetadata');
    $binding = SignedReleaseIndex::verifyCandidateMetadata(
        $index, $indexSignature, $metadata, $metadataSignature, $keys, '0.1.0', 3,
        $verified['generation'], $verified['indexSha256']
    );
    $disk = ['release.sig' => 'previous-signature', 'release.metadata' => 'previous-metadata'];
    $replaceDisk = static function (string $name, string $bytes) use (&$disk, &$fail): bool {
        if ($name === $fail) {
            return false;
        }
        $disk[$name] = $bytes;
        return true;
    };
    $fail = 'release.metadata';
    $assert(!$publish->invoke(null, $binding, $metadata, $metadataSignature, $replaceDisk), 'Interruption not reported.');
    $assert(!SignedReleaseIndex::verifyCandidateMetadata(
        $index, $indexSignature, $disk['release.metadata'], $disk['release.sig'], $keys, '0.1.0', 3,
        $verified['generation'], $verified['indexSha256']
    )['ok'], 'Mixed pair accepted after interruption.');
    $fail = null;
    $assert($publish->invoke(null, $binding, $metadata, $metadataSignature, $replaceDisk), 'Retry failed.');
    $assert(SignedReleaseIndex::verifyCandidateMetadata(
        $index, $indexSignature, $disk['release.metadata'], $disk['release.sig'], $keys, '0.1.0', 3,
        $verified['generation'], $verified['indexSha256']
    )['ok'], 'Retried pair did not verify.');
    $fail = null;
    foreach ([
        [$base . 'release.metadata', null],
        [$base . 'release.metadata', str_repeat('x', 8193)],
        [$base . 'release.metadata', $metadata . 'x'],
        [$base . 'release.sig', null],
        [$base . 'release.sig', str_repeat('x', 16385)],
        [$base . 'release.sig', 'bad-signature'],
    ] as [$url, $bad]) {
        $original = $GLOBALS['responses'][$url];
        $GLOBALS['responses'][$url] = $bad;
        $writes = [];
        $assert(!$invoke($verified) && $writes === [], 'Invalid response reached publication.');
        $GLOBALS['responses'][$url] = $original;
    }
    $GLOBALS['requests'] = [];
    $writes = [];
    $assert(!$invoke(['ok' => false]) && $GLOBALS['requests'] === [] && $writes === [], 'Unverified index used.');
    $assert(!$invoke(array_replace($verified, ['latestAdvertisedCompatible' => null]))
        && $GLOBALS['requests'] === [], 'No compatible candidate fetched.');
    $assert(!$invoke(array_replace($verified, ['indexSha256' => str_repeat('a', 64)])),
        'Inconsistent accepted generation state used.');
    echo "Remote release metadata checks passed ($checks).\n";
}
