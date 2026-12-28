<?php
declare(strict_types=1);

require dirname(__DIR__) . '/src/Orm/Update/SignedReleaseIndex.php';

use Orm\Update\SignedReleaseIndex;

$checks = 0;
$assert = static function (bool $condition, string $message) use (&$checks): void {
    $checks++;
    if (!$condition) {
        fwrite(STDERR, "FAIL: {$message}\n");
        exit(1);
    }
};

$configPath = tempnam(sys_get_temp_dir(), 'orm-openssl-');
if ($configPath === false || file_put_contents(
    $configPath,
    "[ req ]\ndistinguished_name = req_distinguished_name\n[ req_distinguished_name ]\n"
) === false) {
    fwrite(STDERR, "FAIL: could not create fixture OpenSSL config\n");
    exit(1);
}
$privateKey = openssl_pkey_new([
    'private_key_type' => OPENSSL_KEYTYPE_RSA,
    'private_key_bits' => 3072,
    'config' => $configPath,
]);
$rotatedPrivate = openssl_pkey_new([
    'private_key_type' => OPENSSL_KEYTYPE_RSA,
    'private_key_bits' => 3072,
    'config' => $configPath,
]);
$weakPrivate = openssl_pkey_new([
    'private_key_type' => OPENSSL_KEYTYPE_RSA,
    'private_key_bits' => 2048,
    'config' => $configPath,
]);
unlink($configPath);
if ($privateKey === false) {
    fwrite(STDERR, "FAIL: could not generate fixture signing key\n");
    exit(1);
}
$publicKey = openssl_pkey_get_details($privateKey)['key'] ?? null;
if (!is_string($publicKey)) {
    fwrite(STDERR, "FAIL: could not extract fixture public key\n");
    exit(1);
}
$trusted = ['orm-release-fixture' => $publicKey];
$now = 1800000000;
$created = gmdate('Y-m-d\TH:i:s\Z', $now - 60);
$expires = gmdate('Y-m-d\TH:i:s\Z', $now + 3600);
$digestA = str_repeat('a', 64);
$digestB = str_repeat('b', 64);
$digestC = str_repeat('c', 64);
$row = static function (
    string $version = '0.2.0',
    string $min = '0.1.0',
    string $max = '0.1.9',
    string $channel = 'stable',
    string $keyId = 'orm-release-fixture',
    string $migrations = 'none',
    string $size = '1024'
) use ($digestA, $digestB, $digestC): string {
    return implode('|', [
        'release', $version, $channel, $keyId, str_repeat('d', 40), $migrations,
        $digestA, $digestB, $digestC, $size, $min, $max,
    ]);
};
$makeIndex = static function (
    array $rows,
    int $generation = 7,
    ?string $createdAt = null,
    ?string $expiresAt = null
) use ($created, $expires): string {
    return implode("\n", [
        'orm-release-index-v1',
        'product|orm',
        'key_id|orm-release-fixture',
        'generation|' . $generation,
        'created_at|' . ($createdAt ?? $created),
        'expires_at|' . ($expiresAt ?? $expires),
        'release_count|' . count($rows),
        ...$rows,
    ]) . "\n";
};
$sign = static function (string $bytes) use ($privateKey): string {
    if (!openssl_sign($bytes, $signature, $privateKey, OPENSSL_ALGO_SHA256)) {
        throw new RuntimeException('fixture index signature failed');
    }
    return $signature;
};
$verify = static function (
    string $bytes,
    ?string $signature = null,
    ?array $keys = null,
    string $installedVersion = '0.1.0',
    int $manifestSchema = 3,
    int $previousGeneration = 0,
    ?string $previousDigest = null,
    bool $includePreview = false
) use ($sign, $trusted, $now): array {
    return SignedReleaseIndex::verify(
        $bytes, $signature ?? $sign($bytes), $keys ?? $trusted,
        $installedVersion, $manifestSchema, $previousGeneration, $previousDigest, $now,
        $includePreview
    );
};

$valid = $makeIndex([$row()]);
$result = $verify($valid);
$assert(($result['ok'] ?? false) === true, 'valid signed index is accepted');
$assert(($result['indexSignatureVerified'] ?? false) === true
    && ($result['bundleVerified'] ?? true) === false,
    'index signature is distinct from later bundle verification');
