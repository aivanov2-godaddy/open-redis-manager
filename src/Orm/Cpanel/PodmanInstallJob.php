<?php
declare(strict_types=1);

namespace Orm\Cpanel;

/** Account-owned queue for fixed cPanel EA Redis/Valkey package installs. */
final class PodmanInstallJob
{
    private const PACKAGES = ['ea-redis62', 'ea-valkey72'];
    private const MAX_JOBS = 8;
    private const MAX_RUNTIME_SECONDS = 1800;
    private const MAX_STARTS_PER_HOUR = 3;
    private const MIN_START_INTERVAL_SECONDS = 30;
    private const QUEUED_STALE_SECONDS = 60;
    private const DIRECTORY = '.orm/podman-installs';
    private const CPANEL_PHP = '/usr/local/cpanel/3rdparty/bin/php';
    private const WORKER = '/usr/local/cpanel/3rdparty/bin/orm-podman-install-worker.php';

    /** @return array{ok:bool,jobId?:string,state?:string,error?:string} */
    public static function submit(string $username, string $package, ?callable $launcher = null): array
    {
        $identity = self::identity($username);
        if ($identity === null || !in_array($package, self::PACKAGES, true)) {
            return ['ok' => false, 'error' => 'unavailable'];
        }
        $policyAllowed = (new BrokerClient())->providerCacheInstallAllowed();
        if ($policyAllowed !== true) {
            return ['ok' => false, 'error' => $policyAllowed === false ? 'provider-policy-denied' : 'provider-policy-unavailable'];
        }
        $inventory = PodmanCacheDiscovery::currentAccountInventory($username);
        if (($inventory['status'] ?? null) !== 'not-installed') {
            return ['ok' => false, 'error' => 'inventory-unknown-or-present'];
        }
        $readiness = PodmanLifecycleManager::inspectSetup($username);
        $backend = $package === 'ea-redis62' ? 'redis' : 'valkey';
        if (($readiness['status'] ?? null) !== 'checked' || ($readiness[$backend] ?? null) !== 'available'
            || !in_array($readiness['host_platform'] ?? null, ['AlmaLinux', 'Rocky Linux', 'Ubuntu'], true)) {
            return ['ok' => false, 'error' => 'not-eligible'];
        }
        $directory = self::directory($identity, true);
        if ($directory === null) {
            return ['ok' => false, 'error' => 'storage-unavailable'];
        }
        $lock = self::acquireQueueLock($directory);
        if (!is_resource($lock)) { return ['ok' => false, 'error' => 'queue-unavailable']; }
        try {
            $files = glob($directory . '/*.json') ?: [];
            if (count($files) > 64) { return ['ok' => false, 'error' => 'history-full']; }
            $history = [];
            foreach ($files as $file) {
                $job = self::read($file, $identity);
                if ($job === null) {
                    return ['ok' => false, 'error' => 'job-active-or-unknown'];
                }
                $job = self::reconcileRecord($job, $file, $identity);
                if (in_array($job['state'], ['queued', 'running', 'unknown'], true)) {
                    return ['ok' => false, 'error' => 'job-active-or-unknown'];
                }
                $history[] = ['path' => $file, 'job' => $job];
            }
            usort($history, static fn (array $a, array $b): int => strcmp($a['job']['createdAt'], $b['job']['createdAt']));
            $nowEpoch = time();
            $recent = array_filter($history, static fn (array $item): bool =>
                $nowEpoch - (int) strtotime($item['job']['createdAt']) < 3600);
            if (count($recent) >= self::MAX_STARTS_PER_HOUR
                || ($history !== [] && $nowEpoch - (int) strtotime($history[array_key_last($history)]['job']['createdAt'])
                    < self::MIN_START_INTERVAL_SECONDS)) {
                return ['ok' => false, 'error' => 'rate-limited'];
            }
            usort($history, static fn (array $a, array $b): int => strcmp($a['job']['updatedAt'], $b['job']['updatedAt']));
            while (count($history) >= self::MAX_JOBS) {
                $oldest = array_shift($history);
                if (!is_array($oldest) || !@unlink($oldest['path'])) {
                    return ['ok' => false, 'error' => 'history-full'];
                }
            }
            $id = bin2hex(random_bytes(16));
            $now = gmdate('Y-m-d\TH:i:s\Z');
            $job = ['schema' => 'orm-podman-install-v1', 'id' => $id, 'username' => $username,
                'uid' => $identity['uid'], 'home' => $identity['home'], 'package' => $package,
                'state' => 'queued', 'createdAt' => $now, 'updatedAt' => $now, 'pid' => null];
            if (!self::write($directory . '/' . $id . '.json', $job)) {
                return ['ok' => false, 'error' => 'queue-unavailable'];
            }
            $launcher ??= [self::class, 'launchWorker'];
            try { $started = $launcher($id); } catch (\Throwable) { $started = false; }
            if ($started !== true) {
                // Keep the durable queued record: launch acknowledgement may be lost after fork.
                return ['ok' => false, 'jobId' => $id, 'state' => 'queued', 'error' => 'launch-unconfirmed'];
            }
            return ['ok' => true, 'jobId' => $id, 'state' => 'queued'];
        } finally {
            flock($lock, LOCK_UN);
            fclose($lock);
        }
    }

