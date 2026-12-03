<?php
declare(strict_types=1);

use WHMCS\Database\Capsule;

if (!defined('WHMCS')) {
    exit;
}

function orm_events_config(): array
{
    $fields = [
        'enabled' => [
            'FriendlyName' => 'Accept ORM events', 'Type' => 'yesno',
            'Description' => 'Disabled until a signing key and mappings are configured.',
        ],
        'signing_key' => [
            'FriendlyName' => 'Signing key (hex)', 'Type' => 'password', 'Size' => '64',
            'Description' => 'Provision out of band from the ORM host. Never paste into logs or tickets.',
        ],
    ];
    foreach (orm_events_types() as $type => $setting) {
        $fields[$setting] = [
            'FriendlyName' => $type, 'Type' => 'dropdown',
            'Options' => 'Ignore,Record', 'Default' => 'Ignore',
            'Description' => 'Record only an account-neutral operator activity receipt.',
        ];
    }
    return [
        'name' => 'Open Redis Manager Events',
        'description' => 'Optional account-neutral provider-event activity for administrators.',
        'version' => '0.1.0',
        'author' => 'Open Redis Manager contributors',
        'fields' => $fields,
    ];
}

function orm_events_types(): array
{
    return [
        'backend.selected' => 'map_backend_selected',
        'policy.denied' => 'map_policy_denied',
        'quota.reached' => 'map_quota_reached',
        'instance.provisioned' => 'map_instance_provisioned',
        'instance.started' => 'map_instance_started',
        'instance.stopped' => 'map_instance_stopped',
        'instance.restarted' => 'map_instance_restarted',
        'instance.failed' => 'map_instance_failed',
    ];
}

function orm_events_activate(): array
{
    $createdControl = false;
    $createdReceipts = false;
    try {
        if (Capsule::schema()->hasTable('mod_orm_events_control')
            || Capsule::schema()->hasTable('mod_orm_events_receipts')) {
            return ['status' => 'error', 'description' => 'Module tables already exist; review them before activation.'];
        }
        Capsule::schema()->create('mod_orm_events_control', static function ($table): void {
            $table->engine = 'InnoDB';
            $table->unsignedInteger('id')->primary();
        });
        $createdControl = true;
        Capsule::schema()->create('mod_orm_events_receipts', static function ($table): void {
            $table->engine = 'InnoDB';
            $table->string('event_id', 32)->primary();
            $table->unsignedBigInteger('received_at')->index();
            $table->string('event_type', 32);
            $table->string('action', 8);
        });
        $createdReceipts = true;
        Capsule::table('mod_orm_events_control')->insert(['id' => 1]);
        return ['status' => 'success', 'description' => 'The adapter is installed and disabled.'];
    } catch (Throwable $error) {
        // Never remove tables that existed before this activation attempt.
        try {
            if ($createdReceipts) {
                Capsule::schema()->dropIfExists('mod_orm_events_receipts');
            }
            if ($createdControl) {
                Capsule::schema()->dropIfExists('mod_orm_events_control');
            }
        } catch (Throwable $ignored) {
            return ['status' => 'error', 'description' => 'Activation failed; inspect module tables before retry.'];
        }
        return ['status' => 'error', 'description' => 'Activation failed; no event data was accepted.'];
    }
}

function orm_events_deactivate(): array
{
    try {
        Capsule::schema()->dropIfExists('mod_orm_events_receipts');
        Capsule::schema()->dropIfExists('mod_orm_events_control');
        return ['status' => 'success', 'description' => 'Event receipts were removed. Rotate the key before reactivation.'];
    } catch (Throwable $error) {
        return ['status' => 'error', 'description' => 'Could not remove the event tables.'];
    }
}

function orm_events_output(array $vars): void
{
    if (!isset($_SESSION['adminid']) || (int)$_SESSION['adminid'] < 1) {
        echo '<p>Administrator access is required.</p>';
        return;
    }
    $enabled = ($vars['enabled'] ?? '') === 'on';
    echo '<style>
      .orm-events{max-width:1060px;color:#17243b;font-family:system-ui,-apple-system,Segoe UI,sans-serif}
      .orm-events h2{font-size:27px;margin:6px 0 7px}.orm-events p{color:#64748b}
      .orm-events .oe-eyebrow{color:#bd2929;font-size:12px;font-weight:700;letter-spacing:.1em;text-transform:uppercase}
      .orm-events .oe-cards{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:14px;margin:21px 0}
      .orm-events .oe-card,.orm-events .oe-panel{border:1px solid #dfe5ec;border-radius:10px;background:#fff;padding:19px}
      .orm-events .oe-label{color:#6a7b90;font-size:12px;font-weight:700;text-transform:uppercase}
      .orm-events .oe-value{display:block;font-size:25px;margin-top:8px}
      .orm-events .oe-panel h3{margin:0 0 5px}.orm-events .oe-panel p{margin:0 0 15px}
      .orm-events table{width:100%;border-collapse:collapse}.orm-events th,.orm-events td{padding:11px 12px;text-align:left;border-bottom:1px solid #edf1f5}
      .orm-events th{font-size:12px;background:#f8fafc;color:#586981}
      .orm-events .oe-note{margin-top:16px;padding:12px 14px;border-left:3px solid #d4332e;background:#f8fafc}
      @media(max-width:700px){.orm-events .oe-cards{grid-template-columns:1fr}}
    </style>';
    echo '<div class="orm-events"><span class="oe-eyebrow">Addons / Operations</span>';
    echo '<h2>Provider event activity</h2><p>Fixed, signed ORM events selected for operator review.</p>';
    try {
        $since = time() - 86400;
        $query = Capsule::table('mod_orm_events_receipts')->where('received_at', '>=', $since);
        $total = $query->count();
        $recent = Capsule::table('mod_orm_events_receipts')
            ->where('received_at', '>=', $since)
            ->where('action', 'record')
            ->orderBy('received_at', 'desc')
            ->limit(50)
            ->get(['received_at', 'event_type', 'action']);
        echo '<div class="oe-cards"><div class="oe-card"><span class="oe-label">Receiver</span><strong class="oe-value">'
            . ($enabled ? 'Enabled' : 'Disabled') . '</strong></div>';
        echo '<div class="oe-card"><span class="oe-label">Accepted receipts · 24h</span><strong class="oe-value">'
            . (int)$total . '</strong></div>';
        echo '<div class="oe-card"><span class="oe-label">Customer actions</span><strong class="oe-value">None</strong></div></div>';
        echo '<section class="oe-panel"><h3>Recent recorded events</h3>';
        echo '<p>Only event type, receipt time, and action are retained. Up to 50 entries appear here.</p>';
        echo '<table><thead><tr><th>UTC receipt</th><th>Event</th><th>Action</th></tr></thead><tbody>';
        foreach ($recent as $row) {
            $utc = gmdate('Y-m-d H:i:s', (int)$row->received_at) . ' UTC';
            echo '<tr><td>' . htmlspecialchars($utc, ENT_QUOTES, 'UTF-8') . '</td><td>'
                . htmlspecialchars((string)$row->event_type, ENT_QUOTES, 'UTF-8') . '</td><td>'
                . htmlspecialchars((string)$row->action, ENT_QUOTES, 'UTF-8') . '</td></tr>';
        }
        echo '</tbody></table></section>';
    } catch (Throwable $error) {
        echo '<p>Activity is currently unavailable. Check the module database state.</p>';
    }
    echo '<p class="oe-note">Provider event v1 contains no customer or service identifier. '
        . 'This addon cannot change billing or service state. Configure its signing key and mappings under Addon Modules.</p></div>';
}