$assert(($result['latestAdvertisedCompatible']['version'] ?? null) === '0.2.0'
    && ($result['compatibleCount'] ?? null) === 1,
    'latest compatible advertised release is selected');
$assert(($result['indexSha256'] ?? null) === hash('sha256', $valid),
    'result binds the exact signed bytes');

$tampered = str_replace('|1024|', '|2048|', $valid);
$assert(($verify($tampered, $sign($valid))['reason'] ?? null) === 'invalid_index_signature',
    'modifying a signed artifact size is rejected');
$assert(($verify($valid, "\x00\x01")['reason'] ?? null) === 'invalid_index_signature',
    'malformed signature bytes are rejected without a verifier response');
$assert(($verify($valid, null, ['unrelated' => $publicKey])['reason'] ?? null) === 'untrusted_index_key',
    'index key must be locally pinned');
$weakPublic = $weakPrivate === false ? null : (openssl_pkey_get_details($weakPrivate)['key'] ?? null);
$assert(is_string($weakPublic)
    && ($verify($valid, null, ['orm-release-fixture' => $weakPublic])['reason'] ?? null) === 'untrusted_index_key',
    'weak RSA public keys are refused before signature verification');
$assert(is_string($weakPublic)
    && ($verify($makeIndex([$row('0.2.0', '0.1.0', '0.1.9', 'stable', 'weak')]), null,
        $trusted + ['weak' => $weakPublic])['reason'] ?? null) === 'invalid_index',
    'advertised release keys must also meet the RSA strength floor');

$assert(($verify($makeIndex([$row()], 7, null, gmdate('Y-m-d\TH:i:s\Z', $now - 1)))['reason'] ?? null)
    === 'expired_or_invalid_index_time', 'expired index is rejected');
$assert(($verify($makeIndex([$row()], 7, gmdate('Y-m-d\TH:i:s\Z', $now + 301)))['reason'] ?? null)
    === 'expired_or_invalid_index_time', 'future index beyond clock skew is rejected');
$assert(($verify($makeIndex([$row()], 7, null, gmdate('Y-m-d\TH:i:s\Z', $now + 604801)))['reason'] ?? null)
    === 'expired_or_invalid_index_time', 'index validity over seven days is rejected');

$assert(($verify($valid, null, null, '0.1.0', 3, 8, $digestA)['reason'] ?? null)
    === 'index_replay_or_equivocation', 'older signed generation is rejected');
$assert(($verify($valid, null, null, '0.1.0', 3, 7, hash('sha256', $valid))['ok'] ?? false)
    === true, 'same signed generation and digest can be read again');
$assert(($verify($valid, null, null, '0.1.0', 3, 6, $digestA)['ok'] ?? false)
    === true, 'a newer signed generation supersedes protected previous state');
$assert(($verify($valid, null, null, '0.1.0', 3, 7, $digestA)['reason'] ?? null)
    === 'index_replay_or_equivocation', 'same generation with different digest is rejected');
$assert(($verify($valid, null, null, '0.1.0', 3, 1, null)['reason'] ?? null)
    === 'invalid_previous_index_state', 'missing protected previous digest is rejected');

$assert(($verify(str_replace("\n", "\r\n", $valid))['reason'] ?? null) === 'invalid_index',
    'CRLF index bytes are rejected');
$assert(($verify($valid . "release_count|1\n")['reason'] ?? null) === 'invalid_index',
    'extra signed lines are rejected');
$assert(($verify(str_replace('release_count|1', 'release_count|2', $valid))['reason'] ?? null)
    === 'invalid_index', 'declared release count must match exact rows');
$assert(($verify($valid . str_repeat('x', SignedReleaseIndex::MAX_BYTES))['reason'] ?? null)
    === 'invalid_index', 'oversized index is rejected');

$two = $makeIndex([$row('0.2.0'), $row('0.3.0', '0.2.0', '0.2.9')]);
$assert(($verify($two)['latestAdvertisedCompatible']['version'] ?? null) === '0.2.0',
    'incompatible newer release is not offered to an older installation');
$previewRows = $makeIndex([$row('0.2.0'), $row('0.3.0-rc.1', '0.1.0', '0.1.9', 'preview')]);
$assert(($verify($previewRows)['latestAdvertisedCompatible']['version'] ?? null) === '0.2.0',
    'preview releases are excluded by default');
