<?php
declare(strict_types=1);

require dirname(__DIR__) . '/src/Orm/Cpanel/ApplicationDiscovery.php';

use Orm\Cpanel\ApplicationDiscovery;

$checks = 0;
$assert = static function (bool $condition, string $message) use (&$checks): void {
    $checks++;
    if (!$condition) {
        throw new RuntimeException($message);
    }
};
$base = sys_get_temp_dir() . DIRECTORY_SEPARATOR . 'orm-app-discovery-' . bin2hex(random_bytes(8));
$home = $base . DIRECTORY_SEPARATOR . 'home';
$docroot = $home . DIRECTORY_SEPARATOR . 'public_html';
$apiRoot = $home . DIRECTORY_SEPARATOR . 'api-public';
$outside = $base . DIRECTORY_SEPARATOR . 'outside';
$mkdir = static function (string $path): void {
    if (!mkdir($path, 0700, true) && !is_dir($path)) {
        throw new RuntimeException('Unable to create a discovery test directory.');
    }
};
$file = static function (string $path): void {
    $parent = dirname($path);
    if (!is_dir($parent) && !mkdir($parent, 0700, true) && !is_dir($parent)) {
        throw new RuntimeException('Unable to create a discovery test marker directory.');
    }
    if (file_put_contents($path, 'marker test fixture') === false) {
        throw new RuntimeException('Unable to create a discovery test marker.');
    }
};
$removeTree = static function (string $path) use (&$removeTree): void {
    if (is_link($path) || is_file($path)) {
        @unlink($path);
        return;
    }
    if (!is_dir($path)) {
        return;
    }
    $entries = scandir($path);
    if (is_array($entries)) {
        foreach ($entries as $entry) {
            if ($entry !== '.' && $entry !== '..') {
                $removeTree($path . DIRECTORY_SEPARATOR . $entry);
            }
        }
    }
    @rmdir($path);
};

