<?php
declare(strict_types=1);

require dirname(__DIR__) . '/src/Orm/Security/SessionRequestGuard.php';
require dirname(__DIR__) . '/src/Orm/Update/ReleasePreview.php';
require dirname(__DIR__) . '/src/Orm/Security/WhmAuditEventWriter.php';

use Orm\Update\LocalReleaseDiscovery;
use Orm\Security\WhmAuditEventWriter;

$checks = 0;
$assert = static function (bool $condition, string $message) use (&$checks): void {
    if (!$condition) {
        fwrite(STDERR, "FAIL: $message\n");
        exit(1);
    }
    $checks++;
};
$initial = "{\"schema\":\"orm-index-state-v1\",\"generation\":0,\"sha256\":null}\n";
$digest = str_repeat('a', 64);
$accepted = "{\"schema\":\"orm-index-state-v1\",\"generation\":12,\"sha256\":\"$digest\"}\n";
$assert(LocalReleaseDiscovery::parseState($initial) === ['generation' => 0, 'sha256' => null], 'initial state');
$assert(LocalReleaseDiscovery::parseState($accepted) === ['generation' => 12, 'sha256' => $digest], 'accepted state');
foreach ([
    '', '{}', trim($initial), str_replace(':0', ':1', $initial),
    str_replace(':12', ':0', $accepted), str_replace(':12', ':"12"', $accepted),
    str_replace($digest, strtoupper($digest), $accepted),
    str_replace('"generation":12', '"generation":11,"generation":12', $accepted),
    str_repeat('x', 257),
] as $invalid) {
    $assert(LocalReleaseDiscovery::parseState($invalid) === null, 'reject malformed state');
}
$record = 'test|644|' . $digest . '|/usr/local/example';
$manifest = "orm-install-manifest-v3\nversion|1.2.3\n$record\n";
$assert(LocalReleaseDiscovery::validManifest($manifest, '1.2.3'), 'valid manifest');
foreach ([
    str_replace('v3', 'v2', $manifest), str_replace('1.2.3', '1.2.4', $manifest),
    str_replace('/usr/local/example', '/usr/../example', $manifest),
    $manifest . "$record\n", rtrim($manifest), str_replace("\n", "\r\n", $manifest),
] as $invalid) {
    $assert(!LocalReleaseDiscovery::validManifest($invalid, '1.2.3'), 'reject malformed manifest');
}
$assert(LocalReleaseDiscovery::run('reseller', [])['ok'] === false, 'deny non-root');
$assert(LocalReleaseDiscovery::run('root', [])['ok'] === false, 'deny missing session');
$assert(LocalReleaseDiscovery::run('root', [], true)['ok'] === false, 'deny metadata check without session');
$page = file_get_contents(dirname(__DIR__) . '/packaging/whm/cgi/addon_open_redis_manager.php');
$assert(is_string($page) && str_contains($page, "name=\"verify_metadata\" value=\"1\"")
    && str_contains($page, "(\$_POST['verify_metadata'] ?? null) === '1'")
    && str_contains($page, 'Matching release metadata signature verified.')
    && str_contains($page, 'Preview matching candidate')
    && str_contains($page, 'Private candidate inventory unavailable')
    && str_contains($page, 'No private candidate matches')
    && str_contains($page, 'Advertised archive SHA-256')
    && str_contains($page, "htmlspecialchars(\$verifiedIndex['installedVersion']")
    && str_contains($page, "htmlspecialchars(\$releaseDiscovery['candidateId']")
    && !str_contains($page, 'The archive has not been verified or staged.'),
    'expose only explicit metadata verification without claiming archive verification');
$events = [];
$writer = static function (string $identifier, string $message) use (&$events): bool {
    $events[] = [$identifier, $message];
    return true;
};
$assert(WhmAuditEventWriter::updateDiscovery(true, $writer)
    && WhmAuditEventWriter::updateDiscovery(false, $writer), 'write discovery audit events');
$assert($events === [
    ['orm-whm', 'update_operation actor_uid=0 account=global action=update.discovery result=success state=verified'],
    ['orm-whm', 'update_operation actor_uid=0 account=global action=update.discovery result=failure state=rejected'],
], 'fixed metadata-only audit events');
echo "Local release discovery checks passed ($checks).\n";
