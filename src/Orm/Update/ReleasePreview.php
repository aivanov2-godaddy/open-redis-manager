<?php
declare(strict_types=1);

namespace Orm\Update;

use Orm\Security\SessionRequestGuard;

/** Runs the fixed, read-only signed-release preview for the WHM root operator. */
final class ReleasePreview
{
    /** Bound both verified previews and the apply plan derived from them. */
    public const MAX_FILE_ACTIONS = 256;

    private const PACKAGE_ROOT = '/usr/local/cpanel/3rdparty/orm';
    private const STAGED_ROOT = '/var/cpanel/orm/updates/staged';
    private const TRUSTED_KEY_ROOT = '/etc/orm/release-keys';
    private const OUTPUT_LIMIT = 1048576;
    private const VERIFIER_FAILURE_MESSAGE = 'The installed WHM updater could not produce a verified preview. The release may be invalid or may use package paths this older updater does not allow. Do not apply from WHM; follow the reviewed root-only CLI bootstrap guidance. Continue only after the CLI preview verifies the signature and reports zero conflicts.';

    /**
     * @param array<string, mixed> $server
     * @param null|callable(list<string>, array<string, string>): array{exit_code:int,stdout:string} $runner
     * @return array<string, mixed>
     */
    public static function run(string $authenticatedUser, array $server, ?callable $runner = null): array
    {
        if ($authenticatedUser !== 'root' || !SessionRequestGuard::allowsMutation($server)) {
            return ['ok' => false, 'message' => 'Only root may request a signed update preview through the WHM session.'];
        }

        $script = self::PACKAGE_ROOT . '/packaging/preview-release.sh';
        $manifest = self::PACKAGE_ROOT . '/install-manifest';
        $versionFile = self::PACKAGE_ROOT . '/VERSION';
        $installMap = self::PACKAGE_ROOT . '/packaging/release-install-map.txt';
        foreach ([$script, $manifest, $versionFile, $installMap] as $path) {
            if (!self::isProtectedRegularFile($path)) {
                return ['ok' => false, 'message' => 'The installed signed-update verifier is incomplete or has unsafe permissions.'];
            }
        }
        if (!is_file('/usr/bin/bash') || !is_executable('/usr/bin/bash')
            || !is_file('/usr/bin/timeout') || !is_executable('/usr/bin/timeout')
            || !function_exists('proc_open')) {
            return ['ok' => false, 'message' => 'This host cannot safely run the fixed signed-update verifier.'];
        }

        $version = file_get_contents($versionFile);
        if (!is_string($version) || strlen($version) > 128 || !preg_match(
            '/\A(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:-(?:0|[1-9][0-9]*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*)(?:\.(?:0|[1-9][0-9]*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*))*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?\n?\z/D',
            $version
        )) {
            return ['ok' => false, 'message' => 'The installed ORM version could not be verified.'];
        }
        $version = rtrim($version, "\r\n");
        $allowedTargets = self::readInstalledTargets($installMap);
        if ($allowedTargets === null) {
            return ['ok' => false, 'message' => 'The installed signed-update allowlist could not be verified.'];
        }

        $argv = [
            '/usr/bin/timeout', '--signal=KILL', '30s', '/usr/bin/bash', $script,
            self::STAGED_ROOT . '/release.metadata',
            self::STAGED_ROOT . '/release.sig',
            self::STAGED_ROOT . '/release.tar.gz',
            self::TRUSTED_KEY_ROOT,
            $version,
            $manifest,
        ];
        $environment = [
            'HOME' => '/root',
            'LANG' => 'C',
            'LC_ALL' => 'C',
            'PATH' => '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin',
        ];
        $result = $runner === null ? self::execute($argv, $environment) : $runner($argv, $environment);
        if (!is_array($result) || !isset($result['exit_code'], $result['stdout'])
            || !is_int($result['exit_code']) || !is_string($result['stdout'])
            || strlen($result['stdout']) > self::OUTPUT_LIMIT) {
            return ['ok' => false, 'message' => 'The signed-update verifier returned an invalid or oversized response.'];
        }
        if ($result['exit_code'] !== 0) {
            return ['ok' => false, 'message' => self::VERIFIER_FAILURE_MESSAGE];
        }

        return self::validate($result['stdout'], $version, $allowedTargets);
    }

    /** @param list<string> $allowedTargets @return array<string, mixed> */
    public static function validate(string $output, string $installedVersion, array $allowedTargets): array
    {
        if (strlen($output) > self::OUTPUT_LIMIT) {
            return ['ok' => false, 'message' => 'The signed-update verifier returned an invalid or oversized response.'];
        }
        $preview = json_decode($output, true, 32, JSON_BIGINT_AS_STRING);
        if (!is_array($preview) || ($preview['schema'] ?? null) !== 'orm-update-preview-v2'
            || ($preview['verified'] ?? null) !== true
            || ($preview['signatureVerified'] ?? null) !== true
            || ($preview['mutationsApplied'] ?? null) !== false
            || ($preview['targetComparison'] ?? null) !== 'verified'
            || ($preview['installedVersion'] ?? null) !== $installedVersion
            || !is_string($preview['candidateVersion'] ?? null)
            || !preg_match('/\A(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:-(?:0|[1-9][0-9]*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*)(?:\.(?:0|[1-9][0-9]*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*))*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?\z/D', $preview['candidateVersion'])
            || !is_array($preview['summary'] ?? null)
            || !is_array($preview['release'] ?? null)
            || !is_array($preview['fileActions'] ?? null)
            || count($preview['fileActions']) > self::MAX_FILE_ACTIONS) {
            return ['ok' => false, 'message' => 'The signed-update verifier response did not meet ORM’s preview contract.'];
        }

        foreach (['add', 'adopt', 'normalize', 'replace', 'unchanged', 'move', 'conflict', 'retire'] as $action) {
            if (!isset($preview['summary'][$action]) || !is_int($preview['summary'][$action])
                || $preview['summary'][$action] < 0) {
                return ['ok' => false, 'message' => 'The signed-update verifier returned an invalid file summary.'];
            }
        }
        $safeActions = [];
        foreach ($preview['fileActions'] as $entry) {
            if (!is_array($entry) || !is_string($entry['key'] ?? null)
                || !preg_match('/\A[a-z_]{1,64}\z/D', $entry['key'])
                || !in_array($entry['action'] ?? null, ['add', 'adopt', 'normalize', 'replace', 'unchanged', 'move', 'conflict', 'retire'], true)
                || (in_array(($entry['action'] ?? null), ['adopt', 'normalize'], true) && ($entry['requiresReview'] ?? null) !== true)
                || (($entry['action'] ?? null) === 'normalize' && (!is_string($entry['observedSha256'] ?? null)
                    || !preg_match('/\A[a-f0-9]{64}\z/D', $entry['observedSha256'])))
                || !is_string($entry['target'] ?? null)
                || !self::isManagedTarget($entry['target'], $allowedTargets)) {
                return ['ok' => false, 'message' => 'The signed-update verifier returned an invalid file action.'];
            }
            $safeActions[] = [
                'key' => $entry['key'],
                'action' => $entry['action'],
                'target' => $entry['target'],
                'requiresReview' => ($entry['requiresReview'] ?? false) === true,
                'observedSha256' => ($entry['action'] ?? null) === 'normalize' ? $entry['observedSha256'] : null,
            ];
        }

        $release = $preview['release'];
        foreach (['channel', 'keyId', 'artifactSha256', 'stateMigrations', 'sourceCommit'] as $field) {
            if (!is_string($release[$field] ?? null)) {
                return ['ok' => false, 'message' => 'The signed-update verifier returned incomplete release metadata.'];
            }
        }
        if (strlen($release['channel']) > 32 || strlen($release['keyId']) > 64
            || $release['stateMigrations'] !== 'none'
            || !preg_match('/\A(?:[a-f0-9]{40}|[a-f0-9]{64})\z/D', $release['sourceCommit'])
            || !preg_match('/\A[a-f0-9]{64}\z/D', $release['artifactSha256'])) {
            return ['ok' => false, 'message' => 'The signed-update verifier returned an invalid artifact digest.'];
        }

        $digestPlan = [
            'installedVersion' => $installedVersion,
            'candidateVersion' => $preview['candidateVersion'],
            'release' => $release,
            'summary' => $preview['summary'],
            'fileActions' => $preview['fileActions'],
        ];
        $previewPlanSha256 = self::previewPlanDigest($digestPlan);
        if ($previewPlanSha256 === null) {
            return ['ok' => false, 'message' => 'The signed-update verifier returned a plan that could not be fingerprinted safely.'];
        }

        return [
            'ok' => true,
            'installedVersion' => $installedVersion,
            'candidateVersion' => $preview['candidateVersion'],
            'previewPlan' => $digestPlan,
            'previewPlanSha256' => $previewPlanSha256,
            'release' => [
                'channel' => $release['channel'],
                'stateMigrations' => $release['stateMigrations'],
                'sourceCommit' => $release['sourceCommit'],
                'keyId' => $release['keyId'],
                'artifactSha256' => $release['artifactSha256'],
            ],
            'summary' => $preview['summary'],
            'fileActions' => $safeActions,
        ];
    }

