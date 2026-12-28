<?php
declare(strict_types=1);

namespace Orm\Backend;

use Orm\Security\SessionRequestGuard;

/** Fixed root-only bridge to the separately packaged native-install queue. */
final class NativeInstall
{
    private const HELPER = '/usr/local/cpanel/3rdparty/orm/bin/native_package_cli.py';
    private const ROLLOUT_MARKER = '/etc/orm/native-install-enabled';
    private const ROLLOUT_CONTENT = "orm-native-install-v1\n";

    /** @param array<string,mixed> $server @param array<string,mixed> $request
     *  @param null|callable(list<string>):array{exit_code:int,stdout:string} $runner
     *  @return array{state:string}
     */
    public static function request(string $user, bool $whmAcl, array $server, array $request,
        ?callable $runner = null, ?callable $rolloutCheck = null): array
    {
        $unknown = ['state' => 'running_or_unknown'];
        $action = $request['orm_action'] ?? null;
        $keys = array_keys($request);
        sort($keys);
        $readOnlyStatus = $action === 'native.status' && $keys === ['orm_action']
            && SessionRequestGuard::allowsWhmRead($server);
        if ($user !== 'root' || !$whmAcl || (!$readOnlyStatus && !SessionRequestGuard::allowsMutation($server))) {
            return ['state' => 'denied'];
        }
        $confirmedMutation = in_array($action, ['native.install', 'native.reconcile'], true)
            && $keys === ['native_confirm', 'orm_action']
            && ($request['native_confirm'] ?? null) === '1';
        if (($action === 'native.install' && !$confirmedMutation)
            || ($action === 'native.reconcile' && !$confirmedMutation)
            || ($action === 'native.status' && $keys !== ['orm_action'])
            || !in_array($action, ['native.install', 'native.reconcile', 'native.status'], true)) {
            return ['state' => 'denied'];
        }
        if ($action === 'native.install') {
            try {
                $enabled = $rolloutCheck === null ? self::rolloutEnabled() : $rolloutCheck();
            } catch (\Throwable) {
                $enabled = false;
            }
            if ($enabled !== true) {
                return ['state' => 'unavailable'];
            }
        }
        $timeout = $action === 'native.status' ? '8s' : '25s';
        $argv = ['/usr/bin/timeout', '--signal=KILL', $timeout, '/usr/bin/python3', '-I', '-B', self::HELPER,
            $action === 'native.install' ? 'submit' : ($action === 'native.reconcile' ? 'reconcile' : 'status')];
        try {
            $result = $runner === null ? self::execute($argv) : $runner($argv);
        } catch (\Throwable) {
            return $unknown;
        }
        if (!is_array($result) || ($result['exit_code'] ?? null) !== 0 || !is_string($result['stdout'] ?? null)
            || strlen($result['stdout']) > 256 || !str_ends_with($result['stdout'], "\n")
            || substr_count($result['stdout'], "\n") !== 1) {
            return $unknown;
        }
        $matches = [];
        if (preg_match('/\A\{"state":"([a-z_]+)"\}\n\z/D', $result['stdout'], $matches) !== 1) {
            return $unknown;
        }
        $allowed = $action === 'native.install' ? ['prepared', 'already_installed', 'unavailable', 'running_or_unknown']
            : ['none', 'already_installed', 'prepared', 'running', 'succeeded', 'recovery_required', 'unavailable', 'running_or_unknown'];
        if (!in_array($matches[1], $allowed, true)) {
            return $unknown;
        }
        return ['state' => $matches[1]];
    }

