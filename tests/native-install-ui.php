<?php
declare(strict_types=1);

$page = file_get_contents(dirname(__DIR__) . '/packaging/whm/cgi/addon_open_redis_manager.php');
$readOnlyStatus = is_string($page) && str_contains($page, 'SessionRequestGuard::allowsWhmRead($_SERVER)')
    && str_contains($page, "['orm_action' => 'native.status']");
if (!$readOnlyStatus) {
    throw new RuntimeException('The root WHM page must detect native package status on its authenticated GET route');
}
$start = is_string($page) ? strpos($page, '<section aria-labelledby="orm-native-install-title">') : false;
$end = $start === false ? false : strpos($page, '</section>', $start);
if ($start === false || $end === false) { throw new RuntimeException('Native installer section not found'); }
$template = substr($page, $start, $end + strlen('</section>') - $start);
$render = static function (?array $nativeInstallResult, bool $nativeInstallEnabled = false) use ($template): string {
    ob_start();
    try { eval('?>' . $template); return (string) ob_get_clean(); }
    catch (Throwable $e) { ob_end_clean(); throw $e; }
};
$empty = $render(['state' => 'none']);
if (str_contains($empty, 'value="native.install"')
    || !str_contains($empty, 'Native installation is disabled by default')) {
    throw new RuntimeException('Default-off rollout must not render an install form');
}
$enabled = $render(['state' => 'none'], true);
if (!str_contains($enabled, 'value="native.install"') || !str_contains($enabled, 'name="native_confirm" value="1" required')
    || !str_contains($enabled, 'ORM does not provide a package transaction preview')
    || !str_contains($enabled, 'resolves current dependencies at execution time')
    || !str_contains($enabled, 'configured DNF plugins')
    || !str_contains($enabled, '<code>valkey</code> system user and group')
    || !str_contains($enabled, 'valkey-sentinel.service')
    || !str_contains($enabled, 'logrotate.timer')
    || !str_contains($enabled, 'package timers')) {
    throw new RuntimeException('The empty-job state lacks confirmation or transaction disclosure');
}
foreach (['already_installed', 'prepared', 'running', 'recovery_required', 'running_or_unknown', 'unavailable', 'succeeded', 'denied'] as $state) {
    $html = $render(['state' => $state], true);
    if (str_contains($html, 'value="native.install"') || !str_contains($html, 'value="native.status"')) {
        throw new RuntimeException('The install form must remain hidden while state is ' . $state);
    }
    if ($state === 'recovery_required' && (!str_contains($html, 'value="native.reconcile"')
        || !str_contains($html, 'matching DNF receipt'))) {
        throw new RuntimeException('Recovery-required state must provide bounded operator reconciliation');
    }
    if ($state !== 'recovery_required' && str_contains($html, 'value="native.reconcile"')) {
        throw new RuntimeException('Reconciliation must remain hidden outside recovery-required state');
    }
    if (in_array($state, ['recovery_required', 'running_or_unknown'], true) && !str_contains($html, 'Do not retry')) {
        throw new RuntimeException('Uncertain states must prohibit automatic retry');
    }
}
$installed = $render(['state' => 'already_installed']);
if (!str_contains($installed, 'The fixed Valkey package is already installed')
    || str_contains($installed, 'value="native.install"')) {
    throw new RuntimeException('An installed Valkey package must be reported without an install form');
}
echo "Native install UI state checks passed: 10\n";