    /**
     * Validate a fixed verifier's output against the protected installed map.
     * @return array<string,mixed>
     */
    public static function validateInstalledOutput(string $output, string $installedVersion): array
    {
        $map = self::PACKAGE_ROOT . '/packaging/release-install-map.txt';
        $targets = self::isProtectedRegularFile($map) ? self::readInstalledTargets($map) : null;
        return $targets === null
            ? ['ok' => false, 'message' => 'The installed signed-update allowlist could not be verified.']
            : self::validate($output, $installedVersion, $targets);
    }

    /** @param array<string,mixed> $plan */
    private static function previewPlanDigest(array $plan): ?string
    {
        $canonicalize = static function (mixed $value) use (&$canonicalize): mixed {
            if (!is_array($value)) {
                return $value;
            }
            if (array_is_list($value)) {
                return array_map($canonicalize, $value);
            }
            ksort($value, SORT_STRING);
            foreach ($value as $key => $entry) {
                $value[$key] = $canonicalize($entry);
            }
            return $value;
        };
        try {
            $encoded = json_encode($canonicalize($plan), JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE | JSON_THROW_ON_ERROR);
            return hash('sha256', $encoded);
        } catch (\Throwable) {
            return null;
        }
    }

    /** @param list<string> $argv @param array<string, string> $environment @return array{exit_code:int,stdout:string} */
    private static function execute(array $argv, array $environment): array
    {
        $process = proc_open($argv, [
            0 => ['file', '/dev/null', 'r'],
            1 => ['pipe', 'w'],
            2 => ['file', '/dev/null', 'a'],
        ], $pipes, '/', $environment);
        if (!is_resource($process)) {
            return ['exit_code' => 1, 'stdout' => ''];
        }
        $stdout = stream_get_contents($pipes[1], self::OUTPUT_LIMIT + 1);
        fclose($pipes[1]);
        $status = proc_close($process);
        return ['exit_code' => is_int($status) ? $status : 1, 'stdout' => is_string($stdout) ? $stdout : ''];
    }

    private static function isProtectedRegularFile(string $path): bool
    {
        if (!is_file($path) || is_link($path)) {
            return false;
        }
        $owner = fileowner($path);
        $mode = fileperms($path);
        if ($owner !== 0 || $mode === false || ($mode & 0022) !== 0) {
            return false;
        }
        $directory = dirname($path);
        while (true) {
            if (!is_dir($directory) || is_link($directory)) {
                return false;
            }
            $directoryOwner = fileowner($directory);
            $directoryMode = fileperms($directory);
            if ($directoryOwner !== 0 || $directoryMode === false
                || (($directoryMode & 0022) !== 0 && ($directoryMode & 01000) === 0)) {
                return false;
            }
            if ($directory === '/') {
                break;
            }
            $directory = dirname($directory);
        }
        return true;
    }

    /** @return null|list<string> */
    private static function readInstalledTargets(string $path): ?array
    {
        $contents = file_get_contents($path);
        if (!is_string($contents) || strlen($contents) > 65536) {
            return null;
        }
        $targets = [];
        foreach (explode("\n", rtrim($contents, "\r\n")) as $line) {
            $fields = explode('|', $line);
            if (count($fields) !== 4 || !preg_match('/\A[a-z_]+\z/D', $fields[0])
                || !in_array($fields[3], ['600', '644', '755'], true)
                || !self::isSafeAbsolutePath($fields[2]) || in_array($fields[2], $targets, true)) {
                return null;
            }
            $targets[] = $fields[2];
        }
        return $targets === [] ? null : $targets;
    }

    /** @param list<string> $allowedTargets */
    private static function isManagedTarget(string $path, array $allowedTargets): bool
    {
        return self::isSafeAbsolutePath($path) && in_array($path, $allowedTargets, true);
    }

    private static function isSafeAbsolutePath(string $path): bool
    {
        if (strlen($path) > 512 || preg_match('/\A\/(?:[A-Za-z0-9._@-]+\/)*[A-Za-z0-9._@-]+\z/D', $path) !== 1) {
            return false;
        }
        foreach (explode('/', substr($path, 1)) as $component) {
            if ($component === '.' || $component === '..') {
                return false;
            }
        }
        return true;
    }
}

/** Root-only, offline advertisement check. No bundle is fetched or applied. */
final class LocalReleaseDiscovery
{
    private const ROOT = '/var/cpanel/orm/updates/discovery';
    private const KEYS = '/etc/orm/release-keys';
    private const PACKAGE = '/usr/local/cpanel/3rdparty/orm';
    private const CANDIDATES = '/var/cpanel/orm/updates/candidates';
    private const LIFECYCLE_LOCK = '/run/lock/orm-lifecycle.lock';
    private const MIN_FREE_BYTES = 1073741824;