$assert(($verify($previewRows, null, null, '0.1.0', 3, 0, null, true)['latestAdvertisedCompatible']['version'] ?? null)
    === '0.3.0-rc.1', 'preview releases require an explicit selector opt-in');
$incompatible = $verify($valid, null, null, '0.0.9');
$assert(($incompatible['ok'] ?? false) === true
    && array_key_exists('latestAdvertisedCompatible', $incompatible)
    && $incompatible['latestAdvertisedCompatible'] === null,
    'a release incompatible with the installed version is not offered');
$assert(($verify($valid, null, null, '0.1.0', 2)['reason'] ?? null)
    === 'unsupported_installed_manifest', 'older installed manifest cannot use discovery');
$assert(($verify($valid, null, null, 'invalid')['reason'] ?? null)
    === 'invalid_installed_version', 'invalid installed version is rejected');
$assert(($verify($makeIndex([$row('0.3.0'), $row('0.2.0')]))['reason'] ?? null)
    === 'invalid_index', 'unsorted release rows are rejected');
$assert(($verify($makeIndex([$row('0.2.0+one'), $row('0.2.0+two')]))['reason'] ?? null)
    === 'invalid_index', 'semantically duplicate release versions are rejected');
$assert(($verify($makeIndex([$row('0.2.0-rc.1', '0.1.0', '0.1.9', 'stable')]))['reason'] ?? null)
    === 'invalid_index', 'stable channel cannot carry prerelease version');
$assert(($verify($makeIndex([$row('0.2.0', '0.1.0', '0.1.9', 'stable', 'unknown')]))['reason'] ?? null)
    === 'invalid_index', 'untrusted release signing key is not advertised');
$assert(($verify($makeIndex([$row('0.2.0', '0.1.0', '0.1.9', 'stable', 'orm-release-fixture', 'account-migration')]))['reason'] ?? null)
    === 'invalid_index', 'persistent state migration cannot enter this updater');
$assert(($verify($makeIndex([$row('0.2.0', '0.1.0', '0.1.9', 'stable', 'orm-release-fixture', 'none', '134217729')]))['reason'] ?? null)
    === 'invalid_index', 'artifact over existing release size cap is rejected');

$metadataFor = static function (array $changes = []) use ($created, $expires, $digestC): string {
    $fields = array_replace([
        'product' => 'orm', 'key_id' => 'orm-release-fixture', 'version' => '0.2.0',
        'channel' => 'stable', 'source_commit' => str_repeat('d', 40),
        'state_migrations' => 'none', 'artifact' => 'orm-0.2.0.tar.gz',
        'artifact_size' => '1024', 'artifact_sha256' => $digestC,
        'min_from_version' => '0.1.0', 'max_from_version' => '0.1.9',
        'created_at' => $created, 'expires_at' => $expires,
    ], $changes);
    $lines = ['orm-release-metadata-v2'];
    foreach ($fields as $name => $value) {
        $lines[] = $name . '|' . $value;
    }
    return implode("\n", $lines) . "\n";
};
$indexForMetadata = static function (string $metadata, string $metadataSignature, string $releaseKeyId = 'orm-release-fixture') use ($row, $makeIndex): string {
    $parts = explode('|', $row('0.2.0', '0.1.0', '0.1.9', 'stable', $releaseKeyId));
    $parts[6] = hash('sha256', $metadata);
    $parts[7] = hash('sha256', $metadataSignature);
    return $makeIndex([implode('|', $parts)]);
};
$verifyBinding = static function (
    string $index, string $metadata, string $metadataSignature,
    ?array $keys = null, string $installedVersion = '0.1.0',
    int $previousGeneration = 0, ?string $previousDigest = null
) use ($sign, $trusted, $now): array {
    return SignedReleaseIndex::verifyCandidateMetadata(
        $index, $sign($index), $metadata, $metadataSignature,
        $keys ?? $trusted, $installedVersion, 3,
        $previousGeneration, $previousDigest, $now
    );
};
$metadata = $metadataFor();
$metadataSignature = $sign($metadata);
$boundIndex = $indexForMetadata($metadata, $metadataSignature);
$bound = $verifyBinding($boundIndex, $metadata, $metadataSignature);
$assert((SignedReleaseIndex::verifyCandidateMetadata(
    $boundIndex, $sign($valid), $metadata, $metadataSignature,
    $trusted, '0.1.0', 3, 0, null, $now
)['reason'] ?? null) === 'invalid_index_signature',
    'metadata binding never trusts an unsigned or substituted index result');
