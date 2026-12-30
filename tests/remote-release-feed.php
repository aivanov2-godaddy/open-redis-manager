<?php
declare(strict_types=1);

require dirname(__DIR__) . '/src/Orm/Update/RemoteReleaseFeed.php';
require dirname(__DIR__) . '/src/Orm/Update/ReleasePreview.php';

use Orm\Update\RemoteReleaseFeed;

$checks = 0;
$assert = static function (bool $condition, string $message) use (&$checks): void {
    if (!$condition) {
        fwrite(STDERR, "FAIL: $message\n");
        exit(1);
    }
    $checks++;
};
$config = ['schema' => 'orm-release-feed-v1', 'host' => 'releases.example.org', 'ipv4' => '8.8.8.8'];
$assert(RemoteReleaseFeed::parseConfig(json_encode($config)) === [
    'host' => 'releases.example.org', 'ipv4' => '8.8.8.8',
], 'accept explicit host and public pinned address');
foreach (['localhost', '127.0.0.1', 'https://releases.example.org', 'x.example.org:443',
    'x.example.org/path', 'user@x.example.org', 'x.example.org?query', 'x.example.org#fragment',
    'x..example.org', '-x.example.org', "x.example.org\n"] as $host) {
    $assert(RemoteReleaseFeed::parseConfig(json_encode(array_merge($config, ['host' => $host]))) === null,
        'reject malformed host');
}
foreach (['0.0.0.0', '10.0.0.1', '100.64.0.1', '127.0.0.1', '169.254.169.254',
    '172.16.0.1', '192.168.1.1', '192.0.2.1', '198.18.0.1', '198.51.100.1',
    '203.0.113.1', '224.0.0.1', '255.255.255.255', '::1', '0x7f000001', '127.1'] as $ip) {
    $assert(!RemoteReleaseFeed::publicAddress($ip), 'reject non-public address');
}
foreach (['', '{}', str_repeat('x', 1025), json_encode($config + ['url' => 'https://example.org'])] as $bad) {
    $assert(RemoteReleaseFeed::parseConfig($bad) === null, 'reject malformed configuration');
}
$assert(RemoteReleaseFeed::fetch(['host' => 'localhost', 'ipv4' => '127.0.0.1'], false) === null,
    'reject invalid transport inputs before network access');
echo "Remote release feed checks passed ($checks).\n";
