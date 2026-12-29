#!/usr/bin/env php
<?php
declare(strict_types=1);

require __DIR__ . '/../src/Orm/Update/SignedReleaseIndex.php';
require __DIR__ . '/lib/ReleaseIndexPublisher.php';

if (PHP_SAPI !== 'cli') {
    http_response_code(404);
    exit;
}
if ($argc < 8 || $argc > 39 || !function_exists('posix_geteuid')) {
    fwrite(STDERR, "Usage on Linux: php scripts/build-release-index.php GENERATION HOURS KEY_ID PRIVATE_KEY TRUSTED_KEY_DIR NEW_OUTPUT_DIR BUNDLE_DIR...\n");
    exit(2);
}

/** Require a canonical, root- or operator-owned path with no writable untrusted ancestors. */
function protectedPublisherPath(string $path, bool $directory, bool $private = false): string
{
    $resolved = realpath($path);
    if ($resolved === false || $resolved !== $path || is_link($path)) {
        throw new RuntimeException('Unsafe publisher path.');
    }
    $uid = posix_geteuid();
    $stat = lstat($path);
    if ($stat === false || !in_array($stat['uid'], [0, $uid], true)
        || ($directory ? !is_dir($path) : !is_file($path))
        || ($stat['mode'] & ($private ? 0077 : 0022)) !== 0) {
        throw new RuntimeException('Unsafe publisher permissions.');
    }
    for ($parent = dirname($path); ; $parent = dirname($parent)) {
        $s = lstat($parent);
        if ($s === false || !is_dir($parent) || is_link($parent) || !in_array($s['uid'], [0, $uid], true)
            || (($s['mode'] & 0022) !== 0 && !($s['uid'] === 0 && ($s['mode'] & 01000) !== 0))) {
            throw new RuntimeException('Unsafe publisher parent directory.');
        }
        if ($parent === '/') {
            break;
        }
    }
    return $path;
}

function publisherRead(string $path, int $limit): string
{
    if (!is_file($path) || is_link($path)) {
        throw new RuntimeException('Missing or unsafe publisher input.');
    }
    $bytes = file_get_contents($path, false, null, 0, $limit + 1);
    if (!is_string($bytes) || $bytes === '' || strlen($bytes) > $limit) {
        throw new RuntimeException('Invalid publisher input size.');
    }
    return $bytes;
}

try {
    [, $generation, $hours, $keyId, $privatePath, $keyDirectory, $output] = $argv;
    if (!ctype_digit($generation) || !ctype_digit($hours) || strlen($generation) > 9 || strlen($hours) > 3) {
        throw new RuntimeException('Invalid generation or validity.');
    }
    $repo = realpath(__DIR__ . '/..');
    $privatePath = protectedPublisherPath($privatePath, false, true);
    $keyDirectory = protectedPublisherPath($keyDirectory, true);
    $parent = protectedPublisherPath(dirname($output), true);
    if ($repo === false || $privatePath === $repo || str_starts_with($privatePath, $repo . '/')
        || $parent === $repo || str_starts_with($parent, $repo . '/')
        || $output !== $parent . '/' . basename($output)
        || !preg_match('/\A[a-zA-Z0-9][a-zA-Z0-9._-]{0,100}\z/D', basename($output))
        || file_exists($output) || is_link($output)) {
        throw new RuntimeException('Output must be a new directory outside the repository.');
    }
    $keys = [];
    $entries = scandir($keyDirectory);
    if ($entries === false || count($entries) > 66) {
        throw new RuntimeException('Invalid trusted key directory.');
    }
    foreach ($entries as $entry) {
        if (!preg_match('/\A([a-z0-9][a-z0-9._-]{0,63})\.pem\z/D', $entry, $match)) {
            continue;
        }
        $keys[$match[1]] = publisherRead(protectedPublisherPath($keyDirectory . '/' . $entry, false), 16384);
    }
    $private = @openssl_pkey_get_private(publisherRead($privatePath, 16384));
    if ($private === false) {
        throw new RuntimeException('Cannot load the offline signing key.');
    }
    $bundles = [];
    foreach (array_slice($argv, 7) as $directory) {
        $directory = protectedPublisherPath($directory, true);
        $metadata = publisherRead($directory . '/release.metadata', 8192);
        $signature = publisherRead($directory . '/release.sig', 16384);
        if (!preg_match('/^artifact\|(orm-[a-zA-Z0-9.+-]+\.tar\.gz)$/m', $metadata, $match)) {
            throw new RuntimeException('Invalid artifact name.');
        }
        $artifact = $directory . '/' . $match[1];
        if (!is_file($artifact) || is_link($artifact)) {
            throw new RuntimeException('Unsafe artifact.');
        }
        $stream = fopen($artifact, 'rb');
        if ($stream === false) {
            throw new RuntimeException('Cannot open artifact.');
        }
        try {
            $stat = fstat($stream);
            if ($stat === false || $stat['size'] < 1 || $stat['size'] > 134217728) {
                throw new RuntimeException('Invalid artifact size.');
            }
            $hash = hash_init('sha256');
            $size = hash_update_stream($hash, $stream, 134217729);
            if ($size !== $stat['size'] || !feof($stream)) {
                throw new RuntimeException('Artifact changed or exceeded the size limit.');
            }
            $bundles[] = ['metadata' => $metadata, 'signature' => $signature, 'artifactName' => $match[1],
                'artifactSize' => $size, 'artifactSha256' => hash_final($hash)];
        } finally {
            fclose($stream);
        }
    }
    $result = ReleaseIndexPublisher::build($bundles, $keys, $keyId, $private, (int) $generation, (int) $hours, time());
    umask(0077);
    if (!mkdir($output, 0700)) {
        throw new RuntimeException('Cannot create publication directory.');
    }
    try {
        foreach (['release-index' => 'index', 'release-index.sig' => 'signature'] as $name => $field) {
            $file = fopen($output . '/' . $name, 'xb');
            if ($file === false) {
                throw new RuntimeException('Cannot create publication file.');
            }
            try {
                if (fwrite($file, $result[$field]) !== strlen($result[$field]) || !fflush($file)) {
                    throw new RuntimeException('Cannot write publication file.');
                }
            } finally {
                fclose($file);
            }
        }
    } catch (Throwable $e) {
        foreach (['release-index', 'release-index.sig'] as $name) {
            if (is_file($output . '/' . $name) && !is_link($output . '/' . $name)) {
                unlink($output . '/' . $name);
            }
        }
        rmdir($output);
        throw $e;
    }
    fwrite(STDOUT, "Signed release index created in the private output directory.\n");
} catch (Throwable $e) {
    // Do not disclose key paths or OpenSSL diagnostics.
    fwrite(STDERR, "Release index publication failed.\n");
    exit(1);
}