$assert(($bound['ok'] ?? false) === true
    && ($bound['metadataSignatureVerified'] ?? false) === true
    && ($bound['archiveVerified'] ?? true) === false
    && ($bound['bundleVerified'] ?? true) === false,
    'signed index and release metadata bind without claiming archive verification');
$assert(($bound['metadataSha256'] ?? null) === hash('sha256', $metadata)
    && ($bound['signatureSha256'] ?? null) === hash('sha256', $metadataSignature)
    && ($bound['artifactSha256'] ?? null) === $digestC,
    'binding exposes only signed candidate identity and digests');
$assert(($verifyBinding($boundIndex, str_replace('artifact_size|1024', 'artifact_size|2048', $metadata), $metadataSignature)['reason'] ?? null)
    === 'index_release_digest_mismatch', 'metadata byte tampering is rejected before parsing');
$changedSource = $metadataFor(['source_commit' => str_repeat('e', 40)]);
$changedSourceSignature = $sign($changedSource);
$assert(($verifyBinding($indexForMetadata($changedSource, $changedSourceSignature), $changedSource, $changedSourceSignature)['reason'] ?? null)
    === 'index_release_metadata_mismatch', 'individually signed metadata cannot substitute a different source commit');
$badSignature = str_repeat("\x01", strlen($metadataSignature));
$assert(($verifyBinding($indexForMetadata($metadata, $badSignature), $metadata, $badSignature)['reason'] ?? null)
    === 'invalid_release_metadata_signature', 'index-bound but invalid metadata signature is refused');
$expiredMetadata = $metadataFor(['expires_at' => gmdate('Y-m-d\TH:i:s\Z', $now - 1)]);
$expiredSignature = $sign($expiredMetadata);
$assert(($verifyBinding($indexForMetadata($expiredMetadata, $expiredSignature), $expiredMetadata, $expiredSignature)['reason'] ?? null)
    === 'expired_or_invalid_release_metadata_time', 'a valid index cannot revive expired release metadata');
$assert(($verifyBinding($indexForMetadata(str_replace("\n", "\r\n", $metadata), $metadataSignature),
    str_replace("\n", "\r\n", $metadata), $metadataSignature)['reason'] ?? null)
    === 'invalid_release_metadata', 'CRLF release metadata is rejected');
$assert(($verifyBinding($boundIndex, $metadata, $metadataSignature, null, '0.0.9')['reason'] ?? null)
    === 'no_compatible_release', 'incompatible installed versions cannot bind a candidate');
$assert(($verifyBinding($boundIndex, $metadata, $metadataSignature, null, '0.1.0', 8, $digestA)['reason'] ?? null)
    === 'index_replay_or_equivocation', 'candidate binding retains protected index rollback checks');
$rotatedPublic = $rotatedPrivate === false ? null : (openssl_pkey_get_details($rotatedPrivate)['key'] ?? null);
$assert(is_string($rotatedPublic), 'fixture release-key rotation key is available');
if (is_string($rotatedPublic)) {
    $rotatedMetadata = $metadataFor(['key_id' => 'rotated-release']);
    if (!openssl_sign($rotatedMetadata, $rotatedSignature, $rotatedPrivate, OPENSSL_ALGO_SHA256)) {
        throw new RuntimeException('fixture rotation signature failed');
    }
    $rotatedIndex = $indexForMetadata($rotatedMetadata, $rotatedSignature, 'rotated-release');
    $assert(($verifyBinding($rotatedIndex, $rotatedMetadata, $rotatedSignature,
        $trusted + ['rotated-release' => $rotatedPublic])['ok'] ?? false) === true,
        'index signer and rotated release signer may be distinct pinned keys');
    $assert(($verifyBinding($rotatedIndex, $rotatedMetadata, $rotatedSignature)['reason'] ?? null)
        === 'invalid_index', 'an unpinned rotated release key is never accepted');
}

echo "Signed release index: {$checks} checks passed\n";