    /**
     * Publish one verified candidate to the previously absent manual staging
     * directory. This root CLI operation never submits or applies an update.
     * @return array<string,mixed>
     */
    public static function promoteCandidate(string $id): array
    {
        $failure = ['ok' => false, 'message' => 'Candidate promotion refused or unavailable. No update was queued. Inspect protected staging before retrying.'];
        if (PHP_SAPI !== 'cli' || !function_exists('posix_geteuid') || posix_geteuid() !== 0
            || !preg_match('/\A[a-f0-9]{64}\z/D', $id)) {
            return $failure;
        }
        $discovery = $lifecycle = $queue = $archive = null;
        $temporary = null;
        $oldUmask = umask(0077);
        try {
            // All ORM publishers use discovery -> lifecycle -> queue order.
            $discovery = self::openProtected(self::ROOT . '/lock', 0);
            if (!is_resource($discovery) || !RemoteReleaseFeed::tryLock($discovery)
                || !self::candidateInventoryAllows($id)) {
                return $failure;
            }
            $lifecycle = self::acquireLifecycleLock();
            if (!is_resource($lifecycle)) {
                return $failure;
            }
            $root = dirname(self::CANDIDATES);
            $destination = $root . '/staged';
            if (!self::promotionRootReady($root) || @lstat($destination) !== false) {
                return $failure;
            }
            $stateBytes = self::readProtected(self::ROOT . '/state', 256, 0);
            $state = is_string($stateBytes) ? self::parseState($stateBytes) : null;
            $versionBytes = self::readProtected(self::PACKAGE . '/VERSION', 128);
            $manifest = self::readProtected(self::PACKAGE . '/install-manifest', 1048576, 0);
            $index = self::readProtected(self::ROOT . '/release-index', SignedReleaseIndex::MAX_BYTES, 0);
            $indexSignature = self::readProtected(self::ROOT . '/release-index.sig', 16384, 0);
            $metadata = self::readProtected(self::ROOT . '/release.metadata', 8192, 0);
            $signature = self::readProtected(self::ROOT . '/release.sig', 16384, 0);
            $keys = self::trustedKeys();
            if ($state === null || $versionBytes === null || $manifest === null || $index === null
                || $indexSignature === null || $metadata === null || $signature === null || $keys === null) {
                return $failure;
            }
            $version = rtrim($versionBytes, "\n");
            if (!self::validManifest($manifest, $version) || !self::trustedPreviewToolchain($manifest)) {
                return $failure;
            }
            $binding = self::boundCandidate($id, $index, $indexSignature, $metadata, $signature, $keys, $version, $state);
            $source = self::CANDIDATES . '/' . $id;
            if ($binding === null || !self::candidateMatches($source, $index, $indexSignature, $metadata, $signature, $binding, false)) {
                return $failure;
            }
            $incoming = $root . '/.promotion-' . bin2hex(random_bytes(16));
            if (!@mkdir($incoming, 0700)) {
                return $failure;
            }
            $temporary = $incoming;
            if (!self::privateDirectory($temporary)
                || !self::writePrivateFile($temporary . '/release.metadata', $metadata)
                || !self::writePrivateFile($temporary . '/release.sig', $signature)) {
                return $failure;
            }
            $archive = self::openProtected($source . '/release.tar.gz', 0);
            if (!is_resource($archive) || !self::copyPromotionArchive($archive, $temporary . '/release.tar.gz', $binding)) {
                return $failure;
            }
            fclose($archive);
            $archive = null;
            $output = self::candidatePreviewOutput($temporary, $version, true);
            $preview = is_string($output) ? ReleasePreview::validateInstalledOutput($output, $version) : [];
            if (!self::previewMatchesBinding($preview, $binding) || !ReleaseApplyJob::previewIsConflictFree($preview)) {
                return $failure;
            }
            // Hold the queue only for the final publication, not archive verification.
            $queue = ReleaseApplyJob::acquireIdlePromotionQueueLock();
            if (!is_resource($queue)) {
                return $failure;
            }
            $freshKeys = self::trustedKeys();
            $fresh = $freshKeys === null ? null : self::boundCandidate(
                $id, $index, $indexSignature, $metadata, $signature, $freshKeys, $version, $state
            );
            if ($fresh === null || $freshKeys != $keys
                || self::readProtected(self::PACKAGE . '/VERSION', 128) !== $versionBytes
                || self::readProtected(self::PACKAGE . '/install-manifest', 1048576, 0) !== $manifest
                || !self::promotionRootReady($root, basename($temporary)) || @lstat($destination) !== false
                || !self::syncDirectory($temporary) || !self::renameDirectoryNoReplace($temporary, $destination)) {
                return $failure;
            }
            // After rename the complete bundle is present, even if parent sync fails.
            $temporary = null;
            if (!self::syncDirectory($root)) {
                return $failure;
            }
            return ['ok' => true, 'candidateId' => $id, 'candidateVersion' => $preview['candidateVersion'],
                'artifactSha256' => $preview['release']['artifactSha256'],
                'previewPlanSha256' => $preview['previewPlanSha256'],
                'message' => 'Candidate promoted to the fixed staging directory. Review a fresh WHM preview before separately applying.'];
        } catch (\Throwable) {
            return $failure;
        } finally {
            if (is_resource($archive)) {
                fclose($archive);
            }
            if ($temporary !== null && self::privateDirectory($temporary)) {
                foreach (['release.metadata', 'release.sig', 'release.tar.gz'] as $name) {
                    $path = $temporary . '/' . $name;
                    if (is_file($path) && !is_link($path)) {
                        @unlink($path);
                    }
                }
                @rmdir($temporary);
            }
            foreach ([$queue, $lifecycle, $discovery] as $lock) {
                if (is_resource($lock)) {
                    fclose($lock);
                }
            }
            umask($oldUmask);
        }
    }

    /** @param array<string,mixed> $server @param array<string,mixed> $request @return array<string,mixed> */
    public static function listCandidates(string $user, array $server, array $request): array
    {
        $failure = ['ok' => false, 'message' => 'Private release candidates could not be listed safely.'];
        if (!self::authorizedCandidateRequest($user, $server, $request, 'update.candidate.list', ['orm_action'])) {
            return $failure;
        }
        $lock = null;
        try {
            $lock = self::openProtected(self::ROOT . '/lock', 0);
            if (!is_resource($lock) || !RemoteReleaseFeed::tryLock($lock)) {
                return $failure;
            }
            $ids = self::candidateInventory();
            if ($ids === null) {
                return $failure;
            }
            sort($ids, SORT_STRING);
            return ['ok' => true, 'candidateIds' => $ids];
        } catch (\Throwable) {
            return $failure;
        } finally {
            if (is_resource($lock)) {
                fclose($lock);
            }
        }
    }

    /**
     * Read-only preview of an immutable candidate. No candidate can be
     * promoted, queued or applied through this entry point.
     * @param array<string,mixed> $server @param array<string,mixed> $request
     * @return array<string,mixed>
     */
    public static function previewCandidate(string $user, array $server, array $request): array
    {
        $failure = ['ok' => false, 'message' => 'The private candidate could not be verified and previewed. No update was queued.'];
        if (!self::authorizedCandidateRequest($user, $server, $request, 'update.candidate.preview', ['orm_action', 'candidate_id'])
            || !is_string($request['candidate_id'] ?? null)
            || !preg_match('/\A[a-f0-9]{64}\z/D', $request['candidate_id'])) {
            return $failure;
        }
        $id = $request['candidate_id'];
        $discovery = $lifecycle = null;
        try {
            // Same order as staging. Both locks are nonblocking.
            $discovery = self::openProtected(self::ROOT . '/lock', 0);
            if (!is_resource($discovery) || !RemoteReleaseFeed::tryLock($discovery)
                || !self::candidateInventoryAllows($id)) {
                return $failure;
            }
            $lifecycle = self::acquireLifecycleLock();
            if (!is_resource($lifecycle)) {
                return $failure;
            }
            $stateBytes = self::readProtected(self::ROOT . '/state', 256, 0);
            $state = is_string($stateBytes) ? self::parseState($stateBytes) : null;
            $versionBytes = self::readProtected(self::PACKAGE . '/VERSION', 128);
            $manifest = self::readProtected(self::PACKAGE . '/install-manifest', 1048576, 0);
            $index = self::readProtected(self::ROOT . '/release-index', SignedReleaseIndex::MAX_BYTES, 0);
            $indexSignature = self::readProtected(self::ROOT . '/release-index.sig', 16384, 0);
            $metadata = self::readProtected(self::ROOT . '/release.metadata', 8192, 0);
            $signature = self::readProtected(self::ROOT . '/release.sig', 16384, 0);
            $keys = self::trustedKeys();
            if ($state === null || $versionBytes === null || $manifest === null || $index === null
                || $indexSignature === null || $metadata === null || $signature === null || $keys === null) {
                return $failure;
            }
            $version = rtrim($versionBytes, "\n");
            if (!self::validManifest($manifest, $version) || !self::trustedPreviewToolchain($manifest)) {
                return $failure;
            }
            $binding = self::boundCandidate($id, $index, $indexSignature, $metadata, $signature, $keys, $version, $state);
            $directory = self::CANDIDATES . '/' . $id;
            if ($binding === null || !self::candidateMatches(
                $directory, $index, $indexSignature, $metadata, $signature, $binding, false
            )) {
                return $failure;
            }
            $output = self::candidatePreviewOutput($directory, $version);
            if ($output === null) {
                return $failure;
            }
            $preview = ReleasePreview::validateInstalledOutput($output, $version);
            // Recheck trust and expiry after the potentially slow verifier.
            $currentKeys = self::trustedKeys();
            $fresh = $currentKeys === null ? null : self::boundCandidate(
                $id, $index, $indexSignature, $metadata, $signature, $currentKeys, $version, $state
            );
            if ($fresh === null || !self::previewMatchesBinding($preview, $fresh)
                || self::readProtected(self::PACKAGE . '/VERSION', 128) !== $versionBytes
                || self::readProtected(self::PACKAGE . '/install-manifest', 1048576, 0) !== $manifest) {
                return $failure;
            }
            return [
                'ok' => true, 'candidateId' => $id, 'installedVersion' => $preview['installedVersion'],
                'candidateVersion' => $preview['candidateVersion'], 'release' => $preview['release'],
                'summary' => $preview['summary'], 'fileActions' => $preview['fileActions'],
                'previewPlanSha256' => $preview['previewPlanSha256'],
            ];
        } catch (\Throwable) {
            return $failure;
        } finally {
            if (is_resource($lifecycle)) {
                fclose($lifecycle);
            }
            if (is_resource($discovery)) {
                fclose($discovery);
            }
        }
    }

