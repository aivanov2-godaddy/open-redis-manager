<?php
declare(strict_types=1);

namespace Orm\Cpanel;

/** Read-only, bounded marker discovery for the authenticated cPanel account. */
final class ApplicationDiscovery
{
    private const MAX_ROOTS = 32;
    private const MAX_API_NODES = 512;
    private const MAX_API_DEPTH = 8;
    private const MAX_SCAN_MILLISECONDS = 150;
    private const LITESPEED_CACHE_MARKER = 'wp-content/plugins/litespeed-cache/litespeed-cache.php';
    private const PREFERENCE_FILE = 'application-discovery.json';
    private const PREFERENCE_SCHEMA = 'orm-application-discovery-v1';
    private const PREFERENCES = ['auto', 'reported_present', 'dismissed'];
    private const DOMAIN_RECORD_KEYS = ['main_domain', 'addon_domain', 'sub_domain', 'parked_domain'];
    private const DOMAIN_COLLECTION_KEYS = ['addon_domains', 'sub_domains', 'parked_domains', 'domains'];

    /**
     * Each application requires multiple fixed markers. Marker files are only
     * lstat'ed; this class never opens or reads application files.
     * @var array<string, array<string, string>>
     */
    private const APPLICATION_MARKERS = [
        'WordPress' => [
            'wp-includes/version.php' => 'file',
            'wp-admin/admin.php' => 'file',
            'wp-content/plugins' => 'directory',
        ],
        'Laravel' => [
            'artisan' => 'file',
            'bootstrap/app.php' => 'file',
        ],
        'Drupal' => [
            'core/lib/Drupal.php' => 'file',
            'sites/default/settings.php' => 'file',
        ],
        'Joomla' => [
            'administrator/manifests/files/joomla.xml' => 'file',
            'configuration.php' => 'file',
        ],
        'Magento / Adobe Commerce' => [
            'bin/magento' => 'file',
            'app/etc/di.xml' => 'file',
        ],
        'Symfony' => [
            'bin/console' => 'file',
            'symfony.lock' => 'file',
        ],
    ];

    /**
     * Query the authenticated account's cPanel domain API and return fixed app
     * names. Resolve its home from the executing account's passwd record. A
     * mismatched execution user, failed API call, or malformed response fails
     * closed without exposing cPanel errors or filesystem paths.
     *
     * @return array{available:bool,applications:list<string>,litespeed_cache:array{marker_status:string,connection_status:string},roots_inspected:int,truncated:bool}
     */
    public static function fromLiveApi(object $liveApi, string $username, ?callable $identityResolver = null): array
    {
        if (preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $username) !== 1
            || !is_callable([$liveApi, 'uapi'])
            || !function_exists('posix_geteuid')
            || !function_exists('posix_getpwuid')) {
            return self::unavailable();
        }

        $uid = posix_geteuid();
        try {
            $executionAccount = ($identityResolver ?? static fn (int $id): array|false => @posix_getpwuid($id))($uid);
        } catch (\Throwable) {
            return self::unavailable();
        }
        if (!is_array($executionAccount) || ($executionAccount['uid'] ?? null) !== $uid
            || ($executionAccount['name'] ?? null) !== $username
            || !is_string($executionAccount['dir'] ?? null)
            || !str_starts_with($executionAccount['dir'], '/') || rtrim($executionAccount['dir'], '/') === ''
            || strlen($executionAccount['dir']) > 4096
            || preg_match('/[\x00-\x1f\x7f]/', $executionAccount['dir']) === 1) {
            return self::unavailable();
        }

        try {
            $domainsResponse = $liveApi->uapi('DomainInfo', 'domains_data', ['format' => 'hash']);
        } catch (\Throwable) {
            return self::unavailable();
        }

        $domainsData = self::successfulData($domainsResponse);
        if (!is_array($domainsData)) {
            return self::unavailable();
        }

