<?php
declare(strict_types=1);

require dirname(__DIR__) . '/src/Orm/Security/SessionRequestGuard.php';
require dirname(__DIR__) . '/src/Orm/Update/ReleasePreview.php';
require dirname(__DIR__) . '/src/Orm/Update/ReleaseApplyJob.php';

use Orm\Update\ReleaseApplyJob;
use Orm\Update\ReleasePreview;

$allowedTargets = [
    '/usr/local/cpanel/whostmgr/docroot/cgi/addon_open_redis_manager.php',
    '/etc/systemd/system/orm-broker.service',
];
$valid = [
    'schema' => 'orm-update-preview-v2',
    'verified' => true,
    'signatureVerified' => true,
    'mutationsApplied' => false,
    'targetComparison' => 'verified',
    'installedVersion' => '0.1.0-dev',
    'candidateVersion' => '0.2.0',
    'release' => [
        'channel' => 'stable',
        'stateMigrations' => 'none',
        'sourceCommit' => str_repeat('a', 40),
        'keyId' => 'orm-release-2026',
        'artifactSha256' => str_repeat('a', 64),
    ],
    'summary' => ['add' => 1, 'adopt' => 0, 'normalize' => 0, 'replace' => 2, 'unchanged' => 3, 'move' => 0, 'conflict' => 0, 'retire' => 0],
    'fileActions' => [[
        'key' => 'whm_cgi',
        'action' => 'replace',
        'target' => '/usr/local/cpanel/whostmgr/docroot/cgi/addon_open_redis_manager.php',
        'requiresReview' => false,
    ]],
];
$json = static fn (array $value): string => json_encode($value, JSON_THROW_ON_ERROR);
$assert = static function (bool $condition, string $message): void {
    if (!$condition) {
        fwrite(STDERR, "FAIL: {$message}\n");
        exit(1);
    }
};
$runnerCalled = false;
$runner = static function (array $argv, array $environment) use (&$runnerCalled): array {
    $runnerCalled = true;
    return ['exit_code' => 1, 'stdout' => ''];
};
$unauthorized = ReleasePreview::run('reseller', [
    'REQUEST_METHOD' => 'POST',
    'REQUEST_URI' => '/cpsess1234567890/cgi/addon_open_redis_manager.php',
], $runner);
$assert(($unauthorized['ok'] ?? true) === false && !$runnerCalled, 'resellers cannot execute the preview process');
$missingSession = ReleasePreview::run('root', [
    'REQUEST_METHOD' => 'POST',
    'REQUEST_URI' => '/cgi/addon_open_redis_manager.php',
], $runner);
$assert(($missingSession['ok'] ?? true) === false && !$runnerCalled, 'non-cpsess requests cannot execute the preview process');

$result = ReleasePreview::validate($json($valid), '0.1.0-dev', $allowedTargets);
$assert(($result['ok'] ?? false) === true, 'verified candidate is accepted');
$assert($result['candidateVersion'] === '0.2.0', 'candidate version is returned');
$assert($result['fileActions'][0]['key'] === 'whm_cgi', 'file action is returned in normalized form');
$assert($result['release']['stateMigrations'] === 'none', 'signed no-migration contract is returned for operator review');
$assert($result['release']['sourceCommit'] === str_repeat('a', 40), 'signed source commit is returned for operator review');
$assert(is_string($result['previewPlanSha256'] ?? null)
    && ReleaseApplyJob::previewPlanDigest($result) === $result['previewPlanSha256'],
    'the user confirmation digest binds the full signed preview and the sanitized display projection');

// Exercise the actual install inventory, which already exceeds the old 100-action limit.
$inventory = file(dirname(__DIR__) . '/packaging/release-install-map.txt', FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES);
$assert(is_array($inventory) && count($inventory) > 100 && count($inventory) <= ReleasePreview::MAX_FILE_ACTIONS,
    'the complete current install map fits the bounded preview contract');
$inventoryPreview = $valid;
$inventoryPreview['fileActions'] = [];
$inventoryTargets = [];
foreach ($inventory as $row) {
    [$key, , $target] = explode('|', $row);
    $inventoryTargets[] = $target;
    $inventoryPreview['fileActions'][] = ['key' => $key, 'action' => 'unchanged', 'target' => $target];
}
$inventoryPreview['summary'] = ['add' => 0, 'adopt' => 0, 'normalize' => 0, 'replace' => 0,
    'unchanged' => count($inventory), 'move' => 0, 'conflict' => 0, 'retire' => 0];
$fullResult = ReleasePreview::validate($json($inventoryPreview), '0.1.0-dev', $inventoryTargets);
$assert(($fullResult['ok'] ?? false) === true && ReleaseApplyJob::previewIsConflictFree($fullResult)
    && is_string(ReleaseApplyJob::previewPlanDigest($fullResult)),
    'the current full install inventory can be previewed and bound to an apply plan');
$atLimit = $inventoryPreview;
$atLimit['fileActions'] = array_fill(0, ReleasePreview::MAX_FILE_ACTIONS, $inventoryPreview['fileActions'][0]);
$atLimit['summary']['unchanged'] = ReleasePreview::MAX_FILE_ACTIONS;
$limitResult = ReleasePreview::validate($json($atLimit), '0.1.0-dev', $inventoryTargets);
$assert(($limitResult['ok'] ?? false) === true && ReleaseApplyJob::previewIsConflictFree($limitResult),
    'the exact shared action limit is accepted by preview and apply');
$overLimit = $atLimit;
$overLimit['fileActions'][] = $inventoryPreview['fileActions'][0];
$overLimit['summary']['unchanged']++;
$assert(!(ReleasePreview::validate($json($overLimit), '0.1.0-dev', $inventoryTargets)['ok'] ?? false),
    'oversized previews are rejected');
