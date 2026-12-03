<?php
declare(strict_types=1);

/**
 * Validate completed update reconciliation through a real root WHM SSO session.
 *
 * This disposable-host test briefly changes one verified terminal job to
 * recovery_required, then asks the authenticated WHM status form to reconcile
 * it against the real completed maintenance journal. The job and journal are
 * retained; the original job record is restored if the WHM reconciliation
 * cannot be confirmed.
 */

const ORM_LIVE_UPDATE_STATE = '/var/cpanel/orm/updates';
const ORM_LIVE_UPDATE_JOBS = ORM_LIVE_UPDATE_STATE . '/jobs';
const ORM_LIVE_UPDATE_QUEUE_LOCK = ORM_LIVE_UPDATE_JOBS . '/queue.lock';
const ORM_LIVE_UPDATE_JOURNAL = ORM_LIVE_UPDATE_STATE . '/maintenance.journal.json';
const ORM_LIVE_UPDATE_MARKER = ORM_LIVE_UPDATE_STATE . '/maintenance.json';
const ORM_LIVE_UPDATE_RECOVERY = '/usr/local/cpanel/3rdparty/orm/bin/orm-maintenance-recovery.pl';
const ORM_LIVE_WHMAPI = '/usr/local/cpanel/bin/whmapi1';
const ORM_LIVE_PAGE = '/cgi/addon_open_redis_manager.php';
const ORM_LIVE_PORT = 2087;
const ORM_LIVE_PAGE_LIMIT = 2_097_152;
const ORM_LIVE_TIMEOUT = 30;

if (in_array('--help', $argv, true)) {
    fwrite(STDOUT,
        "Usage: php tests/whm-live-update-reconciliation.php --job-id=32_HEX_CHARS --confirm-live-reconciliation\n"
        . "Requires root on a disposable cPanel & WHM host and a matching completed maintenance journal.\n"
        . "The harness temporarily seeds recovery_required, then reconciles through the authenticated WHM status form.\n"
        . "It never deletes the job or journal and prints no job ID, release identity, session, or response body.\n"
        . "Use --self-test for local guard checks that make no WHM request.\n");
    exit(0);
}

if (count($argv) === 2 && $argv[1] === '--self-test') {
    try {
        runReconciliationSafetySelfTest();
    } catch (Throwable) {
        fwrite(STDERR, "WHM live update reconciliation local safety checks failed.\n");
        exit(1);
    }
    fwrite(STDOUT, "WHM live update reconciliation local safety checks passed.\n");
    exit(0);
}

$jobId = null;
$confirmed = false;
foreach (array_slice($argv, 1) as $argument) {
    if (str_starts_with($argument, '--job-id=')) {
        $jobId = substr($argument, strlen('--job-id='));
    } elseif ($argument === '--confirm-live-reconciliation') {
        $confirmed = true;
    } else {
        fwrite(STDERR, "Unsupported argument. See --help.\n");
        exit(2);
    }
}
if (!$confirmed || !is_string($jobId) || preg_match('/\A[a-f0-9]{32}\z/D', $jobId) !== 1) {
    fwrite(STDERR, "A valid job ID and --confirm-live-reconciliation are required. See --help.\n");
    exit(2);
}
if (PHP_SAPI !== 'cli' || !function_exists('posix_geteuid') || posix_geteuid() !== 0
    || PHP_OS_FAMILY !== 'Linux' || !is_file(ORM_LIVE_WHMAPI) || !function_exists('curl_init')) {
    fwrite(STDERR, "Live update reconciliation requires root, Linux, cPanel, and PHP cURL.\n");
    exit(2);
}

/** @return array<string,string> */
function rootCommandEnvironment(): array
{
    return [
        'HOME' => '/root',
        'LANG' => 'C',
        'LC_ALL' => 'C',
        'PATH' => '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin',
    ];
}

