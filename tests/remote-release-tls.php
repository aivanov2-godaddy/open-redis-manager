<?php
declare(strict_types=1);

// Test-only adapter. The production URL, TLS verification, request limits
// and redirect policy remain intact. Only the socket destination and trust
// store are substituted for this isolated loopback fixture.
namespace Orm\Update {
    function curl_setopt_array($handle, $options): bool
    {
        if ($options[CURLOPT_FOLLOWLOCATION] !== false || $options[CURLOPT_PROXY] !== ''
            || $options[CURLOPT_SSL_VERIFYPEER] !== true || $options[CURLOPT_SSL_VERIFYHOST] !== 2
            || $options[CURLOPT_RESOLVE] !== ['releases.example.org:443:8.8.8.8']
                && $options[CURLOPT_RESOLVE] !== ['wrong.example.org:443:8.8.8.8']) {
            throw new \RuntimeException('Production transport policy changed.');
        }
        $options[CURLOPT_CONNECT_TO] = ['::127.0.0.1:' . $GLOBALS['fixturePort']];
        $options[CURLOPT_CAINFO] = $GLOBALS['fixtureCa'];
        return \curl_setopt_array($handle, $options);
    }
}

namespace {
    use Orm\Update\RemoteReleaseFeed;

    if (($argv[1] ?? '') === '--server') {
        $directory = $argv[2];
        $scenario = $argv[3];
        $context = stream_context_create(['ssl' => [
            'local_cert' => $directory . '/server.pem',
            'local_pk' => $directory . '/server.key',
        ]]);
        $listener = stream_socket_server('tcp://127.0.0.1:0', $errno, $error,
            STREAM_SERVER_BIND | STREAM_SERVER_LISTEN, $context);
        if ($listener === false) {
            exit(2);
        }
        $address = stream_socket_get_name($listener, false);
        echo substr(strrchr($address, ':'), 1) . "\n";
        fflush(STDOUT);
        $client = @stream_socket_accept($listener, 10);
        if ($client === false) {
            exit(3);
        }
        stream_set_timeout($client, 5);
        $handshake = @stream_socket_enable_crypto($client, true, STREAM_CRYPTO_METHOD_TLS_SERVER) === true;
        $request = '';
        if ($handshake) {
            $request = '';
            while (!str_contains($request, "\r\n\r\n") && strlen($request) < 8192) {
                $chunk = fread($client, 1024);
                if ($chunk === false || $chunk === '') {
                    break;
                }
                $request .= $chunk;
            }
            if ($scenario === 'redirect' || $scenario === 'archive-redirect') {
                @fwrite($client, "HTTP/1.1 302 Found\r\nLocation: https://releases.example.org/other\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            } else {
                $body = match ($scenario) {
                    'large', 'signature-large', 'archive-large' => str_repeat('x', 16385),
                    'metadata-large' => str_repeat('x', 8193),
                    default => 'fixture-signed-index',
                };
                @fwrite($client, "HTTP/1.1 200 OK\r\nContent-Length: " . strlen($body)
                    . "\r\nConnection: close\r\n\r\n" . $body);
            }
        }
        fclose($client);
        fclose($listener);
        $expectedPath = match ($scenario) {
            'metadata', 'metadata-large' => '/orm/release.metadata',
            'signature', 'signature-large' => '/orm/release.sig',
            'archive', 'archive-large', 'archive-redirect' => '/orm/release.tar.gz',
            default => '/orm/release-index',
        };
        echo $handshake && str_starts_with($request, 'GET ' . $expectedPath . " HTTP/1.")
            && str_contains($request, "\r\n\r\n") ? "request\n" : "rejected\n";
        fflush(STDOUT);
        exit(0);
    }

    if (PHP_SAPI !== 'cli' || !extension_loaded('curl') || !extension_loaded('openssl')
        || !function_exists('proc_open') || !defined('CURLOPT_CONNECT_TO')) {
        fwrite(STDERR, "Real TLS fixture requires CLI cURL, OpenSSL and proc_open.\n");
        exit(2);
    }
    require dirname(__DIR__) . '/src/Orm/Update/SignedReleaseIndex.php';
    require dirname(__DIR__) . '/src/Orm/Update/RemoteReleaseFeed.php';
    $directory = sys_get_temp_dir() . '/orm-feed-tls-' . bin2hex(random_bytes(12));
    if (!mkdir($directory, 0700)) {
        exit(2);
    }
    $checks = 0;
    try {
        $config = $directory . '/openssl.cnf';
        file_put_contents($config, "[req]\ndistinguished_name=dn\n[dn]\n"
            . "[v3_ca]\nbasicConstraints=critical,CA:TRUE\n"
            . "keyUsage=critical,digitalSignature,keyEncipherment,keyCertSign\n"
            . "subjectAltName=DNS:releases.example.org\n");
        $options = ['config' => $config, 'digest_alg' => 'sha256', 'private_key_bits' => 2048];
        $key = openssl_pkey_new($options);
        $csr = $key === false ? false : openssl_csr_new(['commonName' => 'releases.example.org'], $key, $options);
        $cert = $csr === false ? false : openssl_csr_sign($csr, null, $key, 1, $options + ['x509_extensions' => 'v3_ca']);
        if ($cert === false || !openssl_x509_export_to_file($cert, $directory . '/server.pem')
            || !openssl_pkey_export_to_file($key, $directory . '/server.key', null, $options)) {
            throw new RuntimeException('Could not generate fixture certificate.');
        }
        $otherKey = openssl_pkey_new($options);
        $otherCsr = $otherKey === false ? false : openssl_csr_new(['commonName' => 'releases.example.org'], $otherKey, $options);
        $otherCert = $otherCsr === false ? false : openssl_csr_sign($otherCsr, null, $otherKey, 1, $options + ['x509_extensions' => 'v3_ca']);
        if ($otherCert === false || !openssl_x509_export_to_file($otherCert, $directory . '/other-ca.pem')) {
            throw new RuntimeException('Could not generate independent fixture trust anchor.');
        }
        chmod($directory . '/server.key', 0600);
        foreach (['success', 'redirect', 'large', 'wrong-host', 'untrusted',
            'metadata', 'signature', 'metadata-large', 'signature-large',
            'archive', 'archive-large', 'archive-redirect'] as $scenario) {
            $pipes = [];
            $process = proc_open([PHP_BINARY, __FILE__, '--server', $directory, $scenario], [
                0 => ['pipe', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w'],
            ], $pipes);
            if (!is_resource($process)) {
                throw new RuntimeException('Could not start fixture server.');
            }
            try {
                fclose($pipes[0]);
                stream_set_timeout($pipes[1], 12);
                $port = trim((string) fgets($pipes[1]));
                if (!ctype_digit($port) || (int) $port < 1 || (int) $port > 65535) {
                    throw new RuntimeException('Fixture server did not start.');
                }
                $GLOBALS['fixturePort'] = (int) $port;
                $GLOBALS['fixtureCa'] = $directory . ($scenario === 'untrusted' ? '/other-ca.pem' : '/server.pem');
                $feed = ['host' => $scenario === 'wrong-host' ? 'wrong.example.org' : 'releases.example.org',
                    'ipv4' => '8.8.8.8'];
                if (str_starts_with($scenario, 'archive')) {
                    $file = tmpfile();
                    if (!is_resource($file)) {
                        throw new RuntimeException('Cannot open archive fixture.');
                    }
                    try {
                        $result = RemoteReleaseFeed::downloadCandidateArchive(
                            $feed, $file, strlen('fixture-signed-index'), hash('sha256', 'fixture-signed-index')
                        ) ? 'fixture-signed-index' : null;
                    } finally {
                        fclose($file);
                    }
                } else {
                    $result = match ($scenario) {
                        'metadata', 'metadata-large' => RemoteReleaseFeed::fetchCandidateMetadata($feed, false),
                        'signature', 'signature-large' => RemoteReleaseFeed::fetchCandidateMetadata($feed, true),
                        default => RemoteReleaseFeed::fetch($feed, false),
                    };
                }
                $observed = trim((string) fgets($pipes[1]));
                $expected = in_array($scenario, ['wrong-host', 'untrusted'], true) ? 'rejected' : 'request';
                if ($observed !== $expected) {
                    throw new RuntimeException('Unexpected TLS fixture observation for ' . $scenario);
                }
                $success = in_array($scenario, ['success', 'metadata', 'signature', 'archive'], true);
                if (($success && $result !== 'fixture-signed-index') || (!$success && $result !== null)) {
                    throw new RuntimeException('Unexpected result for ' . $scenario);
                }
                $checks++;
            } finally {
                fclose($pipes[1]);
                fclose($pipes[2]);
                proc_terminate($process);
                proc_close($process);
            }
        }
    } finally {
        foreach (['server.key', 'server.pem', 'other-ca.pem', 'openssl.cnf'] as $name) {
            if (is_file($directory . '/' . $name)) {
                unlink($directory . '/' . $name);
            }
        }
        rmdir($directory);
    }
    echo "Real loopback cURL/TLS checks passed ($checks).\n";
}
