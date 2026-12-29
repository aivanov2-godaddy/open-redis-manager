<?php
declare(strict_types=1);

require dirname(__DIR__) . '/src/Orm/Update/SignedReleaseIndex.php';
require dirname(__DIR__) . '/scripts/lib/ReleaseIndexPublisher.php';

use Orm\Update\SignedReleaseIndex;

$config = tempnam(sys_get_temp_dir(), 'orm-publisher-');
if ($config === false || file_put_contents($config, "[ req ]\ndistinguished_name = dn\n[ dn ]\n") === false) {
    throw new RuntimeException('Cannot create OpenSSL fixture configuration.');
}
try {
    $options = ['private_key_type' => OPENSSL_KEYTYPE_RSA, 'private_key_bits' => 3072, 'config' => $config];
    $key = openssl_pkey_new($options);
    $other = openssl_pkey_new($options);
} finally {
    unlink($config);
}
if ($key === false || $other === false) {
    throw new RuntimeException('Cannot create fixture signing keys.');
}
$keys = ['fixture' => openssl_pkey_get_details($key)['key']];
$now = 1800000000;
$artifact = 'fixture archive bytes';
$make = static function (string $version, array $changes = []) use ($key, $now, $artifact): array {
    $fields = array_replace([
        'product' => 'orm', 'key_id' => 'fixture', 'version' => $version, 'channel' => 'stable',
        'source_commit' => str_repeat('a', 40), 'state_migrations' => 'none',
        'artifact' => 'orm-' . $version . '.tar.gz', 'artifact_size' => (string) strlen($artifact),
        'artifact_sha256' => hash('sha256', $artifact), 'min_from_version' => '0.1.0',
        'max_from_version' => '0.1.9', 'created_at' => gmdate('Y-m-d\TH:i:s\Z', $now - 60),
        'expires_at' => gmdate('Y-m-d\TH:i:s\Z', $now + 7200),
    ], $changes);
    $metadata = "orm-release-metadata-v2\n";
    foreach ($fields as $name => $value) {
        $metadata .= $name . '|' . $value . "\n";
    }
    if (!openssl_sign($metadata, $signature, $key, OPENSSL_ALGO_SHA256)) {
        throw new RuntimeException('Fixture signing failed.');
    }
    return ['metadata' => $metadata, 'signature' => $signature, 'artifactName' => 'orm-' . $version . '.tar.gz',
        'artifactSize' => strlen($artifact), 'artifactSha256' => hash('sha256', $artifact)];
};
$assert = static function (bool $ok, string $message): void {
    if (!$ok) {
        throw new RuntimeException($message);
    }
};
$reject = static function (callable $call) use ($assert): void {
    try {
        $call();
    } catch (RuntimeException|InvalidArgumentException) {
        return;
    }
    $assert(false, 'Invalid publication was accepted.');
};
$a = $make('0.2.0');
$b = $make('0.3.0');
$result = ReleaseIndexPublisher::build([$a, $b], $keys, 'fixture', $key, 8, 24, $now);
$verified = SignedReleaseIndex::verify($result['index'], $result['signature'], $keys, '0.1.0', 3, 0, null, $now);
$assert($verified['ok'] && $verified['latestAdvertisedCompatible']['version'] === '0.3.0', 'Index must verify.');
$assert($verified['expiresAt'] === gmdate('Y-m-d\TH:i:s\Z', $now + 7200), 'Index must not outlive metadata.');
$binding = SignedReleaseIndex::verifyCandidateMetadata(
    $result['index'], $result['signature'], $b['metadata'], $b['signature'], $keys, '0.1.0', 3, 0, null, $now
);
$assert($binding['ok'] && !$binding['bundleVerified'], 'Metadata binding must verify without claiming archive verification.');
$reject(static fn () => ReleaseIndexPublisher::build([$b, $a], $keys, 'fixture', $key, 8, 24, $now));
$reject(static fn () => ReleaseIndexPublisher::build([$a, $a], $keys, 'fixture', $key, 8, 24, $now));
$reject(static fn () => ReleaseIndexPublisher::build([$a], $keys, 'fixture', $other, 8, 24, $now));
$bad = $a;
$bad['artifactSha256'] = str_repeat('0', 64);
$reject(static fn () => ReleaseIndexPublisher::build([$bad], $keys, 'fixture', $key, 8, 24, $now));
$bad['artifactSha256'] = $a['artifactSha256'];
$bad['signature'][0] = chr(ord($bad['signature'][0]) ^ 1);
$reject(static fn () => ReleaseIndexPublisher::build([$bad], $keys, 'fixture', $key, 8, 24, $now));
$reject(static fn () => ReleaseIndexPublisher::build(
    [$make('0.2.0', ['expires_at' => gmdate('Y-m-d\TH:i:s\Z', $now - 1)])], $keys, 'fixture', $key, 8, 24, $now
));
$reject(static fn () => ReleaseIndexPublisher::build([$a], $keys, 'fixture', $key, 0, 24, $now));
if (function_exists('posix_geteuid') && PHP_OS_FAMILY === 'Linux') {
    $dir = sys_get_temp_dir() . '/orm-publisher-cli-' . bin2hex(random_bytes(12));
    if (!mkdir($dir, 0700) || !mkdir($dir . '/keys', 0700) || !mkdir($dir . '/bundle', 0700)) {
        throw new RuntimeException('Cannot create private CLI fixture.');
    }
    try {
        openssl_pkey_export($key, $privatePem);
        file_put_contents($dir . '/private.pem', $privatePem);
        chmod($dir . '/private.pem', 0600);
        file_put_contents($dir . '/keys/fixture.pem', $keys['fixture']);
        $metadata = str_replace(
            [gmdate('Y-m-d\TH:i:s\Z', $now - 60), gmdate('Y-m-d\TH:i:s\Z', $now + 7200)],
            [gmdate('Y-m-d\TH:i:s\Z', time() - 60), gmdate('Y-m-d\TH:i:s\Z', time() + 7200)],
            $a['metadata']
        );
        openssl_sign($metadata, $signature, $key, OPENSSL_ALGO_SHA256);
        file_put_contents($dir . '/bundle/release.metadata', $metadata);
        file_put_contents($dir . '/bundle/release.sig', $signature);
        file_put_contents($dir . '/bundle/orm-0.2.0.tar.gz', $artifact);
        $run = static function (string $output) use ($dir): int {
            $process = proc_open([PHP_BINARY, dirname(__DIR__) . '/scripts/build-release-index.php', '1', '1',
                'fixture', $dir . '/private.pem', $dir . '/keys', $dir . '/' . $output, $dir . '/bundle'],
                [0 => ['file', '/dev/null', 'r'], 1 => ['file', '/dev/null', 'w'],
                    2 => ['file', '/dev/null', 'w']], $pipes);
            return is_resource($process) ? proc_close($process) : -1;
        };
        $assert($run('publication') === 0, 'CLI publication must succeed.');
        $assert(SignedReleaseIndex::verify(file_get_contents($dir . '/publication/release-index'),
            file_get_contents($dir . '/publication/release-index.sig'), $keys, '0.1.0', 3)['ok'],
            'CLI output must verify.');
        file_put_contents($dir . '/bundle/orm-0.2.0.tar.gz', 'tampered');
        $assert($run('rejected') !== 0 && !file_exists($dir . '/rejected'), 'Tampered artifact must not publish.');
        $assert($run('publication') !== 0, 'An existing publication must not be overwritten.');
    } finally {
        foreach (['publication/release-index', 'publication/release-index.sig', 'bundle/release.metadata',
            'bundle/release.sig', 'bundle/orm-0.2.0.tar.gz', 'keys/fixture.pem', 'private.pem'] as $file) {
            if (is_file($dir . '/' . $file)) {
                unlink($dir . '/' . $file);
            }
        }
        foreach (['publication', 'bundle', 'keys'] as $subdir) {
            if (is_dir($dir . '/' . $subdir)) {
                rmdir($dir . '/' . $subdir);
            }
        }
        rmdir($dir);
    }
}
echo "Release index publisher checks passed.\n";
