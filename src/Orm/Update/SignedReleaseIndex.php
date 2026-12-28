<?php
declare(strict_types=1);

namespace Orm\Update;

use DateTimeImmutable;
use DateTimeZone;

/** Verifies an offline release advertisement; it never fetches or stages a bundle. */
final class SignedReleaseIndex
{
    public const MAX_BYTES = 16384;
    public const MAX_RELEASES = 32;
    private const MAX_AGE_SECONDS = 604800;
    private const CLOCK_SKEW_SECONDS = 300;
    private const VERSION_PATTERN = '/\A(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?\z/D';

    /**
     * The caller must obtain public keys and the previous index state from protected,
     * verified root-owned storage. This pure verifier does no filesystem or network I/O.
     *
     * @param array<string,string> $trustedPublicKeys Key ID to pinned RSA public PEM.
     * @return array<string,mixed>
     */
    public static function verify(
        string $indexBytes,
        string $signatureBytes,
        array $trustedPublicKeys,
        string $installedVersion,
        int $installedManifestSchema,
        int $previousGeneration = 0,
        ?string $previousDigest = null,
        ?int $now = null,
        bool $includePreview = false
    ): array {
        if ($installedManifestSchema !== 3) {
            return self::failure('unsupported_installed_manifest');
        }
        if (!self::validVersion($installedVersion)) {
            return self::failure('invalid_installed_version');
        }
        if ($previousGeneration < 0 || $previousGeneration > 999999999
            || ($previousGeneration === 0 && $previousDigest !== null)
            || ($previousGeneration > 0 && (!is_string($previousDigest)
                || !preg_match('/\A[a-f0-9]{64}\z/D', $previousDigest)))) {
            return self::failure('invalid_previous_index_state');
        }
        if (strlen($indexBytes) === 0 || strlen($indexBytes) > self::MAX_BYTES
            || strlen($signatureBytes) === 0 || strlen($signatureBytes) > 16384
            || !preg_match('/\A(?:[\x20-\x7e]+\n)+\z/D', $indexBytes)) {
            return self::failure('invalid_index');
        }

        $lines = explode("\n", substr($indexBytes, 0, -1));
        if (count($lines) < 8 || $lines[0] !== 'orm-release-index-v1'
            || $lines[1] !== 'product|orm') {
            return self::failure('invalid_index');
        }
        $keyId = self::field($lines[2], 'key_id');
        $generationText = self::field($lines[3], 'generation');
        $createdText = self::field($lines[4], 'created_at');
        $expiresText = self::field($lines[5], 'expires_at');
        $countText = self::field($lines[6], 'release_count');
        if ($keyId === null || !self::validKeyId($keyId)
            || $generationText === null || !preg_match('/\A[1-9][0-9]{0,8}\z/D', $generationText)
            || $createdText === null || $expiresText === null
            || $countText === null || !preg_match('/\A[1-9][0-9]?\z/D', $countText)
            || (int) $countText > self::MAX_RELEASES
            || count($lines) !== 7 + (int) $countText) {
            return self::failure('invalid_index');
        }

        $created = self::timestamp($createdText);
        $expires = self::timestamp($expiresText);
        $current = $now ?? time();
        if ($created === null || $expires === null || $current < 0
            || $created > $current + self::CLOCK_SKEW_SECONDS
            || $expires <= $current || $expires <= $created
            || $expires - $created > self::MAX_AGE_SECONDS) {
            return self::failure('expired_or_invalid_index_time');
        }

        $publicKey = self::trustedRsaKey($trustedPublicKeys, $keyId);
        if ($publicKey === false) {
            return self::failure('untrusted_index_key');
        }
        if (@openssl_verify($indexBytes, $signatureBytes, $publicKey, OPENSSL_ALGO_SHA256) !== 1) {
            return self::failure('invalid_index_signature');
        }

        $digest = hash('sha256', $indexBytes);
        $generation = (int) $generationText;
        if ($generation < $previousGeneration
            || ($generation === $previousGeneration && !hash_equals((string) $previousDigest, $digest))) {
            return self::failure('index_replay_or_equivocation');
        }

        $latest = null;
        $previousVersion = null;
        $compatibleCount = 0;
        $validatedKeys = [$keyId => true];
        for ($index = 7; $index < count($lines); $index++) {
            $parts = explode('|', $lines[$index]);
            if (count($parts) !== 12 || $parts[0] !== 'release') {
                return self::failure('invalid_index');
            }
            [, $version, $channel, $releaseKeyId, $sourceCommit, $migrations,
                $metadataDigest, $signatureDigest, $artifactDigest, $artifactSize,
                $minVersion, $maxVersion] = $parts;
            if (!self::validVersion($version) || !self::validVersion($minVersion)
                || !self::validVersion($maxVersion) || !self::validKeyId($releaseKeyId)
                || !in_array($channel, ['stable', 'preview'], true)
                || ($channel === 'stable' && str_contains($version, '-'))
                || !preg_match('/\A(?:[a-f0-9]{40}|[a-f0-9]{64})\z/D', $sourceCommit)
                || $migrations !== 'none'
                || !self::validDigest($metadataDigest) || !self::validDigest($signatureDigest)
                || !self::validDigest($artifactDigest)
                || !preg_match('/\A[1-9][0-9]{0,8}\z/D', $artifactSize)
                || (int) $artifactSize > 134217728
                || self::compareVersions($minVersion, $maxVersion) > 0
                || self::compareVersions($version, $maxVersion) <= 0
                || ($previousVersion !== null && self::compareVersions($previousVersion, $version) >= 0)) {
                return self::failure('invalid_index');
            }
            if (!isset($validatedKeys[$releaseKeyId])) {
                if (self::trustedRsaKey($trustedPublicKeys, $releaseKeyId) === false) {
                    return self::failure('invalid_index');
                }
                $validatedKeys[$releaseKeyId] = true;
            }
            $previousVersion = $version;
            if (self::compareVersions($minVersion, $installedVersion) <= 0
                && self::compareVersions($installedVersion, $maxVersion) <= 0
                && ($channel === 'stable' || $includePreview)) {
                $compatibleCount++;
                $latest = [
                    'version' => $version,
                    'channel' => $channel,
                    'keyId' => $releaseKeyId,
                    'sourceCommit' => $sourceCommit,
                    'stateMigrations' => $migrations,
                    'metadataSha256' => $metadataDigest,
                    'signatureSha256' => $signatureDigest,
                    'artifactSha256' => $artifactDigest,
                    'artifactSize' => (int) $artifactSize,
                    'minFromVersion' => $minVersion,
                    'maxFromVersion' => $maxVersion,
                ];
            }
        }

        return [
            'ok' => true,
            'schema' => 'orm-release-index-result-v1',
            'indexSignatureVerified' => true,
            'bundleVerified' => false,
            'generation' => $generation,
            'indexSha256' => $digest,
            'keyId' => $keyId,
            'createdAt' => $createdText,
            'expiresAt' => $expiresText,
            'releaseCount' => (int) $countText,
            'compatibleCount' => $compatibleCount,
            'channelScope' => $includePreview ? 'stable+preview' : 'stable',
            'latestAdvertisedCompatible' => $latest,
        ];
    }

