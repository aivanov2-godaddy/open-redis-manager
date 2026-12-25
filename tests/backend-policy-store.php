<?php
declare(strict_types=1);

require dirname(__DIR__) . '/src/Orm/Backend/BackendPolicyStore.php';

use Orm\Backend\BackendPolicyStore;

$checks = 0;
$assert = static function (bool $ok, string $message) use (&$checks): void {
    ++$checks;
    if (!$ok) {
        throw new RuntimeException($message);
    }
};

$assert(BackendPolicyStore::modeFromJson('{"backend":"redis","version":1}') === 'redis',
    'legacy explicit Redis policy remains readable');
$assert(BackendPolicyStore::modeFromJson('{"backend":"valkey","version":1}') === 'valkey',
    'legacy explicit Valkey policy remains readable');
$assert(BackendPolicyStore::modeFromJson('{"mode":"redis","version":2}') === 'redis',
    'version-2 explicit mode remains concrete');
$assert(BackendPolicyStore::modeFromJson('{"mode":"auto","version":2}') === 'auto',
    'version-2 Auto-detect is recognized');
$assert(BackendPolicyStore::modeFromJson('{"version":2,"mode":"auto"}') === 'auto',
    'policy key order does not change mode interpretation');
$assert(BackendPolicyStore::modeFromJson('{"mode":"auto","version":1}') === null,
    'reject mixed schema versions');
$assert(BackendPolicyStore::modeFromJson('{"backend":"auto","version":1}') === null,
    'never interpret a legacy policy as Auto-detect');
$assert(BackendPolicyStore::modeFromJson('{"mode":"auto","version":2,"extra":true}') === null,
    'reject extra fields');
$assert(BackendPolicyStore::modeFromJson(str_repeat('x', 4097)) === null,
    'reject oversized policy input');

fwrite(STDOUT, "Backend policy checks passed: {$checks}\n");
