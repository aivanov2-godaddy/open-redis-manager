<?php
declare(strict_types=1);

require dirname(__DIR__) . '/src/Orm/Cpanel/HealthGuidance.php';

use Orm\Cpanel\HealthGuidance;

$checks = 0;
$assert = static function (bool $condition, string $message) use (&$checks): void {
    ++$checks;
    if (!$condition) {
        fwrite(STDERR, "FAIL: {$message}\n");
        exit(1);
    }
};

$status = ['success' => true, 'state' => 'running', 'config' => [
    'memory_mib' => 16, 'maxclients' => 40, 'maxmemory_policy' => 'allkeys-lru', 'timeout' => 0,
]];
$now = 1_767_225_600;
$metrics = ['success' => true, 'stale' => false, 'retained' => true, 'sampled_at' => $now - 70,
    'memory_used_bytes' => 8 * 1024 * 1024,
    'connected_clients' => 10, 'keyspace_hits' => 90, 'keyspace_misses' => 10];

$clear = HealthGuidance::build($status, $metrics, $now);
$assert($clear['state'] === 'clear' && count($clear['findings']) === 1,
    'return a bounded clear advisory when current data stays below thresholds');
$assert($clear['score']['value'] === 100 && $clear['score']['coverage_percent'] === 100
    && $clear['score']['evaluated_checks'] === 4,
    'score all four current signals when service, memory, clients, and hit ratio are verifiable');
$assert(str_contains($clear['findings'][0]['title'], 'No current advisory thresholds'),
    'describe threshold status without declaring the service healthy');

$memoryPressure = HealthGuidance::build($status, array_replace($metrics, ['memory_used_bytes' => (int) (16 * 1024 * 1024 * 0.9)]), $now);
$assert($memoryPressure['state'] === 'review' && $memoryPressure['findings'][0]['severity'] === 'warning'
    && str_contains($memoryPressure['findings'][0]['detail'], '90%'), 'warn when memory reaches 85% of its configured ceiling');
$assert($memoryPressure['score']['value'] === 75 && $memoryPressure['score']['label'] === 'Review suggested',
    'deduct one equal-weight check and label a 75 score for review');
$memoryBoundary = HealthGuidance::build($status, array_replace($metrics, [
    'memory_used_bytes' => (int) ceil(16 * 1024 * 1024 * 0.85),
]), $now);
$assert(str_contains($memoryBoundary['findings'][0]['title'], 'Memory use is approaching'),
    'include the 85% configured-memory boundary in the advisory');
$assert($memoryBoundary['score']['value'] === 75, 'treat the exact memory boundary as a failed score check');

$clientPressure = HealthGuidance::build($status, array_replace($metrics, ['connected_clients' => 34]), $now);
$assert(str_contains($clientPressure['findings'][0]['title'], 'clients are near'),
    'warn when connected clients reach 85% of the configured limit');
$assert($clientPressure['score']['value'] === 75, 'deduct one equal-weight check when client pressure crosses its advisory threshold');

$lowHitRatio = HealthGuidance::build($status, array_replace($metrics, ['keyspace_hits' => 40, 'keyspace_misses' => 60]), $now);
$assert(str_contains($lowHitRatio['findings'][0]['title'], 'below 50%'),
    'report cumulative hit ratio below 50% after at least 100 lookups');
$assert($lowHitRatio['score']['value'] === 75, 'deduct one equal-weight check when a sufficiently sampled hit ratio is low');
$allPressure = HealthGuidance::build($status, array_replace($metrics, [
    'memory_used_bytes' => (int) (16 * 1024 * 1024 * 0.9), 'connected_clients' => 34,
    'keyspace_hits' => 40, 'keyspace_misses' => 60,
]), $now);
$assert($allPressure['score']['value'] === 25 && $allPressure['score']['label'] === 'Needs attention',
    'show a low score when each current pressure threshold is crossed');
