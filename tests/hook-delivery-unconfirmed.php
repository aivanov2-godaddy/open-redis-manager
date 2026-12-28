<?php
declare(strict_types=1);

/** Execute isolated post-hook copies against a loopback broker fixture. */
$root = dirname(__DIR__);
$temp = sys_get_temp_dir() . '/orm-hook-delivery-' . bin2hex(random_bytes(8));
if (!mkdir($temp, 0700)) {
    throw new RuntimeException('Could not create the hook fixture directory.');
}
$stub = $temp . '/audit-stub.php';
$queueStub = $temp . '/queue-stub.php';
$malformedStub = $temp . '/bad-audit.php';
file_put_contents($queueStub, <<<'PHP'
<?php
namespace Orm\Cpanel;
final class HookRecoveryQueue {
    public function enqueue(string $action, string $username): ?string {
        file_put_contents(getenv('ORM_TEST_QUEUE_PATH'), 'e', FILE_APPEND);
        return getenv('ORM_TEST_QUEUE_FAIL') === 'enqueue' ? null : str_repeat('a', 32);
    }
    public function complete(string $id): bool {
        file_put_contents(getenv('ORM_TEST_QUEUE_PATH'), 'c', FILE_APPEND);
        return getenv('ORM_TEST_QUEUE_FAIL') !== 'complete';
    }
}
PHP);
file_put_contents($stub, <<<'PHP'
<?php
namespace Orm\Security;
final class WhmAuditEventWriter {
    public static function accountHookEvent(string $action, string $state): bool {
        fwrite(STDOUT, "audit:$action:$state\n");
        return getenv('ORM_TEST_AUDIT_FAIL') !== '1';
    }
}
PHP);
file_put_contents($malformedStub, "<?php this is not valid PHP !!!\n");
$checks = 0;
try {
    foreach (['create', 'remove'] as $kind) {
        $class = $kind === 'create' ? 'AccountCreateHook' : 'AccountRemoveHook';
        $source = file_get_contents($root . '/bin/orm-account-' . $kind . '-hook.php');
        if (!is_string($source)) {
            throw new RuntimeException('Hook fixture source is unavailable.');
        }
        $valid = $kind === 'create'
            ? ['context' => 'Whostmgr::Accounts::Create', 'data' => ['user' => 'privateacct']]
            : ['context' => ['category' => 'Whostmgr', 'event' => 'Accounts::Remove', 'point' => 'main', 'stage' => 'post'],
                'data' => ['user' => 'privateacct']];
        $action = $kind === 'create' ? 'auto_provision' : 'account.remove.cleanup';
        $successOutcome = $kind === 'create' ? 'provisioned' : 'removed';
        $failureOutcome = $kind === 'create' ? 'failed' : 'cleanup_pending';
        $structured = ['version' => 1, 'username' => 'privateacct', 'action' => $action,
            'success' => true, 'outcome' => $successOutcome, 'audit_logged' => true];
        $failed = ['version' => 1, 'username' => 'privateacct', 'action' => $action,
            'success' => false, 'outcome' => $failureOutcome,
            'error' => $kind === 'create' ? 'service_failed' : 'service_unavailable', 'audit_logged' => true];
        if ($kind === 'create') {
            $structured['state'] = 'running';
            $failed['state'] = 'unavailable';
        }
        $noOutcomeFailure = ['version' => 1, 'username' => 'privateacct', 'action' => $action,
            'success' => false, 'error' => 'operation_failed', 'audit_logged' => true];
        $cases = [
            'unavailable' => [null, 'delivery_unconfirmed', 'valid'],
            'invalid_event' => [null, null, 'invalid'],
            'audit_write_failed' => [null, 'delivery_unconfirmed', 'fail'],
            'missing_audit_dependency' => [null, 'delivery_unconfirmed', 'missing'],
            'malformed_audit_dependency' => [null, 'delivery_unconfirmed', 'malformed'],
            'complete_success' => [$structured, null, 'valid'],
            'queue_unavailable' => [$structured, null, 'queue_enqueue_fail'],
            'queue_complete_failed' => [$structured, null, 'queue_complete_fail'],
            'complete_failure' => [$failed, null, 'valid'],
            'failure_without_outcome' => [$noOutcomeFailure, null, 'valid'],
            'success_audit_false' => [array_replace($structured, ['audit_logged' => false]), 'audit_unconfirmed', 'valid'],
            'failure_audit_false' => [array_replace($failed, ['audit_logged' => false]), 'audit_unconfirmed', 'valid'],
            'failure_audit_missing' => [array_diff_key($noOutcomeFailure, ['audit_logged' => true]), 'audit_unconfirmed', 'valid'],
            'invalid_audit_type' => [array_replace($structured, ['audit_logged' => 'true']), 'outcome_unconfirmed', 'valid'],
            'unknown_error' => [array_replace($failed, ['error' => 'unrecognized_error']), 'outcome_unconfirmed', 'valid'],
            'early_failure_unknown_error' => [array_replace($noOutcomeFailure, ['error' => 'unrecognized_error']), 'outcome_unconfirmed', 'valid'],
            'wrong_error_for_early_failure' => [array_replace($noOutcomeFailure,
                ['error' => $kind === 'create' ? 'service_failed' : 'cleanup_pending']), 'outcome_unconfirmed', 'valid'],
            'wrong_error_for_normal_failure' => [array_replace($failed,
                ['error' => $kind === 'create' ? 'not_authorized' : 'operation_failed']), 'outcome_unconfirmed', 'valid'],
            'extra_field' => [array_replace($structured, ['extra' => 'ignored']), 'outcome_unconfirmed', 'valid'],
            'numeric_extra_field' => [array_replace($structured, [1 => 'ignored']), 'outcome_unconfirmed', 'valid'],
            'rate_limited' => [['version' => 1, 'success' => false, 'error' => 'rate_limited'], 'broker_rejected', 'valid'],
            'denied' => [['version' => 1, 'success' => false, 'error' => 'not_authorized'], 'broker_rejected', 'valid'],
            'generic_failure' => [['version' => 1, 'success' => false, 'error' => 'operation_failed'], 'outcome_unconfirmed', 'valid'],
            'wrong_account' => [array_replace($structured, ['username' => 'wrongacct']), 'outcome_unconfirmed', 'valid'],
            'malformed_reply' => ['{bad', 'delivery_unconfirmed', 'valid'],
        ];
        if ($kind === 'create') {
            $cases['known_account_failure'] = [array_replace($failed,
                ['error' => 'account_unavailable']), null, 'valid'];
            $cases['missing_state'] = [array_diff_key($structured, ['state' => true]), 'outcome_unconfirmed', 'valid'];
            $cases['unknown_state'] = [array_replace($structured, ['state' => 'unexpected']), 'outcome_unconfirmed', 'valid'];
            $cases['failure_missing_state'] = [array_diff_key($failed, ['state' => true]), 'outcome_unconfirmed', 'valid'];
        } else {
            $cases['unexpected_state'] = [array_replace($structured, ['state' => 'running']), 'outcome_unconfirmed', 'valid'];
        }
        foreach ($cases as $scenario => [$reply, $expected, $mode]) {
            $queueTrace = $temp . '/queue-trace';
            file_put_contents($queueTrace, '');
            putenv('ORM_TEST_QUEUE_PATH=' . $queueTrace);
            $listener = null;
            $socket = 'unix://' . str_replace('\\', '/', $temp) . '/no-listener-' . bin2hex(random_bytes(8));
            if ($reply !== null) {
                $listener = stream_socket_server('tcp://127.0.0.1:0', $errno, $error);
                if (!is_resource($listener)) {
                    throw new RuntimeException('Could not start the broker fixture.');
                }
                $socket = 'tcp://' . stream_socket_get_name($listener, false);
            }
            $writer = match ($mode) {
                'missing' => $temp . '/absent-audit.php',
                'malformed' => $malformedStub,
                default => $stub,
            };
            $fixture = str_replace(
                ["'/usr/local/cpanel/3rdparty/orm/src/Orm/Cpanel/$class.php'",
                    "'/usr/local/cpanel/3rdparty/orm/src/Orm/Security/WhmAuditEventWriter.php'",
                    "'/usr/local/cpanel/3rdparty/orm/src/Orm/Cpanel/HookRecoveryQueue.php'",
                    'unix:///run/orm/broker.sock'],
                [var_export($root . '/src/Orm/Cpanel/' . $class . '.php', true), var_export($writer, true),
                    var_export($queueStub, true), $socket],
                $source, $replacementCount
            );
            if ($replacementCount !== 4) {
                throw new RuntimeException('Hook fixture could not isolate its dependencies.');
            }
            $script = $temp . '/' . $kind . '.php';
            file_put_contents($script, $fixture);
            putenv('ORM_TEST_AUDIT_FAIL=' . ($mode === 'fail' ? '1' : '0'));
            putenv('ORM_TEST_QUEUE_FAIL=' . ($mode === 'queue_enqueue_fail' ? 'enqueue'
                : ($mode === 'queue_complete_fail' ? 'complete' : '')));
            $process = proc_open([PHP_BINARY, $script], [0 => ['pipe', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']], $pipes);
            if (!is_resource($process)) {
                throw new RuntimeException('Could not start the hook fixture.');
            }
            fwrite($pipes[0], $mode === 'invalid' ? '{invalid' : json_encode($valid, JSON_THROW_ON_ERROR));
            fclose($pipes[0]);
            if (is_resource($listener)) {
                $client = stream_socket_accept($listener, 5);
                if (!is_resource($client)) {
                    throw new RuntimeException('Hook did not reach the broker fixture.');
                }
                stream_set_timeout($client, 5);
                stream_get_contents($client, 4097);
                fwrite($client, (is_string($reply) ? $reply : json_encode($reply, JSON_THROW_ON_ERROR)) . "\n");
                fclose($client);
                fclose($listener);
            }
            $stdout = stream_get_contents($pipes[1]);
            $stderr = stream_get_contents($pipes[2]);
            fclose($pipes[1]);
            fclose($pipes[2]);
            $exit = proc_close($process);
            $queueResult = file_get_contents($queueTrace);
            unlink($queueTrace);
            $wantOutput = $expected === null || in_array($mode, ['missing', 'malformed'], true) ? '' : "audit:$action:$expected\n";
            if ($mode === 'queue_enqueue_fail') $wantOutput = "audit:$action:recovery_unavailable\n";
            if ($mode === 'queue_complete_fail') $wantOutput = "audit:$action:recovery_completion_unconfirmed\n";
            $needsWarning = in_array($mode, ['fail', 'missing', 'malformed'], true);
            $queueWarning = $mode === 'queue_enqueue_fail' ? 'recovery record is unavailable'
                : ($mode === 'queue_complete_fail' ? 'recovery record needs review' : null);
            if ($exit !== 0 || $stdout !== $wantOutput || str_contains($stdout . $stderr, 'privateacct')
                || $queueResult !== ($scenario === 'invalid_event' ? ''
                    : (in_array($scenario, ['complete_success', 'queue_complete_failed'], true) ? 'ec' : 'e'))
                || ($needsWarning && !str_contains($stderr, 'status could not be audited'))
                || ($queueWarning !== null && !str_contains($stderr, $queueWarning))
                || (!$needsWarning && $queueWarning === null && $stderr !== '')) {
                throw new RuntimeException("$kind hook $scenario fixture failed.");
            }
            ++$checks;
        }
        unlink($script);
    }
} finally {
    putenv('ORM_TEST_AUDIT_FAIL');
    putenv('ORM_TEST_QUEUE_PATH');
    putenv('ORM_TEST_QUEUE_FAIL');
    foreach (['create.php', 'remove.php', 'audit-stub.php', 'queue-stub.php', 'queue-trace', 'bad-audit.php'] as $name) {
        if (is_file($temp . '/' . $name)) {
            unlink($temp . '/' . $name);
        }
    }
    rmdir($temp);
}
fwrite(STDOUT, "Hook delivery fixture checks passed: $checks\n");
