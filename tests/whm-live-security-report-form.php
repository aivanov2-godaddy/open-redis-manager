<?php
declare(strict_types=1);

/**
 * Exercise the authenticated WHM security-report POST through cPanel SSO.
 * This intentionally consumes the report throttle and writes one ORM audit event.
 */

const ORM_CPanel_ROOT = '/usr/local/cpanel';
const ORM_INSTALL_ROOT = '/usr/local/cpanel/3rdparty/orm';
const ORM_WHM_PAGE = ORM_CPanel_ROOT . '/whostmgr/docroot/cgi/addon_open_redis_manager.php';
const ORM_SESSION_GUARD = ORM_INSTALL_ROOT . '/src/Orm/Security/SessionRequestGuard.php';
const ORM_WHM_ACL = ORM_INSTALL_ROOT . '/src/Orm/Security/WhmAcl.php';
const ORM_REPORT_POLICY_STORE = ORM_INSTALL_ROOT . '/src/Orm/Security/WhmSecurityReportPolicyStore.php';
const ORM_AUDIT_EVENT_WRITER = ORM_INSTALL_ROOT . '/src/Orm/Security/WhmAuditEventWriter.php';
const ORM_WHM_AUDIT_LOG = ORM_INSTALL_ROOT . '/src/Orm/Security/WhmAuditLog.php';
const ORM_REPORT_POLICY_FILE = '/etc/orm-security-report-policy.json';

if (in_array('--help', $argv, true)) {
    fwrite(STDOUT, "Usage: php tests/whm-live-security-report-form.php (--check-source-match | --fleet-summary-only | --fleet-summary-fast | --confirm-report-write | --confirm-report-fast | --confirm-policy-roundtrip)\n"
        . "Requires root on a disposable cPanel & WHM host. The fleet-summary modes submit only a read-only POST.\n"
        . "The fast modes skip waits to exercise rapid submits while fleet operations may be rate-limited.\n"
        . "The policy-roundtrip mode requires expected SHA-256 environment values for the installed WHM page,\n"
        . "session guard, WHM ACL, report policy store, audit event writer, and audit log before sending any POST.\n"
        . "It submits the supported threshold-update action through missing-token and mismatched-token routes using\n"
        . "the unchanged baseline values, verifies the thresholds and audit state stayed unchanged, then submits\n"
        . "the same values through the valid session route and restores the policy file's original state.\n"
        . "It writes one metadata-only threshold audit event and does not enforce policy or change Redis services.\n"
        . "Run only during a quiet maintenance window with no concurrent WHM policy edits. Forced termination can\n"
        . "leave the unchanged effective thresholds in canonical file form and a private temporary SSO directory.\n"
        . "The report-write mode generates one report, consumes its one-minute throttle, and writes a metadata-only\n"
        . "audit event. It also requires the installed report path to match the source checkout before SSO.\n"
        . "Set ORM_EXPECTED_SOURCE_ROOT when this harness is outside that checkout. Output contains sanitized\n"
        . "status and response diagnostics only.\n");
    exit(0);
}

$checkSourceMatch = in_array('--check-source-match', $argv, true);
$fleetSummaryOnly = in_array('--fleet-summary-only', $argv, true);
$fleetSummaryFast = in_array('--fleet-summary-fast', $argv, true);
$confirmReportWrite = in_array('--confirm-report-write', $argv, true);
$confirmReportFast = in_array('--confirm-report-fast', $argv, true);
$confirmPolicyRoundtrip = in_array('--confirm-policy-roundtrip', $argv, true);
$selectedModes = (int) $checkSourceMatch + (int) $fleetSummaryOnly + (int) $fleetSummaryFast
    + (int) $confirmReportWrite + (int) $confirmReportFast + (int) $confirmPolicyRoundtrip;
if ($selectedModes !== 1) {
    fwrite(STDERR, "Choose exactly one live smoke mode. See --help.\n");
    exit(2);
}
$fleetSummaryOnly = $fleetSummaryOnly || $fleetSummaryFast;
$confirmReportWrite = $confirmReportWrite || $confirmReportFast;
$fastMode = $fleetSummaryFast || $confirmReportFast;

if (PHP_SAPI !== 'cli' || !function_exists('posix_geteuid') || posix_geteuid() !== 0
    || !is_file(ORM_CPanel_ROOT . '/bin/whmapi1') || !is_file(ORM_INSTALL_ROOT . '/src/Orm/Security/WhmAuditLog.php')
    || !function_exists('curl_init')) {
    fwrite(STDERR, "Live WHM report-form smoke requires root, cPanel, installed ORM, and PHP cURL.\n");
    exit(2);
}