$halfHitRatio = HealthGuidance::build($status, array_replace($metrics, ['keyspace_hits' => 50, 'keyspace_misses' => 50]), $now);
$assert(!array_filter($halfHitRatio['findings'], static fn (array $finding): bool => str_contains($finding['title'], 'hit ratio')),
    'do not report a low-ratio finding at exactly 50%');
$assert($halfHitRatio['score']['value'] === 100, 'pass the hit-ratio score check at exactly 50%');
$fewLookups = HealthGuidance::build($status, array_replace($metrics, ['keyspace_hits' => 4, 'keyspace_misses' => 6]), $now);
$assert(!array_filter($fewLookups['findings'], static fn (array $finding): bool => str_contains($finding['title'], 'hit ratio')),
    'do not assess hit ratio before 100 lookups');
$assert($fewLookups['score']['value'] === 100 && $fewLookups['score']['evaluated_checks'] === 3
    && $fewLookups['score']['coverage_percent'] === 75,
    'exclude an insufficient hit-ratio sample and show reduced score coverage');
$insufficient = HealthGuidance::build($status, array_replace($metrics, [
    'memory_used_bytes' => null, 'connected_clients' => null, 'keyspace_hits' => 4, 'keyspace_misses' => 6,
]), $now);
$assert($insufficient['state'] === 'unavailable' && $insufficient['score']['value'] === null
    && str_contains($insufficient['findings'][0]['title'], 'not enough current data'),
    'explain the unavailable score instead of implying missing signals crossed no thresholds');

$stale = HealthGuidance::build($status, array_replace($metrics, ['stale' => true, 'memory_used_bytes' => 16 * 1024 * 1024]), $now);
$assert($stale['state'] === 'stale' && count($stale['findings']) === 1
    && str_contains($stale['findings'][0]['title'], 'paused for stale'),
    'suppress metric thresholds when only retained stale metrics are available');
$assert($stale['score']['value'] === null && $stale['score']['evaluated_checks'] === 0,
    'withhold a score when current metrics are stale');
foreach ([0, -1, null, (string) $now, $now + 1, $now - 901, $now - 86400] as $timestamp) {
    $old = HealthGuidance::build($status, array_replace($metrics, ['sampled_at' => $timestamp]), $now);
    $assert($old['score']['value'] === null && $old['score']['evaluated_checks'] === 0,
        'withhold the score for invalid, future or expired direct readings');
}
foreach (['stale', 'retained', 'sampled_at'] as $required) {
    $incomplete = $metrics;
    unset($incomplete[$required]);
    $assert(HealthGuidance::build($status, $incomplete, $now)['score']['value'] === null,
        'withhold the score without the required freshness evidence');
}
$assert(HealthGuidance::build($status, array_replace($metrics, ['stale' => 0]), $now)['score']['value'] === null,
    'an integer cannot substitute for an explicit freshness flag');
$assert(HealthGuidance::build($status, array_replace($metrics, ['retained' => 1]), $now)['score']['value'] === null,
    'an integer cannot establish sample retention');
$assert(HealthGuidance::usableSample(array_replace($metrics, ['stale' => true, 'retained' => false]), $now) === null,
    'a saved fallback requires explicit retention');
$assert(HealthGuidance::build($status, array_replace($metrics, [
    'sampled_at' => $now - 900, 'retained' => false,
]), $now)['score']['value'] === 100, 'an unsaved live reading remains usable through the 15 minute boundary');
$assert(HealthGuidance::usableSample(array_replace($metrics, [
    'sampled_at' => $now - 901, 'retained' => false,
]), $now) === null, 'never present an expired unsaved reading as a saved fallback');
$assert(HealthGuidance::usableSample(array_replace($metrics, ['sampled_at' => $now - 901]), $now)['stale'] === true,
    'downgrade a retained old reading even if the broker says current');
$assert(HealthGuidance::usableSample(array_replace($metrics, ['sampled_at' => $now - 30 * 86400]), $now)['stale'] === true
    && HealthGuidance::usableSample(array_replace($metrics, ['sampled_at' => $now - 30 * 86400 - 1]), $now) === null,
    'respect the latest-sample fallback retention boundary');