$oversizedApply = $limitResult;
$oversizedApply['fileActions'][] = $limitResult['fileActions'][0];
$assert(!ReleaseApplyJob::previewIsConflictFree($oversizedApply)
    && ReleaseApplyJob::previewRequiresMaintenance($oversizedApply), 'oversized apply plans fail closed');

$changedPlan = $result;
$changedPlan['previewPlan']['summary']['add']++;
$assert(ReleaseApplyJob::previewPlanDigest($changedPlan) === null,
    'a signed-preview plan change invalidates its displayed confirmation digest');
$changedDisplay = $result;
$changedDisplay['fileActions'][0]['target'] = '/etc/systemd/system/orm-broker.service';
$assert(ReleaseApplyJob::previewPlanDigest($changedDisplay) === null,
    'a sanitized displayed action cannot diverge from the signed preview plan');
$assert(!array_key_exists('mutationsApplied', $result), 'UI result does not expose arbitrary verifier fields');
$systemdAction = $valid;
$systemdAction['fileActions'][0]['target'] = '/etc/systemd/system/orm-broker.service';
$assert((ReleasePreview::validate($json($systemdAction), '0.1.0-dev', $allowedTargets)['ok'] ?? false) === true,
    'known managed systemd targets are accepted');
$adoptAction = $valid;
$adoptAction['summary']['adopt'] = 1;
$adoptAction['fileActions'][0]['action'] = 'adopt';
$adoptAction['fileActions'][0]['requiresReview'] = true;
$assert((ReleasePreview::validate($json($adoptAction), '0.1.0-dev', $allowedTargets)['ok'] ?? false) === true,
    'an explicitly reviewed adopt action is returned to the WHM operator');
$adoptWithoutReview = $adoptAction;
$adoptWithoutReview['fileActions'][0]['requiresReview'] = false;
$assert(!(ReleasePreview::validate($json($adoptWithoutReview), '0.1.0-dev', $allowedTargets)['ok'] ?? false),
    'adopt actions without explicit review are rejected');
$normalizeAction = $valid;
$normalizeAction['summary']['normalize'] = 1;
$normalizeAction['fileActions'][0]['action'] = 'normalize';
$normalizeAction['fileActions'][0]['requiresReview'] = true;
$normalizeAction['fileActions'][0]['observedSha256'] = str_repeat('b', 64);
$normalized = ReleasePreview::validate($json($normalizeAction), '0.1.0-dev', $allowedTargets);
$assert(($normalized['ok'] ?? false) === true && $normalized['fileActions'][0]['observedSha256'] === str_repeat('b', 64),
    'a reviewed CRLF-only normalize action retains its previous digest');
$normalizeWithoutReview = $normalizeAction;
$normalizeWithoutReview['fileActions'][0]['requiresReview'] = false;
$assert(!(ReleasePreview::validate($json($normalizeWithoutReview), '0.1.0-dev', $allowedTargets)['ok'] ?? false),
    'normalize actions without explicit review are rejected');
$normalizeWithoutDigest = $normalizeAction;
unset($normalizeWithoutDigest['fileActions'][0]['observedSha256']);
$assert(!(ReleasePreview::validate($json($normalizeWithoutDigest), '0.1.0-dev', $allowedTargets)['ok'] ?? false),
    'normalize actions without the previous digest are rejected');

$assert(!(ReleasePreview::validate($json($valid), '0.1.1', $allowedTargets)['ok'] ?? false), 'installed version must match');
foreach (['verified', 'signatureVerified', 'mutationsApplied'] as $field) {
    $invalid = $valid;
    $invalid[$field] = $field === 'mutationsApplied';
    $assert(!(ReleasePreview::validate($json($invalid), '0.1.0-dev', $allowedTargets)['ok'] ?? false), "{$field} contract is enforced");
}
$invalid = $valid;
$invalid['fileActions'][0]['target'] = '/etc/passwd';
$assert(!(ReleasePreview::validate($json($invalid), '0.1.0-dev', $allowedTargets)['ok'] ?? false), 'unmanaged targets are rejected');
$invalid['fileActions'][0]['target'] = '/usr/local/cpanel/../etc/passwd';
$assert(!(ReleasePreview::validate($json($invalid), '0.1.0-dev', $allowedTargets)['ok'] ?? false), 'traversal targets are rejected');
$invalid = $valid;
$invalid['fileActions'][0]['key'] = '<script>alert(1)</script>';
$assert(!(ReleasePreview::validate($json($invalid), '0.1.0-dev', $allowedTargets)['ok'] ?? false), 'unsafe file keys are rejected');
$invalid = $valid;
$invalid['release']['artifactSha256'] = 'not-a-digest';
$assert(!(ReleasePreview::validate($json($invalid), '0.1.0-dev', $allowedTargets)['ok'] ?? false), 'invalid artifact digests are rejected');
$invalid = $valid;
$invalid['release']['stateMigrations'] = 'v1-to-v2';
$assert(!(ReleasePreview::validate($json($invalid), '0.1.0-dev', $allowedTargets)['ok'] ?? false), 'unsupported state migrations are rejected');
$invalid = $valid;
$invalid['release']['sourceCommit'] = 'not-a-commit';
$assert(!(ReleasePreview::validate($json($invalid), '0.1.0-dev', $allowedTargets)['ok'] ?? false), 'invalid source commits are rejected');
$assert(!(ReleasePreview::validate('{broken', '0.1.0-dev', $allowedTargets)['ok'] ?? false), 'malformed JSON is rejected');
$assert(!(ReleasePreview::validate(str_repeat('x', 1048577), '0.1.0-dev', $allowedTargets)['ok'] ?? false), 'oversized output is rejected');

fwrite(STDOUT, "Release preview contract checks passed.\n");