if ($checkSourceMatch || $confirmReportWrite || $confirmPolicyRoundtrip) {
    $configuredSourceRoot = getenv('ORM_EXPECTED_SOURCE_ROOT');
    $sourceRoot = realpath(is_string($configuredSourceRoot) && $configuredSourceRoot !== ''
        ? $configuredSourceRoot : dirname(__DIR__));
    if (!is_string($sourceRoot) || !is_file($sourceRoot . '/packaging/release-install-map.txt')) {
        fwrite(STDERR, "Live WHM mutation smoke requires the matching ORM source checkout.\n");
        exit(2);
    }

    $sourceMatches = [
        'VERSION' => ORM_INSTALL_ROOT . '/VERSION',
        'packaging/release-install-map.txt' => ORM_INSTALL_ROOT . '/packaging/release-install-map.txt',
        'packaging/whm/cgi/addon_open_redis_manager.php' => ORM_WHM_PAGE,
        'src/Orm/Backend/BackendDiscovery.php' => ORM_INSTALL_ROOT . '/src/Orm/Backend/BackendDiscovery.php',
        'src/Orm/Backend/BackendPolicyStore.php' => ORM_INSTALL_ROOT . '/src/Orm/Backend/BackendPolicyStore.php',
        'src/Orm/Backend/ProviderPolicyStore.php' => ORM_INSTALL_ROOT . '/src/Orm/Backend/ProviderPolicyStore.php',
        'src/Orm/Cpanel/BrokerClient.php' => ORM_INSTALL_ROOT . '/src/Orm/Cpanel/BrokerClient.php',
        'src/Orm/Security/SessionRequestGuard.php' => ORM_SESSION_GUARD,
        'src/Orm/Security/WhmAcl.php' => ORM_WHM_ACL,
        'src/Orm/Security/WhmAuditEventWriter.php' => ORM_AUDIT_EVENT_WRITER,
        'src/Orm/Security/WhmAuditLog.php' => ORM_WHM_AUDIT_LOG,
        'src/Orm/Security/WhmSecurityReport.php' => ORM_INSTALL_ROOT . '/src/Orm/Security/WhmSecurityReport.php',
        'src/Orm/Security/WhmSecurityReportPolicyStore.php' => ORM_REPORT_POLICY_STORE,
        'src/Orm/Update/ReleaseApplyJob.php' => ORM_INSTALL_ROOT . '/src/Orm/Update/ReleaseApplyJob.php',
        'src/Orm/Update/ReleasePreview.php' => ORM_INSTALL_ROOT . '/src/Orm/Update/ReleasePreview.php',
        'bin/orm-broker.pl' => ORM_INSTALL_ROOT . '/bin/orm-broker.pl',
        'bin/orm-metrics-collect.pl' => ORM_INSTALL_ROOT . '/bin/orm-metrics-collect.pl',
        'bin/orm-podman-metrics-collect.pl' => ORM_INSTALL_ROOT . '/bin/orm-podman-metrics-collect.pl',
        'packaging/systemd/orm-broker.service' => '/etc/systemd/system/orm-broker.service',
        'packaging/systemd/orm-metrics-collect@.service' => '/etc/systemd/system/orm-metrics-collect@.service',
        'packaging/systemd/orm-metrics-collect@.timer' => '/etc/systemd/system/orm-metrics-collect@.timer',
        'packaging/systemd/orm-podman-metrics.service' => '/etc/systemd/system/orm-podman-metrics.service',
        'packaging/systemd/orm-podman-metrics.timer' => '/etc/systemd/system/orm-podman-metrics.timer',
    ];
    if (!is_file($sourceRoot . '/tests/whm-live-report-source-map.php')) {
        fwrite(STDERR, "The source checkout is missing the broker module map verifier.\n");
        exit(2);
    }
    require_once $sourceRoot . '/tests/whm-live-report-source-map.php';
    $brokerSources = ormReportBrokerSourceMap($sourceRoot);
    if ($brokerSources === null) {
        fwrite(STDERR, "The source checkout has an incomplete or invalid broker module map.\n");
        exit(2);
    }
    $sourceMatches += $brokerSources;

    $hashRegularFile = static function (string $path): ?string {
        clearstatcache(true, $path);
        $stat = @lstat($path);
        if (!is_array($stat) || (($stat['mode'] & 0170000) !== 0100000)) {
            return null;
        }
        $hash = @hash_file('sha256', $path);
        return is_string($hash) ? $hash : null;
    };
    $sourceMismatches = [];
    foreach ($sourceMatches as $relativePath => $installedPath) {
        $sourcePath = $sourceRoot . '/' . $relativePath;
        $sourceHash = $hashRegularFile($sourcePath);
        $installedHash = $hashRegularFile($installedPath);
        if (!is_string($sourceHash) || !is_string($installedHash)
            || !hash_equals($sourceHash, $installedHash)) {
            $sourceMismatches[] = $relativePath;
        }
    }
    $harnessHash = $hashRegularFile(__FILE__);
    $checkoutHarnessHash = $hashRegularFile($sourceRoot . '/tests/whm-live-security-report-form.php');
    if (!is_string($harnessHash) || !is_string($checkoutHarnessHash)
        || !hash_equals($checkoutHarnessHash, $harnessHash)) {
        $sourceMismatches[] = 'tests/whm-live-security-report-form.php';
    }
    if ($sourceMismatches !== []) {
        fwrite(STDERR, "Live WHM mutation smoke requires exact installed/source matches; mismatches: "
            . implode(', ', $sourceMismatches) . ".\n");
        exit(2);
    }
}

if ($checkSourceMatch) {
    fwrite(STDOUT, "Live WHM report source match passed.\n");
    exit(0);
}

if ($confirmPolicyRoundtrip) {
    $sourceFiles = [
        'ORM_EXPECTED_WHM_PAGE_SHA256' => ORM_WHM_PAGE,
        'ORM_EXPECTED_SESSION_GUARD_SHA256' => ORM_SESSION_GUARD,
        'ORM_EXPECTED_WHM_ACL_SHA256' => ORM_WHM_ACL,
        'ORM_EXPECTED_REPORT_POLICY_STORE_SHA256' => ORM_REPORT_POLICY_STORE,
        'ORM_EXPECTED_AUDIT_EVENT_WRITER_SHA256' => ORM_AUDIT_EVENT_WRITER,
        'ORM_EXPECTED_WHM_AUDIT_LOG_SHA256' => ORM_WHM_AUDIT_LOG,
    ];
    foreach ($sourceFiles as $environmentName => $sourceFile) {
        $expectedHash = getenv($environmentName);
        $actualHash = is_file($sourceFile) ? hash_file('sha256', $sourceFile) : false;
        if (!is_string($expectedHash) || preg_match('/\A[a-f0-9]{64}\z/D', $expectedHash) !== 1
            || !is_string($actualHash) || !hash_equals($expectedHash, $actualHash)) {
            fwrite(STDERR, "Live WHM policy roundtrip requires the expected installed source hashes.\n");
            exit(2);
        }
    }
}