function recoveryToolStatIsProtected(?array $stat, bool $executable): bool
{
    return is_array($stat) && isset($stat['mode'], $stat['uid'], $stat['nlink'])
        && is_int($stat['mode']) && (($stat['mode'] & 0170000) === 0100000)
        && $stat['uid'] === 0 && $stat['nlink'] === 1 && ($stat['mode'] & 0022) === 0
        && $executable;
}

function assertProtectedRecoveryTool(): void
{
    $stat = @lstat(ORM_LIVE_UPDATE_RECOVERY);
    if (!recoveryToolStatIsProtected($stat, is_executable(ORM_LIVE_UPDATE_RECOVERY))) {
        throw new RuntimeException('unsafe-maintenance-verifier');
    }
}

function runReconciliationSafetySelfTest(): void
{
    $safe = ['mode' => 0100755, 'uid' => 0, 'nlink' => 1];
    $cases = [
        [$safe, true, true],
        [['mode' => 0120777, 'uid' => 0, 'nlink' => 1], true, false],
        [['mode' => 0100755, 'uid' => 1000, 'nlink' => 1], true, false],
        [['mode' => 0100755, 'uid' => 0, 'nlink' => 2], true, false],
        [['mode' => 0100775, 'uid' => 0, 'nlink' => 1], true, false],
        [['mode' => 0040755, 'uid' => 0, 'nlink' => 1], true, false],
        [['mode' => 0100644, 'uid' => 0, 'nlink' => 1], false, false],
        [null, true, false],
    ];
    foreach ($cases as [$stat, $executable, $expected]) {
        if (recoveryToolStatIsProtected($stat, $executable) !== $expected) {
            throw new RuntimeException('recovery-tool-protection-check-failed');
        }
    }

    $expectedEnvironment = [
        'HOME' => '/root',
        'LANG' => 'C',
        'LC_ALL' => 'C',
        'PATH' => '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin',
    ];
    if (rootCommandEnvironment() !== $expectedEnvironment) {
        throw new RuntimeException('root-command-environment-check-failed');
    }
}

/** @return array{data:array<string,mixed>,bytes:string} */
function readPrivateJson(string $path, int $maximumBytes, int $mode): array
{
    $before = @lstat($path);
    if (!is_array($before) || (($before['mode'] & 0170000) !== 0100000)
        || $before['uid'] !== 0 || $before['gid'] !== 0 || $before['nlink'] !== 1
        || ($before['mode'] & 0777) !== $mode || $before['size'] > $maximumBytes) {
        throw new RuntimeException('unsafe-private-file');
    }
    $handle = @fopen($path, 'rb');
    if (!is_resource($handle)) {
        throw new RuntimeException('private-file-unavailable');
    }
    $opened = fstat($handle);
    $bytes = stream_get_contents($handle, $maximumBytes + 1);
    fclose($handle);
    if (!is_array($opened) || $opened['dev'] !== $before['dev'] || $opened['ino'] !== $before['ino']
        || (($opened['mode'] & 0170000) !== 0100000) || $opened['uid'] !== 0 || $opened['gid'] !== 0
        || $opened['nlink'] !== 1 || ($opened['mode'] & 0777) !== $mode
        || !is_string($bytes) || strlen($bytes) > $maximumBytes) {
        throw new RuntimeException('private-file-changed');
    }
    try {
        $data = json_decode($bytes, true, 32, JSON_THROW_ON_ERROR);
    } catch (Throwable) {
        throw new RuntimeException('private-json-invalid');
    }
    if (!is_array($data) || array_is_list($data)) {
        throw new RuntimeException('private-json-invalid');
    }
    return ['data' => $data, 'bytes' => $bytes];
}

