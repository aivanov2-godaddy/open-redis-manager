<?php
declare(strict_types=1);

namespace Orm\Security;

/** Reads bounded structured ORM audit sources and returns normalized fields only. */
final class WhmAuditLog
{
    private const MAX_RANGE_SECONDS = 604800;
    private const MAX_SOURCE_LINES = 1001;
    private const MAX_SOURCE_BYTES = 1048576;
    private const MAX_RECORDS = 1000;
    private const COMMAND_TIMEOUT_SECONDS = 3;
    private const JOURNAL_IDENTIFIERS = ['orm-broker', 'orm-whm'];
    private const IDENTIFIERS = ['orm-broker', 'orm-whm', 'orm-updater'];
    private const UPDATE_AUDIT_PATH = '/var/cpanel/orm/updates/update-audit.jsonl';
    private const LIMITATIONS = [
        'Only retained records from the two named ORM journald identifiers and the protected updater audit file are read.',
        'Only recognized fixed-format events are returned; unrecognized rows are counted and omitted.',
        'The viewer does not include cPanel EA Podman commands or all host activity.',
        'Journal retention, forwarding, and persistence are controlled by the host.',
        'Updater outcomes are available only while the protected file is present and within the 1 MiB read limit.',
        'Redis keys, values, passwords, raw log messages, command output, host paths, release versions, and artifact digests are not exported.',
    ];
    private const ACTIONS = [
        'start', 'stop', 'restart', 'backup.create', 'backup.restore', 'migration.to-valkey', 'migration.preflight',
        'instance.provision', 'instance.configure', 'instance.start', 'instance.stop', 'instance.restart', 'auto_provision', 'account.remove.cleanup',
        'diagnostics.read', 'cli.execute', 'diagnostics.ping', 'diagnostics.info_server', 'diagnostics.info_memory',
        'diagnostics.info_clients', 'diagnostics.info_stats', 'diagnostics.info_commandstats', 'diagnostics.slowlog', 'diagnostics.dbsize', 'diagnostics.export',
        'maintenance.scan', 'recovery.scan', 'recovery.start', 'recovery.config_rebuild', 'recovery.config_reset', 'recovery.ownership_fix', 'auth.enable', 'auth.rotate', 'auth.disable',
        'provider.default', 'provider.package.save', 'provider.package.remove',
        'provider.reseller.save', 'provider.reseller.remove', 'provider.branding.save',
        'backend.select', 'provider.events.configure', 'policy.violation', 'security.report', 'security.thresholds.update',
        'update.discovery', 'update.preview', 'update.apply', 'update.status.reconcile',
    ];

    /** @var null|\Closure(string,int,int,int):array{status:string,lines?:list<string>} */
    private ?\Closure $runner;

    /** Test seam accepts captured journal or updater JSON lines; production reads fixed sources. */
    public function __construct(?callable $runner = null)
    {
        $this->runner = $runner === null ? null : \Closure::fromCallable($runner);
    }

