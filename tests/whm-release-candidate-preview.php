<?php
declare(strict_types=1);

use Orm\Update\LocalReleaseDiscovery;

require dirname(__DIR__) . '/src/Orm/Security/SessionRequestGuard.php';
require dirname(__DIR__) . '/src/Orm/Update/ReleasePreview.php';

$check = static function (bool $condition, string $message): void {
    if (!$condition) {
        throw new RuntimeException($message);
    }
};
$post = ['REQUEST_METHOD' => 'POST', 'REQUEST_URI' => '/cpsess1234567890/cgi/addon_open_redis_manager.php'];
$request = ['orm_action' => 'update.candidate.preview', 'candidate_id' => str_repeat('a', 64)];
$check(!LocalReleaseDiscovery::previewCandidate('other', $post, $request)['ok'], 'Non-root preview accepted');
$check(!LocalReleaseDiscovery::previewCandidate('root', ['REQUEST_METHOD' => 'GET'], $request)['ok'], 'GET preview accepted');
$check(!LocalReleaseDiscovery::previewCandidate('root', ['REQUEST_METHOD' => 'POST', 'REQUEST_URI' => '/bad'], $request)['ok'], 'Invalid session accepted');
foreach (['../candidate', str_repeat('A', 64), str_repeat('a', 63), [], null] as $id) {
    $invalid = $request;
    $invalid['candidate_id'] = $id;
    $check(!LocalReleaseDiscovery::previewCandidate('root', $post, $invalid)['ok'], 'Invalid candidate ID accepted');
}
$request['extra'] = 'unexpected';
$check(!LocalReleaseDiscovery::previewCandidate('root', $post, $request)['ok'], 'Extra preview fields accepted');
$check(!LocalReleaseDiscovery::listCandidates('other', $post, ['orm_action' => 'update.candidate.list'])['ok'], 'Non-root listing accepted');
$check(!LocalReleaseDiscovery::listCandidates('root', $post, ['orm_action' => 'update.candidate.list', 'extra' => 1])['ok'], 'Extra listing fields accepted');

// Test the binding comparison without touching any host files or running a verifier.
$matches = new ReflectionMethod(LocalReleaseDiscovery::class, 'previewMatchesBinding');
$binding = ['version' => '1.2.3', 'keyId' => 'key-1', 'channel' => 'stable',
    'sourceCommit' => str_repeat('a', 40), 'artifactSha256' => str_repeat('b', 64)];
$preview = ['ok' => true, 'candidateVersion' => $binding['version'], 'release' => $binding];
$check($matches->invoke(null, $preview, $binding), 'Matching preview rejected');
foreach (['keyId', 'channel', 'sourceCommit', 'artifactSha256'] as $field) {
    $changed = $preview;
    $changed['release'][$field] = 'different';
    $check(!$matches->invoke(null, $changed, $binding), 'Mismatched release binding accepted: ' . $field);
}
$changed = $preview;
$changed['candidateVersion'] = '1.2.4';
$check(!$matches->invoke(null, $changed, $binding), 'Mismatched version accepted');
$changed = $preview;
$changed['ok'] = false;
$check(!$matches->invoke(null, $changed, $binding), 'Failed preview accepted');

// The candidate route and rendered section must remain separate from apply.
$page = file_get_contents(dirname(__DIR__) . '/packaging/whm/cgi/addon_open_redis_manager.php');
foreach (['ReleasePreview.php', 'SignedReleaseIndex.php', 'RemoteReleaseFeed.php'] as $dependency) {
    $bootstrap = strpos($page, "require_once '/usr/local/cpanel/3rdparty/orm/src/Orm/Update/{$dependency}';");
    $dispatch = strpos($page, '$candidatePreview = \\Orm\\Update\\LocalReleaseDiscovery::previewCandidate');
    $check(is_int($bootstrap) && is_int($dispatch) && $bootstrap < $dispatch, 'Missing candidate bootstrap: ' . $dependency);
}
$start = strpos($page, '} elseif ($updateAction === \'update.candidate.preview\') {');
$end = strpos($page, '} elseif ($updateAction === \'update.preview\') {', $start ?: 0);
$check($start !== false && $end !== false && $end > $start, 'Candidate route missing');
$route = substr($page, $start, $end - $start);
$check(str_contains($route, '$candidatePreview =') && !str_contains($route, '$updatePreview =')
    && !str_contains($route, 'ReleaseApplyJob'), 'Candidate route reaches apply workflow');
$start = strpos($page, '<h3>Private release candidates</h3>');
$end = strpos($page, '<p>Verify a root-staged ORM release', $start ?: 0);
$check($start !== false && $end !== false && $end > $start, 'Candidate section missing');
$section = substr($page, $start, $end - $start);
$check(str_contains($section, 'update.candidate.preview') && !str_contains($section, 'update.apply'), 'Candidate section exposes apply');
echo "WHM candidate preview checks passed.\n";
