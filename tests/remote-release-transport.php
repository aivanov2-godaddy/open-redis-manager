<?php
declare(strict_types=1);

// Intercept only the namespaced calls made by RemoteReleaseFeed. No network
// requests are made, even when the real cURL extension is present.
namespace Orm\Update {
    function curl_init($url) {
        $GLOBALS['fakeCurl']['url'] = $url;
        $handle = new \stdClass();
        $GLOBALS['fakeCurl']['handle'] = \WeakReference::create($handle);
        return $handle;
    }
    function curl_setopt_array($handle, $options) {
        $GLOBALS['fakeCurl']['options'] = $options;
        return !($GLOBALS['fakeCurl']['optionFailure'] ?? false);
    }
    function curl_exec($handle) {
        if ($GLOBALS['fakeCurl']['tlsFailure'] ?? false) {
            return false;
        }
        $options = $GLOBALS['fakeCurl']['options'];
        foreach ($GLOBALS['fakeCurl']['chunks'] ?? [] as $chunk) {
            if ($options[CURLOPT_WRITEFUNCTION]($handle, $chunk) !== strlen($chunk)) {
                return false;
            }
        }
        return true;
    }
    function curl_getinfo($handle, $option) {
        return $GLOBALS['fakeCurl']['status'] ?? 200;
    }
}

namespace {
    require dirname(__DIR__) . '/src/Orm/Update/SignedReleaseIndex.php';
    require dirname(__DIR__) . '/src/Orm/Update/RemoteReleaseFeed.php';
    require dirname(__DIR__) . '/src/Orm/Update/ReleasePreview.php';

    use Orm\Update\LocalReleaseDiscovery;
    use Orm\Update\RemoteReleaseFeed;

    $checks = 0;
    $assert = static function (bool $condition, string $message) use (&$checks): void {
        if (!$condition) {
            fwrite(STDERR, "FAIL: $message\n");
            exit(1);
        }
        $checks++;
    };
    if (extension_loaded('curl')) {
        $feed = ['host' => 'releases.example.org', 'ipv4' => '8.8.8.8'];
        $GLOBALS['fakeCurl'] = ['chunks' => ['index', ' bytes']];
        $assert(RemoteReleaseFeed::fetch($feed, false) === 'index bytes', 'bounded success');
        $options = $GLOBALS['fakeCurl']['options'];
        $assert($GLOBALS['fakeCurl']['url'] === 'https://releases.example.org/orm/release-index'
            && $options[CURLOPT_RESOLVE] === ['releases.example.org:443:8.8.8.8'], 'fixed URL and pinned address');
        $assert($options[CURLOPT_PROXY] === '' && $options[CURLOPT_FOLLOWLOCATION] === false
            && $options[CURLOPT_SSL_VERIFYPEER] === true && $options[CURLOPT_SSL_VERIFYHOST] === 2
            && $options[CURLOPT_PROTOCOLS] === CURLPROTO_HTTPS, 'TLS and redirect policy');
        $assert($options[CURLOPT_CONNECTTIMEOUT] === 5 && $options[CURLOPT_TIMEOUT] === 15
            && $GLOBALS['fakeCurl']['handle']->get() === null, 'timeouts and cleanup');
        foreach ([['status' => 302, 'chunks' => ['redirect']], ['tlsFailure' => true],
            ['optionFailure' => true], ['chunks' => [str_repeat('x', 16385)]],
            ['status' => 500, 'chunks' => ['error']], ['chunks' => []]] as $failure) {
            $GLOBALS['fakeCurl'] = $failure;
            $assert(RemoteReleaseFeed::fetch($feed, true) === null && $GLOBALS['fakeCurl']['handle']->get() === null,
                'reject failed or oversized response and release handle');
        }
        $GLOBALS['fakeCurl'] = ['chunks' => [str_repeat('x', 16384)]];
        $assert(strlen((string) RemoteReleaseFeed::fetch($feed, true)) === 16384
            && str_ends_with($GLOBALS['fakeCurl']['url'], '/release-index.sig'), 'signature size boundary');
        $GLOBALS['fakeCurl'] = ['chunks' => [str_repeat('x', 16384), 'x']];
        $assert(RemoteReleaseFeed::fetch($feed, false) === null, 'index streaming size bound');
    }

    $path = tempnam(sys_get_temp_dir(), 'orm-feed-lock-');
    $first = fopen($path, 'c+');
    $second = fopen($path, 'c+');
    try {
        $assert(RemoteReleaseFeed::tryLock($first), 'acquire first discovery lock');
        $assert(!RemoteReleaseFeed::tryLock($second), 'reject concurrent discovery');
        flock($first, LOCK_UN);
        $assert(RemoteReleaseFeed::tryLock($second), 'acquire after release');
    } finally {
        fclose($first);
        fclose($second);
        unlink($path);
    }

    $method = new ReflectionMethod(LocalReleaseDiscovery::class, 'publishVerifiedIndex');
    $verified = ['ok' => true, 'generation' => 2, 'indexSha256' => str_repeat('a', 64)];
    $state = ['generation' => 1];
    foreach (['state', 'release-index.sig', 'release-index', null] as $fail) {
        $writes = [];
        $replace = static function (string $name, string $bytes) use (&$writes, $fail): bool {
            $writes[] = $name;
            return $name !== $fail;
        };
        $ok = $method->invoke(null, $verified, $state, 'index', 'signature', $replace);
        $expected = ['state', 'release-index.sig', 'release-index'];
        if ($fail !== null) {
            $expected = array_slice($expected, 0, array_search($fail, $expected, true) + 1);
        }
        $assert($ok === ($fail === null) && $writes === $expected, 'fail closed at each publication step');
    }
    $writes = [];
    $replace = static function (string $name, string $bytes) use (&$writes): bool {
        $writes[] = $name;
        return true;
    };
    $assert(!$method->invoke(null, ['ok' => false], $state, 'index', 'signature', $replace)
        && $writes === [], 'reject unverified publication');
    $assert($method->invoke(null, $verified, ['generation' => 2], 'index', 'signature', $replace)
        && $writes === ['release-index.sig', 'release-index'], 'unchanged generation preserves state');
    echo "Remote release transport checks passed ($checks).\n";
}