require_once ORM_INSTALL_ROOT . '/src/Orm/Security/WhmAuditLog.php';
require_once ORM_REPORT_POLICY_STORE;

/** @return array{code:int,body:string,location:?string,content_type:?string} */
$request = static function (string $host, string $path, string $cookieFile, ?array $form = null,
    ?string $referer = null): array {
    $location = null;
    $handle = curl_init('https://' . $host . ':2087' . $path);
    if ($handle === false) {
        throw new RuntimeException('curl initialization failed');
    }
    $options = [
        CURLOPT_RETURNTRANSFER => true,
        CURLOPT_PROXY => '',
        CURLOPT_NOPROXY => '*',
        CURLOPT_HTTPHEADER => ['Accept: text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8'],
        CURLOPT_CONNECTTIMEOUT => 5,
        CURLOPT_TIMEOUT => 20,
        CURLOPT_ENCODING => '',
        CURLOPT_FOLLOWLOCATION => false,
        CURLOPT_SSL_VERIFYPEER => false,
        CURLOPT_SSL_VERIFYHOST => 0,
        CURLOPT_RESOLVE => [$host . ':2087:127.0.0.1'],
        CURLOPT_COOKIEFILE => $cookieFile,
        CURLOPT_COOKIEJAR => $cookieFile,
        CURLOPT_HEADERFUNCTION => static function ($curl, string $line) use (&$location): int {
            if (stripos($line, 'Location:') === 0) {
                $location = trim(substr($line, strlen('Location:')));
            }
            return strlen($line);
        },
    ];
    if ($form !== null) {
        $options[CURLOPT_POST] = true;
        $options[CURLOPT_POSTFIELDS] = http_build_query($form, '', '&', PHP_QUERY_RFC3986);
        $options[CURLOPT_HTTPHEADER] = [
            'Accept: text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
            'Content-Type: application/x-www-form-urlencoded',
            'Origin: https://' . $host . ':2087',
        ];
        if (is_string($referer)) {
            $options[CURLOPT_REFERER] = $referer;
        }
    }
    curl_setopt_array($handle, $options);
    $body = curl_exec($handle);
    $code = (int) curl_getinfo($handle, CURLINFO_RESPONSE_CODE);
    $contentType = curl_getinfo($handle, CURLINFO_CONTENT_TYPE);
    $error = curl_error($handle);
    curl_close($handle);
    if (!is_string($body)) {
        throw new RuntimeException($error !== '' ? 'WHM request failed' : 'WHM returned no response');
    }
    return ['code' => $code, 'body' => $body, 'location' => $location,
        'content_type' => is_string($contentType) ? $contentType : null];
};

/** @return array{code:int,body:string} */
$followSameSessionRedirects = static function (string $host, string $path, string $cookieFile) use ($request): array {
    $prefix = preg_match('~\A(/cpsess[0-9]{10})(?:/|\z)~', $path, $match) === 1 ? $match[1] : null;
    if ($prefix === null) {
        throw new RuntimeException('cPanel SSO did not return a valid session path');
    }
    for ($redirect = 0; $redirect <= 4; ++$redirect) {
        $response = $request($host, $path, $cookieFile);
        if (!in_array($response['code'], [301, 302, 303, 307, 308], true)) {
            return ['code' => $response['code'], 'body' => $response['body']];
        }
        $location = $response['location'];
        if (!is_string($location) || $location === '') {
            throw new RuntimeException('WHM returned an empty redirect');
        }
        $parts = parse_url($location);
        if (!is_array($parts)) {
            throw new RuntimeException('WHM returned an invalid redirect');
        }
        if (isset($parts['host']) && (strtolower($parts['host']) !== strtolower($host)
            || ($parts['scheme'] ?? null) !== 'https' || ($parts['port'] ?? 2087) !== 2087)) {
            throw new RuntimeException('WHM attempted a redirect outside its SSO origin');
        }
        $path = (string) ($parts['path'] ?? '/');
        if (!str_starts_with($path, $prefix . '/') && $path !== $prefix) {
            throw new RuntimeException('WHM attempted a redirect outside the authenticated session');
        }
        $decodedPath = rawurldecode($path);
        if (str_contains($decodedPath, '\\')
            || array_intersect(['.', '..'], explode('/', $decodedPath)) !== []) {
            throw new RuntimeException('WHM returned an unsafe session redirect path');
        }
        if (isset($parts['query'])) {
            $path .= '?' . $parts['query'];
        }
    }
    throw new RuntimeException('WHM SSO exceeded the redirect limit');
};