    /** @param array<string,mixed> $server @param array<string,mixed> $request @param list<string> $fields */
    private static function authorizedCandidateRequest(
        string $user, array $server, array $request, string $action, array $fields
    ): bool {
        $keys = array_keys($request);
        sort($keys);
        sort($fields);
        return $user === 'root' && SessionRequestGuard::allowsMutation($server)
            && function_exists('posix_geteuid') && posix_geteuid() === 0
            && ($request['orm_action'] ?? null) === $action && $keys === $fields;
    }

    /**
     * @param array<string,string> $keys @param array<string,mixed> $state
     * @return array<string,mixed>|null
     */
    private static function boundCandidate(
        string $id, string $index, string $indexSignature, string $metadata, string $signature,
        array $keys, string $version, array $state
    ): ?array {
        $binding = SignedReleaseIndex::verifyCandidateMetadata(
            $index, $indexSignature, $metadata, $signature, $keys, $version, 3,
            $state['generation'], $state['sha256']
        );
        $actualId = self::candidateId($binding);
        return $actualId !== null && hash_equals($actualId, $id)
            && ($binding['indexGeneration'] ?? null) === $state['generation']
            && is_string($state['sha256']) && hash_equals($state['sha256'], $binding['indexSha256'])
            ? $binding : null;
    }

    /** @param array<string,mixed> $preview @param array<string,mixed> $binding */
    private static function previewMatchesBinding(array $preview, array $binding): bool
    {
        return ($preview['ok'] ?? false) === true
            && ($preview['candidateVersion'] ?? null) === ($binding['version'] ?? null)
            && ($preview['release']['keyId'] ?? null) === ($binding['keyId'] ?? null)
            && ($preview['release']['channel'] ?? null) === ($binding['channel'] ?? null)
            && ($preview['release']['sourceCommit'] ?? null) === ($binding['sourceCommit'] ?? null)
            && ($preview['release']['artifactSha256'] ?? null) === ($binding['artifactSha256'] ?? null);
    }

    private static function candidatePreviewOutput(string $directory, string $version, bool $cliPromotion = false): ?string
    {
        if (!function_exists('proc_open') || !is_executable('/usr/bin/timeout') || !is_executable('/usr/bin/bash')) {
            return null;
        }
        $process = proc_open([
            '/usr/bin/timeout', '--signal=KILL', $cliPromotion ? '180s' : '10s', '/usr/bin/bash',
            self::PACKAGE . '/packaging/preview-release.sh',
            $directory . '/release.metadata', $directory . '/release.sig', $directory . '/release.tar.gz',
            self::KEYS, $version, self::PACKAGE . '/install-manifest',
        ], [
            0 => ['file', '/dev/null', 'r'], 1 => ['pipe', 'w'], 2 => ['file', '/dev/null', 'w'],
        ], $pipes, '/', [
            'HOME' => '/root', 'LANG' => 'C', 'LC_ALL' => 'C',
            'PATH' => '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin',
        ]);
        if (!is_resource($process)) {
            return null;
        }
        $output = stream_get_contents($pipes[1], 1048577);
        fclose($pipes[1]);
        $status = proc_close($process);
        return $status === 0 && is_string($output) && strlen($output) <= 1048576 ? $output : null;
    }

    private static function promotionRootReady(string $root, ?string $ownTemporary = null): bool
    {
        if ($root !== dirname(self::CANDIDATES) || !self::privateDirectory($root)) {
            return false;
        }
        $count = 0;
        foreach (new \FilesystemIterator($root, \FilesystemIterator::SKIP_DOTS) as $entry) {
            $name = $entry->getFilename();
            if (++$count > 512 || str_starts_with($name, 'transaction.') || $name === 'maintenance.json') {
                return false;
            }
            if (str_starts_with($name, '.promotion-')
                && ($name !== $ownTemporary || !preg_match('/\A\.promotion-[a-f0-9]{32}\z/D', $name)
                    || !self::privateDirectory($root . '/' . $name))) {
                return false;
            }
            if ($name === 'maintenance.journal.json') {
                $bytes = self::readProtected($root . '/' . $name, 65536, 0);
                $journal = is_string($bytes) ? json_decode($bytes, true, 16) : null;
                if (!is_array($journal) || ($journal['schema'] ?? null) !== 'orm-maintenance-journal-v1'
                    || ($journal['phase'] ?? null) !== 'complete') {
                    return false;
                }
            }
        }
        return true;
    }

    /** @param resource $source @param array<string,mixed> $binding */
    private static function copyPromotionArchive($source, string $path, array $binding): bool
    {
        $size = $binding['artifactSize'] ?? null;
        $digest = $binding['artifactSha256'] ?? null;
        $stat = fstat($source);
        if (!is_int($size) || $size < 1 || $size > 134217728 || !is_string($digest)
            || !is_array($stat) || $stat['size'] !== $size || $stat['uid'] !== 0 || $stat['gid'] !== 0
            || ($stat['mode'] & 0177777) !== 0100600 || $stat['nlink'] !== 1) {
            return false;
        }
        $target = @fopen($path, 'xb');
        if (!is_resource($target)) {
            return false;
        }
        try {
            return self::reserveArchiveSpace($target, $path, $size)
                && self::copyPromotionBytes($source, $target, $size, $digest)
                && fflush($target) && function_exists('fsync') && fsync($target);
        } finally {
            fclose($target);
        }
    }

    /** @param resource $source @param resource $target */
    private static function copyPromotionBytes($source, $target, int $size, string $digest): bool
    {
        if ($size < 1 || $size > 134217728 || !preg_match('/\A[a-f0-9]{64}\z/D', $digest)) {
            return false;
        }
        $hash = hash_init('sha256');
        $remaining = $size;
        while ($remaining > 0) {
            $chunk = fread($source, min(1048576, $remaining));
            if (!is_string($chunk) || $chunk === '') {
                return false;
            }
            hash_update($hash, $chunk);
            $remaining -= strlen($chunk);
            $offset = 0;
            while ($offset < strlen($chunk)) {
                $written = fwrite($target, substr($chunk, $offset));
                if (!is_int($written) || $written < 1) {
                    return false;
                }
                $offset += $written;
            }
        }
        return fread($source, 1) === '' && hash_equals($digest, hash_final($hash));
    }

    private static function renameDirectoryNoReplace(string $from, string $to): bool
    {
        if (!function_exists('proc_open') || !is_executable('/usr/bin/perl') || !is_executable('/usr/bin/timeout')) {
            return false;
        }
        // Linux renameat2(RENAME_NOREPLACE) is required. Never fall back to
        // rename(), which could replace an existing empty directory.
        $program = 'require "syscall.ph"; exit 1 unless defined &SYS_renameat2; '
            . 'my ($from, $to) = @ARGV; exit 1 unless defined($from) && defined($to); '
            . 'exit(syscall(&SYS_renameat2, -100, $from, -100, $to, 1) == 0 ? 0 : 1);';
        $process = proc_open(['/usr/bin/timeout', '--signal=KILL', '5s', '/usr/bin/perl', '-e', $program, '--', $from, $to],
            [0 => ['file', '/dev/null', 'r'], 1 => ['file', '/dev/null', 'w'], 2 => ['file', '/dev/null', 'w']],
            $pipes, '/', ['PATH' => '/usr/bin:/bin', 'LC_ALL' => 'C']);
        return is_resource($process) && proc_close($process) === 0;
    }