        $roots = [];
        $visited = 0;
        $truncated = false;
        $incompleteMetadata = false;
        self::collectDocumentRoots($domainsData, $roots, $visited, 0, $truncated, $incompleteMetadata);
        $result = self::scan($executionAccount['dir'], $roots);
        $result['truncated'] = $result['truncated'] || $truncated;
        if (($truncated || $incompleteMetadata) && $result['litespeed_cache']['marker_status'] !== 'detected') {
            $result['litespeed_cache']['marker_status'] = 'unknown';
        }
        return $result;
    }

    /**
     * Scan roots supplied by trusted cPanel metadata. No domain names or paths
     * are returned to callers.
     *
     * @param list<string> $documentRoots
     * @return array{available:bool,applications:list<string>,litespeed_cache:array{marker_status:string,connection_status:string},roots_inspected:int,truncated:bool}
     */
    public static function scan(string $home, array $documentRoots): array
    {
        if (strlen($home) > 4096 || preg_match('/[\x00-\x1f\x7f]/', $home) === 1
            || !self::isAbsolutePath(self::normalizeSeparators($home))) {
            return self::unavailable();
        }
        $canonicalHome = realpath($home);
        if (!is_string($canonicalHome) || !is_dir($canonicalHome)) {
            return self::unavailable();
        }
        $homeStat = @lstat($canonicalHome);
        if (!is_array($homeStat) || !self::isDirectory($homeStat)) {
            return self::unavailable();
        }

        $homeNormalized = self::normalizeSeparators(rtrim($canonicalHome, '/\\'));
        $reportedHome = self::normalizeSeparators(rtrim($home, '/\\'));
        if (!self::isAbsolutePath($homeNormalized)) {
            return self::unavailable();
        }
        $deadline = hrtime(true) + (self::MAX_SCAN_MILLISECONDS * 1_000_000);
        $roots = [];
        $truncated = count($documentRoots) > self::MAX_ROOTS;
        $rootsSkipped = false;
        foreach (array_slice($documentRoots, 0, self::MAX_ROOTS) as $documentRoot) {
            if (hrtime(true) > $deadline) {
                $truncated = true;
                break;
            }
            if (!is_string($documentRoot) || strlen($documentRoot) > 4096
                || preg_match('/[\x00-\x1f\x7f]/', $documentRoot) === 1) {
                $rootsSkipped = true;
                continue;
            }
            $relative = self::relativeToHome($reportedHome, $homeNormalized, $documentRoot);
            if ($relative === null) {
                $rootsSkipped = true;
                continue;
            }
            $root = self::directoryWithoutSymlinks($homeNormalized, $relative, $deadline);
            if (hrtime(true) > $deadline) {
                $truncated = true;
                break;
            }
            if ($root !== null) {
                $roots[$root] = true;
            } else {
                $rootsSkipped = true;
            }
        }

        $roots = array_keys($roots);
        $found = [];
        $rootsInspected = 0;
        $wordpressRootsInspected = 0;
        $litespeedMarkerDetected = false;

        foreach ($roots as $root) {
            $rootsInspected++;
            foreach (self::APPLICATION_MARKERS as $application => $markers) {
                $matched = true;
                foreach ($markers as $marker => $type) {
                    if (hrtime(true) > $deadline) {
                        $truncated = true;
                        break 3;
                    }
                    if (!self::hasMarker($root, $marker, $type, $deadline)) {
                        if (hrtime(true) > $deadline) {
                            $truncated = true;
                            break 3;
                        }
                        $matched = false;
                        break;
                    }
                }
                if ($matched) {
                    $found[$application] = true;
                    if ($application === 'WordPress') {
                        $wordpressRootsInspected++;
                    }
                    if ($application === 'WordPress' && !$litespeedMarkerDetected) {
                        $litespeedMarkerDetected = self::hasMarker(
                            $root, self::LITESPEED_CACHE_MARKER, 'file', $deadline
                        );
                        if (hrtime(true) > $deadline) {
                            $truncated = true;
                            break 2;
                        }
                    }
                }
            }
        }

        return [
            'available' => true,
            'applications' => array_values(array_keys($found)),
            'litespeed_cache' => self::litespeedStatus(
                $litespeedMarkerDetected ? 'detected'
                    : ($truncated || $rootsSkipped || $rootsInspected === 0 ? 'unknown'
                        : ($wordpressRootsInspected === 0 ? 'not_applicable' : 'not_detected'))
            ),
            'roots_inspected' => $rootsInspected,
            'truncated' => $truncated,
        ];
    }

    /**
     * Return an account-owned display preference, not application or connection
     * evidence. Null means the account identity or preference storage is unsafe.
     */
    public static function preference(string $username, ?callable $identityResolver = null): ?string
    {
        $identity = self::preferenceIdentity($username, $identityResolver);
        if ($identity === null) {
            return null;
        }
        $directory = self::preferenceDirectory($identity, false);
        if ($directory === null) {
            return null;
        }
        $path = $directory . '/' . self::PREFERENCE_FILE;
        $stat = @lstat($path);
        if ($stat === false) {
            return 'auto';
        }
        if (!self::privatePreferenceFile($stat, $identity['uid']) || $stat['size'] > 256) {
            return null;
        }
        $handle = @fopen($path, 'rb');
        if (!is_resource($handle)) {
            return null;
        }
        try {
            $opened = fstat($handle);
            if (!is_array($opened) || !self::sameFile($stat, $opened)
                || !self::privatePreferenceFile($opened, $identity['uid'])) {
                return null;
            }
            $raw = fread($handle, 257);
        } finally {
            fclose($handle);
        }
        if (!is_string($raw) || strlen($raw) > 256) {
            return null;
        }
        try {
            $value = json_decode($raw, true, 4, JSON_THROW_ON_ERROR);
        } catch (\JsonException) {
            return null;
        }
        return is_array($value) && array_keys($value) === ['schema', 'litespeed_cache']
            && ($value['schema'] ?? null) === self::PREFERENCE_SCHEMA
            && in_array($value['litespeed_cache'] ?? null, self::PREFERENCES, true)
            ? $value['litespeed_cache'] : null;
    }

    /** Save only a fixed display preference in ORM-owned account metadata. */
    public static function savePreference(string $username, string $choice, ?callable $identityResolver = null): bool
    {
        if (!in_array($choice, self::PREFERENCES, true)) {
            return false;
        }
        $identity = self::preferenceIdentity($username, $identityResolver);
        $directory = $identity === null ? null : self::preferenceDirectory($identity, true);
        if ($directory === null) {
            return false;
        }
        $path = $directory . '/' . self::PREFERENCE_FILE;
        $existing = @lstat($path);
        if ($existing !== false && !self::privatePreferenceFile($existing, $identity['uid'])) {
            return false;
        }
        $temp = $directory . '/.application-discovery-' . bin2hex(random_bytes(12)) . '.tmp';
        $oldUmask = umask(0077);
        try {
            $handle = @fopen($temp, 'xb');
        } finally {
            umask($oldUmask);
        }
        if (!is_resource($handle)) {
            return false;
        }
        $success = false;
        try {
            $stat = fstat($handle);
            if (!is_array($stat) || !self::privatePreferenceFile($stat, $identity['uid'])) {
                return false;
            }
            $body = json_encode(['schema' => self::PREFERENCE_SCHEMA, 'litespeed_cache' => $choice], JSON_THROW_ON_ERROR);
            if (!is_string($body) || fwrite($handle, $body) !== strlen($body)
                || !fflush($handle) || (function_exists('fsync') && !fsync($handle))) {
                return false;
            }
            $success = true;
        } finally {
            fclose($handle);
            if (!$success) {
                @unlink($temp);
            }
        }
        $current = @lstat($path);
        if ($current !== false && !self::privatePreferenceFile($current, $identity['uid'])) {
            @unlink($temp);
            return false;
        }
        if (!@rename($temp, $path)) {
            @unlink($temp);
            return false;
        }
        return true;
    }

    /** @return array{uid:int,home:string}|null */
    private static function preferenceIdentity(string $username, ?callable $identityResolver): ?array
    {
        if (preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $username) !== 1
            || !function_exists('posix_geteuid') || !function_exists('posix_getpwuid')) {
            return null;
        }
        $uid = posix_geteuid();
        try {
            $passwd = ($identityResolver ?? static fn (int $id): array|false => @posix_getpwuid($id))($uid);
        } catch (\Throwable) {
            return null;
        }
        if (!is_array($passwd) || ($passwd['uid'] ?? null) !== $uid
            || ($passwd['name'] ?? null) !== $username || !is_string($passwd['dir'] ?? null)
            || !str_starts_with($passwd['dir'], '/') || strlen($passwd['dir']) > 4096
            || preg_match('/[\x00-\x1f\x7f]/', $passwd['dir']) === 1) {
            return null;
        }
        $home = realpath($passwd['dir']);
        $stat = is_string($home) ? @lstat($home) : false;
        return is_string($home) && $home !== '/' && is_array($stat)
            && self::isDirectory($stat) && ($stat['uid'] ?? null) === $uid
            ? ['uid' => $uid, 'home' => $home] : null;
    }

    /** @param array{uid:int,home:string} $identity */
    private static function preferenceDirectory(array $identity, bool $create): ?string
    {
        $directory = $identity['home'] . '/.orm';
        $stat = @lstat($directory);
        if ($stat === false && $create) {
            @mkdir($directory, 0700);
            $stat = @lstat($directory);
        }
        if ($stat === false && !$create) {
            // A missing ORM directory means no account preference has been set.
            return $directory;
        }
        return is_array($stat) && self::isDirectory($stat)
            && ($stat['uid'] ?? null) === $identity['uid']
            && (($stat['mode'] ?? 0) & 0077) === 0
            ? $directory : null;
    }

    /** @param array<string,int> $stat */
    private static function privatePreferenceFile(array $stat, int $uid): bool
    {
        return self::isRegularFile($stat) && ($stat['uid'] ?? null) === $uid
            && ($stat['nlink'] ?? null) === 1 && (($stat['mode'] ?? 0) & 0077) === 0;
    }

    /** @param array<string,int> $first @param array<string,int> $second */
    private static function sameFile(array $first, array $second): bool
    {
        return $first['dev'] === $second['dev'] && $first['ino'] === $second['ino'];
    }

    /** @return array<string, mixed>|null */
    private static function successfulData(mixed $response): ?array
    {
        if (!is_array($response)) {
            return null;
        }
        $result = $response['cpanelresult']['result'] ?? null;
        if (!is_array($result) || !in_array($result['status'] ?? null, [1, '1'], true)) {
            return null;
        }
        $data = $result['data'] ?? null;
        return is_array($data) ? $data : null;
    }

    /** @param list<string> $roots */
    private static function collectDocumentRoots(
        array $node,
        array &$roots,
        int &$visited,
        int $depth,
        bool &$truncated,
        bool &$incompleteMetadata,
        bool $domainRecord = false,
        bool $domainCollection = false
    ): void {
        if ($depth > self::MAX_API_DEPTH || ++$visited > self::MAX_API_NODES) {
            $truncated = true;
            return;
        }

        $recordRootSeen = false;
        foreach ($node as $key => $value) {
            $normalizedKey = is_string($key) ? strtolower($key) : '';
            if ($normalizedKey === 'documentroot') {
                $recordRootSeen = true;
                if (is_string($value)) {
                    $roots[] = $value;
                } else {
                    $incompleteMetadata = true;
                }
                continue;
            }
            if (is_array($value)) {
                self::collectDocumentRoots($value, $roots, $visited, $depth + 1, $truncated, $incompleteMetadata,
                    $domainCollection || in_array($normalizedKey, self::DOMAIN_RECORD_KEYS, true),
                    in_array($normalizedKey, self::DOMAIN_COLLECTION_KEYS, true));
            } elseif ($domainCollection || in_array($normalizedKey, self::DOMAIN_RECORD_KEYS, true)
                || in_array($normalizedKey, self::DOMAIN_COLLECTION_KEYS, true)) {
                $incompleteMetadata = true;
            }
            if ($truncated) {
                return;
            }
        }
        if ($domainRecord && !$recordRootSeen) {
            $incompleteMetadata = true;
        }
    }

    private static function relativeToHome(string $reportedHome, string $canonicalHome, string $documentRoot): ?string
    {
        $root = self::normalizeSeparators($documentRoot);
        foreach (array_unique([$reportedHome, $canonicalHome]) as $home) {
            $homePrefix = $home . '/';
            if (self::samePath($root, $home)) {
                return '';
            }
            if (self::startsWithPath($root, $homePrefix)) {
                $relative = substr($root, strlen($homePrefix));
                break;
            }
        }
        if (!isset($relative)) {
            if (self::isAbsolutePath($root)) {
                return null;
            }
            $relative = $root;
        }

        $parts = explode('/', $relative);
        if (count($parts) > 32) {
            return null;
        }
        foreach ($parts as $part) {
            if ($part === '' || $part === '.' || $part === '..') {
                return null;
            }
        }
        return $relative;
    }

    private static function directoryWithoutSymlinks(string $home, string $relative, int $deadline): ?string
    {
        $current = $home;
        if ($relative === '') {
            return $current;
        }
        foreach (explode('/', $relative) as $part) {
            if (hrtime(true) > $deadline) {
                return null;
            }
            $current .= DIRECTORY_SEPARATOR . $part;
            $stat = @lstat($current);
            if (!is_array($stat) || !self::isDirectory($stat)) {
                return null;
            }
        }
        return $current;
    }

    private static function hasMarker(string $root, string $marker, string $expectedType, int $deadline): bool
    {
        $parts = explode('/', $marker);
        $current = $root;
        $last = count($parts) - 1;
        foreach ($parts as $index => $part) {
            if (hrtime(true) > $deadline) {
                return false;
            }
            $current .= DIRECTORY_SEPARATOR . $part;
            $stat = @lstat($current);
            if (!is_array($stat)) {
                return false;
            }
            if ($index < $last && !self::isDirectory($stat)) {
                return false;
            }
            if ($index === $last) {
                return $expectedType === 'directory'
                    ? self::isDirectory($stat)
                    : self::isRegularFile($stat);
            }
        }
        return false;
    }

    /** @param array<string, int> $stat */
    private static function isDirectory(array $stat): bool
    {
        return (($stat['mode'] ?? 0) & 0170000) === 0040000;
    }

    /** @param array<string, int> $stat */
    private static function isRegularFile(array $stat): bool
    {
        return (($stat['mode'] ?? 0) & 0170000) === 0100000;
    }

    private static function normalizeSeparators(string $path): string
    {
        return str_replace('\\', '/', $path);
    }

    private static function isAbsolutePath(string $path): bool
    {
        return str_starts_with($path, '/')
            || (DIRECTORY_SEPARATOR === '\\' && preg_match('/\A[A-Za-z]:\//', $path) === 1);
    }

    private static function startsWithPath(string $path, string $prefix): bool
    {
        return DIRECTORY_SEPARATOR === '\\'
            ? strncasecmp($path, $prefix, strlen($prefix)) === 0
            : str_starts_with($path, $prefix);
    }

    private static function samePath(string $left, string $right): bool
    {
        return DIRECTORY_SEPARATOR === '\\' ? strcasecmp($left, $right) === 0 : $left === $right;
    }

    /** @return array{marker_status:string,connection_status:string} */
    private static function litespeedStatus(string $markerStatus): array
    {
        return ['marker_status' => $markerStatus, 'connection_status' => 'unverified'];
    }

    /** @return array{available:bool,applications:list<string>,litespeed_cache:array{marker_status:string,connection_status:string},roots_inspected:int,truncated:bool} */
    private static function unavailable(): array
    {
        return ['available' => false, 'applications' => [], 'litespeed_cache' => self::litespeedStatus('unknown'),
            'roots_inspected' => 0, 'truncated' => false];
    }
}