    /** @return array{ok:bool,job?:array<string,mixed>,error?:string} */
    public static function status(string $username, string $id): array
    {
        $identity = self::identity($username);
        if ($identity === null || preg_match('/\A[a-f0-9]{32}\z/', $id) !== 1) {
            return ['ok' => false, 'error' => 'unavailable'];
        }
        $directory = self::directory($identity, false);
        $lock = $directory === null ? false : self::acquireQueueLock($directory);
        if (!is_resource($lock)) { return ['ok' => false, 'error' => 'unavailable']; }
        try {
            $path = $directory . '/' . $id . '.json';
            $job = self::read($path, $identity);
            if ($job === null || $job['username'] !== $username) {
                return ['ok' => false, 'error' => 'unavailable'];
            }
            $job = self::reconcileRecord($job, $path, $identity);
            $publicJob = ['id' => $job['id'], 'package' => $job['package'], 'state' => $job['state'],
                'createdAt' => $job['createdAt'], 'updatedAt' => $job['updatedAt']];
            if (is_string($job['error'] ?? null)) { $publicJob['error'] = $job['error']; }
            return ['ok' => true, 'job' => $publicJob];
        } finally {
            flock($lock, LOCK_UN);
            fclose($lock);
        }
    }

    /** CLI worker entry point. */
    public static function run(string $id): int
    {
        if (PHP_SAPI !== 'cli' || preg_match('/\A[a-f0-9]{32}\z/', $id) !== 1
            || !function_exists('posix_geteuid') || !function_exists('posix_getpwuid')) { return 2; }
        $pw = posix_getpwuid(posix_geteuid());
        if (!is_array($pw) || !is_string($pw['name'] ?? null)) { return 2; }
        $identity = self::identity($pw['name']);
        $directory = $identity === null ? null : self::directory($identity, false);
        $path = $directory === null ? '' : $directory . '/' . $id . '.json';
        if ($directory === null) { return 2; }
        $lock = self::acquireQueueLock($directory);
        if (!is_resource($lock)) { return 3; }
        try {
            $job = self::read($path, $identity);
            if ($job === null || $job['state'] !== 'queued' || $job['username'] !== $pw['name']) { return 2; }
            $job['state'] = 'running'; $job['pid'] = getmypid(); $job['updatedAt'] = gmdate('Y-m-d\TH:i:s\Z');
            if (!self::write($path, $job)) { return 2; }
        } finally {
            flock($lock, LOCK_UN);
            fclose($lock);
        }
        $inventory = PodmanCacheDiscovery::currentAccountInventory($pw['name']);
        if (self::packagePresent($inventory, $job['package'])) {
            return self::finish($path, $job, 'succeeded');
        }
        if (($inventory['status'] ?? null) !== 'not-installed') {
            $job['error'] = 'inventory-unavailable';
            return self::finish($path, $job, 'unknown');
        }
        $policyAllowed = (new BrokerClient())->providerCacheInstallAllowed();
        if ($policyAllowed !== true) {
            $job['error'] = $policyAllowed === false ? 'provider-policy-denied' : 'provider-policy-unavailable';
            return self::finish($path, $job, 'failed');
        }
        $inventory = PodmanCacheDiscovery::currentAccountInventory($pw['name']);
        if (self::packagePresent($inventory, $job['package'])) { return self::finish($path, $job, 'succeeded'); }
        if (($inventory['status'] ?? null) !== 'not-installed') {
            $job['error'] = 'inventory-unavailable';
            return self::finish($path, $job, 'unknown');
        }
        $process = @proc_open(['/usr/local/cpanel/scripts/ea-podman', 'install', $job['package']],
            [0 => ['file', '/dev/null', 'r'], 1 => ['file', '/dev/null', 'w'], 2 => ['file', '/dev/null', 'w']],
            $pipes, null, ['HOME' => $identity['home'], 'USER' => $pw['name'], 'LOGNAME' => $pw['name'],
                'PATH' => '/usr/local/bin:/usr/bin:/bin', 'LANG' => 'C', 'LC_ALL' => 'C']);
        if (!is_resource($process)) { $job['error'] = 'install-launch-failed'; return self::finish($path, $job, 'unknown'); }
        $deadline = time() + self::MAX_RUNTIME_SECONDS;
        do {
            $state = proc_get_status($process);
            if (!$state['running']) { $code = $state['exitcode']; break; }
            usleep(250000);
        } while (time() < $deadline);
        if (!isset($code)) {
            @proc_terminate($process, 9); proc_close($process);
            $job['error'] = 'install-timeout';
            return self::finish($path, $job, 'unknown');
        }
        proc_close($process);
        $inventory = PodmanCacheDiscovery::currentAccountInventory($pw['name']);
        if ($code !== 0 || !self::packagePresent($inventory, $job['package'])) { $job['error'] = 'install-failed'; }
        return self::finish($path, $job, ($code === 0 && self::packagePresent($inventory, $job['package'])) ? 'succeeded' : 'failed');
    }