    /**
     * Root CLI only. Publish a verified, immutable candidate directory. This
     * never changes the manually staged bundle or queues an update.
     * @return array{ok:bool,message:string,candidateId?:string}
     */
    public static function stageConfiguredCandidate(): array
    {
        $failure = ['ok' => false, 'message' => 'Candidate staging failed or is unavailable. No update was applied.'];
        if (PHP_SAPI !== 'cli' || !function_exists('posix_geteuid') || posix_geteuid() !== 0) {
            return $failure;
        }
        $discoveryLock = $lifecycleLock = $archive = null;
        $temporary = null;
        $oldUmask = umask(0077);
        try {
            $config = self::readProtected('/etc/orm/release-feed.json', 1024, 0);
            $feed = is_string($config) ? RemoteReleaseFeed::parseConfig($config) : null;
            if ($feed === null || !self::privateDirectory(self::CANDIDATES)) {
                return $failure;
            }
            $discoveryLock = self::openProtected(self::ROOT . '/lock', 0);
            if (!is_resource($discoveryLock) || !RemoteReleaseFeed::tryLock($discoveryLock)) {
                return $failure;
            }
            $stateBytes = self::readProtected(self::ROOT . '/state', 256, 0);
            $state = is_string($stateBytes) ? self::parseState($stateBytes) : null;
            $version = self::readProtected(self::PACKAGE . '/VERSION', 128);
            $manifest = self::readProtected(self::PACKAGE . '/install-manifest', 1048576, 0);
            $index = self::readProtected(self::ROOT . '/release-index', SignedReleaseIndex::MAX_BYTES);
            $indexSignature = self::readProtected(self::ROOT . '/release-index.sig', 16384);
            $metadata = self::readProtected(self::ROOT . '/release.metadata', 8192);
            $signature = self::readProtected(self::ROOT . '/release.sig', 16384);
            $keys = self::trustedKeys();
            if ($state === null || $version === null || $manifest === null || $index === null
                || $indexSignature === null || $metadata === null || $signature === null || $keys === null) {
                return $failure;
            }
            $version = rtrim($version, "\n");
            if (!self::validManifest($manifest, $version)) {
                return $failure;
            }
            $binding = SignedReleaseIndex::verifyCandidateMetadata(
                $index, $indexSignature, $metadata, $signature, $keys, $version, 3,
                $state['generation'], $state['sha256']
            );
            // Staging requires the exact index already recorded by discovery.
            if (($binding['indexGeneration'] ?? null) !== $state['generation']
                || !is_string($state['sha256']) || !is_string($binding['indexSha256'] ?? null)
                || !hash_equals($state['sha256'], $binding['indexSha256'])) {
                return $failure;
            }
            $id = self::candidateId($binding);
            if ($id === null) {
                return $failure;
            }
            if (!self::candidateInventoryAllows($id)) {
                return $failure;
            }
            $destination = self::CANDIDATES . '/' . $id;
            clearstatcache(true, $destination);
            if (@lstat($destination) !== false) {
                if (!self::candidateMatches($destination, $index, $indexSignature, $metadata, $signature, $binding)) {
                    return $failure;
                }
            } else {
                $incoming = self::CANDIDATES . '/.incoming-' . bin2hex(random_bytes(16));
                if (!mkdir($incoming, 0700)) {
                    return $failure;
                }
                $temporary = $incoming;
                if (!self::privateDirectory($temporary)
                    || !self::writePrivateFile($temporary . '/release-index', $index)
                    || !self::writePrivateFile($temporary . '/release-index.sig', $indexSignature)
                    || !self::writePrivateFile($temporary . '/release.metadata', $metadata)
                    || !self::writePrivateFile($temporary . '/release.sig', $signature)) {
                    return $failure;
                }
                $archive = @fopen($temporary . '/release.tar.gz', 'xb');
                if (!is_resource($archive)
                    || !self::reserveArchiveSpace($archive, $temporary . '/release.tar.gz', $binding['artifactSize'])
                    || !RemoteReleaseFeed::downloadCandidateArchive(
                        $feed, $archive, $binding['artifactSize'], $binding['artifactSha256']
                    ) || !fflush($archive) || !function_exists('fsync') || !fsync($archive)) {
                    return $failure;
                }
                fclose($archive);
                $archive = null;
            }

            // The download does not hold the lifecycle lock. Bind the final
            // verification to the same installed version and manifest under it.
            $lifecycleLock = self::acquireLifecycleLock();
            if (!is_resource($lifecycleLock)
                || self::readProtected(self::PACKAGE . '/VERSION', 128) !== $version . "\n"
                || self::readProtected(self::PACKAGE . '/install-manifest', 1048576, 0) !== $manifest
                || !self::trustedPreviewToolchain($manifest)) {
                return $failure;
            }
            $currentKeys = self::trustedKeys();
            if ($currentKeys === null) {
                return $failure;
            }
            $binding = SignedReleaseIndex::verifyCandidateMetadata(
                $index, $indexSignature, $metadata, $signature, $currentKeys, $version, 3,
                $state['generation'], $state['sha256']
            );
            if (self::candidateId($binding) !== $id) {
                return $failure;
            }
            $source = $temporary ?? $destination;
            if (!self::candidateMatches($source, $index, $indexSignature, $metadata, $signature, $binding)
                || !self::verifyCandidateArchive($source, $version)) {
                return $failure;
            }
            // Key provisioning can change while the archive preview runs.
            // Re-read the protected trust set before publishing the candidate.
            $freshKeys = self::trustedKeys();
            if ($freshKeys === null || $freshKeys != $currentKeys) {
                return $failure;
            }
            $freshBinding = SignedReleaseIndex::verifyCandidateMetadata(
                $index, $indexSignature, $metadata, $signature, $freshKeys, $version, 3,
                $state['generation'], $state['sha256']
            );
            if (self::candidateId($freshBinding) !== $id) {
                return $failure;
            }
            if ($temporary !== null) {
                if (!self::publishCandidateDirectory($temporary, $destination, self::syncDirectory(...),
                    static fn (string $from, string $to): bool => rename($from, $to),
                    static fn (string $path): bool => @lstat($path) !== false)) {
                    return $failure;
                }
                $temporary = null;
            } elseif (!self::syncDirectory(self::CANDIDATES)) {
                return $failure;
            }
            return ['ok' => true, 'message' => 'Archive verified and staged privately. No conflict-free update was approved or applied.',
                'candidateId' => $id];
        } catch (\Throwable $error) {
            return $failure;
        } finally {
            if (is_resource($archive)) {
                fclose($archive);
            }
            if ($temporary !== null && self::privateDirectory($temporary)) {
                foreach (['release-index', 'release-index.sig', 'release.metadata', 'release.sig', 'release.tar.gz'] as $name) {
                    $path = $temporary . '/' . $name;
                    if (is_file($path) && !is_link($path)) {
                        @unlink($path);
                    }
                }
                @rmdir($temporary);
            }
            if (is_resource($lifecycleLock)) {
                fclose($lifecycleLock);
            }
            if (is_resource($discoveryLock)) {
                fclose($discoveryLock);
            }
            umask($oldUmask);
        }
    }

    /** @param array<string,mixed> $binding */
    private static function candidateId(array $binding): ?string
    {
        if (($binding['ok'] ?? false) !== true || ($binding['metadataSignatureVerified'] ?? false) !== true
            || !is_int($binding['artifactSize'] ?? null) || $binding['artifactSize'] < 1
            || $binding['artifactSize'] > 134217728) {
            return null;
        }
        foreach (['indexSha256', 'metadataSha256', 'signatureSha256', 'artifactSha256'] as $field) {
            if (!is_string($binding[$field] ?? null) || !preg_match('/\A[a-f0-9]{64}\z/D', $binding[$field])) {
                return null;
            }
        }
        return hash('sha256', $binding['indexSha256'] . ':' . $binding['metadataSha256'] . ':' . $binding['signatureSha256']);
    }

    private static function privateDirectory(string $path): bool
    {
        if (!self::protectedDirectory($path)) {
            return false;
        }
        $stat = @lstat($path);
        return is_array($stat) && $stat['uid'] === 0 && $stat['gid'] === 0 && ($stat['mode'] & 07777) === 0700;
    }

    private static function candidateInventoryAllows(?string $id, string $root = self::CANDIDATES): bool
    {
        $ids = self::candidateInventory($root);
        return $ids !== null && ($id === null || count($ids) < 8 || in_array($id, $ids, true));
    }

    /** @return list<string>|null Null denotes an unsafe or unreadable inventory. */
    private static function candidateInventory(string $root = self::CANDIDATES): ?array
    {
        if (!self::privateDirectory($root)) {
            return null;
        }
        $ids = [];
        try {
            foreach (new \FilesystemIterator($root, \FilesystemIterator::SKIP_DOTS) as $entry) {
                $name = $entry->getFilename();
                if (count($ids) >= 8 || !preg_match('/\A[a-f0-9]{64}\z/D', $name)
                    || !self::privateDirectory($root . '/' . $name)) {
                    return null;
                }
                $ids[] = $name;
            }
        } catch (\UnexpectedValueException) {
            return null;
        }
        return $ids;
    }

