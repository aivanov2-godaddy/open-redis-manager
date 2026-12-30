<?php
declare(strict_types=1);

namespace Orm\Update;

/** Fixed-path, pinned-address HTTPS transport for the root CLI discovery worker. */
final class RemoteReleaseFeed
{
    /** @param resource $lock */
    public static function tryLock($lock): bool
    {
        return is_resource($lock) && flock($lock, LOCK_EX | LOCK_NB);
    }

    /** @return array{host:string,ipv4:string}|null */
    public static function parseConfig(string $bytes): ?array
    {
        if (strlen($bytes) > 1024) {
            return null;
        }
        $config = json_decode($bytes, true, 4);
        if (!is_array($config) || array_keys($config) !== ['schema', 'host', 'ipv4']
            || $config['schema'] !== 'orm-release-feed-v1'
            || !is_string($config['host']) || strlen($config['host']) > 253
            || !preg_match('/\A(?=.{1,253}\z)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}\z/D', $config['host'])
            || !is_string($config['ipv4']) || !self::publicAddress($config['ipv4'])) {
            return null;
        }
        return ['host' => $config['host'], 'ipv4' => $config['ipv4']];
    }

    public static function publicAddress(string $address): bool
    {
        if (filter_var($address, FILTER_VALIDATE_IP, FILTER_FLAG_IPV4 | FILTER_FLAG_NO_PRIV_RANGE | FILTER_FLAG_NO_RES_RANGE) === false) {
            return false;
        }
        $number = ip2long($address);
        if ($number === false) {
            return false;
        }
        // Exclude special-use ranges beyond PHP's private/reserved filter.
        foreach ([
            ['0.0.0.0', 8], ['10.0.0.0', 8], ['100.64.0.0', 10],
            ['127.0.0.0', 8], ['169.254.0.0', 16], ['172.16.0.0', 12],
            ['192.0.0.0', 24], ['192.0.2.0', 24], ['192.88.99.0', 24],
            ['192.168.0.0', 16], ['198.18.0.0', 15], ['198.51.100.0', 24],
            ['203.0.113.0', 24], ['224.0.0.0', 4], ['240.0.0.0', 4],
        ] as [$network, $bits]) {
            if (($number >> (32 - $bits)) === (ip2long($network) >> (32 - $bits))) {
                return false;
            }
        }
        return true;
    }

    /** @param array{host:string,ipv4:string} $feed */
    public static function fetch(array $feed, bool $signature): ?string
    {
        return self::fetchResource($feed, $signature ? 'index-signature' : 'index');
    }

    /** @param array{host:string,ipv4:string} $feed */
    public static function fetchCandidateMetadata(array $feed, bool $signature): ?string
    {
        return self::fetchResource($feed, $signature ? 'metadata-signature' : 'metadata');
    }

    /**
     * Stream the fixed archive endpoint into a newly opened, empty private file.
     * The caller must supply size and digest from verified signed metadata.
     * @param array{host:string,ipv4:string} $feed
     * @param resource $target
     */
    public static function downloadCandidateArchive(array $feed, $target, int $size, string $sha256): bool
    {
        $validated = self::parseConfig(json_encode(['schema' => 'orm-release-feed-v1'] + $feed) ?: '');
        if ($validated === null || !function_exists('curl_init') || !is_resource($target)
            || $size < 1 || $size > 134217728 || !preg_match('/\A[a-f0-9]{64}\z/D', $sha256)
            || ftell($target) !== 0 || (fstat($target)['size'] ?? -1) !== 0) {
            return false;
        }
        $handle = curl_init('https://' . $validated['host'] . '/orm/release.tar.gz');
        if ($handle === false) {
            return false;
        }
        $written = 0;
        $digest = hash_init('sha256');
        try {
            $options = [
                CURLOPT_PROXY => '',
                CURLOPT_FOLLOWLOCATION => false,
                CURLOPT_SSL_VERIFYPEER => true,
                CURLOPT_SSL_VERIFYHOST => 2,
                CURLOPT_PROTOCOLS => CURLPROTO_HTTPS,
                CURLOPT_RESOLVE => [$validated['host'] . ':443:' . $validated['ipv4']],
                CURLOPT_CONNECTTIMEOUT => 5,
                CURLOPT_TIMEOUT => 300,
                CURLOPT_LOW_SPEED_LIMIT => 1024,
                CURLOPT_LOW_SPEED_TIME => 30,
                CURLOPT_HTTPHEADER => ['Accept: application/octet-stream', 'Cache-Control: no-cache'],
                CURLOPT_WRITEFUNCTION => static function ($handle, string $chunk) use ($target, $size, &$written, $digest): int {
                    $length = strlen($chunk);
                    if ($length > $size - $written || fwrite($target, $chunk) !== $length) {
                        return 0;
                    }
                    hash_update($digest, $chunk);
                    $written += $length;
                    return $length;
                },
            ];
            return curl_setopt_array($handle, $options) && curl_exec($handle) === true
                && curl_getinfo($handle, CURLINFO_RESPONSE_CODE) === 200 && $written === $size
                && hash_equals($sha256, hash_final($digest));
        } finally {
            unset($handle);
        }
    }

    /** @param array{host:string,ipv4:string} $feed */
    private static function fetchResource(array $feed, string $resource): ?string
    {
        // Revalidate at the transport boundary even when called outside the worker.
        $validated = self::parseConfig(json_encode(['schema' => 'orm-release-feed-v1'] + $feed) ?: '');
        if ($validated === null || !function_exists('curl_init')) {
            return null;
        }
        $resources = [
            'index' => ['/orm/release-index', SignedReleaseIndex::MAX_BYTES],
            'index-signature' => ['/orm/release-index.sig', 16384],
            'metadata' => ['/orm/release.metadata', 8192],
            'metadata-signature' => ['/orm/release.sig', 16384],
        ];
        if (!isset($resources[$resource])) {
            return null;
        }
        [$path, $limit] = $resources[$resource];
        $handle = curl_init('https://' . $validated['host'] . $path);
        if ($handle === false) {
            return null;
        }
        $body = '';
        try {
            $options = [
                CURLOPT_PROXY => '',
                CURLOPT_FOLLOWLOCATION => false,
                CURLOPT_SSL_VERIFYPEER => true,
                CURLOPT_SSL_VERIFYHOST => 2,
                CURLOPT_PROTOCOLS => CURLPROTO_HTTPS,
                CURLOPT_RESOLVE => [$validated['host'] . ':443:' . $validated['ipv4']],
                CURLOPT_CONNECTTIMEOUT => 5,
                CURLOPT_TIMEOUT => 15,
                CURLOPT_HTTPHEADER => ['Accept: application/octet-stream', 'Cache-Control: no-cache'],
                CURLOPT_WRITEFUNCTION => static function ($handle, string $chunk) use (&$body, $limit): int {
                    if (strlen($body) + strlen($chunk) > $limit) {
                        return 0;
                    }
                    $body .= $chunk;
                    return strlen($chunk);
                },
            ];
            if (!curl_setopt_array($handle, $options) || curl_exec($handle) !== true
                || curl_getinfo($handle, CURLINFO_RESPONSE_CODE) !== 200 || $body === '') {
                return null;
            }
            return $body;
        } finally {
            // CurlHandle is released when its last reference is removed on PHP 8+.
            unset($handle);
        }
    }
}