    /**
     * Bind one advertised row to the exact signed release metadata. This remains
     * offline and does not inspect or verify the archive, fetch, stage, or apply.
     *
     * @param array<string,string> $trustedPublicKeys Pinned index and release public PEMs.
     * @return array<string,mixed>
     */
    public static function verifyCandidateMetadata(
        string $indexBytes,
        string $indexSignature,
        string $metadataBytes,
        string $metadataSignature,
        array $trustedPublicKeys,
        string $installedVersion,
        int $installedManifestSchema,
        int $previousGeneration = 0,
        ?string $previousDigest = null,
        ?int $now = null,
        bool $includePreview = false
    ): array {
        $index = self::verify(
            $indexBytes, $indexSignature, $trustedPublicKeys, $installedVersion,
            $installedManifestSchema, $previousGeneration, $previousDigest, $now,
            $includePreview
        );
        if (!$index['ok']) {
            return $index;
        }
        $row = $index['latestAdvertisedCompatible'];
        if ($row === null) {
            return self::failure('no_compatible_release');
        }
        if (strlen($metadataBytes) === 0 || strlen($metadataBytes) > 8192
            || strlen($metadataSignature) === 0 || strlen($metadataSignature) > 16384
            || !preg_match('/\A(?:[\x20-\x7e]+\n)+\z/D', $metadataBytes)) {
            return self::failure('invalid_release_metadata');
        }
        if (!hash_equals($row['metadataSha256'], hash('sha256', $metadataBytes))
            || !hash_equals($row['signatureSha256'], hash('sha256', $metadataSignature))) {
            return self::failure('index_release_digest_mismatch');
        }
        $lines = explode("\n", substr($metadataBytes, 0, -1));
        $names = [
            'product', 'key_id', 'version', 'channel', 'source_commit',
            'state_migrations', 'artifact', 'artifact_size', 'artifact_sha256',
            'min_from_version', 'max_from_version', 'created_at', 'expires_at',
        ];
        if (count($lines) !== 14 || $lines[0] !== 'orm-release-metadata-v2') {
            return self::failure('invalid_release_metadata');
        }
        $fields = [];
        foreach ($names as $offset => $name) {
            $value = self::field($lines[$offset + 1], $name);
            if ($value === null) {
                return self::failure('invalid_release_metadata');
            }
            $fields[$name] = $value;
        }
        $expected = [
            'product' => 'orm',
            'key_id' => $row['keyId'],
            'version' => $row['version'],
            'channel' => $row['channel'],
            'source_commit' => $row['sourceCommit'],
            'state_migrations' => 'none',
            'artifact' => 'orm-' . $row['version'] . '.tar.gz',
            'artifact_size' => (string) $row['artifactSize'],
            'artifact_sha256' => $row['artifactSha256'],
            'min_from_version' => $row['minFromVersion'],
            'max_from_version' => $row['maxFromVersion'],
        ];
        foreach ($expected as $name => $value) {
            if ($fields[$name] !== $value) {
                return self::failure('index_release_metadata_mismatch');
            }
        }
        $created = self::timestamp($fields['created_at']);
        $expires = self::timestamp($fields['expires_at']);
        $current = $now ?? time();
        if ($created === null || $expires === null || $current < 0
            || $created > $current + self::CLOCK_SKEW_SECONDS
            || $expires <= $current || $expires <= $created
            || $expires - $created > 7776000) {
            return self::failure('expired_or_invalid_release_metadata_time');
        }
        $publicKey = self::trustedRsaKey($trustedPublicKeys, $row['keyId']);
        if ($publicKey === false
            || @openssl_verify($metadataBytes, $metadataSignature, $publicKey, OPENSSL_ALGO_SHA256) !== 1) {
            return self::failure('invalid_release_metadata_signature');
        }
        return [
            'ok' => true,
            'schema' => 'orm-release-metadata-binding-v1',
            'indexSignatureVerified' => true,
            'metadataSignatureVerified' => true,
            'archiveVerified' => false,
            'bundleVerified' => false,
            'indexGeneration' => $index['generation'],
            'indexSha256' => $index['indexSha256'],
            'version' => $row['version'],
            'channel' => $row['channel'],
            'keyId' => $row['keyId'],
            'sourceCommit' => $row['sourceCommit'],
            'metadataSha256' => $row['metadataSha256'],
            'signatureSha256' => $row['signatureSha256'],
            'artifactSha256' => $row['artifactSha256'],
            'artifactSize' => $row['artifactSize'],
        ];
    }