$readThresholds = static function (string $html): ?array {
    $fields = [
        'security_evictions_threshold',
        'security_operations_threshold',
        'security_auth_failures_threshold',
    ];
    $thresholds = [];
    foreach ($fields as $field) {
        $pattern = '/<input\b[^>]*\bname="' . preg_quote($field, '/') . '"[^>]*\bvalue="([0-9]+)"/';
        if (preg_match($pattern, $html, $match) !== 1) {
            return null;
        }
        $value = filter_var($match[1], FILTER_VALIDATE_INT);
        if (!is_int($value) || $value < 0 || $value > 9_000_000_000_000_000) {
            return null;
        }
        $thresholds[$field] = $value;
    }
    return $thresholds;
};
$readPolicyFile = static function (): array {
    $stat = @lstat(ORM_REPORT_POLICY_FILE);
    if ($stat === false && !file_exists(ORM_REPORT_POLICY_FILE) && !is_link(ORM_REPORT_POLICY_FILE)) {
        return ['exists' => false, 'contents' => null];
    }
    if (!is_array($stat) || (($stat['mode'] & 0170000) !== 0100000)
        || $stat['uid'] !== 0 || $stat['nlink'] !== 1 || ($stat['mode'] & 0777) !== 0600
        || $stat['size'] > 4096) {
        throw new RuntimeException('The report policy file is not safe to snapshot');
    }
    $handle = @fopen(ORM_REPORT_POLICY_FILE, 'rb');
    if (!is_resource($handle)) {
        throw new RuntimeException('The report policy file could not be read safely');
    }
    $openedStat = fstat($handle);
    $contents = stream_get_contents($handle, 4097);
    fclose($handle);
    if (!is_array($openedStat) || $openedStat['dev'] !== $stat['dev'] || $openedStat['ino'] !== $stat['ino']
        || !is_string($contents) || strlen($contents) > 4096) {
        throw new RuntimeException('The report policy file changed while it was being read');
    }
    return ['exists' => true, 'contents' => $contents];
};
$restorePolicyFile = static function (array $snapshot, string $expectedSavedContents) use ($readPolicyFile): bool {
    try {
        $current = $readPolicyFile();
        if ($current === $snapshot) {
            return true;
        }
        if (($current['exists'] ?? false) !== true || ($current['contents'] ?? null) !== $expectedSavedContents) {
            return false;
        }
        if (($snapshot['exists'] ?? false) !== true) {
            return @unlink(ORM_REPORT_POLICY_FILE)
                && !file_exists(ORM_REPORT_POLICY_FILE) && !is_link(ORM_REPORT_POLICY_FILE);
        }
        $contents = $snapshot['contents'] ?? null;
        if (!is_string($contents) || strlen($contents) > 4096) {
            return false;
        }
        $temporary = dirname(ORM_REPORT_POLICY_FILE) . '/.orm-security-report-policy-test-' . bin2hex(random_bytes(12));
        $handle = @fopen($temporary, 'xb');
        if (!is_resource($handle)) {
            return false;
        }
        $written = fwrite($handle, $contents);
        $flushed = fflush($handle);
        $synced = function_exists('fsync') ? fsync($handle) : true;
        $openedStat = fstat($handle);
        fclose($handle);
        if ($written !== strlen($contents) || !$flushed || !$synced || !is_array($openedStat)
            || $openedStat['uid'] !== 0 || !@chmod($temporary, 0600)
            || !@rename($temporary, ORM_REPORT_POLICY_FILE)) {
            @unlink($temporary);
            return false;
        }
        return $readPolicyFile() === $snapshot;
    } catch (Throwable) {
        return false;
    }
};
$readPolicyEvents = static function (int $fromTimestamp): ?array {
    $audit = (new \Orm\Security\WhmAuditLog())->read($fromTimestamp, time() + 1, [
        'action' => 'security.thresholds.update',
    ]);
    $sources = is_array($audit) && is_array($audit['sources'] ?? null) ? $audit['sources'] : [];
    if (!is_array($audit) || ($audit['success'] ?? false) !== true
        || ($audit['partial'] ?? true) !== false || ($audit['records_truncated'] ?? true) !== false
        || array_column($sources, 'identifier') !== ['orm-broker', 'orm-whm']) {
        return null;
    }
    foreach ($sources as $source) {
        if (!is_array($source) || ($source['status'] ?? null) !== 'complete'
            || ($source['truncated'] ?? true) !== false || ($source['reason'] ?? null) !== null) {
            return null;
        }
    }
    return $audit;
};
$submitThresholds = static function (string $host, string $path, string $cookieFile, array $thresholds) use ($request, $readThresholds): array {
    $response = $request($host, $path, $cookieFile, [
        'orm_action' => 'security.policy.update',
        ...$thresholds,
    ], 'https://' . $host . ':2087' . $path);
    $successMessage = 'Report-only thresholds saved. No automatic enforcement or service changes were applied.';
    return [
        'ok' => $response['code'] === 200 && str_contains($response['body'], $successMessage),
        'thresholds' => $readThresholds($response['body']),
    ];
};
$csrfDenied = static function (array $response): bool {
    $body = strtolower($response['body']);
    return in_array($response['code'], [401, 403], true)
        || str_contains($body, 'invalid security token')
        || str_contains($body, 'msg_code:[invalid_token]');
};

$temporaryDirectory = sys_get_temp_dir() . '/orm-whm-report-form-' . bin2hex(random_bytes(8));
if (!mkdir($temporaryDirectory, 0700) || !chmod($temporaryDirectory, 0700)) {
    fwrite(STDERR, "Could not create a private temporary directory.\n");
    exit(2);
}
$cookieFile = $temporaryDirectory . '/cookies';
if (file_put_contents($cookieFile, '') === false || !chmod($cookieFile, 0600)) {
    @unlink($cookieFile);
    @rmdir($temporaryDirectory);
    fwrite(STDERR, "Could not create a private SSO cookie file.\n");
    exit(2);
}