    public static function launchWorker(string $id): bool
    {
        $identity = self::identityFromCurrent();
        if ($identity === null || preg_match('/\A[a-f0-9]{32}\z/', $id) !== 1
            || !is_executable('/usr/bin/setsid')) { return false; }
        if (!is_executable(self::CPANEL_PHP) || !is_file(self::WORKER)) { return false; }
        $process = @proc_open(['/usr/bin/setsid', '--fork', self::CPANEL_PHP, self::WORKER, $id],
            [0 => ['file', '/dev/null', 'r'], 1 => ['file', '/dev/null', 'w'], 2 => ['file', '/dev/null', 'w']],
            $pipes, $identity['home'], ['HOME' => $identity['home'], 'USER' => $identity['username'],
                'LOGNAME' => $identity['username'], 'PATH' => '/usr/local/bin:/usr/bin:/bin', 'LANG' => 'C', 'LC_ALL' => 'C']);
        if (!is_resource($process)) { return false; }
        $status = proc_get_status($process);
        $code = proc_close($process);
        return $code === 0 || (is_array($status) && !$status['running']);
    }

    private static function finish(string $path, array $job, string $state): int
    {
        $job['state'] = $state; $job['updatedAt'] = gmdate('Y-m-d\TH:i:s\Z'); $job['finishedAt'] = $job['updatedAt'];
        return self::write($path, $job) ? 0 : 1;
    }

    /** @return resource|false */
    private static function acquireQueueLock(string $directory, bool $nonBlocking = false)
    {
        $path = $directory . '/queue.lock';
        $handle = @fopen($path, 'c+');
        if (!is_resource($handle)) { return false; }
        $opened = fstat($handle);
        $onDisk = @lstat($path);
        if (!is_array($opened) || !is_array($onDisk)
            || (($opened['mode'] & 0170000) !== 0100000) || (($onDisk['mode'] & 0170000) !== 0100000)
            || $opened['dev'] !== $onDisk['dev'] || $opened['ino'] !== $onDisk['ino']
            || $opened['uid'] !== posix_geteuid() || $onDisk['uid'] !== posix_geteuid()
            || $opened['nlink'] !== 1 || $onDisk['nlink'] !== 1) {
            fclose($handle); return false;
        }
        if (($opened['mode'] & 0777) !== 0600 && !@chmod($path, 0600)) { fclose($handle); return false; }
        $operation = LOCK_EX | ($nonBlocking ? LOCK_NB : 0);
        if (!@flock($handle, $operation)) { fclose($handle); return false; }
        return $handle;
    }

