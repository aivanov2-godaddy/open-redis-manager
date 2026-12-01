<?php
declare(strict_types=1);

/** Execute isolated copies of both post hooks with an unreachable broker. */
$root = dirname(__DIR__);
$temp = sys_get_temp_dir() . '/orm-hook-delivery-' . bin2hex(random_bytes(8));
if (!mkdir($temp, 0700)) {
    throw new RuntimeException('Could not create the hook fixture directory.');
}
$stub = $temp . '/audit-stub.php';
file_put_contents($stub, <<<'PHP'
<?php
namespace Orm\Security;
final class WhmAuditEventWriter {
    public static function accountHookDeliveryUnconfirmed(string $action): bool {
        fwrite(STDOUT, "audit:$action\n");
        return getenv('ORM_TEST_AUDIT_FAIL') !== '1';
    }
}
PHP);
$checks = 0;
try {
    foreach (['create', 'remove'] as $kind) {
        $class = $kind === 'create' ? 'AccountCreateHook' : 'AccountRemoveHook';
        $source = file_get_contents($root . '/bin/orm-account-' . $kind . '-hook.php');
        if (!is_string($source)) {
            throw new RuntimeException('Hook fixture source is unavailable.');
        }
        $source = str_replace(
            ["'/usr/local/cpanel/3rdparty/orm/src/Orm/Cpanel/$class.php'",
                "'/usr/local/cpanel/3rdparty/orm/src/Orm/Security/WhmAuditEventWriter.php'",
                'unix:///run/orm/broker.sock'],
            [var_export($root . '/src/Orm/Cpanel/' . $class . '.php', true), var_export($stub, true),
                'unix:///orm-unreachable-test-socket'],
            $source,
            $replacementCount
        );
        if ($replacementCount !== 3) {
            throw new RuntimeException('Hook fixture could not isolate its dependencies.');
        }
        $script = $temp . '/' . $kind . '.php';
        file_put_contents($script, $source);
        $valid = $kind === 'create'
            ? ['context' => 'Whostmgr::Accounts::Create', 'data' => ['user' => 'privateacct']]
            : ['context' => ['category' => 'Whostmgr', 'event' => 'Accounts::Remove', 'point' => 'main', 'stage' => 'post'],
                'data' => ['user' => 'privateacct']];
        $expected = $kind === 'create' ? 'auto_provision' : 'account.remove.cleanup';
        foreach (['valid', 'invalid', 'audit_unavailable'] as $scenario) {
            putenv('ORM_TEST_AUDIT_FAIL=' . ($scenario === 'audit_unavailable' ? '1' : '0'));
            $process = proc_open([PHP_BINARY, $script], [0 => ['pipe', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']], $pipes);
            if (!is_resource($process)) {
                throw new RuntimeException('Could not start the hook fixture.');
            }
            fwrite($pipes[0], $scenario === 'invalid' ? '{invalid' : json_encode($valid, JSON_THROW_ON_ERROR));
            fclose($pipes[0]);
            $stdout = stream_get_contents($pipes[1]);
            $stderr = stream_get_contents($pipes[2]);
            fclose($pipes[1]);
            fclose($pipes[2]);
            $exit = proc_close($process);
            $wantOutput = $scenario === 'invalid' ? '' : "audit:$expected\n";
            if ($exit !== 0 || $stdout !== $wantOutput || str_contains($stdout . $stderr, 'privateacct')
                || ($scenario === 'audit_unavailable' && !str_contains($stderr, 'audit are unconfirmed'))
                || ($scenario !== 'audit_unavailable' && $stderr !== '')) {
                throw new RuntimeException("$kind hook $scenario fixture failed.");
            }
            ++$checks;
        }
        unlink($script);
    }
} finally {
    putenv('ORM_TEST_AUDIT_FAIL');
    foreach (['create.php', 'remove.php', 'audit-stub.php'] as $name) {
        if (is_file($temp . '/' . $name)) {
            unlink($temp . '/' . $name);
        }
    }
    rmdir($temp);
}
fwrite(STDOUT, "Hook delivery fixture checks passed: $checks\n");