function assertUpdateDirectoryChain(): void
{
    $directories = [
        '/' => null,
        '/var' => null,
        '/var/cpanel' => null,
        '/var/cpanel/orm' => null,
        ORM_LIVE_UPDATE_STATE => 0700,
        ORM_LIVE_UPDATE_JOBS => 0700,
    ];
    foreach ($directories as $path => $requiredMode) {
        $stat = @lstat($path);
        if (!is_array($stat) || (($stat['mode'] & 0170000) !== 0040000)
            || $stat['uid'] !== 0 || $stat['gid'] !== 0
            || ($requiredMode !== null && ($stat['mode'] & 0777) !== $requiredMode)
            || ($requiredMode === null && ($stat['mode'] & 0022) !== 0)) {
            throw new RuntimeException('unsafe-private-directory-chain');
        }
    }
}

/** @return resource */
function openUpdateQueueLock()
{
    $before = @lstat(ORM_LIVE_UPDATE_QUEUE_LOCK);
    if (!is_array($before) || (($before['mode'] & 0170000) !== 0100000)
        || $before['uid'] !== 0 || $before['gid'] !== 0 || $before['nlink'] !== 1
        || ($before['mode'] & 0777) !== 0600 || $before['size'] !== 0) {
        throw new RuntimeException('unsafe-queue-lock');
    }
    $handle = @fopen(ORM_LIVE_UPDATE_QUEUE_LOCK, 'r+b');
    if (!is_resource($handle)) {
        throw new RuntimeException('queue-lock-unavailable');
    }
    $opened = fstat($handle);
    if (!is_array($opened) || $opened['dev'] !== $before['dev'] || $opened['ino'] !== $before['ino']) {
        fclose($handle);
        throw new RuntimeException('queue-lock-changed');
    }
    return $handle;
}

function writePrivateAtomic(string $path, string $bytes): void
{
    $directory = dirname($path);
    $temporary = $directory . '/.' . basename($path) . '.live-' . bin2hex(random_bytes(8));
    $handle = @fopen($temporary, 'xb');
    if (!is_resource($handle)) {
        throw new RuntimeException('private-temp-create-failed');
    }
    $written = fwrite($handle, $bytes);
    $flushed = fflush($handle);
    $synced = !function_exists('fsync') || fsync($handle);
    $closed = fclose($handle);
    if ($written !== strlen($bytes) || !$flushed || !$synced || !$closed
        || !@chown($temporary, 0) || !@chgrp($temporary, 0) || !@chmod($temporary, 0600)) {
        @unlink($temporary);
        throw new RuntimeException('private-temp-write-failed');
    }
    $stat = @lstat($temporary);
    if (!is_array($stat) || (($stat['mode'] & 0170000) !== 0100000)
        || $stat['uid'] !== 0 || $stat['gid'] !== 0 || $stat['nlink'] !== 1
        || ($stat['mode'] & 0777) !== 0600) {
        @unlink($temporary);
        throw new RuntimeException('private-temp-unsafe');
    }
    if (!@rename($temporary, $path)) {
        @unlink($temporary);
        throw new RuntimeException('private-atomic-rename-failed');
    }
    $final = @lstat($path);
    if (!is_array($final) || (($final['mode'] & 0170000) !== 0100000)
        || $final['uid'] !== 0 || $final['gid'] !== 0 || $final['nlink'] !== 1
        || ($final['mode'] & 0777) !== 0600 || $final['size'] !== strlen($bytes)) {
        throw new RuntimeException('private-final-unsafe');
    }
}