    private static function packagePresent(array $inventory, string $package): bool
    {
        if (($inventory['status'] ?? null) !== 'installed' || !is_array($inventory['caches'] ?? null)) { return false; }
        foreach ($inventory['caches'] as $cache) {
            if (is_array($cache) && is_string($cache['container'] ?? null)
                && str_starts_with($cache['container'], $package . '.')) { return true; }
        }
        return false;
    }

    private static function workerGroupAlive(mixed $pid): ?bool
    {
        if ($pid === null) { return false; }
        if (!is_int($pid) || $pid < 2 || $pid >= 2_147_483_647 || !function_exists('posix_kill')) { return null; }
        if (@posix_kill(-$pid, 0)) { return true; }
        return function_exists('posix_get_last_error') && posix_get_last_error() === 3 ? false : null;
    }

    /** Reconcile an active record only when worker liveness is known to be false. */
    private static function reconcileRecord(array $job, string $path, array $identity): array
    {
        if (!in_array($job['state'] ?? null, ['queued', 'running', 'unknown'], true)) { return $job; }
        $inventory = PodmanCacheDiscovery::currentAccountInventory($identity['username']);
        $workerAlive = self::workerGroupAlive($job['pid'] ?? null);
        $reconciled = self::reconcileState($job, $inventory, $workerAlive, time());
        if ($reconciled !== $job && !self::write($path, $reconciled)) { return $job; }
        return $reconciled;
    }

    /** Pure install-job state transition shared by the status and submit paths. */
    private static function reconcileState(array $job, array $inventory, ?bool $workerAlive, int $nowEpoch): array
    {
        if (!in_array($job['state'] ?? null, ['queued', 'running', 'unknown'], true) || $workerAlive !== false) {
            return $job;
        }
        $package = $job['package'] ?? null;
        if (is_string($package) && self::packagePresent($inventory, $package)) {
            $job['state'] = 'succeeded';
            $job['updatedAt'] = gmdate('Y-m-d\TH:i:s\Z', $nowEpoch);
            $job['finishedAt'] = $job['updatedAt'];
            unset($job['error']);
            return $job;
        }
        $state = $job['state'];
        $staleQueued = $state === 'queued' && ($job['pid'] ?? null) === null
            && is_string($job['createdAt'] ?? null)
            && $nowEpoch - (int) strtotime($job['createdAt']) >= self::QUEUED_STALE_SECONDS;
        if (!$staleQueued && !in_array($state, ['running', 'unknown'], true)) { return $job; }
        $nextState = ($inventory['status'] ?? null) === 'not-installed' ? 'failed' : 'unknown';
        if ($nextState === $state) { return $job; }
        $job['state'] = $nextState;
        $job['updatedAt'] = gmdate('Y-m-d\TH:i:s\Z', $nowEpoch);
        if ($nextState === 'failed') { $job['finishedAt'] = $job['updatedAt']; }
        return $job;
    }

    private static function identity(string $username): ?array
    {
        $identity = self::identityFromCurrent();
        return $identity !== null && $identity['username'] === $username ? $identity : null;
    }