    /** @return array{ok:false,reason:string} */
    private static function failure(string $reason): array
    {
        return ['ok' => false, 'reason' => $reason];
    }

    private static function field(string $line, string $name): ?string
    {
        $prefix = $name . '|';
        $value = str_starts_with($line, $prefix) ? substr($line, strlen($prefix)) : '';
        return $value !== '' && !str_contains($value, '|') ? $value : null;
    }

    private static function validKeyId(string $value): bool
    {
        return (bool) preg_match('/\A[a-z0-9][a-z0-9._-]{0,63}\z/D', $value);
    }

    private static function validDigest(string $value): bool
    {
        return (bool) preg_match('/\A[a-f0-9]{64}\z/D', $value);
    }

    /** @param array<string,string> $trustedPublicKeys */
    private static function trustedRsaKey(array $trustedPublicKeys, string $keyId): \OpenSSLAsymmetricKey|false
    {
        $publicPem = $trustedPublicKeys[$keyId] ?? null;
        if (!is_string($publicPem) || strlen($publicPem) > 16384) {
            return false;
        }
        $publicKey = @openssl_pkey_get_public($publicPem);
        $details = $publicKey === false ? false : openssl_pkey_get_details($publicKey);
        return $details !== false && ($details['type'] ?? null) === OPENSSL_KEYTYPE_RSA
            && ($details['bits'] ?? 0) >= 3072 ? $publicKey : false;
    }