$missing = HealthGuidance::build($status, ['success' => false], $now);
$assert($missing['state'] === 'unavailable', 'show missing metrics as unavailable instead of evaluating thresholds');
$assert($missing['score']['value'] === null, 'withhold a score when current metrics are unavailable');
$unknownStatus = HealthGuidance::build(null, $metrics, $now);
$assert($unknownStatus['state'] === 'unavailable', 'fail closed when the instance status is unknown');
$assert($unknownStatus['score']['value'] === null, 'do not score an unverified service state');
$stopped = HealthGuidance::build(['success' => true, 'state' => 'stopped'], $metrics, $now);
$assert($stopped['state'] === 'attention' && count($stopped['findings']) === 1,
    'avoid performance findings for a stopped instance');
$assert($stopped['score']['value'] === null, 'withhold a score when a stopped service cannot supply current metric checks');
$unconfigured = HealthGuidance::build(['success' => true, 'state' => 'not_configured'], null, $now);
$assert($unconfigured['state'] === 'setup', 'guide an unconfigured account to initialize an instance');
$assert($unconfigured['score']['value'] === null, 'withhold a score until an account cache is configured');

$page = file_get_contents(dirname(__DIR__) . '/packaging/cpanel/files/orm/index.live.php');
$packageMap = file_get_contents(dirname(__DIR__) . '/packaging/lib.sh');
$assert(is_string($page) && str_contains($page, 'HealthGuidance.php')
    && str_contains($page, 'aria-labelledby="orm-health-title"'),
    'load and render the accessible health guidance section in the cPanel page');
$assert(is_string($packageMap) && str_contains($packageMap,
    'health_guidance "$ORM_REPO_ROOT/src/Orm/Cpanel/HealthGuidance.php" "$ORM_3RDPARTY/src/Orm/Cpanel/HealthGuidance.php" 644'),
    'include the health guidance class in the exact installed package manifest');
$assert(is_string($page) && str_contains($page, 'does not test application connectivity or guarantee cache performance'),
    'explain that advisory guidance does not verify application connectivity or guarantee performance');
$assert(is_string($page) && str_contains($page, 'orm-health-score')
    && str_contains($page, 'Unknown checks are not counted as passes'),
    'render the score with explicit evidence coverage and an unknown-state caveat');

$historyPosition = strpos($page, '$instanceClient->metricsHistory(');
$agePosition = strpos($page, '$sampleAgeSeconds =');
$scorePosition = strpos($page, 'HealthGuidance::build(');
$assert(is_int($historyPosition) && is_int($agePosition) && is_int($scorePosition)
    && $historyPosition < $agePosition && $agePosition < $scorePosition
    && str_contains($page, 'HealthGuidance::build($instanceStatus, $liveMetrics, $diagnosticGeneratedAt)'),
    'use one render clock for sample age and scoring after the potentially slow history request');
// Exercise only the health block from the tracked entry point, with no
// cPanel bootstrap, networking, cookies, account files or request inputs.
if (!is_string($page) || preg_match('~<section class="orm-health"[^>]*>.*?</section>~s', $page, $section) !== 1) {
    throw new RuntimeException('cPanel health section missing');
}
$render = static function (array $status, ?array $sample) use ($section, $now): string {
    $liveMetrics = HealthGuidance::usableSample($sample, $now);
    $sampleAgeSeconds = $liveMetrics === null ? null : $now - $liveMetrics['sampled_at'];
    $healthGuidance = HealthGuidance::build($status, $liveMetrics, $now);
    ob_start();
    try {
        eval('?>' . $section[0]);
        return (string) ob_get_contents();
    } finally {
        ob_end_clean();
    }
};
$review = $render($status, array_replace($metrics, [
    'memory_used_bytes' => (int) (16 * 1024 * 1024 * 0.90), 'connected_clients' => 34,
    'keyspace_hits' => 40, 'keyspace_misses' => 60,
]));
$assert(str_contains($review, 'role="img" aria-label="Score 25 out of 100"')
    && str_contains($review, '4 of 4 checks') && str_contains($review, 'Sample age 70 s')
    && substr_count($review, '<dd>Review</dd>') === 3 && substr_count($review, '<dd>Pass</dd>') === 1,
    'render individual check results, evidence, age and accessible score on a live pressure sample');