    /** @param array{account?:string,action?:string,result?:string} $filters
     *  @return array<string,mixed>
     */
    public function read(int $fromTimestamp, int $toTimestamp, array $filters = []): array
    {
        $normalizedFilters = self::normalizeFilters($filters);
        if ($fromTimestamp < 0 || $toTimestamp < $fromTimestamp
            || ($toTimestamp - $fromTimestamp) >= self::MAX_RANGE_SECONDS
            || $normalizedFilters === null) {
            return ['success' => false, 'error' => 'invalid_filter', 'records' => [], 'sources' => [], 'partial' => true];
        }

        $records = [];
        $sources = [];
        $partial = false;
        foreach (self::identifiersForFilters($normalizedFilters) as $identifier) {
            $capture = $this->capture($identifier, $fromTimestamp, $toTimestamp);
            $lines = is_array($capture['lines'] ?? null) ? $capture['lines'] : [];
            $truncated = ($capture['status'] ?? null) === 'truncated' || count($lines) >= self::MAX_SOURCE_LINES;
            $unrecognized = 0;
            $parsedCount = 0;
            foreach (array_slice($lines, 0, self::MAX_SOURCE_LINES - 1) as $line) {
                if (!is_string($line)) {
                    ++$unrecognized;
                    continue;
                }
                $eventRow = $identifier === 'orm-updater'
                    ? self::decodeUpdaterLine($line)
                    : self::decodeJournalLine($line, $identifier);
                if ($eventRow === null) {
                    ++$unrecognized;
                    continue;
                }
                $event = $identifier === 'orm-updater'
                    ? $eventRow['event']
                    : self::parseEvent($identifier, $eventRow['message']);
                if ($event === null) {
                    ++$unrecognized;
                    continue;
                }
                ++$parsedCount;
                if ($eventRow['timestamp'] < $fromTimestamp || $eventRow['timestamp'] > $toTimestamp
                    || !self::matchesFilters($event, $normalizedFilters)) {
                    continue;
                }
                $records[] = [
                    'timestamp_utc' => gmdate('Y-m-d\TH:i:s\Z', $eventRow['timestamp']),
                    'timestamp' => $eventRow['timestamp'],
                    'source' => $identifier,
                    'actor' => $event['actor'],
                    'account' => $event['account'],
                    'action' => $event['action'],
                    'result' => $event['result'],
                    'state' => $event['state'],
                ];
            }
            $captureStatus = $capture['status'] ?? 'unavailable';
            $sourcePartial = $captureStatus !== 'ok' || $truncated || $unrecognized > 0;
            $partial = $partial || $sourcePartial;
            $sources[] = [
                'identifier' => $identifier,
                'status' => $captureStatus === 'ok' && !$truncated && $unrecognized === 0 ? 'complete'
                    : ($captureStatus === 'ok' ? 'partial' : 'unavailable'),
                'parsed_events' => $parsedCount,
                'unrecognized_rows' => $unrecognized,
                'truncated' => $truncated,
                'reason' => $captureStatus === 'ok' ? null : self::sourceReason($captureStatus, $identifier),
            ];
        }

        usort($records, static fn (array $left, array $right): int => $right['timestamp'] <=> $left['timestamp']);
        $truncated = count($records) > self::MAX_RECORDS;
        if ($truncated) {
            $records = array_slice($records, 0, self::MAX_RECORDS);
            $partial = true;
        }
        foreach ($records as &$record) {
            unset($record['timestamp']);
        }
        unset($record);

        return [
            'success' => true,
            'generated_at_utc' => gmdate('c'),
            'range' => ['from_utc' => gmdate('c', $fromTimestamp), 'to_utc' => gmdate('c', $toTimestamp)],
            'filters' => $normalizedFilters,
            'record_count' => count($records),
            'records_truncated' => $truncated,
            'partial' => $partial,
            'sources' => $sources,
            'records' => $records,
            'limitations' => self::LIMITATIONS,
        ];
    }