    /** A root-created, root-private marker is the only native-install opt-in. */
    public static function rolloutEnabled(): bool
    {
        if (!function_exists('posix_geteuid') || posix_geteuid() !== 0) {
            return false;
        }
        foreach (['/', '/etc', '/etc/orm'] as $directory) {
            $info = @lstat($directory);
            if (!is_array($info) || ($info['mode'] & 0170000) !== 0040000
                || $info['uid'] !== 0 || ($info['mode'] & 0022) !== 0) {
                return false;
            }
            if ($directory === '/etc/orm' && ($info['mode'] & 07777) !== 0700) {
                return false;
            }
        }
        $before = @lstat(self::ROLLOUT_MARKER);
        if (!is_array($before) || ($before['mode'] & 0170000) !== 0100000
            || $before['uid'] !== 0 || $before['gid'] !== 0 || ($before['mode'] & 07777) !== 0600
            || $before['nlink'] !== 1 || $before['size'] !== strlen(self::ROLLOUT_CONTENT)) {
            return false;
        }
        $stream = @fopen(self::ROLLOUT_MARKER, 'rb');
        if (!is_resource($stream)) {
            return false;
        }
        try {
            $opened = fstat($stream);
            $content = stream_get_contents($stream, strlen(self::ROLLOUT_CONTENT) + 1);
            return is_array($opened) && $opened['dev'] === $before['dev']
                && $opened['ino'] === $before['ino'] && $opened['uid'] === 0 && $opened['gid'] === 0
                && ($opened['mode'] & 0170000) === 0100000 && ($opened['mode'] & 07777) === 0600
                && $opened['nlink'] === 1 && $opened['size'] === strlen(self::ROLLOUT_CONTENT)
                && $content === self::ROLLOUT_CONTENT;
        } finally {
            fclose($stream);
        }
    }

    private static function trustedToolchain(): bool
    {
        if (!function_exists('posix_geteuid') || posix_geteuid() !== 0 || !function_exists('proc_open')) {
            return false;
        }
        foreach (['/', '/usr', '/usr/bin', '/usr/local', '/usr/local/cpanel', '/usr/local/cpanel/3rdparty',
            '/usr/local/cpanel/3rdparty/orm', '/usr/local/cpanel/3rdparty/orm/bin'] as $directory) {
            $s = @lstat($directory);
            if (!is_array($s) || ($s['mode'] & 0170000) !== 0040000 || $s['uid'] !== 0
                || ($s['mode'] & 0022) !== 0) {
                return false;
            }
        }
        if (!self::trustedManifestModules()) {
            return false;
        }
        foreach (['/usr/bin/python3', '/usr/bin/timeout'] as $binary) {
            $resolved = @realpath($binary);
            if (!is_string($resolved) || !str_starts_with($resolved, '/usr/bin/')
                || !self::trustedRegular($resolved) || !is_executable($resolved)) {
                return false;
            }
        }
        return true;
    }

    private static function trustedManifestModules(string $root = '/usr/local/cpanel/3rdparty/orm'): bool
    {
        $manifest = $root . '/install-manifest';
        $stat = @lstat($manifest);
        if (!self::trustedRegular($manifest) || !is_array($stat) || $stat['gid'] !== 0
            || ($stat['mode'] & 07777) !== 0600 || $stat['size'] > 1048576) {
            return false;
        }
        $contents = @file_get_contents($manifest);
        if (!is_string($contents) || strlen($contents) !== $stat['size'] || !str_ends_with($contents, "\n")) {
            return false;
        }
        $lines = explode("\n", $contents);
        array_pop($lines);
        if (array_shift($lines) !== 'orm-install-manifest-v3'
            || preg_match('/\Aversion\|[0-9A-Za-z.+-]+\z/D', (string) array_shift($lines)) !== 1) {
            return false;
        }
        $records = [];
        foreach ($lines as $line) {
            if (preg_match('/\A([a-z_]+)\|([0-7]{3,4})\|([a-f0-9]{64})\|(\/[^|\r\n]+)\z/D', $line, $m) !== 1
                || isset($records[$m[1]])) {
                return false;
            }
            $records[$m[1]] = [$m[2], $m[3], $m[4]];
        }
        $modules = [
            'native_install_cli' => ['native_package_cli.py', '755'],
            'native_install_journal' => ['native_package_journal.py', '644'],
            'native_install_online_worker' => ['native_package_online_worker.py', '644'],
            'native_install_verifier' => ['native_package_verifier.py', '644'],
            'native_install_worker' => ['native_package_worker.py', '644'],
        ];
        foreach ($modules as $key => [$name, $mode]) {
            $path = $root . '/bin/' . $name;
            $file = @lstat($path);
            $record = $records[$key] ?? null;
            if (!self::trustedRegular($path) || !is_array($file) || $file['gid'] !== 0
                || ($file['mode'] & 07777) !== octdec($mode) || $file['size'] > 1048576
                || !is_array($record) || $record[0] !== $mode || $record[2] !== $path) {
                return false;
            }
            $hash = @hash_file('sha256', $path);
            if (!is_string($hash) || !hash_equals($record[1], $hash)) {
                return false;
            }
        }
        return true;
    }

