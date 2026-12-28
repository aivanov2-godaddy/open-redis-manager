<?php
declare(strict_types=1);

use OpenRedisManager\Whmcs\EventReceiver;
use OpenRedisManager\Whmcs\EventStore;
use WHMCS\Module\Addon\Setting;

require dirname(__DIR__, 3) . '/init.php';
require __DIR__ . '/lib/EventReceiver.php';
require __DIR__ . '/lib/EventStore.php';

header('Content-Type: application/json; charset=utf-8');
header('Cache-Control: no-store');
header('X-Content-Type-Options: nosniff');

// Never trust client-supplied forwarding headers as proof of TLS.
if (!in_array($_SERVER['HTTPS'] ?? '', ['on', '1'], true)) {
    http_response_code(403);
    echo '{"status":"unavailable"}';
    exit;
}

$method = $_SERVER['REQUEST_METHOD'] ?? '';
if ($method !== 'POST') {
    header('Allow: POST');
}
$headers = [
    'content-type' => $_SERVER['CONTENT_TYPE'] ?? '',
    'x-orm-schema-version' => $_SERVER['HTTP_X_ORM_SCHEMA_VERSION'] ?? '',
    'x-orm-event-id' => $_SERVER['HTTP_X_ORM_EVENT_ID'] ?? '',
    'x-orm-event-timestamp' => $_SERVER['HTTP_X_ORM_EVENT_TIMESTAMP'] ?? '',
    'x-orm-signature' => $_SERVER['HTTP_X_ORM_SIGNATURE'] ?? '',
];
$body = file_get_contents('php://input', false, null, 0, 16385);
if ($body === false) {
    http_response_code(400);
    echo '{"status":"invalid_request"}';
    exit;
}

try {
    $settings = [
        'enabled' => Setting::getSettingValueForModule('orm_events', 'enabled'),
        'signing_key' => Setting::getSettingValueForModule('orm_events', 'signing_key'),
        'map' => [],
    ];
    foreach ([
        'backend.selected' => 'map_backend_selected',
        'policy.denied' => 'map_policy_denied',
        'quota.reached' => 'map_quota_reached',
        'instance.provisioned' => 'map_instance_provisioned',
        'instance.started' => 'map_instance_started',
        'instance.stopped' => 'map_instance_stopped',
        'instance.restarted' => 'map_instance_restarted',
        'instance.failed' => 'map_instance_failed',
    ] as $type => $field) {
        $settings['map'][$type] = Setting::getSettingValueForModule('orm_events', $field);
    }
    $store = new EventStore();
    [$status, $code] = EventReceiver::handle(
        $method, $headers, $body, $settings,
        static function (string $id, string $type, string $action, int $now) use ($store): string {
            return $store->record($id, $type, $action, $now);
        }
    );
} catch (Throwable $error) {
    [$status, $code] = [503, 'unavailable'];
}
http_response_code($status);
echo json_encode(['status' => $code], JSON_THROW_ON_ERROR);
