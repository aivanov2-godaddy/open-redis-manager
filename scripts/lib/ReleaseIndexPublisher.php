<?php
declare(strict_types=1);

use Orm\Update\SignedReleaseIndex;

/** Offline publisher. Bundle bytes and signing keys are supplied by the release operator. */
final class ReleaseIndexPublisher
{
    /**
     * @param list<array{metadata:string,signature:string,artifactSize:int,artifactSha256:string,artifactName:string}> $bundles
     * @param array<string,string> $trustedKeys
     * @return array{index:string,signature:string}
     */
    public static function build(array $bundles, array $trustedKeys, string $keyId,
        OpenSSLAsymmetricKey $signer, int $generation, int $hours, int $now): array
    {
        if (count($bundles) < 1 || count($bundles) > SignedReleaseIndex::MAX_RELEASES
            || $generation < 1 || $generation > 999999999 || $hours < 1 || $hours > 168
            || !preg_match('/\A[a-z0-9][a-z0-9._-]{0,63}\z/D', $keyId)) {
            throw new InvalidArgumentException('Invalid publication parameters.');
        }
        $rows = [];
        $firstMinimum = null;
        $expires = $now + $hours * 3600;
        foreach ($bundles as $bundle) {
            $metadata = $bundle['metadata'];
            $signature = $bundle['signature'];
            if (strlen($metadata) > 8192 || strlen($signature) > 16384
                || !preg_match('/\A(?:[\x20-\x7e]+\n)+\z/D', $metadata)) {
                throw new RuntimeException('Invalid release metadata.');
            }
            $lines = explode("\n", substr($metadata, 0, -1));
            $names = ['product', 'key_id', 'version', 'channel', 'source_commit', 'state_migrations',
                'artifact', 'artifact_size', 'artifact_sha256', 'min_from_version', 'max_from_version',
                'created_at', 'expires_at'];
            if (count($lines) !== 14 || $lines[0] !== 'orm-release-metadata-v2') {
                throw new RuntimeException('Invalid release metadata.');
            }
            $fields = [];
            foreach ($names as $i => $name) {
                $parts = explode('|', $lines[$i + 1]);
                if (count($parts) !== 2 || $parts[0] !== $name || $parts[1] === '') {
                    throw new RuntimeException('Invalid release metadata.');
                }
                $fields[$name] = $parts[1];
            }
            $pem = $trustedKeys[$fields['key_id']] ?? null;
            $public = is_string($pem) ? @openssl_pkey_get_public($pem) : false;
            $details = $public === false ? false : openssl_pkey_get_details($public);
            if ($fields['product'] !== 'orm' || $fields['state_migrations'] !== 'none'
                || $fields['artifact'] !== 'orm-' . $fields['version'] . '.tar.gz'
                || $fields['artifact'] !== $bundle['artifactName']
                || $fields['artifact_size'] !== (string) $bundle['artifactSize']
                || !hash_equals($fields['artifact_sha256'], $bundle['artifactSha256'])
                || $details === false || $details['type'] !== OPENSSL_KEYTYPE_RSA || $details['bits'] < 3072
                || @openssl_verify($metadata, $signature, $public, OPENSSL_ALGO_SHA256) !== 1) {
                throw new RuntimeException('Release signature or artifact does not match.');
            }
            $created = self::timestamp($fields['created_at']);
            $end = self::timestamp($fields['expires_at']);
            if ($created > $now + 300 || $end <= $now || $end <= $created || $end - $created > 7776000) {
                throw new RuntimeException('Release metadata is outside its validity window.');
            }
            $expires = min($expires, $end);
            $firstMinimum ??= $fields['min_from_version'];
            $rows[] = implode('|', ['release', $fields['version'], $fields['channel'], $fields['key_id'],
                $fields['source_commit'], 'none', hash('sha256', $metadata), hash('sha256', $signature),
                $fields['artifact_sha256'], $fields['artifact_size'], $fields['min_from_version'],
                $fields['max_from_version']]);
        }
        $index = implode("\n", ['orm-release-index-v1', 'product|orm', 'key_id|' . $keyId,
            'generation|' . $generation, 'created_at|' . gmdate('Y-m-d\TH:i:s\Z', $now),
            'expires_at|' . gmdate('Y-m-d\TH:i:s\Z', $expires), 'release_count|' . count($rows), ...$rows]) . "\n";
        $details = openssl_pkey_get_details($signer);
        if ($details === false || $details['type'] !== OPENSSL_KEYTYPE_RSA || $details['bits'] < 3072
            || !isset($trustedKeys[$keyId])
            || !openssl_sign($index, $signature, $signer, OPENSSL_ALGO_SHA256)) {
            throw new RuntimeException('Index signing failed.');
        }
        // The verifier enforces ordering, version syntax, key trust and the complete index schema.
        $verified = SignedReleaseIndex::verify($index, $signature, $trustedKeys, $firstMinimum, 3, 0, null, $now, true);
        if (($verified['ok'] ?? false) !== true) {
            throw new RuntimeException('Generated index did not pass verification.');
        }
        return ['index' => $index, 'signature' => $signature];
    }

    private static function timestamp(string $value): int
    {
        $date = DateTimeImmutable::createFromFormat('!Y-m-d\TH:i:s\Z', $value, new DateTimeZone('UTC'));
        if ($date === false || $date->format('Y-m-d\TH:i:s\Z') !== $value) {
            throw new RuntimeException('Invalid release timestamp.');
        }
        return $date->getTimestamp();
    }
}