    private static function timestamp(string $value): ?int
    {
        if (!preg_match('/\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z/D', $value)) {
            return null;
        }
        $parsed = DateTimeImmutable::createFromFormat('!Y-m-d\TH:i:s\Z', $value, new DateTimeZone('UTC'));
        return $parsed !== false && $parsed->format('Y-m-d\TH:i:s\Z') === $value
            ? $parsed->getTimestamp() : null;
    }

    private static function validVersion(string $value): bool
    {
        if (strlen($value) > 128 || !preg_match(self::VERSION_PATTERN, $value, $parts)) {
            return false;
        }
        foreach (explode('.', $parts[4] ?? '') as $identifier) {
            if ($identifier !== '' && strlen($identifier) > 1 && $identifier[0] === '0'
                && ctype_digit($identifier)) {
                return false;
            }
        }
        return true;
    }

    /** Both arguments have already passed validVersion(). */
    private static function compareVersions(string $left, string $right): int
    {
        preg_match(self::VERSION_PATTERN, $left, $a);
        preg_match(self::VERSION_PATTERN, $right, $b);
        for ($index = 1; $index <= 3; $index++) {
            $comparison = self::compareNumbers($a[$index], $b[$index]);
            if ($comparison !== 0) {
                return $comparison;
            }
        }
        $leftPre = ($a[4] ?? '') === '' ? null : explode('.', $a[4]);
        $rightPre = ($b[4] ?? '') === '' ? null : explode('.', $b[4]);
        if ($leftPre === null || $rightPre === null) {
            return $leftPre === $rightPre ? 0 : ($leftPre === null ? 1 : -1);
        }
        for ($index = 0; $index < max(count($leftPre), count($rightPre)); $index++) {
            if (!isset($leftPre[$index]) || !isset($rightPre[$index])) {
                return isset($leftPre[$index]) ? 1 : -1;
            }
            $leftNumeric = ctype_digit($leftPre[$index]);
            $rightNumeric = ctype_digit($rightPre[$index]);
            if ($leftNumeric !== $rightNumeric) {
                return $leftNumeric ? -1 : 1;
            }
            $comparison = $leftNumeric
                ? self::compareNumbers($leftPre[$index], $rightPre[$index])
                : strcmp($leftPre[$index], $rightPre[$index]);
            if ($comparison !== 0) {
                return $comparison <=> 0;
            }
        }
        return 0;
    }

    private static function compareNumbers(string $left, string $right): int
    {
        return strlen($left) <=> strlen($right) ?: (strcmp($left, $right) <=> 0);
    }
}