    private static function identityFromCurrent(): ?array
    {
        if (!function_exists('posix_geteuid') || !function_exists('posix_getpwuid')) { return null; }
        $uid = posix_geteuid(); $pw = posix_getpwuid($uid);
        if (!is_array($pw) || !is_string($pw['name'] ?? null) || !is_string($pw['dir'] ?? null)
            || preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $pw['name']) !== 1) { return null; }
        $home = realpath($pw['dir']); $st = is_string($home) ? @lstat($home) : false;
        return is_string($home) && is_array($st) && (($st['mode'] & 0170000) === 0040000) && $st['uid'] === $uid
            ? ['username' => $pw['name'], 'uid' => $uid, 'home' => $home] : null;
    }

    private static function directory(array $identity, bool $create): ?string
    {
        $base = $identity['home'] . '/.orm'; $path = $base . '/podman-installs';
        foreach ([$base, $path] as $dir) {
            $st = @lstat($dir);
            if (!is_array($st) && $create && @mkdir($dir, 0700) && @chmod($dir, 0700)) { $st = @lstat($dir); }
            if (!is_array($st) || (($st['mode'] & 0170000) !== 0040000) || $st['uid'] !== $identity['uid']
                || ($st['mode'] & 0077) !== 0 || realpath($dir) !== $dir) { return null; }
        }
        return $path;
    }

    private static function read(string $path, array $identity): ?array
    {
        $st = @lstat($path);
        if (!is_array($st) || (($st['mode'] & 0170000) !== 0100000) || $st['uid'] !== $identity['uid']
            || $st['nlink'] !== 1 || ($st['mode'] & 0077) !== 0 || $st['size'] > 4096) { return null; }
        $data = @file_get_contents($path); $job = is_string($data) ? json_decode($data, true) : null;
        $name = basename($path);
        $expectedId = preg_match('/\A([a-f0-9]{32})\.json\z/', $name, $match) === 1 ? $match[1] : null;
        $validTimestamp = static fn (mixed $value): bool => is_string($value)
            && preg_match('/\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z/', $value) === 1
            && strtotime($value) !== false && gmdate('Y-m-d\TH:i:s\Z', strtotime($value)) === $value;
        $jobPid = is_array($job) ? ($job['pid'] ?? null) : null;
        $validPid = $jobPid === null || (is_int($jobPid) && $jobPid > 1 && $jobPid < 2_147_483_647);
        $keys = is_array($job) ? array_keys($job) : [];
        sort($keys);
        $requiredKeys = ['createdAt', 'home', 'id', 'package', 'pid', 'schema', 'state', 'uid', 'updatedAt', 'username'];
        $allowedKeysets = [$requiredKeys, [...$requiredKeys, 'error'], [...$requiredKeys, 'finishedAt'],
            [...$requiredKeys, 'error', 'finishedAt']];
        foreach ($allowedKeysets as &$keyset) { sort($keyset); }
        unset($keyset);
        $hasOnlyKnownKeys = in_array($keys, $allowedKeysets, true);
        return is_array($job) && $expectedId !== null && ($job['id'] ?? null) === $expectedId
            && $hasOnlyKnownKeys
            && preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $job['username'] ?? '') === 1
            && $validTimestamp($job['createdAt'] ?? null) && $validTimestamp($job['updatedAt'] ?? null)
            && $validPid
            && ($job['schema'] ?? null) === 'orm-podman-install-v1'
            && ($job['uid'] ?? null) === $identity['uid'] && ($job['home'] ?? null) === $identity['home']
            && in_array($job['package'] ?? null, self::PACKAGES, true)
            && in_array($job['state'] ?? null, ['queued', 'running', 'unknown', 'succeeded', 'failed'], true)
            && (!array_key_exists('error', $job) || in_array($job['error'], ['provider-policy-denied', 'provider-policy-unavailable',
                'install-failed', 'install-timeout', 'inventory-unavailable', 'install-launch-failed'], true))
            && (!array_key_exists('finishedAt', $job) || $validTimestamp($job['finishedAt']))
            ? $job : null;
    }

    private static function write(string $path, array $job): bool
    {
        $tmp = $path . '.' . bin2hex(random_bytes(8)) . '.tmp';
        $json = json_encode($job, JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR) . "\n";
        $handle = @fopen($tmp, 'xb');
        if (!is_resource($handle)) { return false; }
        $written = 0;
        while ($written < strlen($json)) {
            $count = @fwrite($handle, substr($json, $written));
            if (!is_int($count) || $count < 1) { fclose($handle); @unlink($tmp); return false; }
            $written += $count;
        }
        $flushed = @fflush($handle);
        $synced = function_exists('fsync') ? @fsync($handle) : true;
        $opened = fstat($handle);
        fclose($handle);
        if (!$flushed || !$synced || !is_array($opened) || $opened['uid'] !== posix_geteuid()
            || !@chmod($tmp, 0600) || !@rename($tmp, $path)) {
            @unlink($tmp); return false;
        }
        return true;
    }
}
