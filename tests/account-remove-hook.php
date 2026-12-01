<?php
declare(strict_types=1);

require dirname(__DIR__) . '/src/Orm/Cpanel/AccountRemoveHook.php';

use Orm\Cpanel\AccountRemoveHook;

$checks = 0;
$assert = static function (bool $condition, string $message) use (&$checks): void {
    ++$checks;
    if (!$condition) {
        fwrite(STDERR, "FAIL: {$message}\n");
        exit(1);
    }
};

$event = [
    'context' => ['category' => 'Whostmgr', 'event' => 'Accounts::Remove', 'point' => 'main', 'stage' => 'post'],
    'data' => ['user' => 'ormtest', 'killdns' => 1, 'if_child' => 0, 'keep_remote_databases' => 0],
    'hook' => ['stage' => 'post', 'exectype' => 'script'],
];
$assert(AccountRemoveHook::request(json_encode($event, JSON_THROW_ON_ERROR)) === ['username' => 'ormtest'],
    'accept the verified cPanel account-removal post-hook envelope.');

$pre = $event;
$pre['context']['stage'] = 'pre';
$assert(AccountRemoveHook::request(json_encode($pre, JSON_THROW_ON_ERROR)) === null,
    'reject pre-removal callbacks before account deletion has completed.');
$otherEvent = $event;
$otherEvent['context']['event'] = 'Accounts::Create';
$assert(AccountRemoveHook::request(json_encode($otherEvent, JSON_THROW_ON_ERROR)) === null,
    'reject callbacks for other WHM events.');
$wrongCategory = $event;
$wrongCategory['context']['category'] = 'Cpanel';
$assert(AccountRemoveHook::request(json_encode($wrongCategory, JSON_THROW_ON_ERROR)) === null,
    'reject callbacks outside the WHM account-removal category.');
$wrongPoint = $event;
$wrongPoint['context']['point'] = 'pre';
$assert(AccountRemoveHook::request(json_encode($wrongPoint, JSON_THROW_ON_ERROR)) === null,
    'reject callbacks from a non-main hook point.');
$missingUser = $event;
unset($missingUser['data']['user']);
$assert(AccountRemoveHook::request(json_encode($missingUser, JSON_THROW_ON_ERROR)) === null,
    'require the live-verified account field.');
$unsafe = $event;
$unsafe['data']['user'] = '../root';
$assert(AccountRemoveHook::request(json_encode($unsafe, JSON_THROW_ON_ERROR)) === null,
    'reject an unsafe account name.');
$assert(AccountRemoveHook::request('{bad json') === null, 'reject malformed event JSON.');
$assert(AccountRemoveHook::request(str_repeat('x', 16385)) === null, 'reject an oversized event.');
$assert(AccountRemoveHook::brokerFrame(['username' => 'ormtest'])
    === "{\"operation\":\"fleet.account_removed\",\"username\":\"ormtest\",\"version\":1}\n",
    'emit only the fixed root broker operation and validated account name.');
$assert(AccountRemoveHook::brokerFrame(['username' => 'bad/name']) === null,
    'refuse to build a broker frame for an unsafe name.');

$hookSource = file_get_contents(dirname(__DIR__) . '/bin/orm-account-remove-hook.php');
$assert(is_string($hookSource)
    && preg_match('/@fflush\(\$socket\);\s*if \(!@stream_socket_shutdown\(\$socket, STREAM_SHUT_WR\)\)/', $hookSource) === 1,
    'half-close the broker request before waiting for its response.');

fwrite(STDOUT, "Account remove hook checks passed: {$checks}\n");
