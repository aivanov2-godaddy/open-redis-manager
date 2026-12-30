<?php
declare(strict_types=1);

// Offline WHM support POST contract. No listener, installed WHM files or broker socket.
// CGI emits real headers when installed. CLI records header() calls in the child
// because CLI's headers_list() is empty, including after the page calls exit.
namespace Orm\Security {
    final class WhmAcl
    {
        public static function allowsAdministrativeAccess(?string $user): bool
        {
            // Model a reseller with administrative ACLs to exercise the separate root gate.
            return in_array($user, ['root', 'reseller'], true);
        }
    }
}

namespace {
    use Orm\Cpanel\BrokerClient;
    use Orm\Security\WhmSupportReport;

    require dirname(__DIR__) . '/src/Orm/Security/SessionRequestGuard.php';
    require dirname(__DIR__) . '/src/Orm/Security/WhmSupportReport.php';
    require dirname(__DIR__) . '/src/Orm/Cpanel/BrokerClient.php';

    function fixture(string $scenario, int $sampleTime): array
    {
        $source = json_decode(file_get_contents(__DIR__ . '/fixtures/whm-support-export.json'), true, 6, JSON_THROW_ON_ERROR);
        $source['diagnostics_captured_at'] = $source['usage']['sampled_at'] = $sampleTime;
        $source['usage']['connected_clients'] = $scenario === 'preview' ? 3 : 7;
        return $source;
    }

    $cases = [
        'preview' => ['support_export_mode' => 'preview'],
        'download' => [],
        'invalid-mode' => ['support_export_mode' => 'invalid'],
        'invalid-account' => ['username' => '../fixture'],
        'account-unavailable' => [],
        'rate-limited' => [],
        'malformed' => [],
        'wrong-account' => [],
        'audit-failed' => [],
        'nonroot' => [],
        'missing-session' => [],
    ];
    $scenario = getenv('ORM_SUPPORT_CASE');
    if (isset($cases[$scenario]) && in_array(PHP_SAPI, ['cli', 'cgi', 'cgi-fcgi'], true)) {
        if (PHP_SAPI === 'cli') {
            parse_str(stream_get_contents(STDIN), $_POST);
            $_SERVER['REQUEST_METHOD'] = getenv('REQUEST_METHOD');
            $_SERVER['REQUEST_URI'] = getenv('REQUEST_URI');
            $headers = [];
            function header(string $line): void { $GLOBALS['headers'][] = $line; }
            ob_start();
            register_shutdown_function(static function (): void {
                $body = ob_get_clean();
                if (http_response_code()) {
                    header('Status: ' . http_response_code());
                }
                echo implode("\r\n", $GLOBALS['headers']), "\r\n\r\n", $body;
            });
        }
        $fleetClient = new BrokerClient(static function (string $request) use ($scenario): string {
            if ($request !== "{\"operation\":\"fleet.support_export\",\"username\":\"ormfixture\",\"version\":1}\n") {
                throw new RuntimeException('Unexpected broker request');
            }
            if ($scenario === 'malformed') {
                return "private-invalid-payload\n";
            }
            $source = fixture($scenario, (int) getenv('ORM_SAMPLE_TIME'));
            $reply = match ($scenario) {
                'preview', 'download' => $source,
                'audit-failed' => array_replace($source, ['audit_logged' => false]),
                'wrong-account' => array_replace($source, ['username' => 'differentfixture']),
                'rate-limited' => ['success' => false, 'error' => 'rate_limited', 'version' => 1],
                'account-unavailable' => ['success' => false, 'error' => 'account_unavailable', 'version' => 1],
                default => throw new RuntimeException('Denied request reached the broker'),
            };
            return json_encode($reply, JSON_THROW_ON_ERROR) . "\n";
        });

        // Run the unedited guard, identity checks, controller (including exit), and
        // preview template. Skip platform bootstrap, maintenance and unrelated panels.
        $page = file_get_contents(dirname(__DIR__) . '/packaging/whm/cgi/addon_open_redis_manager.php');
        $fragment = static function (string $start, string $end) use ($page): string {
            $from = strpos($page, $start);
            $to = $from === false ? false : strpos($page, $end, $from);
            if ($to === false) {
                throw new RuntimeException('WHM support response section missing');
            }
            return substr($page, $from, $to - $from);
        };
        eval($fragment('if (\Orm\Security\SessionRequestGuard::rejectsMutation(', 'require_once '));
        eval($fragment('$authenticatedUser =', 'if ($authorized)'));
        eval($fragment('$supportReport = null;', '$fleetCommandMessage = null;'));
        eval('?>' . $fragment('<?php if ($supportReportMessage !== null)', '<?php if ($fleetSummaryMessage'));
        exit;
    }
    if (PHP_SAPI !== 'cli') {
        exit(1);
    }