$result = [
    'sso' => false,
    'root' => false,
    'form' => false,
    'summary' => false,
    'rendered' => false,
    'audit' => false,
    'policy_update_accepted' => false,
    'policy_storage_restored' => false,
    'csrf_missing_token_denied' => false,
    'csrf_mismatched_token_denied' => false,
    'csrf_state_unchanged' => false,
    'csrf_audit_unchanged' => false,
    'csrf_policy_file_unchanged' => false,
    'policy_audit_written' => false,
];
$policyBaseline = null;
$policyRestoreNeeded = false;
$policyFileSnapshot = null;
$expectedSavedPolicyContents = null;
try {
    $process = proc_open([
        ORM_CPanel_ROOT . '/bin/whmapi1', '--output=json', 'create_user_session',
        'user=root', 'service=whostmgrd',
    ], [0 => ['pipe', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']], $pipes);
    if (!is_resource($process)) {
        throw new RuntimeException('Could not request a WHM SSO session');
    }
    fclose($pipes[0]);
    stream_set_timeout($pipes[1], 15);
    stream_set_timeout($pipes[2], 15);
    $apiOutput = stream_get_contents($pipes[1]);
    stream_get_contents($pipes[2]);
    fclose($pipes[1]);
    fclose($pipes[2]);
    $processStatus = proc_close($process);
    $session = is_string($apiOutput) ? json_decode($apiOutput, true) : null;
    $ssoUrl = is_array($session) ? ($session['data']['url'] ?? null) : null;
    $sso = is_string($ssoUrl) ? parse_url($ssoUrl) : false;
    if ($processStatus !== 0 || !is_array($session) || ($session['metadata']['result'] ?? null) !== 1
        || !is_array($sso) || ($sso['scheme'] ?? null) !== 'https'
        || !is_string($sso['host'] ?? null)
        || preg_match('/\A[a-zA-Z0-9.-]{1,253}\z/', $sso['host']) !== 1
        || ($sso['port'] ?? 2087) !== 2087
        || isset($sso['user']) || isset($sso['pass']) || isset($sso['fragment'])
        || !is_string($sso['path'] ?? null)
        || preg_match('~\A/cpsess[0-9]{10}/login/?\z~', $sso['path']) !== 1
        || !is_string($sso['query'] ?? null)) {
        throw new RuntimeException('cPanel did not provide a valid WHM SSO session');
    }
    $host = $sso['host'];
    $ssoPath = $sso['path'] . '?' . $sso['query'];
    $login = $followSameSessionRedirects($host, $ssoPath, $cookieFile);
    $result['sso'] = $login['code'] >= 200 && $login['code'] < 400;

    $sessionPrefix = preg_match('~\A(/cpsess[0-9]{10})~', $sso['path'], $match) === 1 ? $match[1] : null;
    if (!$result['sso'] || $sessionPrefix === null) {
        throw new RuntimeException('cPanel SSO authentication failed');
    }
    $reportPath = $sessionPrefix . '/cgi/addon_open_redis_manager.php';
    $page = $followSameSessionRedirects($host, $reportPath, $cookieFile);
    $result['root'] = str_contains($page['body'], 'Configure report-only thresholds');
    $result['form'] = $page['code'] === 200 && $result['root']
        && str_contains($page['body'], 'Security and abuse review')
        && str_contains($page['body'], 'Generate report-only review');
    if (!$result['form']) {
        throw new RuntimeException('Authenticated WHM page did not render the security report form');
    }

    // The page GET immediately above uses the fleet.list broker rate bucket.
    // A real user submits after the page is rendered; don't race that 1/sec limit.
    if (!$fastMode) {
        usleep(1_100_000);
    }
    $summary = $request($host, $reportPath, $cookieFile, ['orm_action' => 'fleet.summary'],
        'https://' . $host . ':2087' . $reportPath);
    $result['summary'] = $summary['code'] === 200
        && str_contains($summary['body'], 'Verified fleet summary');

    if ($fleetSummaryOnly && !$result['summary']) {
        throw new RuntimeException('WHM fleet-summary POST did not render the expected summary markup');
    }
    if ($fleetSummaryFast
        && (!str_contains($summary['body'], 'Security and abuse review')
            || !str_contains($summary['body'], 'Generate report-only review'))) {
        throw new RuntimeException('Rapid fleet-list throttling hid the WHM security report form');
    }

    if (!$fleetSummaryOnly && !$confirmPolicyRoundtrip) {
    $beforeAudit = (new \Orm\Security\WhmAuditLog())->read(max(0, time() - 10), time() + 1, [
        'action' => 'security.report', 'result' => 'success',
    ]);
    if (!is_array($beforeAudit) || ($beforeAudit['success'] ?? false) !== true) {
        throw new RuntimeException('Could not establish the pre-report audit baseline');
    }
    $beforeCount = (int) ($beforeAudit['record_count'] ?? 0);
    $reportStartedAt = time();
    // The fleet-summary POST above consumes a separate 1/sec broker bucket.
    // Let it expire before the report requests fresh summary metrics.
    if (!$fastMode) {
        usleep(1_100_000);
    }
    $report = $request($host, $reportPath, $cookieFile, ['orm_action' => 'security.report'],
        'https://' . $host . ':2087' . $reportPath);
    $reportBody = $report['body'];
    $requireValkeyEvidence = getenv('ORM_LIVE_REQUIRE_VALKEY_EVIDENCE') === '1';
    $requirePodmanEvidence = getenv('ORM_LIVE_REQUIRE_PODMAN_EVIDENCE') === '1';
    $requirePartialPodmanEvidence = getenv('ORM_LIVE_REQUIRE_PARTIAL_PODMAN_EVIDENCE') === '1';
    $requireUnavailablePodmanEvidence = getenv('ORM_LIVE_REQUIRE_UNAVAILABLE_PODMAN_EVIDENCE') === '1';
    $valkeyFindingsRendered = !$requireValkeyEvidence || (
        str_contains($reportBody, '<strong>Managed Backend Coverage</strong>')
        && str_contains($reportBody, '1 managed instance.')
        && str_contains($reportBody, '0 Redis and 1 Valkey')
        && str_contains($reportBody, '<strong>Valkey Operation Rate</strong>')
        && str_contains($reportBody, '1 backend instance.')
        && str_contains($reportBody, '<strong>Valkey Eviction Rate</strong>')
        && str_contains($reportBody, '<strong>Valkey Operation Rate</strong>')
        && str_contains($reportBody, '<strong>Valkey Client Authentication Failures</strong>')
    );
    $podmanFindingsRendered = !$requirePodmanEvidence || (
        str_contains($reportBody, '<strong>Podman Eviction Rate</strong>')
        && str_contains($reportBody, '<strong>Podman Operation Rate</strong>')
        && str_contains($reportBody, '<strong>Podman Authentication Failures</strong>')
    );
    $partialPodmanFindingsRendered = !$requirePartialPodmanEvidence || (
        str_contains($reportBody, '1 EA Podman containers discovered (1 Redis, 0 Valkey); 1 were probed, 0 responded, 1 could not be measured, and 0 were skipped by scan bounds; 0 accounts could not be verified.')
        && str_contains($reportBody, 'Podman metrics are separate from ORM-managed accounts.')
        && str_contains($reportBody, 'Treat skipped, unmeasured, or partial Podman coverage as unknown;')
        && str_contains($reportBody, '<strong>Podman Metrics Coverage</strong> (unknown)')
        && str_contains($reportBody, '<strong>Podman Counter Rates Unknown</strong> (unknown)')
        && str_contains($reportBody, '(incomplete_scan)')
    );
    $unavailablePodmanFindingsRendered = !$requireUnavailablePodmanEvidence || (
        str_contains($reportBody, 'EA Podman Redis/Valkey coverage is unavailable, invalid, or older than 30 minutes; these services were not measured.')
        && str_contains($reportBody, 'Unknown containers are excluded from ORM-managed account totals.')
        && str_contains($reportBody, 'No continuity-verified Podman counter window is available.')
        && str_contains($reportBody, '<strong>Podman Metrics Unknown</strong> (unknown)')
        && str_contains($reportBody, '<strong>Podman Counter Rates Unknown</strong> (unknown)')
    );
    $result['rendered'] = $report['code'] === 200
        && str_contains($reportBody, 'Security and abuse review')
        && preg_match('/Generated [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z/', $reportBody) === 1
        && $valkeyFindingsRendered && $podmanFindingsRendered && $partialPodmanFindingsRendered
        && $unavailablePodmanFindingsRendered;
    $audit = (new \Orm\Security\WhmAuditLog())->read(max(0, $reportStartedAt - 2), time() + 1, [
        'action' => 'security.report', 'result' => 'success',
    ]);
    $result['audit'] = is_array($audit) && ($audit['success'] ?? false) === true
        && (int) ($audit['record_count'] ?? 0) > $beforeCount
        && count(array_filter($audit['records'] ?? [], static fn (array $record): bool =>
            is_string($record['timestamp_utc'] ?? null)
            && strtotime($record['timestamp_utc']) >= $reportStartedAt
            && ($record['state'] ?? null) === 'generated')) > 0;
    if (!$result['rendered']) {
        $title = preg_match('/<title[^>]*>(.*?)<\/title>/is', $reportBody, $titleMatch) === 1
            ? strtolower(trim(strip_tags($titleMatch[1]))) : '';
        $titleClass = $title === '' ? 'missing'
            : (str_contains($title, 'open redis manager') ? 'orm'
                : (str_contains($title, 'webhost manager') || preg_match('/\bwhm\b/', $title) === 1 ? 'whm'
                    : (preg_match('/login|sign in/', $title) === 1 ? 'login'
                        : (preg_match('/error|failure/', $title) === 1 ? 'error' : 'other'))));
        $pageClass = str_contains($title, 'open redis manager') ? 'orm'
            : (str_contains($title, 'login') ? 'login' : (str_contains($title, 'home') ? 'home' : 'other'));
        $diagnostics = 'HTTP ' . $report['code']
            . '; redirect=' . ($report['location'] !== null ? 'yes' : 'no')
            . '; page=' . $pageClass
            . '; invalid_token=' . (stripos($reportBody, 'Invalid Security Token') !== false ? 'yes' : 'no')
            . '; csrf_error=' . (stripos($reportBody, 'CSRF') !== false ? 'yes' : 'no')
            . '; session_expired=' . (stripos($reportBody, 'session has expired') !== false ? 'yes' : 'no')
            . '; throttled=' . (stripos($reportBody, 'limited to one request per minute') !== false ? 'yes' : 'no')
            . '; report_heading=' . (str_contains($reportBody, 'Security and abuse review') ? 'yes' : 'no')
            . '; form_still_present=' . (str_contains($reportBody, 'Generate report-only review') ? 'yes' : 'no')
            . '; generated_label=' . (str_contains($reportBody, 'Generated ') ? 'yes' : 'no')
            . '; report_timestamp=' . (preg_match('/Generated [0-9]{4}-/', $reportBody) === 1 ? 'yes' : 'no')
            . '; body_bytes=' . strlen($reportBody)
            . '; summary_rendered=' . ($result['summary'] ? 'yes' : 'no')
            . '; response_type=' . (str_starts_with((string) $report['content_type'], 'text/html') ? 'html'
                : (str_starts_with((string) $report['content_type'], 'application/json') ? 'json' : 'other'))
            . '; title_class=' . $titleClass
            . '; html_document=' . (preg_match('/\A\s*<!doctype html|\A\s*<html\b/i', $reportBody) === 1 ? 'yes' : 'no')
            . '; whm_shell=' . (stripos($reportBody, 'WebHost Manager') !== false ? 'yes' : 'no')
            . '; php_error_marker=' . (preg_match('/fatal error|uncaught (?:error|exception|typeerror)/i', $reportBody) === 1 ? 'yes' : 'no')
            . '; audit_event=' . ($result['audit'] ? 'yes' : 'no');
        if ($requirePodmanEvidence) {
            $diagnostics .= '; podman_findings=' . ($podmanFindingsRendered ? 'yes' : 'no');
        }
        if ($requirePartialPodmanEvidence) {
            $diagnostics .= '; partial_podman_findings=' . ($partialPodmanFindingsRendered ? 'yes' : 'no');
        }
        if ($requireUnavailablePodmanEvidence) {
            $diagnostics .= '; unavailable_podman_findings=' . ($unavailablePodmanFindingsRendered ? 'yes' : 'no');
        }
        throw new RuntimeException('WHM POST did not render a generated report (' . $diagnostics . ')');
    }
    if (!$result['audit']) {
        throw new RuntimeException('WHM report audit event was not verified');
    }
    }
    if ($confirmPolicyRoundtrip) {
        $policyBaseline = $readThresholds($page['body']);
        if (!is_array($policyBaseline)) {
            throw new RuntimeException('The report threshold values could not be read from the authenticated page');
        }
        $policyFileSnapshot = $readPolicyFile();
        $storedPolicy = ($policyFileSnapshot['exists'] ?? false) === true
            ? json_decode((string) ($policyFileSnapshot['contents'] ?? ''), true, 8, JSON_THROW_ON_ERROR)
            : \Orm\Security\WhmSecurityReportPolicyStore::defaults();
        $normalizedPolicy = \Orm\Security\WhmSecurityReportPolicyStore::normalize($storedPolicy);
        $renderedPolicyThresholds = [
            'evictions_per_window' => $policyBaseline['security_evictions_threshold'],
            'operations_per_second' => $policyBaseline['security_operations_threshold'],
            'auth_failures_per_window' => $policyBaseline['security_auth_failures_threshold'],
        ];
        if (!is_array($normalizedPolicy) || $normalizedPolicy['thresholds'] !== $renderedPolicyThresholds) {
            throw new RuntimeException('The rendered thresholds do not match the safely read policy file');
        }
        $policyForm = ['orm_action' => 'security.policy.update', ...$policyBaseline];
        $expectedSavedPolicyContents = json_encode([
            'version' => 1,
            'thresholds' => [
                'evictions_per_window' => $policyBaseline['security_evictions_threshold'],
                'operations_per_second' => $policyBaseline['security_operations_threshold'],
                'auth_failures_per_window' => $policyBaseline['security_auth_failures_threshold'],
            ],
        ], JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR) . "\n";
        $referer = 'https://' . $host . ':2087' . $reportPath;
        $policyAuditWindowStart = time() + 1;
        while (time() < $policyAuditWindowStart) {
            usleep(10_000);
        }
        $beforePolicyAudit = $readPolicyEvents($policyAuditWindowStart);
        if (!is_array($beforePolicyAudit)) {
            throw new RuntimeException('Could not establish the pre-policy audit baseline');
        }
        $withoutToken = $request($host, '/cgi/addon_open_redis_manager.php', $cookieFile, $policyForm, $referer);
        $result['csrf_missing_token_denied'] = $csrfDenied($withoutToken);

        $sessionPathMatch = [];
        if (preg_match('~\A/cpsess([0-9]{10})(/.*)\z~', $reportPath, $sessionPathMatch) !== 1) {
            throw new RuntimeException('The WHM session route could not be validated');
        }
        $sessionDigits = $sessionPathMatch[1];
        $replacementDigit = $sessionDigits[0] === '0' ? '1' : '0';
        $mismatchedPath = '/cpsess' . $replacementDigit . substr($sessionDigits, 1) . $sessionPathMatch[2];
        $mismatched = $request($host, $mismatchedPath, $cookieFile, $policyForm, $referer);
        $result['csrf_mismatched_token_denied'] = $csrfDenied($mismatched);

        $afterInvalidTokens = $followSameSessionRedirects($host, $reportPath, $cookieFile);
        $result['csrf_state_unchanged'] = $result['csrf_missing_token_denied']
            && $result['csrf_mismatched_token_denied']
            && $afterInvalidTokens['code'] === 200
            && $readThresholds($afterInvalidTokens['body']) === $policyBaseline;
        $afterInvalidPolicyAudit = $readPolicyEvents($policyAuditWindowStart);
        $result['csrf_audit_unchanged'] = is_array($afterInvalidPolicyAudit)
            && (int) ($afterInvalidPolicyAudit['record_count'] ?? -1)
                === (int) ($beforePolicyAudit['record_count'] ?? -2);
        $result['csrf_policy_file_unchanged'] = $readPolicyFile() === $policyFileSnapshot;
        if (!$result['csrf_state_unchanged']) {
            throw new RuntimeException('The supported threshold action was not safely denied for invalid session routes');
        }
        if (!$result['csrf_audit_unchanged'] || !$result['csrf_policy_file_unchanged']) {
            throw new RuntimeException('The invalid session routes changed policy-file state or successful audit records');
        }

        if ($readPolicyFile() !== $policyFileSnapshot) {
            throw new RuntimeException('The report policy file changed concurrently before the valid-token request');
        }
        $policyRestoreNeeded = true;
        $validUpdate = $submitThresholds($host, $reportPath, $cookieFile, $policyBaseline);
        if (!$validUpdate['ok'] || $validUpdate['thresholds'] !== $policyBaseline) {
            throw new RuntimeException('The authenticated idempotent threshold update was not verified');
        }
        $result['policy_update_accepted'] = true;
        $afterValidPolicyAudit = $readPolicyEvents($policyAuditWindowStart);
        $result['policy_audit_written'] = is_array($afterValidPolicyAudit)
            && (int) ($afterValidPolicyAudit['record_count'] ?? 0)
                === (int) ($beforePolicyAudit['record_count'] ?? 0) + 1
            && count(array_filter($afterValidPolicyAudit['records'] ?? [], static fn (array $record): bool =>
                ($record['action'] ?? null) === 'security.thresholds.update'
                && ($record['result'] ?? null) === 'success'
                && ($record['state'] ?? null) === 'updated')) > 0;
        if (!$result['policy_audit_written']) {
            throw new RuntimeException('The valid-session policy audit event was not verified');
        }
        $result['policy_storage_restored'] = $restorePolicyFile($policyFileSnapshot, $expectedSavedPolicyContents);
        $policyRestoreNeeded = !$result['policy_storage_restored'];
        if (!$result['policy_storage_restored']) {
            throw new RuntimeException('The exact original report policy file state could not be restored safely');
        }
    }
} catch (Throwable $error) {
    if ($confirmPolicyRoundtrip && $policyRestoreNeeded && is_array($policyFileSnapshot)
        && is_string($expectedSavedPolicyContents)) {
        $result['policy_storage_restored'] = $restorePolicyFile($policyFileSnapshot, $expectedSavedPolicyContents);
        $policyRestoreNeeded = !$result['policy_storage_restored'];
    }
    $errorMessage = $error->getMessage();
    if ($confirmPolicyRoundtrip && !$result['policy_storage_restored'] && $policyRestoreNeeded) {
        $errorMessage .= ' The exact original policy file state could not be safely restored; inspect the report policy before further use.';
    }
    fwrite(STDERR, "Live WHM report-form smoke failed: " . $errorMessage . "\n");
    $exitCode = 1;
} finally {
    @unlink($cookieFile);
    @rmdir($temporaryDirectory);
}

if (isset($exitCode) && $exitCode !== 0) {
    fwrite(STDOUT, 'Checks: sso=' . ($result['sso'] ? 'pass' : 'fail')
        . ' root=' . ($result['root'] ? 'pass' : 'fail')
        . ' form=' . ($result['form'] ? 'pass' : 'fail')
        . ' summary=' . ($result['summary'] ? 'pass' : 'fail')
        . ' rendered=' . ($result['rendered'] ? 'pass' : 'fail')
        . ' audit=' . ($result['audit'] ? 'pass' : 'fail')
        . ' policy_update_accepted=' . ($result['policy_update_accepted'] ? 'pass' : 'not-run')
        . ' policy_storage_restored=' . ($result['policy_storage_restored'] ? 'pass' : 'not-run')
        . ' csrf_missing_token_denied=' . ($result['csrf_missing_token_denied'] ? 'pass' : 'not-run')
        . ' csrf_mismatched_token_denied=' . ($result['csrf_mismatched_token_denied'] ? 'pass' : 'not-run')
        . ' csrf_state_unchanged=' . ($result['csrf_state_unchanged'] ? 'pass' : 'not-run')
        . ' csrf_audit_unchanged=' . ($result['csrf_audit_unchanged'] ? 'pass' : 'not-run')
        . ' csrf_policy_file_unchanged=' . ($result['csrf_policy_file_unchanged'] ? 'pass' : 'not-run')
        . ' policy_audit_written=' . ($result['policy_audit_written'] ? 'pass' : 'not-run') . "\n");
    exit($exitCode);
}

if ($fleetSummaryOnly) {
    $mode = $fleetSummaryFast ? 'fast ' : '';
    fwrite(STDOUT, "Live WHM {$mode}fleet-summary form passed: authenticated SSO; form rendered; read-only summary POST rendered.\n");
} elseif ($confirmPolicyRoundtrip) {
    fwrite(STDOUT, "Live WHM policy-token smoke passed: installed source hashes matched; missing and mismatched token routes were denied without changing thresholds or writing success audit events; the valid-session idempotent update and its audit event were verified; the exact original policy file state was restored.\n");
} elseif (getenv('ORM_LIVE_REQUIRE_PODMAN_EVIDENCE') === '1') {
    fwrite(STDOUT, "Live WHM Podman report form passed: authenticated SSO; Podman eviction, operation, and optional authentication findings rendered; audit event verified.\n");
} elseif (getenv('ORM_LIVE_REQUIRE_PARTIAL_PODMAN_EVIDENCE') === '1') {
    fwrite(STDOUT, "Live WHM partial Podman report passed: authenticated SSO; synthetic incomplete-scan coverage rendered as unknown; audit event verified.\n");
} elseif (getenv('ORM_LIVE_REQUIRE_UNAVAILABLE_PODMAN_EVIDENCE') === '1') {
    fwrite(STDOUT, "Live WHM unavailable Podman report passed: missing summary rendered coverage and counter rates as unknown; audit event verified.\n");
} elseif (getenv('ORM_LIVE_REQUIRE_VALKEY_EVIDENCE') === '1') {
    fwrite(STDOUT, "Live WHM Valkey report form passed: authenticated SSO; eviction, operation, and optional authentication findings rendered; audit event verified.\n");
} else {
    fwrite(STDOUT, "Live WHM report form passed: authenticated SSO; form rendered; report POST rendered; audit event verified.\n");
}