$partial = $render($status, array_replace($metrics, ['keyspace_hits' => 0, 'keyspace_misses' => 0]));
$assert(str_contains($partial, '3 of 4 checks') && str_contains($partial, 'Score 100 out of 100')
    && substr_count($partial, '<dd>Unknown</dd>') === 1, 'show missing counter evidence even with a perfect score');
$historical = $render($status, array_replace($metrics, ['sampled_at' => $now - 901]));
$assert(str_contains($historical, 'Score unavailable') && str_contains($historical, 'Saved sample captured')
    && !str_contains($historical, '<dd>Pass</dd>') && !str_contains($historical, 'Score 100 out of 100'),
    'show historical time without a numeric score or passes');
foreach ([$now + 1, 0, $now - 31 * 86400] as $badTime) {
    $invalid = $render($status, array_replace($metrics, ['sampled_at' => $badTime]));
    $assert(str_contains($invalid, 'Score unavailable') && !str_contains($invalid, 'Sample age')
        && !str_contains($invalid, 'Saved sample captured'), 'omit unverifiable readings and their timestamps');
}
$assert(!str_contains($render(array_replace($status, ['state' => 'stopped']), $metrics), '<dd>Pass</dd>'),
    'a stopped service cannot inherit passing checks');

if (($argv[1] ?? null) === '--health-preview') {
    if (preg_match('~<style>(.*?)</style>~s', $page, $css) !== 1 || str_contains($css[1], '<?')) {
        throw new RuntimeException('cPanel stylesheet unavailable');
    }
    echo '<!doctype html><html lang="en"><head><meta charset="utf-8">',
        '<meta name="viewport" content="width=device-width, initial-scale=1"><title>ORM cache health preview</title>',
        '<style>', trim($css[1]), '
          *{box-sizing:border-box}body{margin:0;padding:24px 0;background:#f3f6fa;font:16px/1.5 system-ui,sans-serif}
          .orm-entry{--orm-primary:#a31e28;--orm-surface:#fff;--orm-text:#172235;max-width:960px;margin:auto}
          .orm-preview-tag{font-size:13px;font-weight:650;color:#536179;margin:0 0 4px}
          .orm-card{margin-top:16px}.orm-health{margin:0}.orm-health h3{margin:0;font-size:21px}
          .orm-health-item{line-height:1.45}.orm-preview-name{margin:0 0 6px;font-size:15px;color:#536179}
          @media(max-width:600px){body{padding:10px 0}.orm-card{padding:15px}}
        </style></head><body><main class="orm-entry"><p class="orm-preview-tag">Open Redis Manager · cPanel · Synthetic data</p>',
        '<h1>Cache health guidance</h1>';
    foreach ([
        'Redis · High resource use' => $review,
        'Valkey · Too few lookups to assess the hit ratio' => $partial,
        'Redis · Waiting for a live reading' => $historical,
    ] as $label => $card) {
        $sectionHtml = str_replace('<details class="orm-health-evidence">', '<details class="orm-health-evidence" open>', $card);
        $suffix = match ($card) { $review => 'review', $partial => 'partial', default => 'saved' };
        echo '<article class="orm-card"><h2 class="orm-preview-name">', htmlspecialchars($label, ENT_QUOTES, 'UTF-8'),
            '</h2>', str_replace('orm-health-title', 'orm-health-title-' . $suffix, $sectionHtml), '</article>';
    }
    echo "</main></body></html>\n";
    exit(0);
}

fwrite(STDOUT, "cPanel health guidance checks passed: {$checks}\n");
