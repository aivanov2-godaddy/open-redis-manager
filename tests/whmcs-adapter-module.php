<?php
declare(strict_types=1);

namespace WHMCS\Database {
    final class Capsule
    {
        public static function table(string $name): FakeQuery
        {
            if ($name !== 'mod_orm_events_receipts') {
                throw new \RuntimeException('unexpected table');
            }
            return new FakeQuery();
        }
    }

    final class FakeQuery
    {
        public function where(): self { return $this; }
        public function orderBy(): self { return $this; }
        public function limit(): self { return $this; }
        public function count(): int { return 1; }
        public function get(): array
        {
            return [(object)[
                'received_at' => 1795220000,
                'event_type' => 'instance.started',
                'action' => 'record',
            ]];
        }
    }
}

namespace {
    define('WHMCS', true);
    require __DIR__ . '/../integrations/whmcs/modules/addons/orm_events/orm_events.php';

    $config = orm_events_config();
    if ($config['fields']['enabled']['Type'] !== 'yesno'
        || isset($config['fields']['enabled']['Default'])
        || $config['fields']['signing_key']['Type'] !== 'password'
        || count(orm_events_types()) !== 8) {
        throw new \RuntimeException('unsafe module defaults');
    }
    foreach (orm_events_types() as $setting) {
        if ($config['fields'][$setting]['Default'] !== 'Ignore') {
            throw new \RuntimeException('event mapping is not disabled by default');
        }
    }
    ob_start();
    orm_events_output(['enabled' => 'on', 'signing_key' => 'sensitive-test-only']);
    $denied = ob_get_clean();
    if (strpos($denied, 'Administrator access is required') === false
        || strpos($denied, 'sensitive-test-only') !== false) {
        throw new \RuntimeException('admin access or redaction failed');
    }
    $_SESSION['adminid'] = 7;
    ob_start();
    orm_events_output(['enabled' => 'on', 'signing_key' => 'sensitive-test-only']);
    $html = ob_get_clean();
    if (strpos($html, 'instance.started') === false
        || strpos($html, 'sensitive-test-only') !== false
        || strpos($html, 'event_id') !== false) {
        throw new \RuntimeException('activity view omitted safe data or leaked private data');
    }
    echo "WHMCS adapter module checks passed.\n";
}