try {
    $mkdir($home);
    $mkdir($docroot);
    $mkdir($outside);

    $file($docroot . '/wp-includes/version.php');
    $file($docroot . '/wp-admin/admin.php');
    $mkdir($docroot . '/wp-content/plugins');
    $file($docroot . '/wp-config.php');
    file_put_contents($docroot . '/wp-config.php', 'secret-fixture-must-not-be-returned');
    $file($apiRoot . '/wp-includes/version.php');
    $file($apiRoot . '/wp-admin/admin.php');
    $mkdir($apiRoot . '/wp-content/plugins');

    $found = ApplicationDiscovery::scan($home, [$docroot]);
    $assert($found === ['available' => true, 'applications' => ['WordPress'],
        'litespeed_cache' => ['marker_status' => 'not_detected', 'connection_status' => 'unverified'],
        'roots_inspected' => 1, 'truncated' => false], 'Detect WordPress without inferring the LiteSpeed Cache plugin.');
    $assert(ApplicationDiscovery::scan($home, [$docroot, $home . '/missing'])['litespeed_cache']['marker_status'] === 'unknown',
        'Do not claim absence when one of the account domain roots could not be inspected.');
    $assert(!str_contains(json_encode($found, JSON_THROW_ON_ERROR), 'secret-fixture'), 'Never return application configuration contents.');
    $file($docroot . '/wp-content/plugins/litespeed-cache/litespeed-cache.php');
    $litespeed = ApplicationDiscovery::scan($home, [$docroot]);
    $assert($litespeed['applications'] === ['WordPress']
        && $litespeed['litespeed_cache'] === ['marker_status' => 'detected', 'connection_status' => 'unverified'],
        'Distinguish a LiteSpeed Cache plugin file marker from WordPress and from a verified Redis connection.');
    $mkdir($home . '/not-wordpress/wp-content/plugins/litespeed-cache');
    $file($home . '/not-wordpress/wp-content/plugins/litespeed-cache/litespeed-cache.php');
    $unrelated = ApplicationDiscovery::scan($home, [$home . '/not-wordpress']);
    $assert($unrelated['applications'] === [] && $unrelated['litespeed_cache']['marker_status'] === 'not_applicable',
        'A plugin-shaped file without WordPress markers is not a checked WordPress plugin root.');
    $assert(ApplicationDiscovery::scan($home, [$home . '/not-wordpress', $outside])['litespeed_cache']['marker_status'] === 'unknown',
        'Keep status unknown when a non-WordPress root is inspected but another root is outside the account.');
    $multiDomain = ApplicationDiscovery::scan($home, [$apiRoot, $docroot]);
    $assert($multiDomain['roots_inspected'] === 2 && $multiDomain['litespeed_cache']['marker_status'] === 'detected',
        'Detect a plugin marker in one of several verified domain roots without reporting a domain path.');
    $cageAlias = $base . '/cagefs-home';
    if (@symlink($home, $cageAlias)) {
        $cageResult = ApplicationDiscovery::scan($cageAlias, [$cageAlias . '/public_html']);
        $assert($cageResult['litespeed_cache']['marker_status'] === 'detected',
            'Resolve an account-home alias while keeping marker checks under its canonical home.');
    }
    @unlink($docroot . '/wp-content/plugins/litespeed-cache/litespeed-cache.php');
    $outsidePlugin = $outside . '/litespeed-cache.php';
    $file($outsidePlugin);
    $pluginLinkMade = @symlink($outsidePlugin, $docroot . '/wp-content/plugins/litespeed-cache/litespeed-cache.php');
    if ($pluginLinkMade) {
        $linkedPlugin = ApplicationDiscovery::scan($home, [$docroot]);
        $assert($linkedPlugin['litespeed_cache']['marker_status'] === 'not_detected',
            'Reject a symlinked LiteSpeed Cache plugin marker.');
        @unlink($docroot . '/wp-content/plugins/litespeed-cache/litespeed-cache.php');
    }
    $file($docroot . '/wp-content/plugins/litespeed-cache/litespeed-cache.php');
    if (function_exists('posix_mkfifo')) {
        @unlink($docroot . '/wp-content/plugins/litespeed-cache/litespeed-cache.php');
        if (@posix_mkfifo($docroot . '/wp-content/plugins/litespeed-cache/litespeed-cache.php', 0600)) {
            $assert(ApplicationDiscovery::scan($home, [$docroot])['litespeed_cache']['marker_status'] === 'not_detected',
                'Reject a special file at the LiteSpeed Cache plugin marker path.');
            @unlink($docroot . '/wp-content/plugins/litespeed-cache/litespeed-cache.php');
        }
        $file($docroot . '/wp-content/plugins/litespeed-cache/litespeed-cache.php');
    }
    @unlink($docroot . '/wp-content/plugins/litespeed-cache/litespeed-cache.php');
    @rmdir($docroot . '/wp-content/plugins/litespeed-cache');
    if (@symlink($outside, $docroot . '/wp-content/plugins/litespeed-cache')) {
        $assert(ApplicationDiscovery::scan($home, [$docroot])['litespeed_cache']['marker_status'] === 'not_detected',
            'Reject a symlinked plugin directory even when its target has a similarly named file.');
        @unlink($docroot . '/wp-content/plugins/litespeed-cache');
    }
    $file($docroot . '/wp-content/plugins/litespeed-cache/litespeed-cache.php');
    foreach (['', 'relative-home', "/tmp/bad\0home", '/' . str_repeat('a', 4096)] as $invalidHome) {
        $assert(!ApplicationDiscovery::scan($invalidHome, [])['available'], 'Reject invalid home input before filesystem lookup.');
    }
    if (DIRECTORY_SEPARATOR === '/') {
        $assert(!ApplicationDiscovery::scan('C:/relative-on-unix', [])['available'], 'Reject a drive-letter path on Unix.');
    }

    $traversal = ApplicationDiscovery::scan($home, [$home . DIRECTORY_SEPARATOR . '..' . DIRECTORY_SEPARATOR . 'outside']);
    $assert($traversal['applications'] === [], 'Reject a document root containing parent traversal.');
    $assert($traversal['litespeed_cache']['marker_status'] === 'unknown', 'Rejecting a root cannot establish plugin absence.');
    $external = ApplicationDiscovery::scan($home, [$outside]);
    $assert($external['applications'] === [], 'Reject roots outside the authenticated account home.');
    $assert($external['litespeed_cache']['marker_status'] === 'unknown', 'An out-of-account root leaves plugin coverage unknown.');
    $missing = ApplicationDiscovery::scan($home, [$home . DIRECTORY_SEPARATOR . 'missing']);
    $assert($missing['available'] && $missing['applications'] === [], 'Ignore inaccessible or missing roots without failing the page.');
    $assert($missing['litespeed_cache']['marker_status'] === 'unknown', 'A missing root leaves plugin coverage unknown.');
    $deepRoot = $home . DIRECTORY_SEPARATOR . implode(DIRECTORY_SEPARATOR, array_fill(0, 33, 'nested'));
    $tooDeep = ApplicationDiscovery::scan($home, [$deepRoot]);
    $assert($tooDeep['roots_inspected'] === 0, 'Reject roots that exceed the fixed path-depth limit.');
    $assert($tooDeep['litespeed_cache']['marker_status'] === 'unknown', 'A depth-rejected root leaves plugin coverage unknown.');

    $mkdir($outside . '/wp-includes');
    $file($outside . '/wp-includes/version.php');
    $file($outside . '/wp-admin/admin.php');
    $mkdir($outside . '/wp-content/plugins');
    $linkMade = @symlink($outside, $home . DIRECTORY_SEPARATOR . 'linked-root');
    if ($linkMade) {
        $linkedRoot = ApplicationDiscovery::scan($home, [$home . DIRECTORY_SEPARATOR . 'linked-root']);
        $assert($linkedRoot['applications'] === [], 'Do not follow a document-root symlink.');
    }
    $mkdir($docroot . '/wp-includes-link-parent');
    @unlink($docroot . '/wp-includes/version.php');
    @rmdir($docroot . '/wp-includes');
    $parentLinkMade = @symlink($outside . '/wp-includes', $docroot . '/wp-includes');
    if ($parentLinkMade) {
        $nestedLink = ApplicationDiscovery::scan($home, [$docroot]);
        $assert($nestedLink['applications'] === [], 'Do not follow a symlink in a marker path.');
    }

    $manyRoots = [];
    for ($index = 0; $index < 33; $index++) {
        $path = $home . DIRECTORY_SEPARATOR . 'site-' . $index;
        $mkdir($path);
        $manyRoots[] = $path;
    }
    $bounded = ApplicationDiscovery::scan($home, $manyRoots);
    $assert($bounded['truncated'] === true && $bounded['roots_inspected'] <= 32, 'Report and enforce the fixed document-root limit.');
    $assert($bounded['litespeed_cache']['marker_status'] === 'unknown',
        'Never call an absent plugin marker conclusive when domain coverage is truncated.');

    $absent = ApplicationDiscovery::scan($home, []);
    $assert($absent['litespeed_cache']['marker_status'] === 'unknown',
        'Do not claim an absent plugin when no verified roots were inspected.');

    if (function_exists('posix_geteuid') && function_exists('posix_getpwuid')) {
        $fixtureIdentity = static fn (int $uid): array => ['uid' => $uid, 'name' => 'ormfixture', 'dir' => $home];
        $assert(ApplicationDiscovery::preference('ormfixture', $fixtureIdentity) === 'auto',
            'Start with automatic display when the account has no private preference.');
        $assert(ApplicationDiscovery::savePreference('ormfixture', 'reported_present', $fixtureIdentity)
            && ApplicationDiscovery::preference('ormfixture', $fixtureIdentity) === 'reported_present',
            'Persist a self-reported plugin correction without changing application files.');
        $assert(!ApplicationDiscovery::savePreference('ormfixture', 'verified', $fixtureIdentity)
            && ApplicationDiscovery::preference('ormfixture', $fixtureIdentity) === 'reported_present',
            'Never allow a preference to claim verified installation or connection.');
        $assert(ApplicationDiscovery::savePreference('ormfixture', 'dismissed', $fixtureIdentity)
            && ApplicationDiscovery::preference('ormfixture', $fixtureIdentity) === 'dismissed',
            'Persist an owner dismissal separately from raw scan evidence.');
        $preferencePath = $home . '/.orm/application-discovery.json';
        $stored = file_get_contents($preferencePath);
        $assert(is_string($stored) && !str_contains($stored, $home)
            && !str_contains($stored, 'secret-fixture')
            && (lstat($preferencePath)['mode'] & 0077) === 0,
            'Store only a fixed private enum, never paths or application secrets.');
        $assert(ApplicationDiscovery::preference('other', $fixtureIdentity) === null
            && !ApplicationDiscovery::savePreference('other', 'auto', $fixtureIdentity),
            'Reject account-identity mismatches for preference reads and writes.');
        $hardlink = $outside . '/hardlinked-preference.json';
        if (@link($preferencePath, $hardlink)) {
            $assert(ApplicationDiscovery::preference('ormfixture', $fixtureIdentity) === null
                && !ApplicationDiscovery::savePreference('ormfixture', 'auto', $fixtureIdentity),
                'Reject a hardlinked preference file.');
            @unlink($hardlink);
        }
        @unlink($preferencePath);
        $externalPreference = $outside . '/application-discovery.json';
        $file($externalPreference);
        if (@symlink($externalPreference, $preferencePath)) {
            $assert(ApplicationDiscovery::preference('ormfixture', $fixtureIdentity) === null
                && !ApplicationDiscovery::savePreference('ormfixture', 'auto', $fixtureIdentity),
                'Do not read through or overwrite a symlinked preference file.');
            @unlink($preferencePath);
        }
        $assert(ApplicationDiscovery::savePreference('ormfixture', 'auto', $fixtureIdentity),
            'Recover after removing a rejected symlink.');
        file_put_contents($preferencePath, '{invalid');
        $assert(ApplicationDiscovery::preference('ormfixture', $fixtureIdentity) === null,
            'Fail closed on corrupt account preference metadata.');
        $assert(ApplicationDiscovery::savePreference('ormfixture', 'auto', $fixtureIdentity),
            'Replace corrupt account-owned metadata with an explicit valid preference.');
        if (@rename($home . '/.orm', $home . '/.orm-saved') && @symlink($outside, $home . '/.orm')) {
            $assert(ApplicationDiscovery::preference('ormfixture', $fixtureIdentity) === null
                && !ApplicationDiscovery::savePreference('ormfixture', 'auto', $fixtureIdentity),
                'Reject a symlinked ORM preference directory.');
            @unlink($home . '/.orm');
            @rename($home . '/.orm-saved', $home . '/.orm');
        }
        $manyApi = new class($manyRoots) {
            public function __construct(private array $roots) {}
            public function uapi(string $module, string $function, array $parameters): array
            {
                return ['cpanelresult' => ['result' => ['status' => 1, 'data' => [
                    'domains' => array_map(static fn (string $root): array => ['documentroot' => $root], $this->roots),
                ]]]];
            }
        };
        $apiBounded = ApplicationDiscovery::fromLiveApi($manyApi, 'ormfixture', $fixtureIdentity);
        $assert($apiBounded['truncated'] && $apiBounded['litespeed_cache']['marker_status'] === 'unknown',
            'Keep plugin absence unknown when the cPanel domain inventory exceeds the root cap.');
        $malformedApi = new class($apiRoot) {
            public function __construct(private string $root) {}
            public function uapi(string $module, string $function, array $parameters): array
            {
                return ['cpanelresult' => ['result' => ['status' => 1, 'data' => [
                    'main_domain' => ['documentroot' => $this->root],
                    'addon_domain' => ['documentroot' => ['invalid']],
                ]]]];
            }
        };
        $apiMalformed = ApplicationDiscovery::fromLiveApi($malformedApi, 'ormfixture', $fixtureIdentity);
        $assert($apiMalformed['litespeed_cache']['marker_status'] === 'unknown' && !$apiMalformed['truncated'],
            'Treat malformed cPanel document-root metadata as incomplete coverage, even with one verified WordPress root.');
        $missingDomainRootApi = new class($apiRoot) {
            public function __construct(private string $root) {}
            public function uapi(string $module, string $function, array $parameters): array
            {
                return ['cpanelresult' => ['result' => ['status' => 1, 'data' => [
                    'main_domain' => ['domain' => 'primary.invalid', 'documentroot' => $this->root],
                    'addon_domains' => [['domain' => 'addon.invalid', 'type' => 'addon']],
                ]]]];
            }
        };
        $apiMissingDomainRoot = ApplicationDiscovery::fromLiveApi($missingDomainRootApi, 'ormfixture', $fixtureIdentity);
        $assert($apiMissingDomainRoot['applications'] === ['WordPress']
            && $apiMissingDomainRoot['litespeed_cache']['marker_status'] === 'unknown',
            'A successful addon-domain record without a document root prevents a conclusive absent plugin result.');
        $file($apiRoot . '/wp-content/plugins/litespeed-cache/litespeed-cache.php');
        $apiPositiveWithMissingRoot = ApplicationDiscovery::fromLiveApi($missingDomainRootApi, 'ormfixture', $fixtureIdentity);
        $assert($apiPositiveWithMissingRoot['litespeed_cache']['marker_status'] === 'detected',
            'A verified plugin marker remains detected even when another domain record lacks a root.');
        @unlink($apiRoot . '/wp-content/plugins/litespeed-cache/litespeed-cache.php');
        $currentUser = @posix_getpwuid(posix_geteuid());
        $username = is_array($currentUser) ? ($currentUser['name'] ?? null) : null;
        if (is_string($username) && preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $username) === 1) {
            $fakeApi = new class($apiRoot) {
                public function __construct(private string $docroot) {}
                public function uapi(string $module, string $function, array $parameters): array
                {
                    if ($module === 'DomainInfo' && $function === 'domains_data' && $parameters === ['format' => 'hash']) {
                        return ['cpanelresult' => ['result' => ['status' => 1, 'data' => ['addon_domains' => [['documentroot' => $this->docroot]]]]]];
                    }
                    throw new RuntimeException('Unexpected LiveAPI call.');
                }
            };
            $identity = static fn (int $uid): array => ['uid' => $uid, 'name' => $username, 'dir' => $home];
            $apiResult = ApplicationDiscovery::fromLiveApi($fakeApi, $username, $identity);
            $assert($apiResult['available'] && in_array('WordPress', $apiResult['applications'], true), 'Use the executing account home and authenticated LiveAPI domain roots.');
            $assert(!ApplicationDiscovery::fromLiveApi($fakeApi, $username,
                static fn (int $uid): array => ['uid' => $uid + 1, 'name' => $username, 'dir' => $home])['available'],
                'Reject a passwd record with a different UID.');
            $assert(!ApplicationDiscovery::fromLiveApi($fakeApi, $username,
                static fn (int $uid): array => ['uid' => $uid, 'name' => 'other', 'dir' => $home])['available'],
                'Reject a passwd record with a different account name.');
            $assert(!ApplicationDiscovery::fromLiveApi($fakeApi, $username,
                static fn (int $uid): array => ['uid' => $uid, 'name' => $username])['available'],
                'Reject a passwd record without a home directory.');
            foreach (['', 'relative-home', '/', "/tmp/bad\0home", '/' . str_repeat('a', 4096)] as $invalidHome) {
                $assert(!ApplicationDiscovery::fromLiveApi($fakeApi, $username,
                    static fn (int $uid): array => ['uid' => $uid, 'name' => $username, 'dir' => $invalidHome])['available'],
                    'Reject an empty, relative, root, control-character, or oversized account home.');
            }

            $failedApi = new class {
                public function uapi(string $module, string $function, array $parameters): array
                {
                    return ['cpanelresult' => ['result' => ['status' => 0, 'data' => []]]];
                }
            };
            $assert(!ApplicationDiscovery::fromLiveApi($failedApi, $username, $identity)['available'], 'Fail closed when cPanel domain metadata is unavailable.');
        }
    }
} finally {
    $removeTree($base);
}

fwrite(STDOUT, "cPanel application discovery checks passed: {$checks}\n");
