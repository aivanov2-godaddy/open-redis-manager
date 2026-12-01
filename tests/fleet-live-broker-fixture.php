<?php
declare(strict_types=1);

/** Exercise the real PHP client against the real, isolated broker. */
require_once __DIR__ . '/../src/Orm/Cpanel/BrokerClient.php';

use Orm\Cpanel\BrokerClient;

$checks = 0;
$assert = static function (bool $condition, string $message) use (&$checks): void {
    ++$checks;
    if (!$condition) {
        fwrite(STDERR, "FAIL: {$message}\n");
        exit(1);
    }
};
$client = new BrokerClient();
$page = $client->requestFleetPage(0, 'ormfixture', 'all');
$assert(is_array($page) && $page['total'] === 5 && $page['unverified'] === 1 && $page['scanned'] === 4
    && count($page['entries']) === 4, 'first search page covers four of five verified identities');
$assert(array_column($page['entries'], 'username') === ['ormfixture1', 'ormfixture2', 'ormfixture3', 'ormfixture4'],
    'first page contains sorted matching synthetic identities');
usleep(1_100_000);
$page = $client->requestFleetPage(4, 'ormfixture', 'all');
$assert(is_array($page) && $page['total'] === 5 && $page['scanned'] === 1
    && array_column($page['entries'], 'username') === ['ormfixture5'], 'next page reaches the fifth identity');
usleep(1_100_000);
$page = $client->requestFleetPage(0, 'ormfixture5', 'all');
$assert(is_array($page) && $page['total'] === 1 && $page['scanned'] === 1
    && array_column($page['entries'], 'username') === ['ormfixture5'], 'name search reaches an identity from another page');
usleep(1_100_000);
$page = $client->requestFleetPage(0, 'ormfixture', 'running');
$assert(is_array($page) && count($page['entries']) === 4
    && array_unique(array_column($page['entries'], 'state')) === ['unhealthy'],
    'a state filter keeps unverified instance states visible');
$assert($client->requestFleetPage(0, '../invalid', 'all') === null, 'invalid query is rejected');

fwrite(STDOUT, "Isolated live fleet broker checks passed: {$checks}\n");