    $checks = 0;
    $assert = static function (bool $ok, string $message) use (&$checks): void {
        ++$checks;
        if (!$ok) {
            throw new RuntimeException($message);
        }
    };
    $cgi = dirname(PHP_BINARY) . DIRECTORY_SEPARATOR . 'php-cgi' . (PHP_OS_FAMILY === 'Windows' ? '.exe' : '');
    $runners = ['cli' => [PHP_BINARY, '-n', '-d', 'disable_functions=header', __FILE__]];
    if (is_executable($cgi)) {
        $runners['cgi'] = [$cgi, '-n', '-d', 'expose_php=0'];
    }
    $sampleTime = time() - 15;
    $post = ['orm_action' => 'fleet.support_export', 'username' => 'ormfixture', 'support_export_mode' => 'download'];
    foreach ($runners as $runner => $command) {
        foreach ($cases as $case => $changes) {
            $label = "$runner $case";
            $form = http_build_query(array_replace($post, $changes));
            $process = proc_open($command, [0 => ['pipe', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']], $pipes, __DIR__, [
                'SCRIPT_FILENAME' => __FILE__, 'REDIRECT_STATUS' => '200', 'REQUEST_METHOD' => 'POST',
                'CONTENT_TYPE' => 'application/x-www-form-urlencoded', 'CONTENT_LENGTH' => (string) strlen($form),
                'REQUEST_URI' => ($case === 'missing-session' ? '' : '/cpsess0000000000') . '/cgi/addon_open_redis_manager.php',
                'REMOTE_USER' => $case === 'nonroot' ? 'reseller' : 'root',
                'ORM_SUPPORT_CASE' => $case, 'ORM_SAMPLE_TIME' => (string) $sampleTime,
            ]);
            if (!is_resource($process)) {
                throw new RuntimeException("Cannot launch $label");
            }
            fwrite($pipes[0], $form);
            fclose($pipes[0]);
            $response = stream_get_contents($pipes[1]);
            $errors = stream_get_contents($pipes[2]);
            fclose($pipes[1]);
            fclose($pipes[2]);
            $assert(proc_close($process) === 0 && $errors === '', "$label child completed cleanly");
            [$head, $body] = explode("\r\n\r\n", $response, 2);
            $headers = [];
            foreach (explode("\r\n", $head) as $line) {
                if ($line === '') { continue; }
                [$name, $value] = explode(': ', $line, 2);
                $headers[strtolower($name)][] = $value;
            }
            if ($case === 'missing-session') {
                $assert(str_starts_with($headers['status'][0] ?? '', '403') && $body === '', "$label denied before output");
                continue;
            }
            if ($case !== 'nonroot') {
                $assert(($headers['cache-control'] ?? []) === ['private, no-store, max-age=0']
                    && ($headers['pragma'] ?? []) === ['no-cache']
                    && ($headers['referrer-policy'] ?? []) === ['no-referrer']
                    && ($headers['x-content-type-options'] ?? []) === ['nosniff'], "$label private response headers");
            }
            if ($case === 'download') {
                $assert(($headers['content-type'] ?? []) === ['application/json; charset=utf-8']
                    && ($headers['content-length'] ?? []) === [(string) strlen($body)]
                    && count($headers['content-disposition'] ?? []) === 1
                    && preg_match('/\Aattachment; filename="orm-support-diagnostics-[0-9]{8}-[0-9]{6}\.json"\z/',
                        $headers['content-disposition'][0]) === 1, "$label bounded account-neutral attachment");
                $json = $body;
            } else {
                $assert(!isset($headers['content-disposition']) && !isset($headers['content-length'])
                    && !str_contains($head, 'application/json'), "$label cannot attach JSON");
                if ($case !== 'preview') {
                    $assert(!str_contains($body, 'orm-support-report') && !str_contains($body, 'schema_version')
                        && !str_contains($body, 'ormfixture') && !str_contains($body, 'differentfixture')
                        && !str_contains($body, 'private-invalid-payload')
                        && ($case === 'nonroot' ? trim($body) === '' : str_contains($body, 'role="alert"')),
                        "$label withholds the report");
                    if ($case === 'rate-limited') {
                        $assert(str_contains($body, 'Wait before requesting another support report'), "$label retry guidance");
                    }
                    continue;
                }
                $assert(str_contains($body, 'Support report preview for <code>ormfixture</code>')
                    && str_contains($body, '&quot;schema_version&quot;')
                    && preg_match('~<pre><code>(.*?)</code></pre>~s', $body, $match) === 1, "$label HTML preview");
                $json = html_entity_decode($match[1], ENT_QUOTES, 'UTF-8');
            }
            $report = json_decode($json, true, 8, JSON_THROW_ON_ERROR);
            $generated = strtotime($report['generated_at_utc']);
            $expected = WhmSupportReport::build(fixture($case, $sampleTime), $generated);
            $assert(!str_contains($json, 'ormfixture') && $report['partial'] === false
                && $json === WhmSupportReport::toJson($expected), "$label regenerates the account-neutral JSON from this request");
        }
    }
    echo 'WHM support response checks passed (' . implode(', ', array_keys($runners)) . ", $checks checks).\n";
}