    private static function trustedRegular(string $path): bool
    {
        $s = @lstat($path);
        return is_array($s) && ($s['mode'] & 0170000) === 0100000 && $s['uid'] === 0
            && $s['nlink'] === 1 && ($s['mode'] & 0022) === 0;
    }

    /** @param list<string> $argv @return array{exit_code:int,stdout:string} */
    private static function execute(array $argv): array
    {
        $readOnlyStatus = ($argv[count($argv) - 1] ?? null) === 'status';
        $lock = null;
        if (!$readOnlyStatus) {
            $lockPath = '/run/lock/orm-lifecycle.lock';
            $parent = @lstat('/run/lock');
            if (!is_array($parent) || ($parent['mode'] & 0170000) !== 0040000 || $parent['uid'] !== 0
                || (($parent['mode'] & 0022) !== 0 && ($parent['mode'] & 01000) === 0)) {
                return ['exit_code' => 1, 'stdout' => ''];
            }
            $lock = self::openLifecycleLock($lockPath);
            if (!is_resource($lock) || !flock($lock, LOCK_EX | LOCK_NB)) {
                if (is_resource($lock)) {
                    fclose($lock);
                }
                return ['exit_code' => 1, 'stdout' => ''];
            }
        }
        if (!self::trustedToolchain()) {
            if (is_resource($lock)) {
                fclose($lock);
            }
            return ['exit_code' => 1, 'stdout' => ''];
        }
        $descriptors = [0 => ['file', '/dev/null', 'r'], 1 => ['pipe', 'w'],
            2 => ['file', '/dev/null', 'a']];
        if (is_resource($lock)) {
            $descriptors[3] = $lock;
        }
        $process = @proc_open($argv, $descriptors, $pipes, '/',
            ['PATH' => '/usr/sbin:/usr/bin', 'LC_ALL' => 'C', 'LANG' => 'C']);
        if (!is_resource($process)) {
            if (is_resource($lock)) {
                fclose($lock);
            }
            return ['exit_code' => 1, 'stdout' => ''];
        }
        $stdout = stream_get_contents($pipes[1], 257);
        fclose($pipes[1]);
        $status = proc_close($process);
        if (is_resource($lock)) {
            fclose($lock);
        }
        return ['exit_code' => is_int($status) ? $status : 1, 'stdout' => is_string($stdout) ? $stdout : ''];
    }

    /** @return resource|false */
    private static function openLifecycleLock(string $path)
    {
        $before = @lstat($path);
        if (!is_array($before)) {
            $mask = umask(0077);
            $created = @fopen($path, 'x+');
            umask($mask);
            if (is_resource($created)) {
                $before = @lstat($path);
                $opened = fstat($created);
                if (is_array($before) && is_array($opened) && self::trustedRegular($path)
                    && $opened['dev'] === $before['dev'] && $opened['ino'] === $before['ino']) {
                    return $created;
                }
                fclose($created);
                return false;
            }
            $before = @lstat($path);
        }
        if (!is_array($before) || !self::trustedRegular($path)) {
            return false;
        }
        $openedFile = @fopen($path, 'r+');
        if (!is_resource($openedFile)) {
            return false;
        }
        $opened = fstat($openedFile);
        if (!is_array($opened) || $opened['dev'] !== $before['dev'] || $opened['ino'] !== $before['ino']) {
            fclose($openedFile);
            return false;
        }
        return $openedFile;
    }
}