    /**
     * Allocate real filesystem blocks without changing the file's logical
     * length. Unsupported filesystems and allocation failures stop staging.
     * @param resource $file
     */
    private static function reserveArchiveSpace($file, string $path, int $size): bool
    {
        if (!is_resource($file) || $size < 1 || $size > 134217728 || !function_exists('proc_open')
            || !is_executable('/usr/bin/fallocate') || !is_executable('/usr/bin/timeout')
            || !self::hasFreeSpace(dirname($path), self::MIN_FREE_BYTES + $size)) {
            return false;
        }
        $opened = fstat($file);
        $named = @lstat($path);
        if (!is_array($opened) || !is_array($named) || ($opened['mode'] & 0177777) !== 0100600
            || $opened['uid'] !== 0 || $opened['nlink'] !== 1 || $opened['size'] !== 0
            || $opened['dev'] !== $named['dev'] || $opened['ino'] !== $named['ino']) {
            return false;
        }
        $process = proc_open([
            '/usr/bin/timeout', '--signal=KILL', '30s', '/usr/bin/fallocate',
            '--keep-size', '--length', (string) $size, '--', $path,
        ], [
            0 => ['file', '/dev/null', 'r'], 1 => ['file', '/dev/null', 'w'], 2 => ['file', '/dev/null', 'w'],
        ], $pipes, '/', ['PATH' => '/usr/bin:/bin', 'LC_ALL' => 'C']);
        if (!is_resource($process) || proc_close($process) !== 0) {
            return false;
        }
        clearstatcache(true, $path);
        $after = @lstat($path);
        return is_array($after) && $after['dev'] === $opened['dev'] && $after['ino'] === $opened['ino']
            && (fstat($file)['size'] ?? -1) === 0 && self::hasFreeSpace(dirname($path), self::MIN_FREE_BYTES);
    }

    private static function hasFreeSpace(string $directory, int $required): bool
    {
        $available = @disk_free_space($directory);
        return is_float($available) && $available >= $required;
    }

    private static function writePrivateFile(string $path, string $bytes): bool
    {
        $file = @fopen($path, 'xb');
        if (!is_resource($file)) {
            return false;
        }
        try {
            return fwrite($file, $bytes) === strlen($bytes) && fflush($file)
                && function_exists('fsync') && fsync($file);
        } finally {
            fclose($file);
        }
    }

    private static function syncDirectory(string $path): bool
    {
        $directory = @fopen($path, 'rb');
        if (!is_resource($directory)) {
            return false;
        }
        try {
            return function_exists('fsync') && fsync($directory);
        } finally {
            fclose($directory);
        }
    }

    /**
     * The caller holds the discovery and lifecycle locks. A failure after the
     * rename leaves a complete candidate; a retry must verify it in place.
     */
    private static function publishCandidateDirectory(
        string $temporary, string $destination, callable $sync, callable $rename, callable $exists
    ): bool {
        return !$exists($destination) && $sync($temporary) && $rename($temporary, $destination)
            && $sync(dirname($destination));
    }

    /** @param array<string,mixed> $binding */
    private static function candidateMatches(
        string $directory, string $index, string $indexSignature, string $metadata, string $signature,
        array $binding, bool $hashArchive = true
    ): bool
    {
        if (!self::privateDirectory($directory)) {
            return false;
        }
        $entries = [];
        foreach (new \FilesystemIterator($directory, \FilesystemIterator::SKIP_DOTS) as $entry) {
            $entries[] = $entry->getFilename();
            if (count($entries) > 5) {
                return false;
            }
        }
        sort($entries);
        if ($entries !== ['release-index', 'release-index.sig', 'release.metadata', 'release.sig', 'release.tar.gz']
            || self::readProtected($directory . '/release-index', SignedReleaseIndex::MAX_BYTES, 0) !== $index
            || self::readProtected($directory . '/release-index.sig', 16384, 0) !== $indexSignature
            || self::readProtected($directory . '/release.metadata', 8192, 0) !== $metadata
            || self::readProtected($directory . '/release.sig', 16384, 0) !== $signature) {
            return false;
        }
        $file = self::openProtected($directory . '/release.tar.gz', 0);
        if (!is_resource($file)) {
            return false;
        }
        try {
            $stat = fstat($file);
            if (!is_array($stat) || $stat['gid'] !== 0 || $stat['size'] !== $binding['artifactSize']) {
                return false;
            }
            if (!$hashArchive) {
                // The bounded installed preview independently hashes the archive.
                return true;
            }
            $hash = hash_init('sha256');
            $count = hash_update_stream($hash, $file, $binding['artifactSize'] + 1);
            return $count === $binding['artifactSize'] && hash_equals($binding['artifactSha256'], hash_final($hash));
        } finally {
            fclose($file);
        }
    }

    /** @return resource|null */
    private static function acquireLifecycleLock()
    {
        // /run/lock may be a root-owned sticky directory. The lock itself must
        // be an existing root:root single-link mode-0600 file.
        $directory = dirname(self::LIFECYCLE_LOCK);
        while (true) {
            clearstatcache(true, $directory);
            $stat = @lstat($directory);
            if (!is_array($stat) || ($stat['mode'] & 0170000) !== 0040000 || $stat['uid'] !== 0
                || (($stat['mode'] & 0022) !== 0 && ($stat['mode'] & 01000) === 0)) {
                return null;
            }
            if ($directory === '/') {
                break;
            }
            $directory = dirname($directory);
        }
        clearstatcache(true, self::LIFECYCLE_LOCK);
        $before = @lstat(self::LIFECYCLE_LOCK);
        if (!is_array($before) || ($before['mode'] & 0177777) !== 0100600
            || $before['uid'] !== 0 || $before['gid'] !== 0 || $before['nlink'] !== 1) {
            return null;
        }
        $file = @fopen(self::LIFECYCLE_LOCK, 'rb');
        if (!is_resource($file)) {
            return null;
        }
        $opened = fstat($file);
        if (!is_array($opened) || $opened['dev'] !== $before['dev'] || $opened['ino'] !== $before['ino']
            || !flock($file, LOCK_EX | LOCK_NB)) {
            fclose($file);
            return null;
        }
        clearstatcache(true, self::LIFECYCLE_LOCK);
        $after = @lstat(self::LIFECYCLE_LOCK);
        if (!is_array($after) || $after['dev'] !== $opened['dev'] || $after['ino'] !== $opened['ino']) {
            fclose($file);
            return null;
        }
        return $file;
    }

    private static function trustedPreviewToolchain(string $manifest): bool
    {
        $required = [
            'packaging/preview-release.sh', 'packaging/lib.sh', 'packaging/release-lib.sh',
            'packaging/inspect-release-archive.pl', 'packaging/release-required-files.txt',
            'packaging/compare-release-preview.pl', 'packaging/release-install-map.txt',
        ];
        $records = [];
        foreach (explode("\n", $manifest) as $line) {
            $fields = explode('|', $line);
            if (count($fields) === 4) {
                $records[$fields[3]] = [$fields[1], $fields[2]];
            }
        }
        foreach ($required as $relative) {
            $path = self::PACKAGE . '/' . $relative;
            if (!isset($records[$path])) {
                return false;
            }
            $file = self::openProtected($path);
            if (!is_resource($file)) {
                return false;
            }
            try {
                $stat = fstat($file);
                [$mode, $digest] = $records[$path];
                if (!is_array($stat) || $stat['size'] > 8388608 || ($stat['mode'] & 07777) !== octdec($mode)) {
                    return false;
                }
                $hash = hash_init('sha256');
                if (hash_update_stream($hash, $file, 8388609) !== $stat['size']
                    || !hash_equals($digest, hash_final($hash))) {
                    return false;
                }
            } finally {
                fclose($file);
            }
        }
        return true;
    }

