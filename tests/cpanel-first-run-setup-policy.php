<?php
declare(strict_types=1);

require dirname(__DIR__) . '/src/Orm/Cpanel/PodmanCacheDiscovery.php';

use Orm\Cpanel\PodmanCacheDiscovery;

$checks = 0;
$assert = static function (bool $condition, string $message) use (&$checks): void {
    ++$checks;
    if (!$condition) {
        fwrite(STDERR, "FAIL: {$message}\n");
        exit(1);
    }
};

$verifiedAbsent = PodmanCacheDiscovery::firstRunSetupPolicy(true, 'not-installed');
$assert($verifiedAbsent === ['show_wizard' => true, 'allow_podman_install' => true],
    'offer both setup choices and fixed Podman installation steps for a verified empty inventory');

$unknown = PodmanCacheDiscovery::firstRunSetupPolicy(true, 'unavailable');
$assert($unknown === ['show_wizard' => true, 'allow_podman_install' => false],
    'keep the first-run wizard visible while withholding Podman installation for unavailable inventory');

$futureUnknown = PodmanCacheDiscovery::firstRunSetupPolicy(true, 'future-unknown-state');
$assert($futureUnknown === ['show_wizard' => true, 'allow_podman_install' => false],
    'fail closed for unrecognized inventory states without hiding native backend discovery');

$verifiedInstalled = PodmanCacheDiscovery::firstRunSetupPolicy(true, 'installed');
$assert($verifiedInstalled === ['show_wizard' => false, 'allow_podman_install' => false],
    'avoid duplicate first-run setup when a verified account-owned Podman cache exists');

$configured = PodmanCacheDiscovery::firstRunSetupPolicy(false, 'not-installed');
$assert($configured === ['show_wizard' => false, 'allow_podman_install' => false],
    'hide first-run setup after an ORM-managed instance is configured');

// Render the tracked native wizard with synthetic broker responses only.
$page = file_get_contents(dirname(__DIR__) . '/packaging/cpanel/files/orm/index.live.php');
if (!is_string($page) || preg_match('~<\?php elseif \(\$setupMode === \'native\'\): \?>(.*?)<\?php else: \?>\s*<h4>cPanel EA Podman~s', $page, $native) !== 1) {
    throw new RuntimeException('Native setup section missing');
}
$render = static function (?array $nativePolicy, bool $developerExposure = false, ?array $actionResult = null) use ($native): string {
    $errorMessages = ['backend_selection_changed' => 'Review the current backend'];
    ob_start();
    try {
        eval('?>' . $native[1]);
        return (string) ob_get_contents();
    } finally {
        ob_end_clean();
    }
};
foreach (['redis', 'valkey'] as $mode) {
    foreach ([true, false] as $developer) {
        $ready = $render(['mode' => $mode, 'state' => 'binaries_available'], $developer);
        $assert(str_contains($ready, 'name="orm_expected_backend" value="' . $mode . '"')
            && str_contains($ready, '<strong>' . ucfirst($mode) . '</strong>')
            && substr_count($ready, 'Initialize native cache') === 1,
            'submit only the provider backend displayed to the user');
        $assert(str_contains($ready, 'id="orm-preset"') === $developer && !str_contains($ready, 'Check again'),
            'preserve exposure-specific controls when setup is ready');
    }
}
$changed = $render(['mode' => 'valkey', 'state' => 'binaries_available'], false, ['error' => 'backend_selection_changed']);
$assert(str_contains($changed, 'role="alert">Review the current backend')
    && str_contains($changed, 'name="orm_expected_backend" value="valkey"'), 'show the new selection alongside the stale form warning');
foreach ([
    ['redis', 'binaries_missing'], ['valkey', 'binaries_missing'], ['auto', 'auto_unavailable'],
    ['unconfigured', 'policy_required'], ['auto', 'binaries_available'], [null, null],
] as [$mode, $state]) {
    $blocked = $render($mode === null ? null : ['mode' => $mode, 'state' => $state]);
    $assert(!str_contains($blocked, '<form') && substr_count($blocked, '>Check again</a>') === 1,
        'offer a single retry when no explicit backend is ready');
    $assert(str_contains($blocked, 'Native package setup steps') === ($state === 'binaries_missing'),
        'only suggest package installation after a missing binary check');
}

if (($argv[1] ?? null) === '--native-preview') {
    if (preg_match('~<style>(.*?)</style>~s', $page, $css) !== 1 || str_contains($css[1], '<?')) {
        throw new RuntimeException('cPanel stylesheet unavailable');
    }
    echo '<!doctype html><html lang="en"><head><meta charset="utf-8">',
        '<meta name="viewport" content="width=device-width, initial-scale=1"><title>ORM · Native setup</title>',
        '<style>', trim($css[1]), '
        *{box-sizing:border-box}body{margin:0;background:#f3f6fa;font:16px/1.5 system-ui,sans-serif}
        .orm-entry{--orm-primary:#a31e28;--orm-secondary:#254b9f;--orm-surface:#fff;--orm-text:#172235;max-width:820px}
        .orm-card h3{margin:0 0 16px;font-size:22px}.orm-card{margin-top:16px}
        .orm-card button{font:inherit;font-weight:650}.orm-card p{margin:12px 0}
        .orm-caption{font-size:14px;color:#51627a;font-weight:600}
        @media(max-width:500px){.orm-card{padding:14px}.orm-entry{padding:0 10px}}
        </style></head><body><main class="orm-entry"><p class="orm-caption">Open Redis Manager · cPanel · First-time setup · Synthetic preview</p>';
    $card = $render(['mode' => 'valkey', 'state' => 'binaries_available'], true);
    echo '<section class="orm-card">', str_replace(
        ['<form method="post" class="orm-preset-form">', '</form>', 'type="submit"'],
        ['<div class="orm-preset-form">', '</div>', 'type="button"'], $card
    ), '</section><section class="orm-card">', $render(['mode' => 'unconfigured', 'state' => 'policy_required']),
        "</section></main></body></html>\n";
    exit(0);
}

fwrite(STDOUT, "cPanel first-run setup policy checks passed: {$checks}\n");