/** @return array{job:array<string,mixed>,job_bytes:string,journal:array<string,mixed>,journal_bytes:string,outcome:string} */
function validateCompletedJob(string $jobId): array
{
    assertUpdateDirectoryChain();
    $jobPath = ORM_LIVE_UPDATE_JOBS . '/' . $jobId . '.json';
    $job = readPrivateJson($jobPath, 8192, 0600);
    $journal = readPrivateJson(ORM_LIVE_UPDATE_JOURNAL, 65536, 0600);
    $record = $job['data'];
    $maintenance = $journal['data'];
    $versionPattern = '/\A(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9]*)(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?\z/D';
    if (($record['schema'] ?? null) !== 'orm-update-job-v2' || ($record['id'] ?? null) !== $jobId
        || !in_array($record['state'] ?? null, ['succeeded', 'failed'], true)
        || !is_string($record['installedVersion'] ?? null) || preg_match($versionPattern, $record['installedVersion']) !== 1
        || !is_string($record['candidateVersion'] ?? null) || preg_match($versionPattern, $record['candidateVersion']) !== 1
        || !is_string($record['artifactSha256'] ?? null) || preg_match('/\A[a-f0-9]{64}\z/D', $record['artifactSha256']) !== 1
        || !is_string($record['previewPlanSha256'] ?? null) || preg_match('/\A[a-f0-9]{64}\z/D', $record['previewPlanSha256']) !== 1) {
        throw new RuntimeException('job-identity-invalid');
    }
    $outcome = $maintenance['updater_outcome'] ?? null;
    if (($maintenance['schema'] ?? null) !== 'orm-maintenance-journal-v1'
        || ($maintenance['job_id'] ?? null) !== $jobId || ($maintenance['phase'] ?? null) !== 'complete'
        || !in_array($outcome, ['success', 'rolled_back'], true)
        || ($maintenance['installed_version'] ?? null) !== $record['installedVersion']
        || ($maintenance['candidate_version'] ?? null) !== $record['candidateVersion']
        || ($maintenance['artifact_sha256'] ?? null) !== $record['artifactSha256']
        || ($maintenance['preview_plan_sha256'] ?? null) !== $record['previewPlanSha256']
        || file_exists(ORM_LIVE_UPDATE_MARKER) || is_link(ORM_LIVE_UPDATE_MARKER)) {
        throw new RuntimeException('maintenance-journal-mismatch');
    }
    $expectedState = $outcome === 'success' ? 'succeeded' : 'failed';
    if ($record['state'] !== $expectedState) {
        throw new RuntimeException('job-outcome-mismatch');
    }

    assertProtectedRecoveryTool();
    $process = proc_open([
        '/usr/bin/timeout', '--signal=TERM', '--kill-after=2s', '20s', '/usr/bin/perl',
        ORM_LIVE_UPDATE_RECOVERY, '--verify-complete', $jobId, $record['installedVersion'],
        $record['candidateVersion'], $record['artifactSha256'], $record['previewPlanSha256'],
    ], [0 => ['pipe', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']], $pipes, '/',
        rootCommandEnvironment());
    if (!is_resource($process)) {
        throw new RuntimeException('maintenance-verifier-unavailable');
    }
    fclose($pipes[0]);
    stream_set_timeout($pipes[1], 25);
    stream_set_timeout($pipes[2], 25);
    $stdout = stream_get_contents($pipes[1], 1024);
    stream_get_contents($pipes[2], 4096);
    fclose($pipes[1]);
    fclose($pipes[2]);
    $status = proc_close($process);
    if ($status !== 0 || !is_string($stdout) || trim($stdout) !== $outcome) {
        throw new RuntimeException('maintenance-verifier-rejected');
    }
    return ['job' => $record, 'job_bytes' => $job['bytes'], 'journal' => $maintenance,
        'journal_bytes' => $journal['bytes'], 'outcome' => $outcome];
}

/** @return array{host:string,port:int,prefix:string,loginPath:string} */
function createWhmSession(): array
{
    $process = proc_open([
        ORM_LIVE_WHMAPI, '--output=json', 'create_user_session', 'user=root', 'service=whostmgrd',
    ], [0 => ['pipe', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']], $pipes, '/',
        rootCommandEnvironment());
    if (!is_resource($process)) {
        throw new RuntimeException('sso-create-failed');
    }
    fclose($pipes[0]);
    stream_set_timeout($pipes[1], 15);
    stream_set_timeout($pipes[2], 15);
    $stdout = stream_get_contents($pipes[1], 65536);
    stream_get_contents($pipes[2], 4096);
    fclose($pipes[1]);
    fclose($pipes[2]);
    $status = proc_close($process);
    $payload = is_string($stdout) ? json_decode($stdout, true) : null;
    $url = is_array($payload) ? ($payload['data']['url'] ?? null) : null;
    $parts = is_string($url) ? parse_url($url) : false;
    if ($status !== 0 || !is_array($payload) || ($payload['metadata']['result'] ?? null) !== 1
        || !is_array($parts) || ($parts['scheme'] ?? null) !== 'https'
        || !is_string($parts['host'] ?? null) || preg_match('/\A[a-zA-Z0-9.-]{1,253}\z/', $parts['host']) !== 1
        || ($parts['port'] ?? ORM_LIVE_PORT) !== ORM_LIVE_PORT || isset($parts['user']) || isset($parts['pass'])
        || isset($parts['fragment']) || !is_string($parts['path'] ?? null)
        || preg_match('~\A(/cpsess[0-9]{10})/login/?\z~', $parts['path'], $match) !== 1
        || !is_string($parts['query'] ?? null) || $parts['query'] === '') {
        throw new RuntimeException('sso-session-invalid');
    }
    return ['host' => $parts['host'], 'port' => ORM_LIVE_PORT, 'prefix' => $match[1],
        'loginPath' => $parts['path'] . '?' . $parts['query']];
}

/** @return array{status:int,body:string,location:?string} */
function requestWhm(string $host, string $path, string $cookieFile, ?array $form = null): array
{
    $body = '';
    $location = null;
    $handle = curl_init('https://' . $host . ':' . ORM_LIVE_PORT . $path);
    if ($handle === false) {
        throw new RuntimeException('curl-init-failed');
    }
    $headers = ['Accept: text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8'];
    $options = [
        CURLOPT_RETURNTRANSFER => false,
        CURLOPT_CONNECTTIMEOUT => 5,
        CURLOPT_TIMEOUT => ORM_LIVE_TIMEOUT,
        CURLOPT_FOLLOWLOCATION => false,
        CURLOPT_SSL_VERIFYPEER => false,
        CURLOPT_SSL_VERIFYHOST => 0,
        CURLOPT_PROXY => '',
        CURLOPT_RESOLVE => [$host . ':' . ORM_LIVE_PORT . ':127.0.0.1'],
        CURLOPT_COOKIEFILE => $cookieFile,
        CURLOPT_COOKIEJAR => $cookieFile,
        CURLOPT_HTTPHEADER => $headers,
        CURLOPT_HEADERFUNCTION => static function ($curl, string $line) use (&$location): int {
            if (stripos($line, 'Location:') === 0) {
                $location = trim(substr($line, strlen('Location:')));
            }
            return strlen($line);
        },
        CURLOPT_WRITEFUNCTION => static function ($curl, string $chunk) use (&$body): int {
            if (strlen($body) + strlen($chunk) > ORM_LIVE_PAGE_LIMIT) {
                return 0;
            }
            $body .= $chunk;
            return strlen($chunk);
        },
    ];
    if ($form !== null) {
        $options[CURLOPT_POST] = true;
        $options[CURLOPT_POSTFIELDS] = http_build_query($form, '', '&', PHP_QUERY_RFC3986);
        $options[CURLOPT_HTTPHEADER] = [...$headers, 'Content-Type: application/x-www-form-urlencoded',
            'Origin: https://' . $host . ':' . ORM_LIVE_PORT];
        $options[CURLOPT_REFERER] = 'https://' . $host . ':' . ORM_LIVE_PORT . $path;
    }
    curl_setopt_array($handle, $options);
    $ok = curl_exec($handle);
    $status = (int) curl_getinfo($handle, CURLINFO_RESPONSE_CODE);
    curl_close($handle);
    if ($ok === false) {
        throw new RuntimeException('whm-request-failed');
    }
    return ['status' => $status, 'body' => $body, 'location' => $location];
}

/** @return array{status:int,body:string} */
function followWhmSession(string $host, string $path, string $prefix, string $cookieFile,
    ?array $form = null): array
{
    for ($redirect = 0; $redirect <= 4; ++$redirect) {
        $response = requestWhm($host, $path, $cookieFile, $form);
        $form = null;
        if (!in_array($response['status'], [301, 302, 303, 307, 308], true)) {
            return ['status' => $response['status'], 'body' => $response['body']];
        }
        if (!is_string($response['location']) || $response['location'] === '') {
            throw new RuntimeException('whm-redirect-invalid');
        }
        $parts = parse_url($response['location']);
        if (!is_array($parts)
            || (isset($parts['host']) && (strtolower($parts['host']) !== strtolower($host)
                || ($parts['scheme'] ?? null) !== 'https' || ($parts['port'] ?? ORM_LIVE_PORT) !== ORM_LIVE_PORT))) {
            throw new RuntimeException('whm-redirect-origin-invalid');
        }
        $path = (string) ($parts['path'] ?? '/');
        if (!str_starts_with($path, $prefix . '/') && $path !== $prefix) {
            throw new RuntimeException('whm-redirect-session-invalid');
        }
        $decoded = rawurldecode($path);
        if (str_contains($decoded, '\\') || array_intersect(['.', '..'], explode('/', $decoded)) !== []) {
            throw new RuntimeException('whm-redirect-path-invalid');
        }
        if (isset($parts['query'])) {
            $path .= '?' . $parts['query'];
        }
    }
    throw new RuntimeException('whm-redirect-limit');
}

$originalBytes = null;
$syntheticBytes = null;
$recordPath = ORM_LIVE_UPDATE_JOBS . '/' . $jobId . '.json';
$fixtureChanged = false;
$fixtureRestored = false;
$phase = 'preflight';
$failureCode = 'validation-failed';
$tempDirectory = sys_get_temp_dir() . '/orm-live-update-' . bin2hex(random_bytes(8));
if (!@mkdir($tempDirectory, 0700)) {
    fwrite(STDERR, "Could not create private WHM session state.\n");
    exit(2);
}
if (!@chmod($tempDirectory, 0700)) {
    @rmdir($tempDirectory);
    fwrite(STDERR, "Could not create private WHM session state.\n");
    exit(2);
}
$cookieFile = $tempDirectory . '/cookies';
try {
    $completed = validateCompletedJob($jobId);
    $originalBytes = $completed['job_bytes'];
    $expectedState = $completed['outcome'] === 'success' ? 'succeeded' : 'failed';
    if (file_put_contents($cookieFile, '') === false || !chmod($cookieFile, 0600)) {
        $failureCode = 'cookie-setup';
        throw new RuntimeException('cookie-setup-failed');
    }
    $phase = 'sso-session';
    $session = createWhmSession();
    $phase = 'sso-login';
    $landing = followWhmSession($session['host'], $session['loginPath'], $session['prefix'], $cookieFile);
    if ($landing['status'] < 200 || $landing['status'] >= 400) {
        $failureCode = 'sso-login';
        throw new RuntimeException('sso-login-failed');
    }
    $phase = 'authenticated-page';
    $page = followWhmSession($session['host'], $session['prefix'] . ORM_LIVE_PAGE,
        $session['prefix'], $cookieFile);
    if ($page['status'] !== 200 || !str_contains($page['body'], 'Signed update preview')
        || !str_contains($page['body'], 'Open Redis Manager')) {
        $failureCode = 'page-read';
        throw new RuntimeException('authenticated-page-failed');
    }
    usleep(2_000_000);

    $phase = 'fixture-state';
    try {
        $queue = openUpdateQueueLock();
    } catch (Throwable) {
        $failureCode = 'queue-lock';
        throw new RuntimeException('queue-lock-failed');
    }
    if (!flock($queue, LOCK_EX)) {
        fclose($queue);
        $failureCode = 'queue-lock';
        throw new RuntimeException('queue-lock-failed');
    }
    try {
        $latest = readPrivateJson($recordPath, 8192, 0600);
        if ($latest['bytes'] !== $originalBytes || ($latest['data']['state'] ?? null) !== $expectedState) {
            $failureCode = 'job-changed';
            throw new RuntimeException('job-changed');
        }
        $synthetic = $latest['data'];
        $synthetic['state'] = 'recovery_required';
        unset($synthetic['finishedAt']);
        $syntheticBytes = json_encode($synthetic, JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR) . "\n";
        $fixtureChanged = true;
        writePrivateAtomic($recordPath, $syntheticBytes);
    } finally {
        flock($queue, LOCK_UN);
        fclose($queue);
    }

    $phase = 'status-post';
    $result = followWhmSession($session['host'], $session['prefix'] . ORM_LIVE_PAGE,
        $session['prefix'], $cookieFile, ['orm_action' => 'update.status', 'job_id' => $jobId]);
    $visible = preg_replace('/\s+/', ' ',
        html_entity_decode(strip_tags($result['body']), ENT_QUOTES | ENT_HTML5));
    $reconciledMarker = is_string($visible) && str_contains($visible, 'update history was reconciled');
    $expectedMessage = $completed['outcome'] === 'success'
        ? 'update history was reconciled without retrying'
        : 'update history was reconciled as failed';
    if ($result['status'] !== 200 || !$reconciledMarker || !str_contains((string) $visible, $expectedMessage)
        || str_contains((string) $visible, 'could not confirm that its audit event was recorded')) {
        $failureCode = 'reconciliation-marker-missing';
        throw new RuntimeException('reconciliation-response-unverified');
    }
    $after = readPrivateJson($recordPath, 8192, 0600);
    $stableExpectedRecord = $completed['job'];
    unset($stableExpectedRecord['finishedAt']);
    $stableActualRecord = $after['data'];
    unset($stableActualRecord['finishedAt']);
    if (($after['data']['state'] ?? null) !== $expectedState
        || !is_string($after['data']['finishedAt'] ?? null)
        || preg_match('/\\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\\z/D', $after['data']['finishedAt']) !== 1
        || $stableActualRecord !== $stableExpectedRecord) {
        $failureCode = 'terminal-record-mismatch';
        throw new RuntimeException('terminal-record-mismatch');
    }
    $afterJournal = readPrivateJson(ORM_LIVE_UPDATE_JOURNAL, 65536, 0600);
    if ($afterJournal['bytes'] !== $completed['journal_bytes']
        || file_exists(ORM_LIVE_UPDATE_MARKER) || is_link(ORM_LIVE_UPDATE_MARKER)) {
        $failureCode = 'journal-changed';
        throw new RuntimeException('journal-changed');
    }
    $fixtureChanged = false;
    fwrite(STDOUT, 'http=' . $result['status'] . ' reconciliation=verified result=' . $expectedState . "\n");
} catch (Throwable $error) {
    if ($fixtureChanged && is_string($originalBytes) && is_string($syntheticBytes)) {
        try {
            $queue = openUpdateQueueLock();
            if (!flock($queue, LOCK_EX)) {
                fclose($queue);
                throw new RuntimeException('queue-lock-failed');
            }
            try {
                $current = readPrivateJson($recordPath, 8192, 0600);
                if ($current['bytes'] === $syntheticBytes) {
                    writePrivateAtomic($recordPath, $originalBytes);
                    $fixtureRestored = true;
                } elseif ($current['bytes'] === $originalBytes) {
                    $fixtureRestored = true;
                }
            } finally {
                flock($queue, LOCK_UN);
                fclose($queue);
            }
        } catch (Throwable) {
            $fixtureRestored = false;
        }
    }
    fwrite(STDERR, 'Live update reconciliation failed at ' . $phase . ' (' . $failureCode . ', '
        . get_class($error) . ').' . ($fixtureChanged && !$fixtureRestored ? ' Fixture state may need review.' : '') . "\n");
    $status = 1;
} finally {
    if (is_file($cookieFile) && !is_link($cookieFile)) {
        unlink($cookieFile);
    }
    @rmdir($tempDirectory);
}
if (isset($status)) {
    exit($status);
}