    private static function verifyCandidateArchive(string $directory, string $version): bool
    {
        if (!function_exists('proc_open') || !is_executable('/usr/bin/timeout') || !is_executable('/usr/bin/bash')) {
            return false;
        }
        // The installed preview verifies the signature, size, digest and tar
        // structure. Discard its potentially large comparison output.
        $process = proc_open([
            '/usr/bin/timeout', '--signal=KILL', '180s', '/usr/bin/bash',
            self::PACKAGE . '/packaging/preview-release.sh',
            $directory . '/release.metadata', $directory . '/release.sig', $directory . '/release.tar.gz',
            self::KEYS, $version, self::PACKAGE . '/install-manifest',
        ], [
            0 => ['file', '/dev/null', 'r'],
            1 => ['file', '/dev/null', 'w'],
            2 => ['file', '/dev/null', 'w'],
        ], $pipes, '/', [
            'HOME' => '/root', 'LANG' => 'C', 'LC_ALL' => 'C',
            'PATH' => '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin',
        ]);
        return is_resource($process) && proc_close($process) === 0;
    }

    /** @param array<string,mixed> $server @return array<string,mixed> */
    public static function run(string $user, array $server, bool $verifyMetadata = false): array
    {
        $unavailable = ['ok' => false, 'message' => 'The local signed release index could not be verified or recorded. Check root-owned discovery provisioning.'];
        if ($user !== 'root' || !SessionRequestGuard::allowsMutation($server)
            || !function_exists('posix_geteuid') || posix_geteuid() !== 0) {
            return $unavailable;
        }
        $lock = $lifecycle = null;
        try {
            $lockPath = self::ROOT . '/lock';
            $lock = self::openProtected($lockPath, 0);
            if ($lock === null || !flock($lock, LOCK_EX | LOCK_NB)) {
                return $unavailable;
            }
            $lifecycle = self::acquireLifecycleLock();
            if (!is_resource($lifecycle)) {
                return $unavailable;
            }
            $stateBytes = self::readProtected(self::ROOT . '/state', 256, 0);
            $state = is_string($stateBytes) ? self::parseState($stateBytes) : null;
            $version = self::readProtected(self::PACKAGE . '/VERSION', 128);
            $manifest = self::readProtected(self::PACKAGE . '/install-manifest', 1048576, 0);
            $index = self::readProtected(self::ROOT . '/release-index', SignedReleaseIndex::MAX_BYTES);
            $signature = self::readProtected(self::ROOT . '/release-index.sig', 16384);
            if ($state === null || !is_string($version) || !is_string($manifest)
                || !is_string($index) || !is_string($signature)) {
                return $unavailable;
            }
            $version = rtrim($version, "\n");
            if (!self::validManifest($manifest, $version)) {
                return $unavailable;
            }
            $keys = self::trustedKeys();
            if ($keys === null) {
                return $unavailable;
            }
            $result = SignedReleaseIndex::verify(
                $index, $signature, $keys, $version, 3, $state['generation'], $state['sha256']
            );
            if (($result['ok'] ?? false) !== true) {
                return $unavailable;
            }
            if ($result['generation'] !== $state['generation']) {
                $next = json_encode([
                    'schema' => 'orm-index-state-v1',
                    'generation' => $result['generation'],
                    'sha256' => $result['indexSha256'],
                ], JSON_UNESCAPED_SLASHES) . "\n";
                if (!self::replaceState($next)) {
                    return $unavailable;
                }
            }
            $result['installedVersion'] = $version;
            if ($verifyMetadata && is_array($result['latestAdvertisedCompatible'])) {
                $metadataUnavailable = [
                    'ok' => false, 'verifiedIndex' => $result,
                    'message' => 'Matching release metadata is missing or could not be verified.',
                ];
                $metadata = self::readProtected(self::ROOT . '/release.metadata', 8192);
                $metadataSignature = self::readProtected(self::ROOT . '/release.sig', 16384);
                if (!is_string($metadata) || !is_string($metadataSignature)) {
                    return $metadataUnavailable;
                }
                $binding = SignedReleaseIndex::verifyCandidateMetadata(
                    $index, $signature, $metadata, $metadataSignature, $keys, $version, 3,
                    $result['generation'], $result['indexSha256']
                );
                if (($binding['ok'] ?? false) !== true) {
                    return $metadataUnavailable;
                }
                $id = self::candidateId($binding);
                if ($id === null) {
                    return $metadataUnavailable;
                }
                $result['metadataBinding'] = $binding;
                $ids = self::candidateInventory();
                $result['candidatePresence'] = $ids === null ? 'unknown'
                    : (in_array($id, $ids, true) ? 'present' : 'absent');
                if ($result['candidatePresence'] === 'present') {
                    $result['candidateId'] = $id;
                }
            }
            return $result;
        } catch (\Throwable $error) {
            return $unavailable;
        } finally {
            if (is_resource($lifecycle)) {
                fclose($lifecycle);
            }
            if (is_resource($lock)) {
                fclose($lock);
            }
        }
    }

    /**
     * Root CLI only. Fetch an index from an explicitly provisioned, pinned
     * HTTPS origin. Nothing is installed, and no web request supplies a URL.
     * @return array{ok:bool,message:string}
     */
    public static function fetchConfiguredIndex(bool $fetchMetadata = false): array
    {
        $failure = ['ok' => false, 'message' => 'Signed index retrieval failed or is not configured.'];
        if (PHP_SAPI !== 'cli' || !function_exists('posix_geteuid') || posix_geteuid() !== 0) {
            return $failure;
        }
        $lock = null;
        try {
            $config = self::readProtected('/etc/orm/release-feed.json', 1024, 0);
            $feed = is_string($config) ? RemoteReleaseFeed::parseConfig($config) : null;
            if ($feed === null) {
                return $failure;
            }
            $lock = self::openProtected(self::ROOT . '/lock', 0);
            if ($lock === null || !RemoteReleaseFeed::tryLock($lock)) {
                return $failure;
            }
            $stateBytes = self::readProtected(self::ROOT . '/state', 256, 0);
            $state = is_string($stateBytes) ? self::parseState($stateBytes) : null;
            $version = self::readProtected(self::PACKAGE . '/VERSION', 128);
            $manifest = self::readProtected(self::PACKAGE . '/install-manifest', 1048576, 0);
            $keys = self::trustedKeys();
            if ($state === null || $version === null || $manifest === null || $keys === null
                || !self::validManifest($manifest, rtrim($version, "\n"))) {
                return $failure;
            }
            $index = RemoteReleaseFeed::fetch($feed, false);
            $signature = RemoteReleaseFeed::fetch($feed, true);
            if ($index === null || $signature === null) {
                return $failure;
            }
            $verified = SignedReleaseIndex::verify(
                $index, $signature, $keys, rtrim($version, "\n"), 3, $state['generation'], $state['sha256']
            );
            if (($verified['ok'] ?? false) !== true) {
                return $failure;
            }
            if (!self::publishVerifiedIndex($verified, $state, $index, $signature, self::replaceProtected(...))) {
                return $failure;
            }
            if ($fetchMetadata) {
                $metadataFailure = ['ok' => false, 'message' => 'The index was accepted, but candidate metadata could not be verified or published. No bundle was staged.'];
                if (!self::retrieveCandidateMetadata($feed, $index, $signature, $keys, rtrim($version, "\n"),
                    $verified, RemoteReleaseFeed::fetchCandidateMetadata(...), self::replaceProtected(...))) {
                    return $metadataFailure;
                }
                return ['ok' => true, 'message' => 'Signed candidate metadata retrieved and verified. No bundle was staged or applied.'];
            }
            return ['ok' => true, 'message' => 'Signed index retrieved and verified. No release was applied.'];
        } catch (\Throwable $error) {
            return $failure;
        } finally {
            if (is_resource($lock)) {
                fclose($lock);
            }
        }
    }

