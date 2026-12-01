<?php
declare(strict_types=1);

namespace Orm\Cpanel;

/** Root-private, bounded records for post-hook requests needing operator review. */
final class HookRecoveryQueue
{
    private const LIMIT = 256;
    private const MAX_RECORD_BYTES = 512;

    public function __construct(private string $directory = '/var/lib/orm-hook-recovery')
    {
    }

    /** Persist before broker dispatch. A null result does not imply the request ran. */
    public function enqueue(string $action, string $username): ?string
    {
        if (!in_array($action, ['auto_provision', 'account.remove.cleanup'], true)
            || preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $username) !== 1) {
            return null;
        }
        return $this->locked(function ($dir, $lock) use ($action, $username): ?string {
            $entries = $this->readEntries();
            if ($entries === null || count($entries) >= self::LIMIT) {
                return null;
            }
            $id = bin2hex(random_bytes(16));
            $path = $this->directory . '/' . $id . '.json';
            $temporary = $this->directory . '/.' . $id . '.tmp';
            $record = json_encode(['version' => 1, 'id' => $id, 'action' => $action,
                'username' => $username, 'created_at' => time()], JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR);
            if (!$this->mutationSafe($dir, $lock)) return null;
            $oldMask = umask(0077);
            try {
                $file = @fopen($temporary, 'x+b');
            } finally {
                umask($oldMask);
            }
            if (!is_resource($file)) {
                return null;
            }
            $ok = @chmod($temporary, 0600) && $this->safeFile($file, $temporary)
                && fwrite($file, $record) === strlen($record) && fflush($file) && fsync($file)
                && $this->safeFile($file, $temporary);
            if (!$ok || !$this->mutationSafe($dir, $lock) || !@link($temporary, $path)) {
                if ($this->mutationSafe($dir, $lock) && $this->safeFile($file, $temporary)) {
                    @unlink($temporary);
                }
                fclose($file);
                return null;
            }
            // Make the new name durable before removing the old name. On sync
            // failure preserve both links for explicit interrupted recovery.
            if (!$this->mutationSafe($dir, $lock) || !@fsync($dir)) {
                fclose($file);
                return null;
            }
            if (!$this->mutationSafe($dir, $lock) || !@unlink($temporary) || !fclose($file) || !@fsync($dir)) {
                // The record may exist; report uncertainty and leave it for inspection.
                return null;
            }
            return $id;
        });
    }

    /** Complete only after a validated success or an explicit administrator decision. */
    public function complete(string $id): bool
    {
        if (preg_match('/\A[a-f0-9]{32}\z/', $id) !== 1) {
            return false;
        }
        return $this->locked(function ($dir, $lock) use ($id): bool {
            $entries = $this->readEntries();
            if ($entries === null || !isset($entries[$id])) {
                return false;
            }
            $path = $this->directory . '/' . $id . '.json';
            if (!$this->safeRecordMetadata($path)) return false;
            $file = @fopen($path, 'rb');
            if (!is_resource($file) || !$this->safeFile($file, $path)) {
                return false;
            }
            $removed = $this->mutationSafe($dir, $lock) && @unlink($path);
            fclose($file);
            return $removed && fsync($dir);
        }) === true;
    }

    /** @return array<string,array<string,mixed>>|null */
    public function pending(): ?array
    {
        return $this->locked(fn () => $this->readEntries());
    }

    /** Recover only fully formed interrupted writes; no broker request is replayed. */
    public function recoverInterrupted(): bool
    {
        return $this->locked(function ($dir, $lock): bool {
            $names = @scandir($this->directory);
            if (!is_array($names) || count($names) > self::LIMIT * 2 + 3) return false;
            $ids = [];
            $temporary = [];
            foreach ($names as $name) {
                if (in_array($name, ['.', '..', '.lock'], true)) continue;
                if (preg_match('/\A([a-f0-9]{32})\.json\z/', $name, $match) === 1) {
                    $ids[$match[1]] = true;
                } elseif (preg_match('/\A\.([a-f0-9]{32})\.tmp\z/', $name, $match) === 1) {
                    $ids[$match[1]] = true;
                    $temporary[] = $match[1];
                } else return false;
            }
            if (count($ids) > self::LIMIT) return false;
            // Validate the entire bounded inventory before changing any entry.
            foreach (array_keys($ids) as $id) {
                $tmp = $this->directory . '/.' . $id . '.tmp';
                $target = $this->directory . '/' . $id . '.json';
                clearstatcache(true, $tmp);
                clearstatcache(true, $target);
                $tmpStat = @lstat($tmp);
                $targetStat = @lstat($target);
                if (!is_array($tmpStat)) {
                    if ($this->readRecord($target, $id) === null) return false;
                    continue;
                }
                $links = is_array($targetStat) ? 2 : 1;
                if (!$this->safeRecordMetadata($tmp, $links) || (is_array($targetStat)
                    && (!$this->safeRecordMetadata($target, 2) || $targetStat['dev'] !== $tmpStat['dev']
                        || $targetStat['ino'] !== $tmpStat['ino']))
                    || $this->readRecord($tmp, $id, $links) === null) return false;
            }
            foreach ($temporary as $id) {
                $tmp = $this->directory . '/.' . $id . '.tmp';
                $target = $this->directory . '/' . $id . '.json';
                clearstatcache(true, $tmp);
                clearstatcache(true, $target);
                $tmpStat = @lstat($tmp);
                $targetStat = @lstat($target);
                $links = is_array($targetStat) ? 2 : 1;
                if (!$this->safeRecordMetadata($tmp, $links) || (is_array($targetStat)
                    && (!$this->safeRecordMetadata($target, 2) || $targetStat['dev'] !== $tmpStat['dev']
                        || $targetStat['ino'] !== $tmpStat['ino']))) return false;
                $file = @fopen($tmp, 'rb');
                if (!is_resource($file) || !$this->safeFile($file, $tmp, $links)) return false;
                $raw = stream_get_contents($file, self::MAX_RECORD_BYTES + 1);
                $valid = is_string($raw) && $this->decodeRecord($raw, $id) !== null
                    && $this->safeFile($file, $tmp, $links) && @fsync($file);
                if (!$valid) { fclose($file); return false; }
                if (!$this->mutationSafe($dir, $lock)
                    || ($links === 1 && !@link($tmp, $target))) { fclose($file); return false; }
                clearstatcache(true, $tmp);
                clearstatcache(true, $target);
                $afterTmp = @lstat($tmp);
                $afterTarget = @lstat($target);
                if (!is_array($afterTmp) || !is_array($afterTarget) || !$this->safeFile($file, $tmp, 2)
                    || $afterTmp['dev'] !== $afterTarget['dev'] || $afterTmp['ino'] !== $afterTarget['ino']
                    || !$this->mutationSafe($dir, $lock) || !@fsync($dir)
                    || !$this->mutationSafe($dir, $lock) || !@unlink($tmp)) { fclose($file); return false; }
                fclose($file);
                if (!@fsync($dir)) return false;
            }
            return $this->readEntries() !== null && @fsync($dir);
        }) === true;
    }

    /** @return array<string,array<string,mixed>>|null */
    private function readEntries(): ?array
    {
        $names = @scandir($this->directory);
        if (!is_array($names) || count($names) > self::LIMIT + 3) {
            return null;
        }
        $records = [];
        foreach ($names as $name) {
            if (in_array($name, ['.', '..', '.lock'], true)) {
                continue;
            }
            if (preg_match('/\A([a-f0-9]{32})\.json\z/', $name, $match) !== 1) {
                return null;
            }
            $record = $this->readRecord($this->directory . '/' . $name, $match[1]);
            if ($record === null) return null;
            $records[$match[1]] = $record;
        }
        return $records;
    }

    /** @return array<string,mixed>|null */
    private function readRecord(string $path, string $id, int $links = 1): ?array
    {
        if (!$this->safeRecordMetadata($path, $links)) return null;
        $file = @fopen($path, 'rb');
        if (!is_resource($file) || !$this->safeFile($file, $path, $links)) return null;
        $raw = stream_get_contents($file, self::MAX_RECORD_BYTES + 1);
        $valid = $this->safeFile($file, $path, $links);
        fclose($file);
        return $valid && is_string($raw) ? $this->decodeRecord($raw, $id) : null;
    }

    /** @return array<string,mixed>|null */
    private function decodeRecord(string $raw, string $id): ?array
    {
        if (strlen($raw) > self::MAX_RECORD_BYTES) return null;
        try { $record = json_decode($raw, true, 4, JSON_THROW_ON_ERROR); } catch (\Throwable) { return null; }
        if (!is_array($record) || array_keys($record) !== ['version', 'id', 'action', 'username', 'created_at']
            || ($record['version'] ?? null) !== 1 || ($record['id'] ?? null) !== $id
            || !in_array($record['action'] ?? null, ['auto_provision', 'account.remove.cleanup'], true)
            || !is_string($record['username'] ?? null)
            || preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $record['username']) !== 1
            || !is_int($record['created_at'] ?? null) || $record['created_at'] < 1
            || json_encode($record, JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR) !== $raw) return null;
        return $record;
    }

    private function safeRecordMetadata(string $path, int $links = 1): bool
    {
        clearstatcache(true, $path);
        $stat = @lstat($path);
        return is_array($stat) && ($stat['mode'] & 0170000) === 0100000
            && $stat['uid'] === 0 && $stat['nlink'] === $links && ($stat['mode'] & 07777) === 0600
            && $stat['size'] <= self::MAX_RECORD_BYTES;
    }

    private function safeFile($file, string $path, int $links = 1): bool
    {
        clearstatcache(true, $path);
        $opened = fstat($file);
        $current = @lstat($path);
        return is_array($opened) && is_array($current)
            && ($opened['mode'] & 0170000) === 0100000 && ($current['mode'] & 0170000) === 0100000
            && $opened['dev'] === $current['dev'] && $opened['ino'] === $current['ino']
            && $opened['uid'] === 0 && $current['uid'] === 0 && $opened['nlink'] === $links && $current['nlink'] === $links
            && ($opened['mode'] & 07777) === 0600 && ($current['mode'] & 07777) === 0600;
    }

    private function mutationSafe($dir, $lock): bool
    {
        clearstatcache(true, $this->directory);
        $opened = fstat($dir);
        $current = @lstat($this->directory);
        return is_array($opened) && is_array($current)
            && ($opened['mode'] & 0170000) === 0040000 && ($current['mode'] & 0170000) === 0040000
            && $opened['dev'] === $current['dev'] && $opened['ino'] === $current['ino']
            && $opened['uid'] === 0 && $current['uid'] === 0
            && ($opened['mode'] & 07777) === 0700 && ($current['mode'] & 07777) === 0700
            && realpath($this->directory) === $this->directory
            && $this->safeFile($lock, $this->directory . '/.lock');
    }

    private function locked(callable $operation): mixed
    {
        if (PHP_OS_FAMILY !== 'Linux' || !function_exists('posix_geteuid') || posix_geteuid() !== 0
            || !function_exists('fsync') || !$this->safeDirectory()) {
            return null;
        }
        $dir = @fopen($this->directory, 'r');
        $dirStat = is_resource($dir) ? fstat($dir) : false;
        $current = @lstat($this->directory);
        if (!is_resource($dir) || !is_array($dirStat) || !is_array($current)
            || $dirStat['dev'] !== $current['dev'] || $dirStat['ino'] !== $current['ino']) {
            return null;
        }
        $lockPath = $this->directory . '/.lock';
        $lockStat = @lstat($lockPath);
        if (is_array($lockStat) && (($lockStat['mode'] & 0170000) !== 0100000 || is_link($lockPath))) {
            fclose($dir);
            return null;
        }
        $oldMask = umask(0077);
        try {
            $lock = @fopen($lockPath, 'c+b');
        } finally {
            umask($oldMask);
        }
        $acquired = false;
        if (is_resource($lock) && $this->safeFile($lock, $lockPath)) {
            for ($attempt = 0; $attempt < 20; ++$attempt) {
                if (flock($lock, LOCK_EX | LOCK_NB)) { $acquired = true; break; }
                usleep(25_000);
            }
        }
        if (!$acquired) {
            if (is_resource($lock)) fclose($lock);
            fclose($dir);
            return null;
        }
        try {
            if (!$this->mutationSafe($dir, $lock)) return null;
            $result = $operation($dir, $lock);
            $after = @lstat($this->directory);
            if (!$this->safeFile($lock, $lockPath) || !is_array($after)
                || $after['dev'] !== $dirStat['dev'] || $after['ino'] !== $dirStat['ino']) return null;
            return $result;
        } catch (\Throwable) {
            return null;
        } finally {
            flock($lock, LOCK_UN);
            fclose($lock);
            fclose($dir);
        }
    }

    private function safeDirectory(): bool
    {
        if (!str_starts_with($this->directory, '/') || str_contains($this->directory, "\0")
            || str_contains($this->directory, '//') || preg_match('~(?:^|/)\.{1,2}(?:/|$)~', $this->directory)) {
            return false;
        }
        $parent = dirname($this->directory);
        if (realpath($parent) !== $parent) return false;
        $prefix = '';
        foreach (explode('/', trim($parent, '/')) as $part) {
            $prefix .= '/' . $part;
            $stat = @lstat($prefix);
            if (!is_array($stat) || ($stat['mode'] & 0170000) !== 0040000 || $stat['uid'] !== 0
                || (($stat['mode'] & 0022) !== 0 && ($stat['mode'] & 01000) === 0)) return false;
        }
        clearstatcache(true, $this->directory);
        if (!file_exists($this->directory) && !is_link($this->directory)) {
            $oldMask = umask(0077);
            try { @mkdir($this->directory, 0700); } finally { umask($oldMask); }
            $parentHandle = @fopen($parent, 'r');
            if (!is_resource($parentHandle) || !fsync($parentHandle)) return false;
            fclose($parentHandle);
        }
        $stat = @lstat($this->directory);
        return is_array($stat) && ($stat['mode'] & 0170000) === 0040000 && $stat['uid'] === 0
            && ($stat['mode'] & 07777) === 0700 && realpath($this->directory) === $this->directory;
    }
}