    /** @return array<string,mixed>|null */
    public static function normalizeFilters(array $filters): ?array
    {
        $allowedKeys = ['account', 'action', 'result'];
        foreach (array_keys($filters) as $key) {
            if (!in_array($key, $allowedKeys, true)) {
                return null;
            }
        }
        $account = $filters['account'] ?? '';
        $action = $filters['action'] ?? '';
        $result = $filters['result'] ?? '';
        if (!is_string($account) || ($account !== '' && $account !== 'global'
                && preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $account) !== 1)
            || !is_string($action) || ($action !== '' && !in_array($action, self::ACTIONS, true))
            || !is_string($result) || ($result !== '' && preg_match('/\A[a-z][a-z0-9_-]{0,47}\z/', $result) !== 1)) {
            return null;
        }
        return ['account' => $account, 'action' => $action, 'result' => $result];
    }

    /** @param array<string,mixed> $result */
    public static function toJson(array $result): ?string
    {
        if (($result['success'] ?? null) !== true || !is_array($result['records'] ?? null)
            || !is_array($result['sources'] ?? null) || !is_array($result['range'] ?? null)
            || !is_array($result['filters'] ?? null) || !is_array($result['limitations'] ?? null)
            || !is_string($result['generated_at_utc'] ?? null)
            || preg_match('/\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\+00:00|Z)\z/', $result['generated_at_utc']) !== 1
            || !is_bool($result['partial'] ?? null) || !is_bool($result['records_truncated'] ?? null)
            || !is_int($result['record_count'] ?? null) || $result['record_count'] !== count($result['records'])
            || count($result['records']) > self::MAX_RECORDS
            || self::normalizeFilters($result['filters']) !== $result['filters']) {
            return null;
        }
        $range = $result['range'];
        if (!is_string($range['from_utc'] ?? null) || !is_string($range['to_utc'] ?? null)
            || preg_match('/\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\+00:00\z/', $range['from_utc']) !== 1
            || preg_match('/\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\+00:00\z/', $range['to_utc']) !== 1) {
            return null;
        }
        $records = [];
        foreach ($result['records'] as $record) {
            if (!is_array($record) || !is_string($record['timestamp_utc'] ?? null)
                || preg_match('/\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z/', $record['timestamp_utc']) !== 1
                || !in_array($record['source'] ?? null, self::IDENTIFIERS, true)
                || !is_string($record['actor'] ?? null) || preg_match('/\A(?:[0-9]{1,10}|unknown)\z/', $record['actor']) !== 1
                || !is_string($record['account'] ?? null) || preg_match('/\A(?:[a-zA-Z0-9_-]{1,16}|global|invalid)\z/', $record['account']) !== 1
                || !is_string($record['action'] ?? null) || !in_array($record['action'], self::ACTIONS, true)
                || !is_string($record['result'] ?? null) || preg_match('/\A[a-z][a-z0-9_-]{0,47}\z/', $record['result']) !== 1
                || !is_string($record['state'] ?? null) || preg_match('/\A[a-z][a-z0-9_, -]{0,95}\z/', $record['state']) !== 1) {
                return null;
            }
            $records[] = [
                'timestamp_utc' => $record['timestamp_utc'], 'source' => $record['source'],
                'actor' => $record['actor'], 'account' => $record['account'], 'action' => $record['action'],
                'result' => $record['result'], 'state' => $record['state'],
            ];
        }
        $sources = [];
        foreach ($result['sources'] as $source) {
            if (!is_array($source) || !in_array($source['identifier'] ?? null, self::IDENTIFIERS, true)
                || !in_array($source['status'] ?? null, ['complete', 'partial', 'unavailable'], true)
                || !is_int($source['parsed_events'] ?? null) || $source['parsed_events'] < 0
                || !is_int($source['unrecognized_rows'] ?? null) || $source['unrecognized_rows'] < 0
                || !is_bool($source['truncated'] ?? null)
                || !in_array($source['reason'] ?? null, [null, 'journal query timed out', 'journal output reached a safety limit', 'journal source is unavailable', 'updater audit file reached a safety limit', 'updater audit file is unavailable'], true)) {
                return null;
            }
            $sources[] = [
                'identifier' => $source['identifier'], 'status' => $source['status'],
                'parsed_events' => $source['parsed_events'], 'unrecognized_rows' => $source['unrecognized_rows'],
                'truncated' => $source['truncated'], 'reason' => $source['reason'],
            ];
        }
        $expectedIdentifiers = self::identifiersForFilters($result['filters']);
        if (count($sources) !== count($expectedIdentifiers)
            || array_column($sources, 'identifier') !== $expectedIdentifiers) {
            return null;
        }
        $export = [
            'schema_version' => 1,
            'generated_at_utc' => $result['generated_at_utc'],
            'range' => ['from_utc' => $range['from_utc'], 'to_utc' => $range['to_utc']],
            'filters' => $result['filters'],
            'record_count' => $result['record_count'],
            'records_truncated' => $result['records_truncated'],
            'partial' => $result['partial'],
            'sources' => $sources,
            'records' => $records,
            'limitations' => self::LIMITATIONS,
        ];
        try {
            return json_encode($export, JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR) . "\n";
        } catch (\Throwable) {
            return null;
        }
    }

    /** @return array{status:string,lines:list<string>} */
    private function capture(string $identifier, int $fromTimestamp, int $toTimestamp): array
    {
        if ($this->runner !== null) {
            try {
                $result = ($this->runner)($identifier, $fromTimestamp, $toTimestamp, self::MAX_SOURCE_LINES);
            } catch (\Throwable) {
                return ['status' => 'unavailable', 'lines' => []];
            }
            if (!is_array($result) || !in_array($result['status'] ?? null, ['ok', 'unavailable', 'timed_out', 'truncated'], true)
                || !is_array($result['lines'] ?? null) || !array_is_list($result['lines'])) {
                return ['status' => 'unavailable', 'lines' => []];
            }
            $lines = $identifier === 'orm-updater'
                ? array_slice($result['lines'], -(self::MAX_SOURCE_LINES))
                : array_slice($result['lines'], 0, self::MAX_SOURCE_LINES);
            return ['status' => $result['status'], 'lines' => $lines];
        }
        if ($identifier === 'orm-updater') {
            return self::runUpdaterAuditFile();
        }
        return self::runJournalctl($identifier, $fromTimestamp, $toTimestamp);
    }

    /** @return array{status:string,lines:list<string>} */
    private static function runUpdaterAuditFile(): array
    {
        return self::readProtectedJsonlFile(self::UPDATE_AUDIT_PATH, [
            '/' => null,
            '/var' => null,
            '/var/cpanel' => null,
            '/var/cpanel/orm' => 0711,
            '/var/cpanel/orm/updates' => 0700,
        ], 0);
    }

    /** @param array<string,int|null> $requiredDirectories @return array{status:string,lines:list<string>} */
    private static function readProtectedJsonlFile(string $path, array $requiredDirectories, int $ownerUid): array
    {
        if (!self::safeUpdaterAuditDirectories($requiredDirectories, $ownerUid)) {
            return ['status' => 'unavailable', 'lines' => []];
        }
        clearstatcache(true, $path);
        $before = @lstat($path);
        if (!is_array($before) || (($before['mode'] & 0170000) !== 0100000)
            || $before['uid'] !== $ownerUid || $before['nlink'] !== 1 || ($before['mode'] & 0777) !== 0600
            || $before['size'] < 0) {
            return ['status' => 'unavailable', 'lines' => []];
        }
        $handle = @fopen($path, 'rb');
        if (!is_resource($handle) || !@flock($handle, LOCK_SH)) {
            if (is_resource($handle)) {
                fclose($handle);
            }
            return ['status' => 'unavailable', 'lines' => []];
        }
        $opened = fstat($handle);
        clearstatcache(true, $path);
        $after = @lstat($path);
        if (!is_array($opened) || !is_array($after)
            || (($opened['mode'] & 0170000) !== 0100000) || $opened['uid'] !== $ownerUid
            || $opened['nlink'] !== 1 || ($opened['mode'] & 0777) !== 0600
            || $opened['dev'] !== $before['dev'] || $opened['ino'] !== $before['ino']
            || $after['dev'] !== $opened['dev'] || $after['ino'] !== $opened['ino']) {
            flock($handle, LOCK_UN);
            fclose($handle);
            return ['status' => 'unavailable', 'lines' => []];
        }
        if ($opened['size'] > self::MAX_SOURCE_BYTES) {
            flock($handle, LOCK_UN);
            fclose($handle);
            return ['status' => 'truncated', 'lines' => []];
        }
        $content = stream_get_contents($handle, self::MAX_SOURCE_BYTES + 1);
        flock($handle, LOCK_UN);
        fclose($handle);
        if (!is_string($content)) {
            return ['status' => 'unavailable', 'lines' => []];
        }
        if (strlen($content) > self::MAX_SOURCE_BYTES) {
            return ['status' => 'truncated', 'lines' => []];
        }
        $status = 'ok';
        $lines = preg_split('/\r?\n/', trim($content), -1, PREG_SPLIT_NO_EMPTY);
        $lines = is_array($lines) ? $lines : [];
        if (count($lines) >= self::MAX_SOURCE_LINES) {
            $status = 'truncated';
            $lines = array_slice($lines, -(self::MAX_SOURCE_LINES - 1));
        }
        return ['status' => $status, 'lines' => $lines];
    }

    /** @param array<string,int|null> $requiredDirectories */
    private static function safeUpdaterAuditDirectories(array $requiredDirectories, int $ownerUid): bool
    {
        foreach ($requiredDirectories as $directory => $requiredMode) {
            clearstatcache(true, $directory);
            $stat = @lstat($directory);
            if (!is_array($stat) || (($stat['mode'] & 0170000) !== 0040000)
                || $stat['uid'] !== $ownerUid || (($stat['mode'] & 0022) !== 0)) {
                return false;
            }
            if ($requiredMode !== null && ($stat['mode'] & 0777) !== $requiredMode) {
                return false;
            }
        }
        return true;
    }

    /** @param array{account:string,action:string,result:string} $filters @return list<string> */
    private static function identifiersForFilters(array $filters): array
    {
        $updaterRelevant = ($filters['account'] === '' || $filters['account'] === 'global')
            && ($filters['action'] === '' || $filters['action'] === 'update.apply');
        return $updaterRelevant
            ? self::IDENTIFIERS : self::JOURNAL_IDENTIFIERS;
    }

    /** @return array{timestamp:int,event:array{actor:string,account:string,action:string,result:string,state:string}}|null */
    private static function decodeUpdaterLine(string $line): ?array
    {
        if (strlen($line) > 8192) {
            return null;
        }
        try {
            $row = json_decode($line, true, 12, JSON_THROW_ON_ERROR);
        } catch (\Throwable) {
            return null;
        }
        if (!is_array($row) || ($row['actor'] ?? null) !== 'root' || ($row['event'] ?? null) !== 'release.update'
            || !is_string($row['timestamp'] ?? null)
            || preg_match('/\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z/', $row['timestamp']) !== 1
            || !is_string($row['fromVersion'] ?? null) || strlen($row['fromVersion']) > 128
            || preg_match('/\A[0-9A-Za-z.+-]+\z/', $row['fromVersion']) !== 1
            || !is_string($row['toVersion'] ?? null) || strlen($row['toVersion']) > 128
            || preg_match('/\A[0-9A-Za-z.+-]+\z/', $row['toVersion']) !== 1
            || !is_string($row['artifactSha256'] ?? null)
            || preg_match('/\A[a-f0-9]{64}\z/', $row['artifactSha256']) !== 1
            || !in_array($row['outcome'] ?? null, ['success', 'rejected', 'rolled_back', 'recovery_required'], true)
            || (isset($row['transactionId']) && (!is_string($row['transactionId'])
                || preg_match('/\Atransaction\.[A-Za-z0-9]{1,64}\z/', $row['transactionId']) !== 1))) {
            return null;
        }
        $allowedKeys = ['actor', 'artifactSha256', 'event', 'fromVersion', 'outcome', 'timestamp', 'toVersion'];
        if (isset($row['transactionId'])) {
            $allowedKeys[] = 'transactionId';
        }
        $keys = array_keys($row);
        sort($keys);
        sort($allowedKeys);
        if ($keys !== $allowedKeys) {
            return null;
        }
        $date = \DateTimeImmutable::createFromFormat('!Y-m-d\\TH:i:s\\Z', $row['timestamp'], new \DateTimeZone('UTC'));
        $errors = \DateTimeImmutable::getLastErrors();
        if (!$date instanceof \DateTimeImmutable || (is_array($errors) && ($errors['warning_count'] > 0 || $errors['error_count'] > 0))
            || $date->format('Y-m-d\\TH:i:s\\Z') !== $row['timestamp']) {
            return null;
        }
        $eventState = match ($row['outcome']) {
            'success' => ['success', 'succeeded'],
            'rejected' => ['failure', 'rejected'],
            'rolled_back' => ['failure', 'rolled_back'],
            'recovery_required' => ['failure', 'recovery_required'],
        };
        return [
            'timestamp' => $date->getTimestamp(),
            'event' => [
                'actor' => '0', 'account' => 'global', 'action' => 'update.apply',
                'result' => $eventState[0], 'state' => $eventState[1],
            ],
        ];
    }

    /** @return array{status:string,lines:list<string>} */
    private static function runJournalctl(string $identifier, int $fromTimestamp, int $toTimestamp): array
    {
        if (!in_array($identifier, self::JOURNAL_IDENTIFIERS, true) || !function_exists('proc_open')
            || !is_executable('/usr/bin/journalctl')) {
            return ['status' => 'unavailable', 'lines' => []];
        }
        $command = [
            '/usr/bin/journalctl', '--quiet', '--no-pager', '--output=json', '--facility=authpriv',
            '--identifier=' . $identifier, '--since=@' . $fromTimestamp, '--until=@' . $toTimestamp,
            '--lines=' . self::MAX_SOURCE_LINES,
        ];
        $pipes = [];
        $process = @proc_open($command, [0 => ['pipe', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']], $pipes, null, ['LANG' => 'C', 'LC_ALL' => 'C']);
        if (!is_resource($process) || count($pipes) !== 3) {
            return ['status' => 'unavailable', 'lines' => []];
        }
        fclose($pipes[0]);
        stream_set_blocking($pipes[1], false);
        stream_set_blocking($pipes[2], false);
        $stdout = '';
        $status = 'ok';
        $deadline = microtime(true) + self::COMMAND_TIMEOUT_SECONDS;
        $exitCode = null;
        do {
            $processState = proc_get_status($process);
            if (!$processState['running']) {
                $exitCode = $processState['exitcode'];
            }
            $read = [];
            if (!feof($pipes[1])) {
                $read[] = $pipes[1];
            }
            if (!feof($pipes[2])) {
                $read[] = $pipes[2];
            }
            if ($read !== []) {
                $write = null;
                $except = null;
                @stream_select($read, $write, $except, 0, 100000);
                foreach ($read as $stream) {
                    $chunk = fread($stream, 8192);
                    if (!is_string($chunk) || $chunk === '') {
                        continue;
                    }
                    if ($stream === $pipes[1]) {
                        $stdout .= $chunk;
                        if (strlen($stdout) > self::MAX_SOURCE_BYTES) {
                            $status = 'truncated';
                        }
                    }
                }
            }
            if ($status === 'truncated') {
                proc_terminate($process);
                break;
            }
            if (microtime(true) >= $deadline) {
                $status = 'timed_out';
                proc_terminate($process);
                break;
            }
        } while ($processState['running'] || !feof($pipes[1]) || !feof($pipes[2]));
        foreach ([1, 2] as $descriptor) {
            fclose($pipes[$descriptor]);
        }
        $closedCode = proc_close($process);
        if ($status === 'ok' && $exitCode !== 0 && $closedCode !== 0) {
            return ['status' => 'unavailable', 'lines' => []];
        }
        $lines = preg_split('/\r?\n/', trim($stdout), -1, PREG_SPLIT_NO_EMPTY);
        $lines = is_array($lines) ? array_slice($lines, 0, self::MAX_SOURCE_LINES) : [];
        if ($status === 'ok' && count($lines) >= self::MAX_SOURCE_LINES) {
            $status = 'truncated';
        }
        return ['status' => $status, 'lines' => $lines];
    }

    /** @return array{timestamp:int,message:string}|null */
    private static function decodeJournalLine(string $line, string $identifier): ?array
    {
        if (strlen($line) > self::MAX_SOURCE_BYTES) {
            return null;
        }
        try {
            $row = json_decode($line, true, 8, JSON_THROW_ON_ERROR);
        } catch (\Throwable) {
            return null;
        }
        if (!is_array($row) || ($row['SYSLOG_IDENTIFIER'] ?? null) !== $identifier
            || !is_string($row['MESSAGE'] ?? null)
            || (str_starts_with($row['MESSAGE'], 'account_hook ') && ($row['_UID'] ?? null) !== '0')
            || !is_string($row['__REALTIME_TIMESTAMP'] ?? null)
            || preg_match('/\A[0-9]{1,20}\z/', $row['__REALTIME_TIMESTAMP']) !== 1) {
            return null;
        }
        $microseconds = (int) $row['__REALTIME_TIMESTAMP'];
        if ($microseconds <= 0) {
            return null;
        }
        return ['timestamp' => intdiv($microseconds, 1_000_000), 'message' => $row['MESSAGE']];
    }

    /** @return array{actor:string,account:string,action:string,result:string,state:string}|null */
    private static function parseEvent(string $identifier, string $message): ?array
    {
        $actor = '(?<actor>(?:[0-9]{1,10}|unknown))';
        $account = '(?<account>(?:[a-zA-Z0-9_-]{1,16}|global|invalid))';
        $action = '(?<action>[a-z][a-z0-9_.-]{0,39})';
        $result = '(?<result>[a-z][a-z0-9_-]{0,47})';
        $state = '(?<state>[a-z][a-z0-9_-]{0,47})';
        if ($identifier === 'orm-broker') {
            $patterns = [
                '/\Afleet_operation actor_uid=' . $actor . ' account=' . $account . ' action=' . $action . ' result=' . $result . ' state=' . $state . '\z/',
                '/\Aaccount_auth actor_uid=' . $actor . ' account=' . $account . ' action=(?<action>auth\.(?:enable|rotate|disable)) result=' . $result . ' state=' . $state . '\z/',
                '/\Aaccount_operation actor_uid=' . $actor . ' account=' . $account
                    . ' action=(?<action>instance\.(?:provision|configure|start|stop|restart)|backup\.create) result=(?<result>success|failure) state=(?<state>running|stopped|starting|stopping|failed|unavailable|not_configured)\z/',
                '/\Abackup_restore actor_uid=' . $actor . ' account=' . $account
                    . ' backup=(?:snapshot-[0-9]{10}-[a-f0-9]{8}\.rdb|invalid) safety=(?:snapshot-[0-9]{10}-[a-f0-9]{8}\.rdb|none) result=' . $result . ' state=' . $state . '\z/',
                '/\Aprovider_policy actor_uid=' . $actor . ' account=' . $account . ' action=(?<action>policy\.violation) result=(?<result>report-only|warn|enforce) state=(?<state>(?:package_disabled|memory_limit_exceeded|client_limit_exceeded|reseller_usage_unavailable|reseller_instance_quota_exceeded|reseller_memory_quota_exceeded)(?:,(?:package_disabled|memory_limit_exceeded|client_limit_exceeded|reseller_usage_unavailable|reseller_instance_quota_exceeded|reseller_memory_quota_exceeded))*)\z/',
            ];
        } else {
            $patterns = [
                '/\Aaccount_hook actor_uid=0 account=global action=(?<action>auto_provision|account\.remove\.cleanup) result=(?<result>unknown|failure) state=(?<state>delivery_unconfirmed|outcome_unconfirmed|audit_unconfirmed|broker_rejected|recovery_unavailable|recovery_completion_unconfirmed)\z/',
                '/\Aprovider_policy actor_uid=0 account=global action=(?<action>provider\.(?:default|package\.save|package\.remove|reseller\.save|reseller\.remove|branding\.save)) result=(?<result>success) state=(?<state>updated)\z/',
                '/\Abackend_policy actor_uid=0 account=global action=(?<action>backend\.select) result=(?<result>success|failure) state=(?<state>redis|valkey|unavailable)\z/',
                '/\Aprovider_events actor_uid=0 account=global action=(?<action>provider\.events\.configure) result=(?<result>success|failure) state=(?<state>(?:enabled|disabled)(?:,key_rotated)?|rejected)\z/',
                '/\Asecurity_report actor_uid=0 account=global action=(?<action>security\.report) result=(?<result>success) state=(?<state>generated)\z/',
                '/\Asecurity_report_policy actor_uid=0 account=global action=(?<action>security\.thresholds\.update) result=(?<result>success|failure) state=(?<state>updated|rejected)\z/',
                '/\Aupdate_operation actor_uid=0 account=global action=(?<action>update\.(?:discovery|preview|apply|status\.reconcile)) result=(?<result>success|failure) state=(?<state>verified|queued|rejected|interrupted|recovery_required|succeeded|failed)\z/',
            ];
        }
        foreach ($patterns as $pattern) {
            if (preg_match($pattern, $message, $matches) !== 1) {
                continue;
            }
            $event = [
                'actor' => $matches['actor'] ?? '0',
                'account' => $matches['account'] ?? 'global',
                'action' => $matches['action'] ?? (str_starts_with($message, 'backup_restore ') ? 'backup.restore' : ''),
                'result' => $matches['result'] ?? '',
                'state' => $matches['state'] ?? '',
            ];
            if (!in_array($event['action'], self::ACTIONS, true)
                || preg_match('/\A[a-z][a-z0-9_-]{0,47}\z/', $event['result']) !== 1
                || preg_match('/\A[a-z][a-z0-9_, -]{0,95}\z/', $event['state']) !== 1) {
                return null;
            }
            if ((str_starts_with($message, 'account_hook ') && (($event['state'] === 'broker_rejected') !== ($event['result'] === 'failure')))
                || (in_array($event['action'], ['update.discovery', 'update.preview'], true) && !in_array([$event['result'], $event['state']], [['success', 'verified'], ['failure', 'rejected']], true))
                || ($event['action'] === 'update.apply' && !in_array([$event['result'], $event['state']], [['success', 'queued'], ['failure', 'rejected']], true))
                || ($event['action'] === 'update.status.reconcile' && ($event['result'] !== 'success'
                    || !in_array($event['state'], ['interrupted', 'recovery_required', 'succeeded', 'failed'], true)))) {
                return null;
            }
            return $event;
        }
        return null;
    }

    /** @param array{account:string,action:string,result:string} $filters
     *  @param array{actor:string,account:string,action:string,result:string,state:string} $event
     */
    private static function matchesFilters(array $event, array $filters): bool
    {
        return ($filters['account'] === '' || $event['account'] === $filters['account'])
            && ($filters['action'] === '' || $event['action'] === $filters['action'])
            && ($filters['result'] === '' || $event['result'] === $filters['result']);
    }

    private static function sourceReason(string $status, string $identifier): string
    {
        if ($identifier === 'orm-updater') {
            return $status === 'truncated' ? 'updater audit file reached a safety limit' : 'updater audit file is unavailable';
        }
        return match ($status) {
            'timed_out' => 'journal query timed out',
            'truncated' => 'journal output reached a safety limit',
            default => 'journal source is unavailable',
        };
    }
}