    /**
     * The caller holds the discovery lock and has accepted the index and its
     * generation. The fetcher accepts only the two fixed metadata resources.
     * @param array<string,mixed> $verified
     * @param array<string,string> $keys
     */
    private static function retrieveCandidateMetadata(
        array $feed, string $index, string $signature, array $keys, string $version,
        array $verified, callable $fetch, callable $replace
    ): bool {
        if (($verified['ok'] ?? false) !== true || ($verified['latestAdvertisedCompatible'] ?? null) === null
            || !is_int($verified['generation'] ?? null) || !is_string($verified['indexSha256'] ?? null)) {
            return false;
        }
        $metadata = $fetch($feed, false);
        if (!is_string($metadata)) {
            return false;
        }
        $metadataSignature = $fetch($feed, true);
        if (!is_string($metadataSignature)) {
            return false;
        }
        $binding = SignedReleaseIndex::verifyCandidateMetadata(
            $index, $signature, $metadata, $metadataSignature, $keys, $version, 3,
            $verified['generation'], $verified['indexSha256']
        );
        return self::publishVerifiedMetadata($binding, $metadata, $metadataSignature, $replace);
    }

    /**
     * The caller must hold the discovery lock and supply a verified index.
     * Advance rollback protection before either member of the pair. An
     * interrupted pair is rejected by the normal signature check.
     * @param array<string,mixed> $verified
     * @param array<string,mixed> $state
     */
    private static function publishVerifiedIndex(
        array $verified, array $state, string $index, string $signature, callable $replace
    ): bool {
        if (($verified['ok'] ?? false) !== true) {
            return false;
        }
        if ($verified['generation'] !== $state['generation']) {
            $next = json_encode([
                'schema' => 'orm-index-state-v1',
                'generation' => $verified['generation'],
                'sha256' => $verified['indexSha256'],
            ], JSON_UNESCAPED_SLASHES) . "\n";
            if (!$replace('state', $next)) {
                return false;
            }
        }
        return $replace('release-index.sig', $signature) && $replace('release-index', $index);
    }

    /**
     * The caller holds the discovery lock and has verified both files against
     * the accepted index. A torn pair cannot pass the signed digest checks.
     * @param array<string,mixed> $binding
     */
    private static function publishVerifiedMetadata(
        array $binding, string $metadata, string $signature, callable $replace
    ): bool {
        if (($binding['ok'] ?? false) !== true || ($binding['metadataSignatureVerified'] ?? false) !== true
            || !is_string($binding['metadataSha256'] ?? null) || !is_string($binding['signatureSha256'] ?? null)
            || !hash_equals($binding['metadataSha256'], hash('sha256', $metadata))
            || !hash_equals($binding['signatureSha256'], hash('sha256', $signature))) {
            return false;
        }
        return $replace('release.sig', $signature) && $replace('release.metadata', $metadata);
    }

    /** @return array<string,string>|null */
    private static function trustedKeys(): ?array
    {
        if (!self::protectedDirectory(self::KEYS)) {
            return null;
        }
        $keys = [];
        $entries = new \FilesystemIterator(self::KEYS, \FilesystemIterator::SKIP_DOTS);
        $count = 0;
        foreach ($entries as $entry) {
            if (++$count > 64) {
                return null;
            }
            $name = $entry->getFilename();
            if (!preg_match('/\A([a-z0-9][a-z0-9._-]{0,63})\.pem\z/D', $name, $match)) {
                continue;
            }
            $pem = self::readProtected(self::KEYS . '/' . $name, 16384);
            if ($pem === null) {
                return null;
            }
            $keys[$match[1]] = $pem;
        }
        return $keys;
    }

    /** @return null|array{generation:int,sha256:?string} */
    public static function parseState(string $bytes): ?array
    {
        if (strlen($bytes) > 256) {
            return null;
        }
        $state = json_decode($bytes, true, 4);
        if (!is_array($state) || array_keys($state) !== ['schema', 'generation', 'sha256']
            || $state['schema'] !== 'orm-index-state-v1' || !is_int($state['generation'])
            || $state['generation'] < 0 || $state['generation'] > 999999999
            || ($state['generation'] === 0 && $state['sha256'] !== null)
            || ($state['generation'] > 0 && (!is_string($state['sha256'])
                || !preg_match('/\A[a-f0-9]{64}\z/D', $state['sha256'])))
            || json_encode($state, JSON_UNESCAPED_SLASHES) . "\n" !== $bytes) {
            return null;
        }
        return ['generation' => $state['generation'], 'sha256' => $state['sha256']];
    }

    public static function validManifest(string $bytes, string $version): bool
    {
        if (!str_ends_with($bytes, "\n") || str_contains($bytes, "\r")) {
            return false;
        }
        $lines = explode("\n", substr($bytes, 0, -1));
        if (count($lines) < 3 || $lines[0] !== 'orm-install-manifest-v3' || $lines[1] !== 'version|' . $version) {
            return false;
        }
        $keys = [];
        $targets = [];
        foreach (array_slice($lines, 2) as $line) {
            $fields = explode('|', $line);
            if (count($fields) !== 4 || !preg_match('/\A[a-z_]+\z/D', $fields[0])
                || !in_array($fields[1], ['600', '644', '755'], true)
                || !preg_match('/\A[a-f0-9]{64}\z/D', $fields[2])
                || strlen($fields[3]) > 512 || !preg_match('/\A\/(?:[A-Za-z0-9._@-]+\/)*[A-Za-z0-9._@-]+\z/D', $fields[3])
                || array_intersect(explode('/', $fields[3]), ['.', '..']) !== []
                || isset($keys[$fields[0]]) || isset($targets[$fields[3]])) {
                return false;
            }
            $keys[$fields[0]] = true;
            $targets[$fields[3]] = true;
        }
        return true;
    }

    private static function protectedDirectory(string $path): bool
    {
        while (true) {
            clearstatcache(true, $path);
            $stat = @lstat($path);
            if (!is_array($stat) || ($stat['mode'] & 0170000) !== 0040000
                || $stat['uid'] !== 0 || ($stat['mode'] & 0022) !== 0) {
                return false;
            }
            if ($path === '/') {
                return true;
            }
            $path = dirname($path);
        }
    }

    /** @return resource|null */
    private static function openProtected(string $path, ?int $privateMode = null)
    {
        if (!self::protectedDirectory(dirname($path))) {
            return null;
        }
        clearstatcache(true, $path);
        $before = @lstat($path);
        if (!is_array($before) || ($before['mode'] & 0170000) !== 0100000
            || $before['uid'] !== 0 || $before['nlink'] !== 1 || ($before['mode'] & 0022) !== 0
            || ($privateMode === 0 && ($before['mode'] & 0777) !== 0600)) {
            return null;
        }
        $file = @fopen($path, 'rb');
        if (!is_resource($file)) {
            return null;
        }
        $after = fstat($file);
        if (!is_array($after) || $before['dev'] !== $after['dev'] || $before['ino'] !== $after['ino']) {
            fclose($file);
            return null;
        }
        return $file;
    }

    private static function readProtected(string $path, int $limit, ?int $privateMode = null): ?string
    {
        $file = self::openProtected($path, $privateMode);
        if ($file === null) {
            return null;
        }
        try {
            $bytes = stream_get_contents($file, $limit + 1);
            return is_string($bytes) && strlen($bytes) <= $limit ? $bytes : null;
        } finally {
            fclose($file);
        }
    }

    private static function replaceState(string $bytes): bool
    {
        return self::replaceProtected('state', $bytes);
    }

    private static function replaceProtected(string $name, string $bytes): bool
    {
        if (!in_array($name, ['state', 'release-index', 'release-index.sig', 'release.metadata', 'release.sig'], true)) {
            return false;
        }
        $temporary = @tempnam(self::ROOT, '.state-');
        if (!is_string($temporary)) {
            return false;
        }
        try {
            if (dirname($temporary) !== self::ROOT) {
                return false;
            }
            $file = @fopen($temporary, 'wb');
            if (!is_resource($file)) {
                return false;
            }
            try {
                $written = fwrite($file, $bytes);
                $synced = $written === strlen($bytes) && fflush($file)
                    && function_exists('fsync') && fsync($file);
            } finally {
                fclose($file);
            }
            if (!$synced || !chmod($temporary, 0600) || !rename($temporary, self::ROOT . '/' . $name)) {
                return false;
            }
            $directory = @fopen(self::ROOT, 'rb');
            if (!is_resource($directory)) {
                return false;
            }
            try {
                return fsync($directory);
            } finally {
                fclose($directory);
            }
        } finally {
            if (is_file($temporary)) {
                @unlink($temporary);
            }
        }
    }
}
