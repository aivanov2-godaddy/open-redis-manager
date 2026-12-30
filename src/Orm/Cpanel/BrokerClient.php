<?php
declare(strict_types=1);

namespace Orm\Cpanel;

use Throwable;

/** Sends fixed ORM operations to the local broker and validates their bounded replies. */
final class BrokerClient
{
    private const SOCKET_PATH = 'unix:///run/orm/broker.sock';
    private const MAX_RESPONSE_BYTES = 262144;
    private const MAX_DIAGNOSTIC_INTEGER = 9_000_000_000_000_000;
    private const DIAGNOSTIC_COMMAND_CLASSES = ['ping', 'info_server', 'info_memory', 'info_clients', 'info_stats', 'info_commandstats', 'slowlog', 'dbsize'];
    private const BACKUP_OPERATION_TIMEOUT_SECONDS = 180;
    private const OPERATIONS = [
        'instance.status',
        'instance.auth.status',
        'instance.auth.rotate',
        'instance.auth.disable',
        'instance.metrics',
        'metrics.history',
        'instance.provision',
        'instance.configure',
        'instance.start',
        'instance.stop',
        'instance.restart',
        'backup.list',
        'backup.create',
        'backup.restore',
        'provider.exposure',
        'provider.backend.status',
        'provider.cache.install.allowed',
        'provider.branding',
        'provider.resellers',
        'provider.events.status',
        'provider.events.configure',
        'provider.events.queue.status',
        'provider.backend.selected',
    ];
    private const MEMORY_POLICIES = [
        'allkeys-lru', 'allkeys-lfu', 'allkeys-random', 'volatile-lru',
        'volatile-lfu', 'volatile-random', 'volatile-ttl', 'noeviction',
    ];

    /** @param null|callable(string): ?string $exchange Test seam; production uses the fixed Unix socket. */
    public function __construct(private readonly mixed $exchange = null)
    {
        if ($exchange !== null && !is_callable($exchange)) {
            throw new \InvalidArgumentException('The broker exchange must be callable.');
        }
    }

    /** @return array{success:bool,version:int,state?:string,preset?:string,exposure?:string,branding?:array{product_name:string,logo_png_base64:string,support_url:string,preset:string,primary_color:string,secondary_color:string,surface_color:string,text_color:string,footer_visible:bool},resellers?:list<array{owner:string,account_count:int,active_instances:int,memory_mib:int,max_instances:int,max_memory_mib:int}>,config?:array{memory_mib:int,maxmemory_policy:string,maxclients:int,timeout:int},backups?:list<array{id:string,created_at:int,size_bytes:int}>,backup?:array{id:string,created_at:int,size_bytes:int},backup_id?:string,safety_backup_id?:string,error?:string,memory_used_bytes?:int,memory_peak_bytes?:int,connected_clients?:int,uptime_seconds?:int,commands_per_second?:int,keyspace_hits?:int,keyspace_misses?:int,ping_latency_us?:int,sampled_at?:int,stale?:bool,retained?:bool}|null */
    public function request(string $operation, ?string $preset = null, ?array $config = null, ?string $backupId = null, ?string $range = null, ?string $backend = null, ?string $expectedBackend = null): ?array
    {
        if (!in_array($operation, self::OPERATIONS, true)) {
            return null;
        }
        if ($preset !== null && ($operation !== 'instance.provision'
            || !in_array($preset, ['wordpress', 'laravel', 'magento', 'session', 'generic'], true))) {
            return null;
        }
        if ($config !== null && ($preset !== null || ($operation === 'instance.configure'
            ? !self::validConfig($config)
            : ($operation !== 'provider.events.configure' || !self::validProviderEventConfig($config))))) {
            return null;
        }
        if ($operation === 'instance.configure' && $config === null) {
            return null;
        }
        if (($operation === 'backup.restore') !== ($backupId !== null)
            || ($backupId !== null && !self::validBackupId($backupId))) {
            return null;
        }
        if (($operation === 'metrics.history') !== ($range !== null)
            || ($range !== null && !in_array($range, ['24h', '7d'], true))) {
            return null;
        }
        if (($operation === 'provider.backend.selected') !== ($backend !== null)
            || ($backend !== null && !in_array($backend, ['redis', 'valkey'], true))) {
            return null;
        }

        if ($expectedBackend !== null) {
            if ($operation !== 'instance.provision' || $preset === null
                || !in_array($expectedBackend, ['redis', 'valkey'], true)) {
                return null;
            }
            $payload = ['expected_backend' => $expectedBackend, 'operation' => $operation, 'preset' => $preset, 'version' => 1];
        } elseif ($operation === 'provider.backend.selected') {
            $payload = ['backend' => $backend, 'operation' => $operation, 'version' => 1];
        } elseif ($config !== null && $operation === 'provider.events.configure') {
            $payload = [
                'destination' => $config['destination'],
                'enabled' => $config['enabled'],
                'operation' => $operation,
                'rotate_key' => $config['rotate_key'],
                'version' => 1,
            ];
        } elseif ($config !== null) {
            $payload = [
                'maxclients' => $config['maxclients'],
                'maxmemory_policy' => $config['maxmemory_policy'],
                'memory_mib' => $config['memory_mib'],
                'operation' => $operation,
                'timeout' => $config['timeout'],
                'version' => 1,
            ];
        } elseif ($operation === 'backup.restore') {
            $payload = [
                'backup_id' => $backupId,
                'operation' => $operation,
                'version' => 1,
            ];
        } elseif ($operation === 'metrics.history') {
            $payload = ['operation' => $operation, 'range' => $range, 'version' => 1];
        } else {
            $payload = $preset === null
                ? ['operation' => $operation, 'version' => 1]
                : ['operation' => $operation, 'preset' => $preset, 'version' => 1];
        }
        $request = json_encode(
            $payload,
            JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR
        ) . "\n";
        $timeoutSeconds = in_array($operation, ['backup.create', 'backup.restore'], true)
            ? self::BACKUP_OPERATION_TIMEOUT_SECONDS : 35;
        $response = $this->exchange === null
            ? $this->exchangeWithLocalBroker($request, $timeoutSeconds)
            : ($this->exchange)($request);
        if (!is_string($response) || $response === '' || strlen($response) > self::MAX_RESPONSE_BYTES
            || !str_ends_with($response, "\n") || substr_count($response, "\n") !== 1) {
            return null;
        }

        try {
            $decoded = json_decode(substr($response, 0, -1), true, 4, JSON_THROW_ON_ERROR);
        } catch (Throwable) {
            return null;
        }
        if (!is_array($decoded) || ($decoded['version'] ?? null) !== 1 || !is_bool($decoded['success'] ?? null)) {
            return null;
        }

        $keys = array_keys($decoded);
        sort($keys);
        if ($decoded['success']) {
            if ($operation === 'provider.cache.install.allowed') {
                return $keys === ['allowed', 'success', 'version'] && is_bool($decoded['allowed'])
                    ? $decoded : null;
            }
            if ($operation === 'provider.backend.selected') {
                return $keys === ['queued', 'success', 'version'] && is_bool($decoded['queued'])
                    ? $decoded : null;
            }
            if ($operation === 'instance.auth.status') {
                return $keys === ['auth_configured', 'success', 'version']
                    && is_bool($decoded['auth_configured'] ?? null) ? $decoded : null;
            }
            if ($operation === 'instance.auth.rotate') {
                return $keys === ['auth_configured', 'secret', 'success', 'version']
                    && ($decoded['auth_configured'] ?? null) === true
                    && is_string($decoded['secret'] ?? null)
                    && preg_match('/\A[A-Za-z0-9_-]{43}\z/', $decoded['secret']) === 1
                    ? $decoded : null;
            }
            if ($operation === 'instance.auth.disable') {
                return $keys === ['auth_configured', 'success', 'version']
                    && ($decoded['auth_configured'] ?? null) === false ? $decoded : null;
            }
            if ($operation === 'provider.exposure') {
                return $keys === ['exposure', 'success', 'version']
                    && in_array($decoded['exposure'] ?? null, ['simple', 'developer', 'advanced'], true)
                    ? $decoded : null;
            }
            if ($operation === 'provider.backend.status') {
                if ($keys !== ['mode', 'state', 'success', 'version']) {
                    return null;
                }
                $valid = [
                    'unconfigured' => ['policy_required'],
                    'auto' => ['auto_unavailable'],
                    'redis' => ['binaries_available', 'binaries_missing'],
                    'valkey' => ['binaries_available', 'binaries_missing'],
                ];
                return is_string($decoded['mode']) && isset($valid[$decoded['mode']])
                    && in_array($decoded['state'], $valid[$decoded['mode']], true) ? $decoded : null;
            }
            if ($operation === 'provider.branding') {
                if ($keys !== ['branding', 'success', 'version'] || !is_array($decoded['branding'])) {
                    return null;
                }
                $branding = $decoded['branding'];
                $brandingKeys = array_keys($branding);
                sort($brandingKeys);
                if ($brandingKeys !== ['footer_visible', 'logo_png_base64', 'preset', 'primary_color', 'product_name', 'secondary_color', 'support_url', 'surface_color', 'text_color']
                    || !is_string($branding['product_name'])
                    || preg_match('/\A[A-Za-z0-9][A-Za-z0-9 .&()+\/_-]{0,47}\z/', $branding['product_name']) !== 1
                    || !is_string($branding['support_url']) || !self::validBrandSupportUrl($branding['support_url'])
                    || !is_string($branding['preset']) || !in_array($branding['preset'], ['custom', 'orm', 'underhost', 'redis', 'valkey'], true)
                    || !is_string($branding['primary_color']) || !self::isBrandHexColor($branding['primary_color'])
                    || !is_string($branding['secondary_color']) || !self::isBrandHexColor($branding['secondary_color'])
                    || !is_string($branding['surface_color']) || !self::isBrandHexColor($branding['surface_color'])
                    || !is_string($branding['text_color']) || !self::isBrandHexColor($branding['text_color'])
                    || !self::hasBrandContrast($branding['primary_color'], '#FFFFFF')
                    || !self::hasBrandContrast($branding['primary_color'], $branding['surface_color'])
                    || !self::hasBrandContrast($branding['secondary_color'], $branding['surface_color'])
                    || !self::hasBrandContrast($branding['text_color'], '#FFFFFF')
                    || !self::hasBrandContrast($branding['text_color'], $branding['surface_color'])
                    || !is_bool($branding['footer_visible']) || !is_string($branding['logo_png_base64'])) {
                    return null;
                }
                $logo = $branding['logo_png_base64'];
                if ($logo !== '') {
                    $bytes = strlen($logo) <= 43700 ? base64_decode($logo, true) : false;
                    if (!is_string($bytes) || strlen($bytes) > 32768 || base64_encode($bytes) !== $logo) {
                        return null;
                    }
                    $image = getimagesizefromstring($bytes);
                    if (!is_array($image) || ($image['mime'] ?? null) !== 'image/png'
                        || $image[0] < 16 || $image[0] > 512 || $image[1] < 16 || $image[1] > 256) {
                        return null;
                    }
                }
                return [
                    'branding' => [
                        'product_name' => $branding['product_name'],
                        'logo_png_base64' => $logo,
                        'support_url' => $branding['support_url'],
                        'preset' => $branding['preset'],
                        'primary_color' => strtoupper($branding['primary_color']),
                        'secondary_color' => strtoupper($branding['secondary_color']),
                        'surface_color' => strtoupper($branding['surface_color']),
                        'text_color' => strtoupper($branding['text_color']),
                        'footer_visible' => $branding['footer_visible'],
                    ],
                    'success' => true,
                    'version' => 1,
                ];
            }
            if ($operation === 'provider.resellers') {
                if ($keys !== ['resellers', 'success', 'version'] || !is_array($decoded['resellers'])
                    || !array_is_list($decoded['resellers']) || count($decoded['resellers']) > 1000) {
                    return null;
                }
                $previousOwner = '';
                $resellers = [];
                foreach ($decoded['resellers'] as $reseller) {
                    if (!is_array($reseller)) {
                        return null;
                    }
                    $resellerKeys = array_keys($reseller);
                    sort($resellerKeys);
                    if ($resellerKeys !== ['account_count', 'active_instances', 'max_instances', 'max_memory_mib', 'memory_mib', 'owner']
                        || !is_string($reseller['owner']) || preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $reseller['owner']) !== 1
                        || strcmp($reseller['owner'], $previousOwner) <= 0) {
                        return null;
                    }
                    foreach (['account_count' => 10000, 'active_instances' => 10000, 'max_instances' => 100000,
                        'max_memory_mib' => 1000000, 'memory_mib' => 640000] as $field => $maximum) {
                        if (!is_int($reseller[$field]) || $reseller[$field] < 0 || $reseller[$field] > $maximum) {
                            return null;
                        }
                    }
                    if ($reseller['active_instances'] > $reseller['account_count']) {
                        return null;
                    }
                    $previousOwner = $reseller['owner'];
                    $resellers[] = [
                        'owner' => $reseller['owner'],
                        'account_count' => $reseller['account_count'],
                        'active_instances' => $reseller['active_instances'],
                        'memory_mib' => $reseller['memory_mib'],
                        'max_instances' => $reseller['max_instances'],
                        'max_memory_mib' => $reseller['max_memory_mib'],
                    ];
                }
                return ['resellers' => $resellers, 'success' => true, 'version' => 1];
            }
            if ($operation === 'provider.events.status') {
                if ($keys !== ['destination', 'enabled', 'key_configured', 'success', 'version']
                    || !is_string($decoded['destination']) || !self::validProviderEventDestination($decoded['destination'])
                    || !is_bool($decoded['enabled']) || !is_bool($decoded['key_configured'])) {
                    return null;
                }
                return ['destination' => $decoded['destination'], 'enabled' => $decoded['enabled'],
                    'key_configured' => $decoded['key_configured'], 'success' => true, 'version' => 1];
            }
            if ($operation === 'provider.events.configure') {
                if ($keys !== ['destination', 'enabled', 'key_configured', 'key_rotated', 'success', 'version']
                    || !is_string($decoded['destination']) || !self::validProviderEventDestination($decoded['destination'])
                    || !is_bool($decoded['enabled']) || !is_bool($decoded['key_configured'])
                    || !is_bool($decoded['key_rotated'])) {
                    return null;
                }
                return ['destination' => $decoded['destination'], 'enabled' => $decoded['enabled'],
                    'key_configured' => $decoded['key_configured'], 'key_rotated' => $decoded['key_rotated'],
                    'success' => true, 'version' => 1];
            }
            if ($operation === 'provider.events.queue.status') {
                if ($keys !== ['counts', 'records', 'success', 'version']
                    || !is_array($decoded['counts']) || !is_array($decoded['records'])
                    || !array_is_list($decoded['records']) || count($decoded['records']) > 256) {
                    return null;
                }
                $countKeys = array_keys($decoded['counts']);
                sort($countKeys);
                if ($countKeys !== ['delivered', 'expired', 'failed', 'pending', 'sending']) {
                    return null;
                }
                foreach ($decoded['counts'] as $count) {
                    if (!is_int($count) || $count < 0 || $count > 256) { return null; }
                }
                $records = [];
                foreach ($decoded['records'] as $record) {
                    if (!is_array($record)) { return null; }
                    $recordKeys = array_keys($record);
                    sort($recordKeys);
                    if (!in_array($recordKeys, [
                        ['age_seconds', 'attempts', 'next_attempt_at', 'state'],
                        ['age_seconds', 'attempts', 'next_attempt_at', 'outcome', 'state'],
                    ], true) || !is_int($record['age_seconds']) || $record['age_seconds'] < 0 || $record['age_seconds'] > 172800
                        || !is_int($record['attempts']) || $record['attempts'] < 0 || $record['attempts'] > 8
                        || !is_int($record['next_attempt_at']) || $record['next_attempt_at'] < 0
                        || !is_string($record['state']) || !in_array($record['state'], ['pending', 'sending', 'delivered', 'failed', 'expired'], true)
                        || (isset($record['outcome']) && (!is_string($record['outcome'])
                            || !in_array($record['outcome'], ['delivered', 'retryable', 'permanent'], true)))) {
                        return null;
                    }
                    $records[] = $record;
                }
                return ['counts' => $decoded['counts'], 'records' => $records, 'success' => true, 'version' => 1];
            }
            if ($operation === 'instance.configure' && !array_key_exists('config', $decoded)) {
                return null;
            }
            if ($operation === 'backup.list') {
                if ($keys !== ['backups', 'success', 'version'] || !is_array($decoded['backups'])
                    || !array_is_list($decoded['backups']) || count($decoded['backups']) > 3) {
                    return null;
                }
                $lastCreatedAt = PHP_INT_MAX;
                foreach ($decoded['backups'] as $backup) {
                    if (!self::validBackup($backup) || $backup['created_at'] > $lastCreatedAt) {
                        return null;
                    }
                    $lastCreatedAt = $backup['created_at'];
                }
                return $decoded;
            }
            if ($operation === 'backup.create') {
                return $keys === ['backup', 'success', 'version'] && self::validBackup($decoded['backup'] ?? null)
                    ? $decoded
                    : null;
            }
            if ($operation === 'backup.restore') {
                return $keys === ['backup_id', 'safety_backup_id', 'state', 'success', 'version']
                    && self::validBackupId($decoded['backup_id'] ?? null)
                    && $decoded['backup_id'] === $backupId
                    && self::validBackupId($decoded['safety_backup_id'] ?? null)
                    && $decoded['state'] === 'running'
                    ? $decoded
                    : null;
            }
            if ($operation === 'metrics.history') {
                $keys = array_keys($decoded);
                sort($keys);
                if ($keys !== ['history', 'range', 'scheduled', 'success', 'version']
                    || ($decoded['range'] ?? null) !== $range || !is_bool($decoded['scheduled'] ?? null)
                    || !is_array($decoded['history'] ?? null) || !array_is_list($decoded['history'])
                    || count($decoded['history']) > ($range === '24h' ? 24 : 168)) {
                    return null;
                }
                $previousTimestamp = 0;
                foreach ($decoded['history'] as $sample) {
                    if (!is_array($sample)) {
                        return null;
                    }
                    $sampleKeys = array_keys($sample);
                    sort($sampleKeys);
                    $expectedSampleKeys = ['connected_clients', 'keyspace_hits', 'keyspace_misses', 'memory_used_bytes', 'sampled_at'];
                    if (array_key_exists('ping_latency_us', $sample)) {
                        $expectedSampleKeys[] = 'ping_latency_us';
                        sort($expectedSampleKeys);
                    }
                    if ($sampleKeys !== $expectedSampleKeys) {
                        return null;
                    }
                    foreach (['sampled_at', 'memory_used_bytes', 'connected_clients', 'keyspace_hits', 'keyspace_misses'] as $field) {
                        if (!is_int($sample[$field]) || $sample[$field] < 0 || $sample[$field] > 9_000_000_000_000_000) {
                            return null;
                        }
                    }
                    if (array_key_exists('ping_latency_us', $sample)
                        && (!is_int($sample['ping_latency_us']) || $sample['ping_latency_us'] < 1
                            || $sample['ping_latency_us'] > 250_000)) {
                        return null;
                    }
                    if ($sample['sampled_at'] > 9_999_999_999 || $sample['sampled_at'] <= $previousTimestamp) {
                        return null;
                    }
                    $previousTimestamp = $sample['sampled_at'];
                }
                return $decoded;
            }
            if (in_array('memory_used_bytes', $keys, true)) {
                $metricKeys = ['commands_per_second', 'connected_clients', 'keyspace_hits', 'keyspace_misses',
                    'memory_peak_bytes', 'memory_used_bytes', 'retained', 'sampled_at', 'stale', 'success', 'uptime_seconds', 'version'];
                if (array_key_exists('ping_latency_us', $decoded)) {
                    $metricKeys[] = 'ping_latency_us';
                }
                sort($metricKeys);
                if ($keys !== $metricKeys) {
                    return null;
                }
                foreach (['memory_used_bytes', 'memory_peak_bytes', 'connected_clients', 'uptime_seconds',
                    'commands_per_second', 'keyspace_hits', 'keyspace_misses'] as $field) {
                    if (!is_int($decoded[$field]) || $decoded[$field] < 0 || $decoded[$field] > 9_000_000_000_000_000) {
                        return null;
                    }
                }
                if (array_key_exists('ping_latency_us', $decoded)
                    && (!is_int($decoded['ping_latency_us']) || $decoded['ping_latency_us'] < 1
                        || $decoded['ping_latency_us'] > 250_000)) {
                    return null;
                }
                if (!is_int($decoded['sampled_at']) || $decoded['sampled_at'] < 0 || $decoded['sampled_at'] > 9_999_999_999
                    || !is_bool($decoded['stale']) || !is_bool($decoded['retained'])
                    || ($decoded['stale'] && !$decoded['retained'])) {
                    return null;
                }
                return $decoded;
            }
            if (!in_array($decoded['state'] ?? null, ['not_configured', 'stopped', 'starting', 'running', 'stopping', 'failed'], true)) {
                return null;
            }
            if ($operation === 'instance.restart' && !in_array($decoded['state'], ['running', 'starting', 'stopping'], true)) {
                return null;
            }
            if (array_key_exists('config', $decoded)) {
                $expectedKeys = ['config', 'preset', 'state', 'success', 'version'];
                if (in_array($operation, ['instance.provision', 'instance.configure'], true)
                    && array_key_exists('policy_warnings', $decoded)) {
                    if (!self::validProviderPolicyWarnings($decoded['policy_warnings'])) {
                        return null;
                    }
                    $expectedKeys[] = 'policy_warnings';
                }
                sort($expectedKeys);
                if (!in_array($decoded['preset'] ?? null, ['wordpress', 'laravel', 'magento', 'session', 'generic'], true)
                    || !self::validConfig($decoded['config'])
                    || $keys !== $expectedKeys || (array_key_exists('policy_warnings', $decoded)
                        && !in_array($operation, ['instance.provision', 'instance.configure'], true))) {
                    return null;
                }
                $result = [
                    'success' => true,
                    'state' => $decoded['state'],
                    'version' => 1,
                    'preset' => $decoded['preset'],
                    'config' => $decoded['config'],
                ];
                if (array_key_exists('policy_warnings', $decoded)) {
                    $result['policy_warnings'] = $decoded['policy_warnings'];
                }
                return $result;
            }
            if (array_key_exists('preset', $decoded)) {
                if (!in_array($decoded['preset'], ['wordpress', 'laravel', 'magento', 'session', 'generic'], true)
                    || $keys !== ['preset', 'state', 'success', 'version']) {
                    return null;
                }
                return ['success' => true, 'state' => $decoded['state'], 'version' => 1, 'preset' => $decoded['preset']];
            }
            if ($keys !== ['state', 'success', 'version']) {
                return null;
            }
            return ['success' => true, 'state' => $decoded['state'], 'version' => 1];
        }

        $keys = array_keys($decoded);
        sort($keys);
        if ($operation === 'backup.restore') {
            if (!in_array($decoded['error'] ?? null, [
                'invalid_request', 'not_authorized', 'operation_failed', 'not_configured', 'not_running',
                'provider_policy_unavailable',
                'backup_not_found', 'backup_invalid', 'backup_validation_unavailable', 'backup_in_progress', 'backup_retention_failed', 'backup_recovery_required',
                'backup_storage_unavailable', 'restore_validation_unavailable', 'restore_failed',
                'restore_rollback_failed', 'rate_limited',
            ], true)) {
                return null;
            }
            if ($keys === ['error', 'success', 'version']) {
                return ['success' => false, 'error' => $decoded['error'], 'version' => 1];
            }
            if ($keys === ['error', 'safety_backup_id', 'success', 'version']
                && self::validBackupId($decoded['safety_backup_id'])) {
                return ['success' => false, 'error' => $decoded['error'],
                    'safety_backup_id' => $decoded['safety_backup_id'], 'version' => 1];
            }
            return null;
        }
        if ($keys !== ['error', 'success', 'version']
            || !in_array($decoded['error'], [
                'invalid_request', 'not_authorized', 'operation_failed', 'invalid_destination', 'operation_in_progress', 'instance_unavailable',
                'account_unavailable',
                'instance_exists', 'storage_unavailable', 'backend_policy_required', 'backend_unavailable', 'backend_selection_changed',
                'backend_auto_unsupported', 'backend_auto_unknown', 'backend_auto_missing',
                'backend_auto_incomplete', 'backend_auto_ambiguous',
                'provider_policy_denied', 'provider_policy_unavailable',
                'service_failed', 'not_configured', 'not_running', 'metrics_unavailable', 'rate_limited',
                'configuration_unavailable', 'configuration_failed', 'configuration_storage_unavailable',
                'configuration_uncertain',
                'auth_generation_failed', 'auth_rotation_failed', 'auth_disable_failed', 'auth_recovery_required',
                'backup_failed', 'backup_invalid', 'backup_validation_unavailable', 'backup_in_progress', 'backup_retention_failed', 'backup_recovery_required',
                'backup_storage_unavailable',
                'metrics_history_unavailable',
            ], true)) {
            return null;
        }
        return ['success' => false, 'error' => $decoded['error'], 'version' => 1];
    }

    private static function validConfig(mixed $config): bool
    {
        if (!is_array($config)) {
            return false;
        }
        $keys = array_keys($config);
        sort($keys);
        if ($keys !== ['maxclients', 'maxmemory_policy', 'memory_mib', 'timeout']) {
            return false;
        }
        return is_int($config['memory_mib']) && $config['memory_mib'] >= 8 && $config['memory_mib'] <= 64
            && is_int($config['maxclients']) && $config['maxclients'] >= 10 && $config['maxclients'] <= 100
            && is_int($config['timeout']) && $config['timeout'] >= 0 && $config['timeout'] <= 300
            && is_string($config['maxmemory_policy']) && in_array($config['maxmemory_policy'], self::MEMORY_POLICIES, true);
    }

    private static function validProviderEventConfig(mixed $config): bool
    {
        if (!is_array($config)) { return false; }
        $keys = array_keys($config);
        sort($keys);
        return $keys === ['destination', 'enabled', 'rotate_key']
            && is_string($config['destination']) && self::validProviderEventDestination($config['destination'])
            && is_bool($config['enabled']) && is_bool($config['rotate_key']);
    }

    private static function validProviderEventDestination(string $destination): bool
    {
        return $destination === '' || (strlen($destination) <= 2048
            && preg_match('#\Ahttps://[A-Za-z0-9.-]+(?::443)?(?:/[A-Za-z0-9/._~!$&\'()*+,;=:@%-]*)?\z#i', $destination) === 1);
    }

    /** @return array{auth_configured:bool,success:true,version:1,error?:string}|null */
    public function authStatus(): ?array
    {
        return $this->request('instance.auth.status');
    }

    /** @return array{auth_configured:true,secret:string,success:true,version:1,error?:string}|null */
    public function rotateAuth(): ?array
    {
        return $this->request('instance.auth.rotate');
    }

    /** @return array{auth_configured:false,success:true,version:1,error?:string}|null */
    public function disableAuth(): ?array
    {
        return $this->request('instance.auth.disable');
    }

    public function providerEventStatus(): ?array
    {
        return $this->request('provider.events.status');
    }

    /** Return null when provider policy cannot be verified; callers must fail closed. */
    public function providerCacheInstallAllowed(): ?bool
    {
        $result = $this->request('provider.cache.install.allowed');
        return is_array($result) && ($result['success'] ?? false) === true
            && is_bool($result['allowed'] ?? null) ? $result['allowed'] : null;
    }

    public function providerBackendSelected(string $backend): ?array
    {
        return $this->request('provider.backend.selected', null, null, null, null, $backend);
    }

    public function providerEventQueueStatus(): ?array
    {
        return $this->request('provider.events.queue.status');
    }

    public function configureProviderEvents(string $destination, bool $enabled, bool $rotateKey): ?array
    {
        return $this->request('provider.events.configure', null, [
            'destination' => $destination, 'enabled' => $enabled, 'rotate_key' => $rotateKey,
        ]);
    }

    private static function isBrandHexColor(string $color): bool
    {
        return preg_match('/\A#[A-Fa-f0-9]{6}\z/', $color) === 1;
    }

    private static function hasBrandContrast(string $foreground, string $background): bool
    {
        $luminance = static function (string $color): float {
            $components = array_map(static fn (string $part): float => hexdec($part) / 255, str_split(substr($color, 1), 2));
            $linear = array_map(static fn (float $value): float => $value <= 0.04045 ? $value / 12.92 : (($value + 0.055) / 1.055) ** 2.4, $components);
            return 0.2126 * $linear[0] + 0.7152 * $linear[1] + 0.0722 * $linear[2];
        };
        $first = $luminance($foreground);
        $second = $luminance($background);
        return (max($first, $second) + 0.05) / (min($first, $second) + 0.05) >= 4.5;
    }

    private static function validBrandSupportUrl(string $url): bool
    {
        if ($url === '') {
            return true;
        }
        if (strlen($url) > 200 || preg_match('~\Ahttps://[^\s/?#@]+(?::[0-9]{1,5})?(?:/[A-Za-z0-9._\~!$&\'()*+,;=:@%/-]*)?\z~', $url) !== 1) {
            return false;
        }
        $parts = parse_url($url);
        $host = is_array($parts) ? ($parts['host'] ?? null) : null;
        $validHost = is_string($host) && (filter_var($host, FILTER_VALIDATE_IP) !== false
            || filter_var($host, FILTER_VALIDATE_DOMAIN, FILTER_FLAG_HOSTNAME) !== false);
        return is_array($parts) && strtolower($parts['scheme'] ?? '') === 'https'
            && $validHost
            && !isset($parts['user'], $parts['pass'], $parts['query'], $parts['fragment'])
            && filter_var($url, FILTER_VALIDATE_URL) !== false
            && (!isset($parts['port']) || ($parts['port'] >= 1 && $parts['port'] <= 65535));
    }

    private static function validProviderPolicyWarnings(mixed $warnings): bool
    {
        if (!is_array($warnings) || !array_is_list($warnings) || count($warnings) > 6) {
            return false;
        }
        foreach ($warnings as $warning) {
            if (!is_string($warning) || !in_array($warning, [
                'package_disabled', 'memory_limit_exceeded', 'client_limit_exceeded',
                'reseller_instance_quota_exceeded',
                'reseller_memory_quota_exceeded', 'reseller_usage_unavailable',
            ], true)) {
                return false;
            }
        }
        return count(array_unique($warnings)) === count($warnings);
    }

    private static function validBackup(mixed $backup): bool
    {
        if (!is_array($backup)) {
            return false;
        }
        $keys = array_keys($backup);
        sort($keys);
        if ($keys !== ['created_at', 'id', 'size_bytes'] || !is_string($backup['id'])
            || preg_match('/\Asnapshot-([0-9]{10})-[a-f0-9]{8}[.]rdb\z/', $backup['id'], $matches) !== 1
            || !is_int($backup['created_at']) || $backup['created_at'] !== (int) $matches[1]
            || !is_int($backup['size_bytes']) || $backup['size_bytes'] < 1 || $backup['size_bytes'] > 134_217_728) {
            return false;
        }
        return true;
    }

    private static function validBackupId(mixed $backupId): bool
    {
        return is_string($backupId) && preg_match('/\Asnapshot-[0-9]{10}-[a-f0-9]{8}[.]rdb\z/', $backupId) === 1;
    }

    /** @return array{success:bool,version:int,backup_id?:string,safety_backup_id?:string,state?:string,error?:string}|null */
    public function restoreBackup(string $backupId): ?array
    {
        return $this->request('backup.restore', null, null, $backupId);
    }

    /** @return array{success:bool,version:int,range:string,scheduled:bool,history:list<array{sampled_at:int,memory_used_bytes:int,connected_clients:int,keyspace_hits:int,keyspace_misses:int,ping_latency_us?:int}>}|null */
    public function metricsHistory(string $range): ?array
    {
        return $this->request('metrics.history', null, null, null, $range);
    }

    /** @return array{success:bool,version:int,offset:int,total:int,entries:list<array{username:string,state:string,backend:string,backups_available:bool,backups:list<array{id:string,created_at:int,size_bytes:int}>,usage:array{connected_clients:?int,client_limit:?int,memory_limit_bytes:?int,memory_used_bytes:?int,sampled_at:?int,state:string}}>}|null */
    public function requestFleetPage(int $offset, ?string $query = null, ?string $state = null): ?array
    {
        if ($offset < 0 || $offset > 10000) {
            return null;
        }
        $search = $query !== null || $state !== null;
        if ($search && (!is_string($query) || preg_match('/\A[a-zA-Z0-9_-]{0,16}\z/', $query) !== 1
            || !is_string($state) || !in_array($state, ['all', 'running', 'starting', 'stopping', 'stopped', 'failed', 'unhealthy'], true))) {
            return null;
        }
        $request = json_encode(
            $search ? ['offset' => $offset, 'operation' => 'fleet.search', 'query' => $query, 'state' => $state, 'version' => 1]
                : ['offset' => $offset, 'operation' => 'fleet.list', 'version' => 1],
            JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR
        ) . "\n";
        $response = $this->exchange === null
            ? $this->exchangeWithLocalBroker($request)
            : ($this->exchange)($request);
        if (!is_string($response) || $response === '' || strlen($response) > self::MAX_RESPONSE_BYTES
            || !str_ends_with($response, "\n") || substr_count($response, "\n") !== 1) {
            return null;
        }

        try {
            $decoded = json_decode(substr($response, 0, -1), true, 6, JSON_THROW_ON_ERROR);
        } catch (Throwable) {
            return null;
        }
        if (!is_array($decoded) || ($decoded['success'] ?? null) !== true || ($decoded['version'] ?? null) !== 1
            || ($decoded['offset'] ?? null) !== $offset || !is_int($decoded['total'] ?? null)
            || $decoded['total'] < 0 || $decoded['total'] > 10000 || !is_array($decoded['entries'] ?? null)
            || !array_is_list($decoded['entries'])
            || count($decoded['entries']) > 4) {
            return null;
        }
        $keys = array_keys($decoded);
        sort($keys);
        if ($keys !== ($search ? ['entries', 'offset', 'scanned', 'success', 'total', 'unverified', 'version']
            : ['entries', 'offset', 'success', 'total', 'version'])) {
            return null;
        }
        if ($search && (!is_int($decoded['scanned']) || $offset > $decoded['total']
            || $decoded['scanned'] !== min(4, $decoded['total'] - $offset)
            || !is_int($decoded['unverified']) || $decoded['unverified'] < 0
            || $decoded['unverified'] + $decoded['total'] > 10000
            || count($decoded['entries']) > $decoded['scanned'])) {
            return null;
        }
        $previous = '';
        foreach ($decoded['entries'] as $entry) {
            if (!is_array($entry) || !is_string($entry['username'] ?? null)
                || preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $entry['username']) !== 1
                || strcmp($entry['username'], $previous) <= 0 || !is_string($entry['state'] ?? null)
                || !in_array($entry['state'], ['stopped', 'starting', 'running', 'stopping', 'failed', 'unhealthy'], true)) {
                return null;
            }
            if ($search && (stripos($entry['username'], $query) === false
                || ($state !== 'all' && $entry['state'] !== $state && $entry['state'] !== 'unhealthy'))) {
                return null;
            }
            $entryKeys = array_keys($entry);
            sort($entryKeys);
            $legacyEntryKeys = ['backend', 'backups', 'backups_available', 'state', 'usage', 'username'];
            $entryKeysWithPackagePolicy = [...$legacyEntryKeys, 'package_policy'];
            sort($entryKeysWithPackagePolicy);
            if (($entryKeys !== $legacyEntryKeys && $entryKeys !== $entryKeysWithPackagePolicy)
                || !in_array($entry['backend'] ?? null, ['redis', 'valkey', 'unknown'], true)
                || !is_bool($entry['backups_available']) || !is_array($entry['backups'])
                || count($entry['backups']) > 3
                || (!$entry['backups_available'] && $entry['backups'] !== [])) {
                return null;
            }
            if (array_key_exists('package_policy', $entry) && $entry['package_policy'] !== null) {
                $packagePolicy = $entry['package_policy'];
                if (!is_array($packagePolicy)) {
                    return null;
                }
                $packagePolicyKeys = array_keys($packagePolicy);
                sort($packagePolicyKeys);
                if ($packagePolicyKeys !== ['backup_retention', 'enabled', 'max_clients', 'max_databases', 'max_memory_mib', 'package_name', 'source']
                    || !is_string($packagePolicy['package_name'] ?? null)
                    || preg_match('/\A[a-zA-Z0-9_.-]{1,64}\z/', $packagePolicy['package_name']) !== 1
                    || !in_array($packagePolicy['source'] ?? null, ['default', 'package'], true)
                    || !is_bool($packagePolicy['enabled'] ?? null)
                    || !is_int($packagePolicy['max_memory_mib'] ?? null)
                    || $packagePolicy['max_memory_mib'] < 8 || $packagePolicy['max_memory_mib'] > 64
                    || !is_int($packagePolicy['max_clients'] ?? null)
                    || $packagePolicy['max_clients'] < 10 || $packagePolicy['max_clients'] > 100
                    || !is_int($packagePolicy['max_databases'] ?? null)
                    || $packagePolicy['max_databases'] < 1 || $packagePolicy['max_databases'] > 16
                    || !is_int($packagePolicy['backup_retention'] ?? null)
                    || $packagePolicy['backup_retention'] < 2 || $packagePolicy['backup_retention'] > 3) {
                    return null;
                }
            }
            $usage = $entry['usage'] ?? null;
            if (!is_array($usage)) {
                return null;
            }
            $usageKeys = array_keys($usage);
            if (!self::validFleetHitCounters($usage)) {
                return null;
            }
            $usageKeys = array_values(array_diff($usageKeys, ['keyspace_hits', 'keyspace_misses']));
            sort($usageKeys);
            if ($usageKeys !== ['client_limit', 'connected_clients', 'memory_limit_bytes', 'memory_used_bytes', 'sampled_at', 'state']
                && $usageKeys !== ['client_limit', 'connected_clients', 'generation', 'memory_limit_bytes', 'memory_used_bytes', 'sampled_at', 'state']) {
                return null;
            }
            if ((array_key_exists('generation', $usage)
                    && !in_array($usage['generation'], ['verified', 'changed', 'unknown'], true))
                || !is_string($usage['state'] ?? null)
                || !in_array($usage['state'], ['fresh', 'stale', 'unknown'], true)) {
                return null;
            }
            foreach (['connected_clients', 'client_limit', 'memory_limit_bytes', 'memory_used_bytes', 'sampled_at'] as $usageField) {
                if ($usage[$usageField] !== null && !is_int($usage[$usageField])) {
                    return null;
                }
                if ($usage[$usageField] !== null && $usage[$usageField] < 0) {
                    return null;
                }
            }
            if (($usage['connected_clients'] !== null && $usage['connected_clients'] > 9000000000000000)
                || ($usage['memory_used_bytes'] !== null && $usage['memory_used_bytes'] > 9000000000000000)
                || ($usage['sampled_at'] !== null && $usage['sampled_at'] > 9999999999)
                || ($usage['client_limit'] !== null && ($usage['client_limit'] < 10 || $usage['client_limit'] > 100))
                || ($usage['memory_limit_bytes'] !== null && ($usage['memory_limit_bytes'] < 8388608
                    || $usage['memory_limit_bytes'] > 67108864 || $usage['memory_limit_bytes'] % 1048576 !== 0))) {
                return null;
            }
            if ($usage['state'] === 'unknown') {
                if ($usage['connected_clients'] !== null || $usage['memory_used_bytes'] !== null || $usage['sampled_at'] !== null) {
                    return null;
                }
            } elseif ($usage['connected_clients'] === null || $usage['memory_used_bytes'] === null
                || $usage['sampled_at'] === null || $usage['client_limit'] === null
                || $usage['memory_limit_bytes'] === null) {
                return null;
            }
            foreach ($entry['backups'] as $backup) {
                if (!self::validBackup($backup)) {
                    return null;
                }
            }
            $previous = $entry['username'];
        }
        if ($offset + count($decoded['entries']) > $decoded['total']) {
            return null;
        }
        return $decoded;
    }

    /** @return array{success:true,version:1,offset:int,next_offset:int,total:int,scanned:int,unverified:int,malformed:int,has_more:bool,entries:list<array{username:string,uid:int,gid:int,backend:string,package_backup_retention:int}>}|null */
    public function requestFleetBackupPlan(int $offset): ?array
    {
        if ($offset < 0 || $offset > 10000) {
            return null;
        }
        $request = json_encode(['offset' => $offset, 'operation' => 'fleet.backup.plan', 'version' => 1],
            JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR) . "\n";
        $response = $this->exchange === null
            ? $this->exchangeWithLocalBroker($request)
            : ($this->exchange)($request);
        if (!is_string($response) || $response === '' || strlen($response) > self::MAX_RESPONSE_BYTES
            || !str_ends_with($response, "\n") || substr_count($response, "\n") !== 1) {
            return null;
        }
        try {
            $decoded = json_decode(substr($response, 0, -1), true, 6, JSON_THROW_ON_ERROR);
        } catch (Throwable) {
            return null;
        }
        if (!is_array($decoded)) {
            return null;
        }
        $keys = array_keys($decoded);
        sort($keys);
        if ($keys !== ['entries', 'has_more', 'malformed', 'next_offset', 'offset', 'scanned', 'success', 'total', 'unverified', 'version']
            || $decoded['success'] !== true || $decoded['version'] !== 1
            || $decoded['offset'] !== $offset || !is_int($decoded['total'])
            || $decoded['total'] < 0 || $decoded['total'] > 10000
            || !is_int($decoded['malformed']) || $decoded['malformed'] < 0
            || $decoded['malformed'] + $decoded['total'] > 10000
            || !is_int($decoded['scanned']) || $offset > $decoded['total']
            || $decoded['scanned'] !== min(16, $decoded['total'] - $offset)
            || !is_int($decoded['next_offset']) || $decoded['next_offset'] !== $offset + $decoded['scanned']
            || !is_bool($decoded['has_more']) || $decoded['has_more'] !== ($decoded['next_offset'] < $decoded['total'])
            || !is_int($decoded['unverified']) || $decoded['unverified'] < 0
            || $decoded['unverified'] > $decoded['scanned']
            || !is_array($decoded['entries']) || !array_is_list($decoded['entries'])
            || count($decoded['entries']) !== $decoded['scanned'] - $decoded['unverified']) {
            return null;
        }
        $previous = '';
        foreach ($decoded['entries'] as $entry) {
            if (!is_array($entry)) {
                return null;
            }
            $entryKeys = array_keys($entry);
            sort($entryKeys);
            if ($entryKeys !== ['backend', 'gid', 'package_backup_retention', 'uid', 'username']
                || !is_string($entry['username'])
                || preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $entry['username']) !== 1
                || strcmp($entry['username'], $previous) <= 0
                || !is_int($entry['uid']) || $entry['uid'] < 1 || $entry['uid'] > 4294967295
                || !is_int($entry['gid']) || $entry['gid'] < 1 || $entry['gid'] > 4294967295
                || !in_array($entry['backend'], ['redis', 'valkey'], true)
                || !in_array($entry['package_backup_retention'], [2, 3], true)) {
                return null;
            }
            $previous = $entry['username'];
        }
        return $decoded;
    }

    /** @return array<string,mixed>|null A fixed, path-free direct-instance transport observation. */
    public function requestFleetTransportStatus(string $username): ?array
    {
        if (preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $username) !== 1) {
            return null;
        }
        $request = json_encode(
            ['operation' => 'fleet.transport.status', 'username' => $username, 'version' => 1],
            JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR
        ) . "\n";
        $response = $this->exchange === null
            ? $this->exchangeWithLocalBroker($request, 25)
            : ($this->exchange)($request);
        if (!is_string($response) || $response === '' || strlen($response) > 1024
            || !str_ends_with($response, "\n") || substr_count($response, "\n") !== 1) {
            return null;
        }
        try {
            $decoded = json_decode(substr($response, 0, -1), true, 5, JSON_THROW_ON_ERROR);
        } catch (Throwable) {
            return null;
        }
        if (!is_array($decoded) || ($decoded['version'] ?? null) !== 1
            || !is_bool($decoded['success'] ?? null)) {
            return null;
        }
        $keys = array_keys($decoded);
        sort($keys);
        if (!$decoded['success']) {
            return $keys === ['error', 'success', 'version']
                && in_array($decoded['error'], [
                    'invalid_request', 'not_authorized', 'operation_failed', 'rate_limited',
                    'account_unavailable', 'instance_unavailable', 'not_configured',
                    'configuration_unavailable',
                ], true) ? $decoded : null;
        }
        // Older v1 brokers never sampled TLS. Only an absent field is legacy.
        if (!array_key_exists('live_tls_port', $decoded)) {
            $decoded['live_tls_port'] = 'unknown';
            $keys = array_keys($decoded);
            sort($keys);
        }
        if ($keys !== [
            'backend', 'config_auth', 'config_plaintext_port', 'config_socket', 'live_auth',
            'live_plaintext_port', 'live_socket', 'live_tls_port', 'sampled_at', 'service_state', 'success',
            'username', 'version',
        ] || ($decoded['username'] ?? null) !== $username
            || !in_array($decoded['backend'] ?? null, ['redis', 'valkey'], true)
            || ($decoded['config_socket'] ?? null) !== 'private_unix'
            || ($decoded['config_plaintext_port'] ?? null) !== 'disabled'
            || !in_array($decoded['config_auth'] ?? null, ['enabled', 'disabled'], true)
            || !in_array($decoded['service_state'] ?? null,
                ['running', 'stopped', 'starting', 'stopping', 'failed', 'unknown'], true)
            || !in_array($decoded['live_socket'] ?? null,
                ['responding', 'configured', 'unexpected', 'unknown'], true)
            || !in_array($decoded['live_plaintext_port'] ?? null, ['disabled', 'unexpected', 'unknown'], true)
            || !in_array($decoded['live_tls_port'] ?? null, ['disabled', 'unexpected', 'unknown'], true)
            || !in_array($decoded['live_auth'] ?? null, ['enabled', 'disabled', 'unknown'], true)
            || !is_int($decoded['sampled_at'] ?? null)
            || $decoded['sampled_at'] < time() - 60 || $decoded['sampled_at'] > time() + 5) {
            return null;
        }
        if ($decoded['service_state'] !== 'running'
            && ($decoded['live_socket'] !== 'unknown' || $decoded['live_plaintext_port'] !== 'unknown'
                || $decoded['live_tls_port'] !== 'unknown' || $decoded['live_auth'] !== 'unknown')) {
            return null;
        }
        if (($decoded['live_socket'] === 'responding' && $decoded['live_auth'] === 'unknown')
            || ($decoded['live_socket'] === 'configured' && $decoded['live_auth'] !== 'unknown')) {
            return null;
        }
        return $decoded;
    }

    /** @return array<string,mixed>|null Bounded, path-free direct-instance configuration status. */
    public function requestFleetPersistenceStatus(string $username): ?array
    {
        if (preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $username) !== 1) {
            return null;
        }
        $request = json_encode(
            ['operation' => 'fleet.persistence.status', 'username' => $username, 'version' => 1],
            JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR
        ) . "\n";
        $response = $this->exchange === null
            ? $this->exchangeWithLocalBroker($request, 25)
            : ($this->exchange)($request);
        if (!is_string($response) || $response === '' || strlen($response) > 1024
            || !str_ends_with($response, "\n") || substr_count($response, "\n") !== 1) {
            return null;
        }
        try {
            $decoded = json_decode(substr($response, 0, -1), true, 5, JSON_THROW_ON_ERROR);
        } catch (Throwable) {
            return null;
        }
        if (!is_array($decoded) || ($decoded['version'] ?? null) !== 1
            || !is_bool($decoded['success'] ?? null)) {
            return null;
        }
        $keys = array_keys($decoded);
        sort($keys);
        if (!$decoded['success']) {
            return $keys === ['error', 'success', 'version']
                && in_array($decoded['error'], [
                    'invalid_request', 'not_authorized', 'operation_failed', 'rate_limited',
                    'account_unavailable', 'instance_unavailable', 'not_configured',
                    'operation_in_progress',
                ], true) ? $decoded : null;
        }
        if (array_key_exists('policy_max_databases', $decoded) || array_key_exists('policy_mode', $decoded)) {
            if (!is_int($decoded['policy_max_databases'] ?? null) || $decoded['policy_max_databases'] < 1
                || $decoded['policy_max_databases'] > 16
                || !in_array($decoded['policy_mode'] ?? null, ['report-only', 'warn', 'enforce'], true)) {
                return null;
            }
            $keys = array_values(array_diff($keys, ['policy_max_databases', 'policy_mode']));
        }
        if (array_key_exists('highest_populated_database', $decoded)) {
            $highest = $decoded['highest_populated_database'];
            if (!is_int($highest) || $highest < -1 || $highest > 15
                || !is_int($decoded['saved_databases'] ?? null) || $highest >= $decoded['saved_databases']
                || ($decoded['live_databases'] ?? null) !== 'matched'
                || ($decoded['service_state'] ?? null) !== 'running') {
                return null;
            }
            $keys = array_values(array_diff($keys, ['highest_populated_database']));
        }
        if ($keys !== [
            'backend', 'live_aof', 'live_databases', 'live_scheduled_rdb', 'sampled_at',
            'saved_databases', 'service_state', 'success', 'username', 'version',
        ] || ($decoded['username'] ?? null) !== $username
            || !in_array($decoded['backend'] ?? null, ['redis', 'valkey'], true)
            || !in_array($decoded['service_state'] ?? null, ['running', 'stopped', 'failed'], true)
            || !is_int($decoded['saved_databases'] ?? null)
            || $decoded['saved_databases'] < 1 || $decoded['saved_databases'] > 16
            || !is_int($decoded['sampled_at'] ?? null)
            || $decoded['sampled_at'] < time() - 60 || $decoded['sampled_at'] > time() + 5) {
            return null;
        }
        foreach (['live_databases', 'live_scheduled_rdb', 'live_aof'] as $field) {
            if (!in_array($decoded[$field] ?? null, ['matched', 'changed', 'unknown'], true)) {
                return null;
            }
        }
        if ($decoded['service_state'] !== 'running'
            && ($decoded['live_databases'] !== 'unknown'
                || $decoded['live_scheduled_rdb'] !== 'unknown'
                || $decoded['live_aof'] !== 'unknown')) {
            return null;
        }
        $liveStates = [$decoded['live_databases'], $decoded['live_scheduled_rdb'], $decoded['live_aof']];
        return in_array('unknown', $liveStates, true) && count(array_unique($liveStates)) !== 1
            ? null : $decoded;
    }

    /** @return array{success:true,version:1,account_count:int,managed_count:int,backend_counts:?array{redis:int,valkey:int},backend_metrics:?array{redis:array<string,int>,valkey:array<string,int>},unconfigured_count:int,unverified_count:int,state_counts:array<string,int>,metrics:array<string,int>,partial:bool}|null */
    public function requestFleetSummary(bool $withOldest = false, bool $withRateOldest = false): ?array
    {
        $withOldest = $withOldest || $withRateOldest;
        $request = $withRateOldest ? "{\"operation\":\"fleet.summary.v3\",\"version\":1}\n"
            : ($withOldest ? "{\"operation\":\"fleet.summary.v2\",\"version\":1}\n"
            : "{\"operation\":\"fleet.summary\",\"version\":1}\n");
        $response = $this->exchange === null
            ? $this->exchangeWithLocalBroker($request, 60)
            : ($this->exchange)($request);
        if (!is_string($response) || $response === '' || strlen($response) > self::MAX_RESPONSE_BYTES
            || !str_ends_with($response, "\n") || substr_count($response, "\n") !== 1) {
            return null;
        }
        try {
            $decoded = json_decode(substr($response, 0, -1), true, 6, JSON_THROW_ON_ERROR);
        } catch (Throwable) {
            return null;
        }
        if ($withRateOldest && $decoded === ['error' => 'invalid_request', 'success' => false, 'version' => 1]) {
            return $this->requestFleetSummary(true);
        }
        if ($withOldest && $decoded === ['error' => 'invalid_request', 'success' => false, 'version' => 1]) {
            return $this->requestFleetSummary();
        }
        if (!is_array($decoded) || ($decoded['success'] ?? null) !== true || ($decoded['version'] ?? null) !== 1
            || !is_bool($decoded['partial'] ?? null)) {
            return null;
        }
        $keys = array_keys($decoded);
        sort($keys);
        $expectedKeys = ['account_count', 'managed_count', 'metrics', 'partial', 'state_counts', 'success', 'unconfigured_count', 'unverified_count', 'version'];
        $hasBackendCounts = array_key_exists('backend_counts', $decoded);
        if ($hasBackendCounts) {
            $expectedKeys[] = 'backend_counts';
            sort($expectedKeys);
        }
        $hasBackendMetrics = array_key_exists('backend_metrics', $decoded);
        if ($hasBackendMetrics) {
            $expectedKeys[] = 'backend_metrics';
            sort($expectedKeys);
        }
        $hasPodmanMetrics = array_key_exists('podman_metrics', $decoded);
        if ($hasPodmanMetrics) {
            $expectedKeys[] = 'podman_metrics';
            sort($expectedKeys);
        }
        if ($keys !== $expectedKeys) {
            return null;
        }
        foreach (['account_count', 'managed_count', 'unconfigured_count', 'unverified_count'] as $field) {
            if (!is_int($decoded[$field]) || $decoded[$field] < 0 || $decoded[$field] > 10000) {
                return null;
            }
        }
        if ($decoded['managed_count'] + $decoded['unconfigured_count'] + $decoded['unverified_count'] !== $decoded['account_count']) {
            return null;
        }
        if ($hasBackendCounts) {
            if (!is_array($decoded['backend_counts'])) {
                return null;
            }
            $backendKeys = array_keys($decoded['backend_counts']);
            sort($backendKeys);
            if ($backendKeys !== ['redis', 'valkey']) {
                return null;
            }
            foreach (['redis', 'valkey'] as $backend) {
                if (!is_int($decoded['backend_counts'][$backend]) || $decoded['backend_counts'][$backend] < 0
                    || $decoded['backend_counts'][$backend] > $decoded['managed_count']) {
                    return null;
                }
            }
            if ($decoded['backend_counts']['redis'] + $decoded['backend_counts']['valkey'] !== $decoded['managed_count']) {
                return null;
            }
        }
        $stateKeys = ['failed', 'running', 'starting', 'stopped', 'stopping', 'unavailable'];
        if (!is_array($decoded['state_counts']) || array_keys($decoded['state_counts']) !== $stateKeys) {
            return null;
        }
        $stateTotal = 0;
        foreach ($stateKeys as $key) {
            if (!is_int($decoded['state_counts'][$key]) || $decoded['state_counts'][$key] < 0
                || $decoded['state_counts'][$key] > $decoded['managed_count']) {
                return null;
            }
            $stateTotal += $decoded['state_counts'][$key];
        }
        if ($stateTotal !== $decoded['managed_count']) {
            return null;
        }
        $legacyMetricKeys = ['alert_accounts', 'connected_clients', 'fresh_accounts', 'high_client_accounts',
            'high_memory_accounts', 'latest_sampled_at', 'low_hit_ratio_accounts',
            'memory_used_bytes', 'missing_accounts', 'stale_accounts'];
        if ($withOldest) {
            $legacyMetricKeys[] = 'oldest_sampled_at';
        }
        $rateMetricKeys = ['eviction_activity_accounts', 'max_evictions_per_window', 'max_operations_per_second',
            'rate_accounts', 'rate_missing_accounts', 'rate_window_earliest_start_at', 'rate_window_latest_end_at',
            'rate_window_max_seconds', 'rate_window_min_seconds'];
        $extendedMetricKeys = [...$legacyMetricKeys, ...$rateMetricKeys];
        $authRateMetricKeys = ['auth_failure_accounts', 'auth_rate_accounts', 'auth_rate_missing_accounts',
            'auth_rate_window_earliest_start_at', 'auth_rate_window_latest_end_at', 'auth_rate_window_max_seconds',
            'auth_rate_window_min_seconds', 'max_auth_failures_per_window'];
        $authExtendedMetricKeys = [...$extendedMetricKeys, ...$authRateMetricKeys];
        if ($withRateOldest) {
            $authExtendedMetricKeys[] = 'rate_window_earliest_end_at';
            $authExtendedMetricKeys[] = 'auth_rate_window_earliest_end_at';
        }
        sort($legacyMetricKeys);
        sort($extendedMetricKeys);
        sort($authExtendedMetricKeys);
        $actualMetricKeys = is_array($decoded['metrics']) ? array_keys($decoded['metrics']) : [];
        sort($actualMetricKeys);
        $hasAuthRateMetrics = $actualMetricKeys === $authExtendedMetricKeys;
        $hasRateMetrics = $hasAuthRateMetrics || $actualMetricKeys === $extendedMetricKeys;
        if ($withRateOldest && !$hasAuthRateMetrics) {
            return null;
        }
        if (!$hasRateMetrics && $actualMetricKeys !== $legacyMetricKeys) {
            return null;
        }
        $metricKeys = $hasAuthRateMetrics ? $authExtendedMetricKeys
            : ($hasRateMetrics ? $extendedMetricKeys : $legacyMetricKeys);
        foreach ($metricKeys as $field) {
            $maximum = in_array($field, ['memory_used_bytes', 'connected_clients', 'latest_sampled_at', 'oldest_sampled_at'], true)
                ? self::MAX_DIAGNOSTIC_INTEGER : 10000;
            if (in_array($field, ['max_evictions_per_window', 'max_operations_per_second'], true)) {
                $maximum = self::MAX_DIAGNOSTIC_INTEGER;
            } elseif ($field === 'max_auth_failures_per_window') {
                $maximum = self::MAX_DIAGNOSTIC_INTEGER;
            } elseif (in_array($field, ['rate_window_earliest_start_at', 'rate_window_earliest_end_at', 'rate_window_latest_end_at'], true)) {
                $maximum = 9_999_999_999;
            } elseif (in_array($field, ['auth_rate_window_earliest_start_at', 'auth_rate_window_earliest_end_at', 'auth_rate_window_latest_end_at'], true)) {
                $maximum = 9_999_999_999;
            } elseif (in_array($field, ['rate_window_max_seconds', 'rate_window_min_seconds'], true)) {
                $maximum = 26 * 60 * 60;
            } elseif (in_array($field, ['auth_rate_window_max_seconds', 'auth_rate_window_min_seconds'], true)) {
                $maximum = 26 * 60 * 60;
            }
            if (!is_int($decoded['metrics'][$field]) || $decoded['metrics'][$field] < 0
                || $decoded['metrics'][$field] > $maximum) {
                return null;
            }
        }
        if ($withOldest && (($decoded['metrics']['fresh_accounts'] === 0
                    && ($decoded['metrics']['oldest_sampled_at'] !== 0 || $decoded['metrics']['latest_sampled_at'] !== 0))
                || ($decoded['metrics']['fresh_accounts'] > 0
                    && ($decoded['metrics']['oldest_sampled_at'] < 1
                        || $decoded['metrics']['oldest_sampled_at'] > $decoded['metrics']['latest_sampled_at'])))) {
            return null;
        }
        if ($withRateOldest) {
            foreach (['rate', 'auth_rate'] as $prefix) {
                $count = $decoded['metrics'][$prefix . '_accounts'];
                $oldest = $decoded['metrics'][$prefix . '_window_earliest_end_at'];
                $latest = $decoded['metrics'][$prefix . '_window_latest_end_at'];
                if (($count === 0 && $oldest !== 0) || ($count > 0 && ($oldest < 1 || $oldest > $latest
                    || $oldest < $decoded['metrics'][$prefix . '_window_earliest_start_at']))) {
                    return null;
                }
            }
        }
        $expectedPartial = $decoded['unverified_count'] > 0 || $decoded['state_counts']['unavailable'] > 0
            || $decoded['metrics']['stale_accounts'] > 0 || $decoded['metrics']['missing_accounts'] > 0;
        if ($hasRateMetrics) {
            $expectedPartial = $expectedPartial || $decoded['metrics']['rate_missing_accounts'] > 0;
        }
        if ($hasAuthRateMetrics) {
            $expectedPartial = $expectedPartial || $decoded['metrics']['auth_rate_missing_accounts'] > 0;
        }
        if ($hasPodmanMetrics) {
            $expectedPartial = $expectedPartial || $decoded['podman_metrics'] === null
                || (is_array($decoded['podman_metrics']) && $decoded['podman_metrics']['partial']);
        }
        if ($decoded['metrics']['fresh_accounts'] + $decoded['metrics']['stale_accounts']
            + $decoded['metrics']['missing_accounts'] !== $decoded['managed_count']
            || $decoded['metrics']['alert_accounts'] > $decoded['metrics']['fresh_accounts']
            || $decoded['partial'] !== $expectedPartial) {
            return null;
        }
        if ($hasRateMetrics) {
            $metrics = $decoded['metrics'];
            if ($metrics['rate_accounts'] + $metrics['rate_missing_accounts'] !== $decoded['managed_count']
                || $metrics['eviction_activity_accounts'] > $metrics['rate_accounts']) {
                return null;
            }
            if ($metrics['rate_accounts'] === 0) {
                if ($metrics['max_evictions_per_window'] !== 0 || $metrics['max_operations_per_second'] !== 0
                    || $metrics['rate_window_earliest_start_at'] !== 0 || $metrics['rate_window_latest_end_at'] !== 0
                    || $metrics['rate_window_min_seconds'] !== 0 || $metrics['rate_window_max_seconds'] !== 0
                    || $metrics['eviction_activity_accounts'] !== 0) {
                    return null;
                }
            } elseif ($metrics['rate_window_min_seconds'] < 1
                || $metrics['rate_window_max_seconds'] < $metrics['rate_window_min_seconds']
                || $metrics['rate_window_earliest_start_at'] > $metrics['rate_window_latest_end_at']) {
                return null;
            }
        }
        if ($hasAuthRateMetrics) {
            $metrics = $decoded['metrics'];
            if ($metrics['auth_rate_accounts'] + $metrics['auth_rate_missing_accounts'] !== $decoded['managed_count']
                || $metrics['auth_failure_accounts'] > $metrics['auth_rate_accounts']) {
                return null;
            }
            if ($metrics['auth_rate_accounts'] === 0) {
                if ($metrics['max_auth_failures_per_window'] !== 0
                    || $metrics['auth_rate_window_earliest_start_at'] !== 0
                    || $metrics['auth_rate_window_latest_end_at'] !== 0
                    || $metrics['auth_rate_window_min_seconds'] !== 0
                    || $metrics['auth_rate_window_max_seconds'] !== 0
                    || $metrics['auth_failure_accounts'] !== 0) {
                    return null;
                }
            } elseif ($metrics['auth_rate_window_min_seconds'] < 1
                || $metrics['auth_rate_window_max_seconds'] < $metrics['auth_rate_window_min_seconds']
                || $metrics['auth_rate_window_earliest_start_at'] > $metrics['auth_rate_window_latest_end_at']) {
                return null;
            }
        }
        if ($hasPodmanMetrics && $decoded['podman_metrics'] !== null
            && !self::validPodmanMetrics($decoded['podman_metrics'])) {
            return null;
        }
        if ($hasBackendMetrics && (!$hasBackendCounts || !self::validBackendMetrics(
            $decoded['backend_metrics'], $decoded['backend_counts'], $decoded['metrics'], $decoded['managed_count'], $withRateOldest
        ))) {
            return null;
        }
        $decoded['backend_counts'] ??= null;
        $decoded['backend_metrics'] ??= null;
        return $decoded;
    }

    /** @return array{success:true,version:1,range:string,source:string,bucket_seconds:3600,scanned_count:int,unscanned_count:int,unverified_count:int,coverage:string,partial:bool,buckets:list<array{bucket_start_at:int,memory_used_bytes:?int,connected_clients:?int,measured_count:int,missing_count:int,sampled_at:?int,coverage:string}>}|null */
    public function requestFleetHistory(string $range): ?array
    {
        if (!in_array($range, ['24h', '7d'], true)) {
            return null;
        }
        $request = json_encode(['operation' => 'fleet.history', 'range' => $range, 'version' => 1],
            JSON_THROW_ON_ERROR) . "\n";
        $response = $this->exchange === null
            ? $this->exchangeWithLocalBroker($request, 35)
            : ($this->exchange)($request);
        if (!is_string($response) || $response === '' || strlen($response) > self::MAX_RESPONSE_BYTES
            || !str_ends_with($response, "\n") || substr_count($response, "\n") !== 1) {
            return null;
        }
        try {
            $decoded = json_decode(substr($response, 0, -1), true, 6, JSON_THROW_ON_ERROR);
        } catch (Throwable) {
            return null;
        }
        if (!is_array($decoded) || array_is_list($decoded)
            || ($decoded['success'] ?? null) !== true || ($decoded['version'] ?? null) !== 1
            || ($decoded['range'] ?? null) !== $range || ($decoded['source'] ?? null) !== 'orm_managed_direct'
            || ($decoded['bucket_seconds'] ?? null) !== 3600 || !is_bool($decoded['partial'] ?? null)) {
            return null;
        }
        $keys = array_keys($decoded);
        sort($keys);
        if ($keys !== ['bucket_seconds', 'buckets', 'coverage', 'partial', 'range', 'scanned_count',
            'source', 'success', 'unscanned_count', 'unverified_count', 'version']) {
            return null;
        }
        foreach (['scanned_count', 'unscanned_count', 'unverified_count'] as $field) {
            if (!is_int($decoded[$field]) || $decoded[$field] < 0 || $decoded[$field] > 10000) {
                return null;
            }
        }
        $scanned = $decoded['scanned_count'];
        $unscanned = $decoded['unscanned_count'];
        $unverified = $decoded['unverified_count'];
        if ($scanned > 64 || $scanned + $unscanned + $unverified > 10000
            || !is_array($decoded['buckets']) || !array_is_list($decoded['buckets'])
            || count($decoded['buckets']) !== ($range === '24h' ? 24 : 168)) {
            return null;
        }
        $expectedStart = null;
        $measuredAny = false;
        $complete = $scanned > 0 && $unscanned === 0 && $unverified === 0;
        $now = time();
        foreach ($decoded['buckets'] as $bucket) {
            if (!is_array($bucket) || array_is_list($bucket)) {
                return null;
            }
            $bucketKeys = array_keys($bucket);
            sort($bucketKeys);
            if ($bucketKeys !== ['bucket_start_at', 'connected_clients', 'coverage', 'measured_count',
                'memory_used_bytes', 'missing_count', 'sampled_at']) {
                return null;
            }
            $start = $bucket['bucket_start_at'];
            $measured = $bucket['measured_count'];
            $missing = $bucket['missing_count'];
            if (!is_int($start) || $start < 0 || $start > 9_999_999_999 || $start % 3600 !== 0
                || ($expectedStart !== null && $start !== $expectedStart)
                || !is_int($measured) || !is_int($missing) || $measured < 0 || $missing < 0
                || $measured + $missing !== $scanned) {
                return null;
            }
            $expectedStart = $start + 3600;
            $expectedCoverage = $measured === 0 ? 'unavailable'
                : ($missing === 0 && $unscanned === 0 && $unverified === 0 ? 'complete' : 'partial');
            if ($bucket['coverage'] !== $expectedCoverage) {
                return null;
            }
            if ($measured === 0) {
                if ($bucket['memory_used_bytes'] !== null || $bucket['connected_clients'] !== null
                    || $bucket['sampled_at'] !== null) {
                    return null;
                }
            } elseif (!is_int($bucket['memory_used_bytes']) || $bucket['memory_used_bytes'] < 0
                || $bucket['memory_used_bytes'] > 64 * 999_999_999_999_999
                || !is_int($bucket['connected_clients']) || $bucket['connected_clients'] < 0
                || $bucket['connected_clients'] > 64 * 999_999_999_999_999
                || !is_int($bucket['sampled_at']) || $bucket['sampled_at'] < $start
                || $bucket['sampled_at'] >= $expectedStart || $bucket['sampled_at'] > $now + 300) {
                return null;
            }
            $measuredAny = $measuredAny || $measured > 0;
            $complete = $complete && $expectedCoverage === 'complete';
        }
        $currentHour = intdiv($now, 3600) * 3600;
        $lastBucketStart = $expectedStart - 3600;
        if ($lastBucketStart !== $currentHour
            && !($lastBucketStart === $currentHour - 3600 && $now - $currentHour <= 300)) {
            return null;
        }
        $expectedCoverage = $complete ? 'complete' : ($measuredAny ? 'partial' : 'unavailable');
        if ($decoded['coverage'] !== $expectedCoverage || $decoded['partial'] !== !$complete) {
            return null;
        }
        return $decoded;
    }

    /** @param mixed $backendMetrics @param mixed $backendCounts @param mixed $metrics */
    private static function validBackendMetrics(mixed $backendMetrics, mixed $backendCounts, mixed $metrics,
        int $managedCount, bool $withRateOldest = false): bool
    {
        if (!is_array($backendMetrics) || !is_array($backendCounts) || !is_array($metrics)) {
            return false;
        }
        $backends = array_keys($backendMetrics);
        sort($backends);
        if ($backends !== ['redis', 'valkey']) {
            return false;
        }
        $fields = [
            'auth_failure_accounts', 'auth_rate_accounts', 'auth_rate_missing_accounts',
            'auth_rate_window_earliest_start_at', 'auth_rate_window_latest_end_at',
            'auth_rate_window_max_seconds', 'auth_rate_window_min_seconds',
            'eviction_activity_accounts', 'max_auth_failures_per_window',
            'max_evictions_per_window', 'max_operations_per_second', 'rate_accounts',
            'rate_missing_accounts', 'rate_window_earliest_start_at', 'rate_window_latest_end_at',
            'rate_window_max_seconds', 'rate_window_min_seconds',
        ];
        if ($withRateOldest) {
            array_push($fields, 'rate_window_earliest_end_at', 'auth_rate_window_earliest_end_at');
        }
        sort($fields);
        $boundedFields = [
            'auth_rate_window_earliest_start_at', 'auth_rate_window_latest_end_at',
            'rate_window_earliest_start_at', 'rate_window_latest_end_at',
        ];
        if ($withRateOldest) {
            array_push($boundedFields, 'rate_window_earliest_end_at', 'auth_rate_window_earliest_end_at');
        }
        $windowFields = [
            'auth_rate_window_max_seconds', 'auth_rate_window_min_seconds',
            'rate_window_max_seconds', 'rate_window_min_seconds',
        ];
        foreach (['redis', 'valkey'] as $backend) {
            $bucket = $backendMetrics[$backend] ?? null;
            if (!is_array($bucket)) {
                return false;
            }
            $keys = array_keys($bucket);
            sort($keys);
            if ($keys !== $fields) {
                return false;
            }
            $backendCount = $backendCounts[$backend] ?? null;
            if (!is_int($backendCount) || $backendCount < 0 || $backendCount > $managedCount) {
                return false;
            }
            foreach ($fields as $field) {
                $maximum = in_array($field, ['max_evictions_per_window', 'max_operations_per_second',
                    'max_auth_failures_per_window'], true) ? self::MAX_DIAGNOSTIC_INTEGER
                    : (in_array($field, $boundedFields, true) ? 9_999_999_999
                        : (in_array($field, $windowFields, true) ? 26 * 60 * 60 : 10000));
                if (!is_int($bucket[$field]) || $bucket[$field] < 0 || $bucket[$field] > $maximum) {
                    return false;
                }
            }
            if ($bucket['rate_accounts'] + $bucket['rate_missing_accounts'] !== $backendCount
                || $bucket['eviction_activity_accounts'] > $bucket['rate_accounts']
                || $bucket['auth_rate_accounts'] + $bucket['auth_rate_missing_accounts'] !== $backendCount
                || $bucket['auth_failure_accounts'] > $bucket['auth_rate_accounts']) {
                return false;
            }
            if ($withRateOldest) {
                foreach (['rate', 'auth_rate'] as $prefix) {
                    $count = $bucket[$prefix . '_accounts'];
                    $oldest = $bucket[$prefix . '_window_earliest_end_at'];
                    $latest = $bucket[$prefix . '_window_latest_end_at'];
                    if (($count === 0 && $oldest !== 0) || ($count > 0 && ($oldest < 1 || $oldest > $latest
                        || $oldest < $bucket[$prefix . '_window_earliest_start_at']))) {
                        return false;
                    }
                }
            }
            foreach ([
                ['rate_accounts', 'rate_window_min_seconds', 'rate_window_max_seconds',
                    'rate_window_earliest_start_at', 'rate_window_latest_end_at',
                    ['max_evictions_per_window', 'max_operations_per_second', 'eviction_activity_accounts']],
                ['auth_rate_accounts', 'auth_rate_window_min_seconds', 'auth_rate_window_max_seconds',
                    'auth_rate_window_earliest_start_at', 'auth_rate_window_latest_end_at',
                    ['max_auth_failures_per_window', 'auth_failure_accounts']],
            ] as [$accountField, $minField, $maxField, $startField, $endField, $zeroFields]) {
                if ($bucket[$accountField] === 0) {
                    foreach ([$minField, $maxField, $startField, $endField, ...$zeroFields] as $field) {
                        if ($bucket[$field] !== 0) {
                            return false;
                        }
                    }
                } elseif ($bucket[$minField] < 1 || $bucket[$maxField] < $bucket[$minField]
                    || $bucket[$startField] > $bucket[$endField]) {
                    return false;
                }
            }
        }
        foreach ([
            'rate_accounts', 'rate_missing_accounts', 'eviction_activity_accounts',
            'auth_rate_accounts', 'auth_rate_missing_accounts', 'auth_failure_accounts',
        ] as $field) {
            if (!is_int($metrics[$field] ?? null)
                || $backendMetrics['redis'][$field] + $backendMetrics['valkey'][$field] !== $metrics[$field]) {
                return false;
            }
        }
        foreach ([
            [['max_evictions_per_window', 'max_operations_per_second',
                'rate_window_min_seconds', 'rate_window_max_seconds',
                'rate_window_earliest_start_at', 'rate_window_latest_end_at'], 'rate_accounts'],
            [['max_auth_failures_per_window', 'auth_rate_window_min_seconds', 'auth_rate_window_max_seconds',
                'auth_rate_window_earliest_start_at', 'auth_rate_window_latest_end_at'], 'auth_rate_accounts'],
        ] as [$maxOrWindowFields, $accountField]) {
            $measured = array_values(array_filter(['redis', 'valkey'], static fn (string $backend): bool =>
                $backendMetrics[$backend][$accountField] > 0));
            foreach ($maxOrWindowFields as $field) {
                $values = array_map(static fn (string $backend): int => $backendMetrics[$backend][$field], $measured);
                $expected = $values === [] ? 0 : (str_contains($field, 'min_seconds')
                    || str_contains($field, 'earliest_start_at') ? min($values) : max($values));
                if (!is_int($metrics[$field] ?? null) || $metrics[$field] !== $expected) {
                    return false;
                }
            }
        }
        if ($withRateOldest) {
            foreach (['rate', 'auth_rate'] as $prefix) {
                $field = $prefix . '_window_earliest_end_at';
                $measured = array_values(array_filter(['redis', 'valkey'], static fn (string $backend): bool =>
                    $backendMetrics[$backend][$prefix . '_accounts'] > 0));
                $values = array_map(static fn (string $backend): int => $backendMetrics[$backend][$field], $measured);
                if (($metrics[$field] ?? null) !== ($values === [] ? 0 : min($values))) {
                    return false;
                }
            }
        }
        return true;
    }

    /** @param mixed $metrics */
    private static function validPodmanMetrics(mixed $metrics): bool
    {
        if (!is_array($metrics)) {
            return false;
        }
        $expectedKeys = ['backend_counts', 'discovered_count', 'metrics', 'partial', 'reachable_count',
            'sampled_at', 'sampled_backend_counts', 'sampled_count', 'scan_complete', 'skipped_count',
            'success', 'unmeasured_count', 'unverified_account_count', 'version'];
        $version = $metrics['version'] ?? null;
        if ($version === 2) {
            $expectedKeys[] = 'counter_window';
        }
        $keys = array_keys($metrics);
        sort($keys);
        sort($expectedKeys);
        if ($keys !== $expectedKeys || ($metrics['success'] ?? null) !== true || !in_array($version, [1, 2], true)
            || !is_bool($metrics['partial'] ?? null) || !is_bool($metrics['scan_complete'] ?? null)
            || !is_int($metrics['sampled_at'] ?? null) || $metrics['sampled_at'] < time() - 1800
            || $metrics['sampled_at'] > time() + 30) {
            return false;
        }
        $maximumCount = 10000 * 1024;
        foreach (['discovered_count', 'sampled_count', 'reachable_count', 'unmeasured_count', 'skipped_count', 'unverified_account_count'] as $field) {
            if (!is_int($metrics[$field] ?? null) || $metrics[$field] < 0 || $metrics[$field] > $maximumCount) {
                return false;
            }
        }
        if ($metrics['sampled_count'] !== $metrics['reachable_count'] + $metrics['unmeasured_count']
            || $metrics['sampled_count'] + $metrics['skipped_count'] !== $metrics['discovered_count']) {
            return false;
        }
        if ($metrics['scan_complete'] === true && ($metrics['unmeasured_count'] > 0
            || $metrics['skipped_count'] > 0 || $metrics['unverified_account_count'] > 0)) {
            return false;
        }
        $expectedPartial = $metrics['scan_complete'] !== true || $metrics['unmeasured_count'] > 0
            || $metrics['skipped_count'] > 0 || $metrics['unverified_account_count'] > 0;
        if ($metrics['partial'] !== $expectedPartial) {
            return false;
        }
        foreach (['backend_counts', 'sampled_backend_counts'] as $field) {
            if (!is_array($metrics[$field])) {
                return false;
            }
            $backendKeys = array_keys($metrics[$field]);
            sort($backendKeys);
            if ($backendKeys !== ['redis', 'valkey']) {
                return false;
            }
            foreach (['redis', 'valkey'] as $backend) {
                if (!is_int($metrics[$field][$backend]) || $metrics[$field][$backend] < 0
                    || $metrics[$field][$backend] > $maximumCount) {
                    return false;
                }
            }
        }
        if (array_sum($metrics['backend_counts']) !== $metrics['discovered_count']
            || array_sum($metrics['sampled_backend_counts']) !== $metrics['sampled_count']) {
            return false;
        }
        foreach (['redis', 'valkey'] as $backend) {
            if ($metrics['sampled_backend_counts'][$backend] > $metrics['backend_counts'][$backend]) {
                return false;
            }
        }
        $metricKeys = ['connected_clients', 'evicted_keys', 'keyspace_hits', 'keyspace_misses',
            'memory_used_bytes', 'total_commands_processed'];
        if (!is_array($metrics['metrics'])) {
            return false;
        }
        $actualMetricKeys = array_keys($metrics['metrics']);
        sort($actualMetricKeys);
        sort($metricKeys);
        if ($actualMetricKeys !== $metricKeys) {
            return false;
        }
        foreach ($metricKeys as $field) {
            if (!is_int($metrics['metrics'][$field]) || $metrics['metrics'][$field] < 0
                || $metrics['metrics'][$field] > PHP_INT_MAX) {
                return false;
            }
        }
        if ($version === 2) {
            $counterWindow = $metrics['counter_window'] ?? null;
            if (!self::validPodmanCounterWindow($counterWindow, $metrics['sampled_at'])
                || ($expectedPartial && $counterWindow['status'] === 'measured')
                || ($counterWindow['status'] === 'measured'
                    && $counterWindow['process_count'] !== $metrics['reachable_count'])) {
                return false;
            }
        }
        return true;
    }

    /** @param mixed $window */
    private static function validPodmanCounterWindow(mixed $window, int $sampledAt): bool
    {
        if (!is_array($window)) {
            return false;
        }
        $expected = ['auth_available', 'max_auth_failures_delta', 'max_evictions_delta',
            'max_operations_per_second', 'process_count', 'reason', 'sampled_at', 'status',
            'window_seconds', 'window_start_at'];
        $keys = array_keys($window);
        sort($keys);
        sort($expected);
        $reasons = ['first_sample', 'incomplete_scan', 'identity_missing', 'invalid_identity', 'duplicate_identity',
            'state_unavailable', 'invalid_baseline', 'non_monotonic_time', 'stale_baseline',
            'process_set_changed', 'counter_reset', 'no_processes', 'matched_process_set'];
        if ($keys !== $expected || !in_array($window['status'] ?? null, ['unknown', 'measured'], true)
            || !in_array($window['reason'] ?? null, $reasons, true)
            || !is_bool($window['auth_available'] ?? null)
            || !is_int($window['sampled_at'] ?? null) || $window['sampled_at'] !== $sampledAt) {
            return false;
        }
        foreach (['window_start_at', 'window_seconds', 'process_count', 'max_evictions_delta',
            'max_operations_per_second', 'max_auth_failures_delta'] as $field) {
            if (!is_int($window[$field] ?? null) || $window[$field] < 0 || $window[$field] > 1_000_000_000_000_000) {
                return false;
            }
        }
        if ($window['status'] === 'measured') {
            return $window['reason'] === 'matched_process_set' && $window['process_count'] >= 1
                && $window['process_count'] <= 256 && $window['window_seconds'] >= 1
                && $window['window_seconds'] <= 93600
                && $window['window_start_at'] + $window['window_seconds'] === $sampledAt
                && ($window['auth_available'] || $window['max_auth_failures_delta'] === 0);
        }
        return $window['reason'] !== 'matched_process_set' && $window['window_start_at'] === 0
            && $window['window_seconds'] === 0 && $window['process_count'] === 0
            && $window['max_evictions_delta'] === 0 && $window['max_operations_per_second'] === 0
            && $window['auth_available'] === false && $window['max_auth_failures_delta'] === 0;
    }

    /** @param list<array{username:string,backup_id?:string}> $targets @return array{success:true,version:1,action:string,partial:bool,requested_count:int,succeeded_count:int,results:list<array<string,mixed>>}|null */
    public function backupFleetBatch(string $action, array $targets): ?array
    {
        if (!in_array($action, ['create', 'restore'], true) || count($targets) < 1 || count($targets) > 2) {
            return null;
        }
        $seen = [];
        $canonicalTargets = [];
        foreach ($targets as $target) {
            if (!is_array($target) || !is_string($target['username'] ?? null)
                || preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $target['username']) !== 1
                || isset($seen[$target['username']])) {
                return null;
            }
            $seen[$target['username']] = true;
            if ($action === 'create') {
                if (array_keys($target) !== ['username']) {
                    return null;
                }
                $canonicalTargets[] = $target['username'];
            } else {
                if (array_keys($target) !== ['username', 'backup_id'] && array_keys($target) !== ['backup_id', 'username']) {
                    return null;
                }
                if (!self::validBackupId($target['backup_id'] ?? null)) {
                    return null;
                }
                $canonicalTargets[] = ['backup_id' => $target['backup_id'], 'username' => $target['username']];
            }
        }
        $operation = 'fleet.backup.batch.' . $action;
        $request = json_encode(['operation' => $operation, 'targets' => $canonicalTargets, 'version' => 1],
            JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR) . "\n";
        $timeoutSeconds = self::BACKUP_OPERATION_TIMEOUT_SECONDS * count($targets);
        $response = $this->exchange === null
            ? $this->exchangeWithLocalBroker($request, $timeoutSeconds)
            : ($this->exchange)($request);
        if (!is_string($response) || $response === '' || strlen($response) > self::MAX_RESPONSE_BYTES
            || !str_ends_with($response, "\n") || substr_count($response, "\n") !== 1) {
            return null;
        }
        try {
            $decoded = json_decode(substr($response, 0, -1), true, 8, JSON_THROW_ON_ERROR);
        } catch (Throwable) {
            return null;
        }
        $keys = is_array($decoded) ? array_keys($decoded) : [];
        sort($keys);
        if ($keys !== ['action', 'partial', 'requested_count', 'results', 'succeeded_count', 'success', 'version']
            || ($decoded['success'] ?? null) !== true || ($decoded['version'] ?? null) !== 1
            || ($decoded['action'] ?? null) !== 'backup.' . $action || !is_bool($decoded['partial'] ?? null)
            || ($decoded['requested_count'] ?? null) !== count($targets) || !is_int($decoded['succeeded_count'] ?? null)
            || !is_array($decoded['results']) || !array_is_list($decoded['results'])
            || count($decoded['results']) !== count($targets)) {
            return null;
        }
        $succeeded = 0;
        foreach ($targets as $index => $target) {
            $item = $decoded['results'][$index];
            if (!is_array($item) || ($item['username'] ?? null) !== $target['username']
                || ($item['action'] ?? null) !== 'backup.' . $action || !is_bool($item['success'] ?? null)) {
                return null;
            }
            $itemKeys = array_keys($item);
            sort($itemKeys);
            if ($item['success']) {
                $succeeded++;
                if (!is_bool($item['audit_logged'] ?? null)) {
                    return null;
                }
                if ($action === 'create') {
                    if ($itemKeys !== ['action', 'audit_logged', 'backup', 'success', 'username']
                        || !self::validBackup($item['backup'] ?? null)) {
                        return null;
                    }
                } elseif ($itemKeys !== ['action', 'audit_logged', 'backup_id', 'safety_backup_id', 'state', 'success', 'username']
                    || ($item['backup_id'] ?? null) !== $target['backup_id']
                    || !self::validBackupId($item['safety_backup_id'] ?? null) || ($item['state'] ?? null) !== 'running') {
                    return null;
                }
            } else {
                $error = $item['error'] ?? null;
                if (!is_string($error) || !in_array($error, [
                    'invalid_request', 'not_authorized', 'operation_failed', 'account_unavailable', 'not_configured',
                    'not_running', 'backup_not_found', 'backup_failed', 'backup_invalid', 'backup_validation_unavailable', 'backup_in_progress',
                    'backup_retention_failed', 'backup_recovery_required', 'backup_storage_unavailable', 'restore_validation_unavailable',
                    'restore_failed', 'restore_rollback_failed', 'rate_limited',
                ], true)) {
                    return null;
                }
                $expected = ['action', 'audit_logged', 'error', 'success', 'username'];
                if (isset($item['safety_backup_id'])) {
                    $expected[] = 'safety_backup_id';
                    if (!self::validBackupId($item['safety_backup_id'])) {
                        return null;
                    }
                }
                if (isset($item['audit_logged'])) {
                    if (!is_bool($item['audit_logged'])) {
                        return null;
                    }
                } else {
                    $expected = array_values(array_diff($expected, ['audit_logged']));
                }
                sort($expected);
                if ($itemKeys !== $expected) {
                    return null;
                }
            }
        }
        if ($decoded['succeeded_count'] !== $succeeded || $decoded['partial'] !== ($succeeded !== count($targets))) {
            return null;
        }
        return $decoded;
    }

    /** @return array{success:bool,version:int,username?:string,command_class?:string,action?:string,audit_logged?:bool,state?:string,result?:array<string,mixed>,error?:string}|null */
    public function diagnoseFleetAccount(string $username, string $commandClass): ?array
    {
        if (preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $username) !== 1) {
            return null;
        }
        if (!in_array($commandClass, self::DIAGNOSTIC_COMMAND_CLASSES, true)) {
            return null;
        }
        $request = json_encode(
            ['command_class' => $commandClass, 'operation' => 'fleet.diagnostics', 'username' => $username, 'version' => 1],
            JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR
        ) . "\n";
        $response = $this->exchange === null
            ? $this->exchangeWithLocalBroker($request, 30)
            : ($this->exchange)($request);
        if (!is_string($response) || $response === '' || strlen($response) > self::MAX_RESPONSE_BYTES
            || !str_ends_with($response, "\n") || substr_count($response, "\n") !== 1) {
            return null;
        }
        try {
            $decoded = json_decode(substr($response, 0, -1), true, 6, JSON_THROW_ON_ERROR);
        } catch (Throwable) {
            return null;
        }
        if (!is_array($decoded) || ($decoded['version'] ?? null) !== 1 || !is_bool($decoded['success'] ?? null)) {
            return null;
        }
        $keys = array_keys($decoded);
        sort($keys);
        if ($decoded['success']) {
            if ($keys !== ['action', 'audit_logged', 'command_class', 'result', 'state', 'success', 'username', 'version']
                || ($decoded['action'] ?? null) !== ('diagnostics.' . $commandClass)
                || ($decoded['command_class'] ?? null) !== $commandClass || ($decoded['username'] ?? null) !== $username
                || ($decoded['state'] ?? null) !== 'running' || !is_bool($decoded['audit_logged'] ?? null)
                || !self::validDiagnosticCommandResult($commandClass, $decoded['result'] ?? null)) {
                return null;
            }
            return $decoded;
        }
        $allowedKeySets = [
            ['error', 'success', 'version'],
            ['action', 'audit_logged', 'error', 'success', 'username', 'version'],
        ];
        if (!in_array($keys, $allowedKeySets, true)
            || !in_array($decoded['error'] ?? null, [
                'invalid_request', 'not_authorized', 'operation_failed', 'account_unavailable',
                'not_configured', 'not_running', 'diagnostics_unavailable', 'rate_limited',
            ], true)) {
            return null;
        }
        if (isset($decoded['action']) && ($decoded['action'] !== ('diagnostics.' . $commandClass)
            || ($decoded['username'] ?? null) !== $username || !is_bool($decoded['audit_logged'] ?? null))) {
            return null;
        }
        return [
            'success' => false,
            'error' => $decoded['error'],
            'version' => 1,
            ...(isset($decoded['action']) ? [
                'action' => 'diagnostics.' . $commandClass,
                'command_class' => $commandClass,
                'username' => $username,
                'audit_logged' => $decoded['audit_logged'],
            ] : []),
        ];
    }

    /** @return array<string,mixed>|null Strict root-only, bounded fleet maintenance result. */
    public function requestFleetMaintenance(string $action, ?string $jobId = null, ?int $afterScanned = null): ?array
    {
        if (!in_array($action, ['start', 'next', 'cancel'], true)
            || ($action === 'start' && $jobId !== null)
            || ($action !== 'start' && (!is_string($jobId)
                || preg_match('/\A[a-f0-9]{32}\z/', $jobId) !== 1))
            || ($action === 'next' && ($afterScanned === null || $afterScanned < 0 || $afterScanned > 10000))
            || ($action !== 'next' && $afterScanned !== null)) {
            return null;
        }
        $request = json_encode($action === 'start'
            ? ['operation' => 'fleet.maintenance.start', 'version' => 1]
            : ($action === 'next'
                ? ['after_scanned' => $afterScanned, 'job_id' => $jobId,
                    'operation' => 'fleet.maintenance.next', 'version' => 1]
                : ['job_id' => $jobId, 'operation' => 'fleet.maintenance.cancel', 'version' => 1]),
            JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR) . "\n";
        $response = $this->exchange === null
            ? $this->exchangeWithLocalBroker($request, 35)
            : ($this->exchange)($request);
        if (!is_string($response) || $response === '' || strlen($response) > 32768
            || !str_ends_with($response, "\n") || substr_count($response, "\n") !== 1) {
            return null;
        }
        try {
            $decoded = json_decode(substr($response, 0, -1), true, 6, JSON_THROW_ON_ERROR);
        } catch (Throwable) {
            return null;
        }
        if (!is_array($decoded) || ($decoded['version'] ?? null) !== 1
            || !is_bool($decoded['success'] ?? null)) {
            return null;
        }
        $keys = array_keys($decoded);
        sort($keys);
        if (!$decoded['success']) {
            return $keys === ['error', 'success', 'version']
                && in_array($decoded['error'], [
                    'invalid_request', 'operation_failed', 'inventory_unavailable',
                    'inventory_changed', 'job_unavailable', 'job_expired',
                    'audit_unavailable', 'rate_limited', 'operation_in_progress', 'not_authorized',
                ], true) ? $decoded : null;
        }
        if ($action === 'cancel') {
            return $keys === ['cancelled', 'success', 'version']
                && ($decoded['cancelled'] ?? null) === true ? $decoded : null;
        }
        if ($keys !== ['audit_logged', 'counts', 'coverage', 'entries', 'job_id',
                'remaining', 'scanned', 'success', 'total', 'version']
            || ($decoded['audit_logged'] ?? null) !== true
            || !is_string($decoded['job_id'] ?? null)
            || preg_match('/\A[a-f0-9]{32}\z/', $decoded['job_id']) !== 1
            || ($jobId !== null && $decoded['job_id'] !== $jobId)
            || !in_array($decoded['coverage'] ?? null, ['partial', 'complete'], true)
            || !is_int($decoded['scanned'] ?? null) || !is_int($decoded['total'] ?? null)
            || !is_int($decoded['remaining'] ?? null) || $decoded['total'] < 0
            || $decoded['total'] > 10000 || $decoded['scanned'] < 0
            || $decoded['scanned'] > $decoded['total']
            || $decoded['remaining'] !== $decoded['total'] - $decoded['scanned']
            || ($decoded['remaining'] > 0 && $decoded['coverage'] !== 'partial')
            || !is_array($decoded['entries'] ?? null) || !array_is_list($decoded['entries'])
            || count($decoded['entries']) > 16
            || count($decoded['entries']) > $decoded['scanned']
            || !is_array($decoded['counts'] ?? null)) {
            return null;
        }
        if ($action === 'next' && ($decoded['scanned'] <= $afterScanned
            || $decoded['scanned'] - $afterScanned > 16
            || count($decoded['entries']) > $decoded['scanned'] - $afterScanned)) {
            return null;
        }
        $countFields = [
            'identity_unavailable', 'manifest_unavailable', 'service_unavailable',
            'service_failed', 'service_stopped', 'service_transitioning',
            'metrics_stale', 'metrics_unavailable', 'service_running', 'scan_unavailable',
        ];
        sort($countFields);
        $actualCountFields = array_keys($decoded['counts']);
        sort($actualCountFields);
        if ($actualCountFields !== $countFields) {
            return null;
        }
        $sum = 0;
        foreach ($countFields as $field) {
            $count = $decoded['counts'][$field];
            if (!is_int($count) || $count < 0 || $count > 10000) {
                return null;
            }
            $sum += $count;
        }
        if ($sum !== $decoded['scanned']) {
            return null;
        }
        $incomplete = 0;
        foreach (['identity_unavailable', 'manifest_unavailable', 'service_unavailable',
            'metrics_stale', 'metrics_unavailable', 'scan_unavailable'] as $field) {
            $incomplete += $decoded['counts'][$field];
        }
        if (($decoded['coverage'] === 'complete') !== ($decoded['remaining'] === 0 && $incomplete === 0)) {
            return null;
        }
        $previous = '';
        foreach ($decoded['entries'] as $entry) {
            if (!is_array($entry)) {
                return null;
            }
            $entryKeys = array_keys($entry);
            sort($entryKeys);
            if ($entryKeys !== ['backend', 'finding', 'metrics_coverage', 'state', 'username']
                || !is_string($entry['username'])
                || preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $entry['username']) !== 1
                || strcmp($entry['username'], $previous) <= 0
                || !in_array($entry['backend'], ['redis', 'valkey', 'unknown'], true)
                || !in_array($entry['state'], ['running', 'stopped', 'starting', 'stopping', 'failed', 'unavailable'], true)
                || !in_array($entry['metrics_coverage'], ['fresh', 'stale', 'unknown'], true)
                || !in_array($entry['finding'], $countFields, true)
                || $entry['finding'] === 'identity_unavailable') {
                return null;
            }
            $expected = match ($entry['finding']) {
                'manifest_unavailable', 'scan_unavailable' => ['unknown', 'unavailable', 'unknown'],
                'service_unavailable' => [$entry['backend'], 'unavailable', 'unknown'],
                'service_failed' => [$entry['backend'], 'failed', 'unknown'],
                'service_stopped' => [$entry['backend'], 'stopped', 'unknown'],
                'service_transitioning' => [$entry['backend'], $entry['state'], 'unknown'],
                'metrics_stale' => [$entry['backend'], 'running', 'stale'],
                'metrics_unavailable' => [$entry['backend'], 'running', 'unknown'],
                'service_running' => [$entry['backend'], 'running', 'fresh'],
                default => null,
            };
            if ($expected === null || [$entry['backend'], $entry['state'], $entry['metrics_coverage']] !== $expected
                || ($entry['finding'] === 'service_transitioning'
                    && !in_array($entry['state'], ['starting', 'stopping'], true))
                || (!in_array($entry['finding'], ['manifest_unavailable', 'scan_unavailable'], true)
                    && $entry['backend'] === 'unknown')) {
                return null;
            }
            $previous = $entry['username'];
        }
        return $decoded;
    }

    /** @return array<string,mixed>|null A validated broker response; the report builder removes the account identifier. */
    public function requestFleetSupportExport(string $username): ?array
    {
        if (preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $username) !== 1) {
            return null;
        }
        $request = json_encode(
            ['operation' => 'fleet.support_export', 'username' => $username, 'version' => 1],
            JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR
        ) . "\n";
        $response = $this->exchange === null
            ? $this->exchangeWithLocalBroker($request, 35)
            : ($this->exchange)($request);
        if (!is_string($response) || $response === '' || strlen($response) > 16384
            || !str_ends_with($response, "\n") || substr_count($response, "\n") !== 1) {
            return null;
        }
        try {
            $decoded = json_decode(substr($response, 0, -1), true, 6, JSON_THROW_ON_ERROR);
        } catch (Throwable) {
            return null;
        }
        if (!is_array($decoded) || ($decoded['version'] ?? null) !== 1
            || !is_bool($decoded['success'] ?? null)) {
            return null;
        }
        $keys = array_keys($decoded);
        sort($keys);
        if ($decoded['success']) {
            if ($keys !== [
                'action', 'audit_logged', 'backend', 'configuration', 'diagnostics',
                'diagnostics_captured_at', 'diagnostics_coverage', 'preset', 'state',
                'status_coverage', 'success', 'usage', 'username', 'version',
            ] || ($decoded['action'] ?? null) !== 'diagnostics.export'
                || ($decoded['username'] ?? null) !== $username
                || !is_bool($decoded['audit_logged'] ?? null)
                || !in_array($decoded['backend'] ?? null, ['redis', 'valkey'], true)
                || !in_array($decoded['status_coverage'] ?? null, ['verified', 'unavailable'], true)
                || !in_array($decoded['state'] ?? null,
                    ['running', 'stopped', 'starting', 'stopping', 'failed', 'unavailable'], true)
                || !self::validSupportUsage($decoded['usage'] ?? null)) {
                return null;
            }
            if ($decoded['status_coverage'] === 'verified') {
                if ($decoded['state'] === 'unavailable'
                    || !in_array($decoded['preset'] ?? null,
                        ['wordpress', 'laravel', 'magento', 'session', 'generic'], true)
                    || !self::validSupportConfiguration($decoded['configuration'] ?? null)) {
                    return null;
                }
            } elseif ($decoded['state'] !== 'unavailable' || $decoded['preset'] !== null
                || $decoded['configuration'] !== null) {
                return null;
            }
            if (!in_array($decoded['diagnostics_coverage'] ?? null,
                ['fresh', 'not_running', 'unavailable'], true)) {
                return null;
            }
            if ($decoded['diagnostics_coverage'] === 'fresh') {
                if ($decoded['state'] !== 'running'
                    || !is_int($decoded['diagnostics_captured_at'] ?? null)
                    || $decoded['diagnostics_captured_at'] < 1
                    || $decoded['diagnostics_captured_at'] > 9_999_999_999
                    || !self::validSupportDiagnostics($decoded['diagnostics'] ?? null, $decoded['backend'])) {
                    return null;
                }
            } elseif ($decoded['diagnostics'] !== null || $decoded['diagnostics_captured_at'] !== null
                || ($decoded['diagnostics_coverage'] === 'not_running'
                    && ($decoded['state'] === 'running' || $decoded['state'] === 'unavailable'))) {
                return null;
            }
            return $decoded;
        }
        if (!in_array($keys, [
            ['error', 'success', 'version'],
            ['action', 'audit_logged', 'error', 'success', 'username', 'version'],
        ], true) || !in_array($decoded['error'] ?? null, [
            'invalid_request', 'not_authorized', 'operation_failed', 'account_unavailable',
            'not_configured', 'instance_unavailable', 'rate_limited',
        ], true)) {
            return null;
        }
        if (isset($decoded['action']) && ($decoded['action'] !== 'diagnostics.export'
            || ($decoded['username'] ?? null) !== $username || !is_bool($decoded['audit_logged'] ?? null))) {
            return null;
        }
        return $decoded;
    }

    /** @param list<string> $arguments
     *  @return array{success:bool,version:int,username?:string,audit_logged?:bool,output?:string,error?:string}|null
     */
    public function executeFleetCommand(string $username, array $arguments, bool $confirmed): ?array
    {
        if (preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $username) !== 1 || !$confirmed
            || $arguments === [] || count($arguments) > 64) {
            return null;
        }
        $encodedArguments = [];
        $totalBytes = 0;
        foreach ($arguments as $argument) {
            if (!is_string($argument) || strlen($argument) > 4096) {
                return null;
            }
            $totalBytes += strlen($argument);
            if ($totalBytes > 8192) {
                return null;
            }
            $encodedArguments[] = base64_encode($argument);
        }
        if (preg_match('/\A[A-Za-z][A-Za-z0-9_.:-]{0,63}\z/', $arguments[0]) !== 1) {
            return null;
        }
        $request = json_encode(
            ['command_b64' => $encodedArguments, 'confirmed' => true, 'operation' => 'fleet.command', 'username' => $username, 'version' => 1],
            JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR
        ) . "\n";
        if (strlen($request) > 16384) {
            return null;
        }
        $response = $this->exchange === null
            ? $this->exchangeWithLocalBroker($request, 10)
            : ($this->exchange)($request);
        if (!is_string($response) || $response === '' || strlen($response) > self::MAX_RESPONSE_BYTES
            || !str_ends_with($response, "\n") || substr_count($response, "\n") !== 1) {
            return null;
        }
        try {
            $decoded = json_decode(substr($response, 0, -1), true, 8, JSON_THROW_ON_ERROR);
        } catch (Throwable) {
            return null;
        }
        if (!is_array($decoded) || ($decoded['version'] ?? null) !== 1 || !is_bool($decoded['success'] ?? null)) {
            return null;
        }
        $keys = array_keys($decoded);
        sort($keys);
        if ($decoded['success']) {
            if ($keys !== ['action', 'audit_logged', 'output_base64', 'state', 'success', 'username', 'version']
                || ($decoded['action'] ?? null) !== 'cli.execute' || ($decoded['username'] ?? null) !== $username
                || ($decoded['state'] ?? null) !== 'running' || !is_bool($decoded['audit_logged'] ?? null)
                || !is_string($decoded['output_base64'] ?? null) || strlen($decoded['output_base64']) > 87384
                || preg_match('/\A(?:[A-Za-z0-9+\/]{4})*(?:[A-Za-z0-9+\/]{2}==|[A-Za-z0-9+\/]{3}=)?\z/', $decoded['output_base64']) !== 1) {
                return null;
            }
            $output = base64_decode($decoded['output_base64'], true);
            if (!is_string($output) || strlen($output) > 65536 || base64_encode($output) !== $decoded['output_base64']) {
                return null;
            }
            return [
                'audit_logged' => $decoded['audit_logged'],
                'output' => $output,
                'success' => true,
                'username' => $username,
                'version' => 1,
            ];
        }
        if (!in_array($keys, [
            ['action', 'audit_logged', 'error', 'success', 'username', 'version'],
            ['error', 'success', 'version'],
        ], true) || ($decoded['error'] ?? null) === null
            || !in_array($decoded['error'], ['account_unavailable', 'not_configured', 'not_running', 'command_unavailable', 'rate_limited', 'operation_failed'], true)) {
            return null;
        }
        if (isset($decoded['action']) && ($decoded['action'] !== 'cli.execute' || ($decoded['username'] ?? null) !== $username
            || !is_bool($decoded['audit_logged'] ?? null))) {
            return null;
        }
        return [
            'audit_logged' => $decoded['audit_logged'] ?? false,
            'error' => $decoded['error'],
            'success' => false,
            'username' => $username,
            'version' => 1,
        ];
    }

    /** @return list<string>|null */
    public static function parseRedisCommandLine(string $line): ?array
    {
        if (strlen($line) > 4096 || str_contains($line, "\0") || str_contains($line, "\r") || str_contains($line, "\n")) {
            return null;
        }
        $arguments = [];
        $argument = '';
        $quote = null;
        $started = false;
        $totalBytes = 0;
        $length = strlen($line);
        for ($index = 0; $index < $length; $index++) {
            $character = $line[$index];
            if (ord($character) < 0x20 && $character !== "\t") {
                return null;
            }
            if ($character === '\\') {
                if ($index + 1 >= $length) {
                    return null;
                }
                $next = $line[++$index];
                if ($next === 'x') {
                    if ($index + 2 >= $length || preg_match('/\A[0-9a-fA-F]{2}\z/', $line[$index + 1] . $line[$index + 2]) !== 1) {
                        return null;
                    }
                    $argument .= chr(hexdec($line[$index + 1] . $line[$index + 2]));
                    $index += 2;
                } else {
                    $escapes = ['n' => "\n", 'r' => "\r", 't' => "\t", '\\' => '\\', '"' => '"', "'" => "'", ' ' => ' '];
                    if (!array_key_exists($next, $escapes)) {
                        return null;
                    }
                    $argument .= $escapes[$next];
                }
                $started = true;
            } elseif ($quote !== null) {
                if ($character === $quote) {
                    $quote = null;
                } else {
                    $argument .= $character;
                }
                $started = true;
            } elseif ($character === '"' || $character === "'") {
                $quote = $character;
                $started = true;
            } elseif ($character === ' ' || $character === "\t") {
                if ($started) {
                    $arguments[] = $argument;
                    $totalBytes += strlen($argument);
                    if (count($arguments) > 64 || $totalBytes > 8192) {
                        return null;
                    }
                    $argument = '';
                    $started = false;
                }
            } else {
                $argument .= $character;
                $started = true;
            }
            if (strlen($argument) > 4096) {
                return null;
            }
        }
        if ($quote !== null) {
            return null;
        }
        if ($started) {
            $arguments[] = $argument;
            $totalBytes += strlen($argument);
        }
        return $arguments !== [] && count($arguments) <= 64 && $totalBytes <= 8192
            && preg_match('/\A[A-Za-z][A-Za-z0-9_.:-]{0,63}\z/', $arguments[0]) === 1
            ? $arguments : null;
    }

    /** @return array{success:bool,version:int,username?:string,action?:string,audit_logged?:bool,finding?:string,state?:string,repair?:string,error?:string}|null */
    public function scanFleetRecovery(string $username): ?array
    {
        if (preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $username) !== 1) {
            return null;
        }
        $request = json_encode(
            ['operation' => 'fleet.recovery.scan', 'username' => $username, 'version' => 1],
            JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR
        ) . "\n";
        $response = $this->exchange === null
            ? $this->exchangeWithLocalBroker($request, 30)
            : ($this->exchange)($request);
        $decoded = self::decodeSingleBrokerResponse($response);
        if (!is_array($decoded) || ($decoded['version'] ?? null) !== 1 || !is_bool($decoded['success'] ?? null)) {
            return null;
        }
        $keys = array_keys($decoded);
        sort($keys);
        if ($decoded['success']) {
            $baseKeys = ['action', 'audit_logged', 'finding', 'state', 'success', 'username', 'version'];
            $withRepairKeys = [...$baseKeys, 'repair'];
            sort($withRepairKeys);
            if (($keys !== $baseKeys && $keys !== $withRepairKeys)
                || ($decoded['action'] ?? null) !== 'recovery.scan'
                || ($decoded['username'] ?? null) !== $username || !is_bool($decoded['audit_logged'] ?? null)
                || !in_array($decoded['finding'] ?? null, [
                    'config_drift', 'config_malformed', 'config_missing', 'data_directory_ownership', 'health_probe_failed', 'not_configured', 'service_failed', 'service_healthy',
                    'service_stopped', 'service_transitioning',
                ], true)
                || !in_array($decoded['state'] ?? null, [
                    'failed', 'not_configured', 'running', 'starting', 'stopped', 'stopping',
                ], true)) {
                return null;
            }
            if ($decoded['finding'] === 'config_drift'
                && !in_array($decoded['state'], ['running', 'starting', 'stopping', 'stopped', 'failed'], true)) {
                return null;
            }
            $expected = match ($decoded['finding']) {
                'service_stopped' => ['stopped', 'start'],
                'service_failed' => ['failed', 'start'],
                'service_transitioning' => [in_array($decoded['state'], ['starting', 'stopping'], true) ? $decoded['state'] : '', null],
                'config_drift' => [$decoded['state'], in_array($decoded['state'], ['stopped', 'failed'], true) ? 'config_rebuild' : null],
                'config_missing', 'config_malformed' => [$decoded['state'], in_array($decoded['state'], ['stopped', 'failed'], true) ? 'config_reset' : null],
                'data_directory_ownership' => [$decoded['state'], in_array($decoded['state'], ['stopped', 'failed'], true) ? 'ownership_fix' : null],
                'service_healthy', 'health_probe_failed' => ['running', null],
                'not_configured' => ['not_configured', null],
            };
            if ($decoded['state'] !== $expected[0]
                || (isset($decoded['repair']) ? $decoded['repair'] !== $expected[1] : $expected[1] !== null)) {
                return null;
            }
            return $decoded;
        }
        $allowedKeySets = [
            ['error', 'success', 'version'],
            ['action', 'audit_logged', 'error', 'success', 'username', 'version'],
        ];
        if (!in_array($keys, $allowedKeySets, true)
            || !in_array($decoded['error'] ?? null, [
                'account_unavailable', 'instance_unavailable', 'invalid_request', 'not_authorized', 'operation_failed', 'rate_limited',
            ], true)) {
            return null;
        }
        if (isset($decoded['action']) && ($decoded['action'] !== 'recovery.scan'
            || ($decoded['username'] ?? null) !== $username || !is_bool($decoded['audit_logged'] ?? null))) {
            return null;
        }
        return [
            'success' => false,
            'error' => $decoded['error'],
            'version' => 1,
            ...(isset($decoded['action']) ? [
                'action' => 'recovery.scan',
                'username' => $username,
                'audit_logged' => $decoded['audit_logged'],
            ] : []),
        ];
    }

    /** @return array{success:bool,version:int,username?:string,action?:string,audit_logged?:bool,auth_configured?:bool,secret?:string,state?:string,error?:string}|null */
    public function repairFleetAccount(string $username, string $repair): ?array
    {
        if (preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $username) !== 1
            || !in_array($repair, ['start', 'config_rebuild', 'config_reset', 'ownership_fix'], true)) {
            return null;
        }
        $action = match ($repair) {
            'start' => 'recovery.start',
            'config_rebuild' => 'recovery.config_rebuild',
            'config_reset' => 'recovery.config_reset',
            default => 'recovery.ownership_fix',
        };
        $request = json_encode(
            ['operation' => 'fleet.recovery.repair', 'repair' => $repair, 'username' => $username, 'version' => 1],
            JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR
        ) . "\n";
        $response = $this->exchange === null
            ? $this->exchangeWithLocalBroker($request, 30)
            : ($this->exchange)($request);
        $decoded = self::decodeSingleBrokerResponse($response);
        if (!is_array($decoded) || ($decoded['version'] ?? null) !== 1 || !is_bool($decoded['success'] ?? null)) {
            return null;
        }
        $keys = array_keys($decoded);
        sort($keys);
        if ($decoded['success']) {
            $states = $repair === 'start' ? ['running', 'starting'] : ['stopped', 'failed'];
            $expectedKeys = $repair === 'config_reset'
                ? ['action', 'audit_logged', 'auth_configured', 'secret', 'state', 'success', 'username', 'version']
                : ['action', 'audit_logged', 'state', 'success', 'username', 'version'];
            if ($keys !== $expectedKeys
                || ($decoded['action'] ?? null) !== $action || ($decoded['username'] ?? null) !== $username
                || !is_bool($decoded['audit_logged'] ?? null)
                || !in_array($decoded['state'] ?? null, $states, true)) {
                return null;
            }
            if ($repair === 'config_reset'
                && (($decoded['auth_configured'] ?? null) !== true || !is_string($decoded['secret'] ?? null)
                    || preg_match('/\A[A-Za-z0-9_-]{43}\z/', $decoded['secret']) !== 1)) {
                return null;
            }
            return $decoded;
        }
        $allowedKeySets = [
            ['error', 'success', 'version'],
            ['action', 'audit_logged', 'error', 'success', 'username', 'version'],
        ];
        if (!in_array($keys, $allowedKeySets, true)
            || !in_array($decoded['error'] ?? null, [
                'account_unavailable', 'auth_generation_failed', 'configuration_storage_unavailable', 'instance_unavailable', 'invalid_request', 'not_authorized', 'not_configured',
                'operation_in_progress', 'rate_limited', 'repair_not_applicable', 'scan_failed', 'service_failed',
            ], true)) {
            return null;
        }
        if (isset($decoded['action']) && ($decoded['action'] !== $action
            || ($decoded['username'] ?? null) !== $username || !is_bool($decoded['audit_logged'] ?? null))) {
            return null;
        }
        return [
            'success' => false,
            'error' => $decoded['error'],
            'version' => 1,
            ...(isset($decoded['action']) ? [
                'action' => $action,
                'username' => $username,
                'audit_logged' => $decoded['audit_logged'],
            ] : []),
        ];
    }

    /** @return array{success:bool,version:int,action?:string,audit_logged?:bool,auth_configured?:bool,secret?:string,state?:string,username?:string,error?:string}|null */
    public function rotateFleetAuth(string $username): ?array
    {
        if (preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $username) !== 1) {
            return null;
        }
        $request = json_encode(
            ['operation' => 'fleet.auth.rotate', 'username' => $username, 'version' => 1],
            JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR
        ) . "\n";
        $response = $this->exchange === null
            ? $this->exchangeWithLocalBroker($request, 30)
            : ($this->exchange)($request);
        $decoded = self::decodeSingleBrokerResponse($response);
        if (!is_array($decoded) || ($decoded['version'] ?? null) !== 1 || !is_bool($decoded['success'] ?? null)) {
            return null;
        }
        $keys = array_keys($decoded);
        sort($keys);
        if ($decoded['success']) {
            if ($keys !== ['action', 'audit_logged', 'auth_configured', 'secret', 'state', 'success', 'username', 'version']
                || ($decoded['action'] ?? null) !== 'auth.rotate' || ($decoded['username'] ?? null) !== $username
                || ($decoded['auth_configured'] ?? null) !== true || ($decoded['state'] ?? null) !== 'running'
                || !is_bool($decoded['audit_logged'] ?? null)
                || !is_string($decoded['secret'] ?? null)
                || preg_match('/\A[A-Za-z0-9_-]{43}\z/', $decoded['secret']) !== 1) {
                return null;
            }
            return $decoded;
        }
        if ($keys === ['error', 'success', 'version']
            && in_array($decoded['error'] ?? null, ['not_authorized', 'operation_failed', 'rate_limited'], true)) {
            return ['error' => $decoded['error'], 'success' => false, 'version' => 1];
        }
        $expectedKeys = ['action', 'audit_logged', 'error', 'success', 'username', 'version'];
        if ($keys !== $expectedKeys || ($decoded['action'] ?? null) !== 'auth.rotate'
            || ($decoded['username'] ?? null) !== $username || !is_bool($decoded['audit_logged'] ?? null)
            || !in_array($decoded['error'] ?? null, [
                'account_unavailable', 'auth_generation_failed', 'auth_recovery_required', 'auth_rotation_failed',
                'configuration_storage_unavailable', 'configuration_unavailable', 'instance_unavailable',
                'invalid_request', 'not_configured', 'not_running', 'operation_in_progress', 'operation_failed', 'rate_limited',
            ], true)) {
            return null;
        }
        return [
            'action' => 'auth.rotate',
            'audit_logged' => $decoded['audit_logged'],
            'error' => $decoded['error'],
            'success' => false,
            'username' => $username,
            'version' => 1,
        ];
    }

    private static function validSupportConfiguration(mixed $configuration): bool
    {
        if (!is_array($configuration)) {
            return false;
        }
        $keys = array_keys($configuration);
        sort($keys);
        return $keys === ['maxclients', 'maxmemory_policy', 'memory_mib', 'timeout']
            && is_int($configuration['memory_mib']) && $configuration['memory_mib'] >= 8 && $configuration['memory_mib'] <= 64
            && is_int($configuration['maxclients']) && $configuration['maxclients'] >= 10 && $configuration['maxclients'] <= 100
            && is_int($configuration['timeout']) && $configuration['timeout'] >= 0 && $configuration['timeout'] <= 300
            && in_array($configuration['maxmemory_policy'], [
                'allkeys-lru', 'allkeys-lfu', 'allkeys-random', 'volatile-lru',
                'volatile-lfu', 'volatile-random', 'volatile-ttl', 'noeviction',
            ], true);
    }

    private static function validFleetHitCounters(array $usage): bool
    {
        if (!array_key_exists('keyspace_hits', $usage) && !array_key_exists('keyspace_misses', $usage)) {
            return true;
        }
        if (($usage['state'] ?? null) === 'unknown') {
            return false;
        }
        foreach (['keyspace_hits', 'keyspace_misses'] as $field) {
            if (!is_int($usage[$field] ?? null) || $usage[$field] < 0 || $usage[$field] > 9_000_000_000_000_000) {
                return false;
            }
        }
        return true;
    }

    private static function validSupportUsage(mixed $usage): bool
    {
        if (!is_array($usage)) {
            return false;
        }
        if (!self::validFleetHitCounters($usage)) {
            return false;
        }
        $keys = array_values(array_diff(array_keys($usage), ['keyspace_hits', 'keyspace_misses']));
        sort($keys);
        if ($keys !== ['client_limit', 'connected_clients', 'memory_limit_bytes', 'memory_used_bytes', 'sampled_at', 'state']
            && $keys !== ['client_limit', 'connected_clients', 'generation', 'memory_limit_bytes', 'memory_used_bytes', 'sampled_at', 'state']) {
            return false;
        }
        if ((array_key_exists('generation', $usage)
                && !in_array($usage['generation'], ['verified', 'changed', 'unknown'], true))
            || !in_array($usage['state'], ['fresh', 'stale', 'unknown'], true)) {
            return false;
        }
        foreach (['connected_clients', 'memory_used_bytes', 'sampled_at', 'client_limit', 'memory_limit_bytes'] as $field) {
            if ($usage[$field] !== null && (!is_int($usage[$field]) || $usage[$field] < 0)) {
                return false;
            }
        }
        if (($usage['connected_clients'] !== null && $usage['connected_clients'] > 9_000_000_000_000_000)
            || ($usage['memory_used_bytes'] !== null && $usage['memory_used_bytes'] > 9_000_000_000_000_000)
            || ($usage['sampled_at'] !== null && $usage['sampled_at'] > 9_999_999_999)
            || ($usage['client_limit'] !== null && ($usage['client_limit'] < 10 || $usage['client_limit'] > 100))
            || ($usage['memory_limit_bytes'] !== null && ($usage['memory_limit_bytes'] < 8_388_608
                || $usage['memory_limit_bytes'] > 67_108_864 || $usage['memory_limit_bytes'] % 1_048_576 !== 0))) {
            return false;
        }
        return $usage['state'] === 'unknown'
            ? $usage['connected_clients'] === null && $usage['memory_used_bytes'] === null && $usage['sampled_at'] === null
            : $usage['connected_clients'] !== null && $usage['memory_used_bytes'] !== null
                && $usage['sampled_at'] !== null && $usage['sampled_at'] > 0
                && $usage['client_limit'] !== null && $usage['memory_limit_bytes'] !== null;
    }

    private static function validSupportDiagnostics(mixed $diagnostics, string $backend): bool
    {
        if (!is_array($diagnostics)) {
            return false;
        }
        $keys = array_keys($diagnostics);
        sort($keys);
        if ($keys !== [
            'backend', 'blocked_clients', 'commands_per_second', 'connected_clients', 'database_keys',
            'evicted_keys', 'expired_keys', 'keyspace_hits', 'keyspace_misses', 'maxclients',
            'maxmemory_bytes', 'memory_peak_bytes', 'memory_used_bytes', 'server_version', 'uptime_seconds',
        ] || ($diagnostics['backend'] ?? null) !== $backend
            || !is_string($diagnostics['server_version'] ?? null)
            || preg_match('/\A[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}(?:[-+][A-Za-z0-9.-]{1,24})?\z/', $diagnostics['server_version']) !== 1) {
            return false;
        }
        foreach ($keys as $field) {
            if ($field === 'backend' || $field === 'server_version') {
                continue;
            }
            if (!is_int($diagnostics[$field]) || $diagnostics[$field] < 0
                || $diagnostics[$field] > 9_000_000_000_000_000) {
                return false;
            }
        }
        return $diagnostics['memory_peak_bytes'] >= $diagnostics['memory_used_bytes']
            && $diagnostics['connected_clients'] <= $diagnostics['maxclients']
            && $diagnostics['maxclients'] >= 1 && $diagnostics['maxclients'] <= 100_000;
    }

    private static function decodeSingleBrokerResponse(?string $response): ?array
    {
        if (!is_string($response) || $response === '' || strlen($response) > self::MAX_RESPONSE_BYTES
            || !str_ends_with($response, "\n") || substr_count($response, "\n") !== 1) {
            return null;
        }
        try {
            $decoded = json_decode(substr($response, 0, -1), true, 8, JSON_THROW_ON_ERROR);
        } catch (Throwable) {
            return null;
        }
        return is_array($decoded) ? $decoded : null;
    }

    private static function validDiagnosticCommandResult(string $commandClass, mixed $result): bool
    {
        if (!is_array($result)) {
            return false;
        }
        $expected = match ($commandClass) {
            'ping' => ['response'],
            'dbsize' => ['database_keys'],
            'info_server' => ['server_version', 'uptime_seconds'],
            'info_memory' => ['maxmemory_bytes', 'memory_peak_bytes', 'memory_used_bytes'],
            'info_clients' => ['blocked_clients', 'connected_clients', 'maxclients'],
            'info_stats' => ['commands_per_second', 'evicted_keys', 'expired_keys', 'keyspace_hits', 'keyspace_misses'],
            'info_commandstats' => ['commands', 'truncated'],
            'slowlog' => ['entries', 'truncated'],
            default => [],
        };
        $keys = array_keys($result);
        sort($keys);
        sort($expected);
        if ($expected === [] || $keys !== $expected) {
            return false;
        }
        if ($commandClass === 'ping') {
            return ($result['response'] ?? null) === 'PONG';
        }
        if ($commandClass === 'info_server' && (!is_string($result['server_version'] ?? null)
            || preg_match('/\A[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}(?:[-+][A-Za-z0-9.-]{1,24})?\z/', $result['server_version']) !== 1)) {
            return false;
        }
        if ($commandClass === 'info_commandstats') {
            if (!is_int($result['truncated'] ?? null) || !in_array($result['truncated'], [0, 1], true)
                || !is_array($result['commands'] ?? null)
                || !array_is_list($result['commands']) || count($result['commands']) > 60) {
                return false;
            }
            $seen = [];
            foreach ($result['commands'] as $command) {
                if (!is_array($command)
                    || !is_string($command['command'] ?? null)
                    || preg_match('/\A[A-Za-z0-9_.|]{1,64}\z/', $command['command']) !== 1
                    || isset($seen[$command['command']])) {
                    return false;
                }
                $commandKeys = array_keys($command);
                sort($commandKeys);
                if ($commandKeys !== ['calls', 'command', 'usec']) {
                    return false;
                }
                $seen[$command['command']] = true;
                foreach (['calls', 'usec'] as $counter) {
                    if (!is_int($command[$counter] ?? null) || $command[$counter] < 0
                        || $command[$counter] > self::MAX_DIAGNOSTIC_INTEGER) {
                        return false;
                    }
                }
            }
            return true;
        }
        if ($commandClass === 'slowlog') {
            if (!is_int($result['truncated'] ?? null) || !in_array($result['truncated'], [0, 1], true)
                || !is_array($result['entries'] ?? null)
                || !array_is_list($result['entries']) || count($result['entries']) > 10) {
                return false;
            }
            foreach ($result['entries'] as $entry) {
                if (!is_array($entry) || array_is_list($entry)
                    || array_diff(array_keys($entry), ['command', 'duration_usec', 'timestamp']) !== []
                    || count($entry) !== 3
                    || !is_string($entry['command'] ?? null)
                    || preg_match('/\A(?:[A-Za-z][A-Za-z0-9_.|]{0,63}|other)\z/', $entry['command']) !== 1) {
                    return false;
                }
                foreach (['duration_usec', 'timestamp'] as $counter) {
                    if (!is_int($entry[$counter] ?? null) || $entry[$counter] < 0
                        || $entry[$counter] > self::MAX_DIAGNOSTIC_INTEGER) {
                        return false;
                    }
                }
                if ($entry['timestamp'] > 253402300799) {
                    return false;
                }
            }
            return true;
        }
        foreach ($expected as $field) {
            if ($field === 'server_version') {
                continue;
            }
            if (!is_int($result[$field]) || $result[$field] < 0 || $result[$field] > self::MAX_DIAGNOSTIC_INTEGER) {
                return false;
            }
        }
        return ($commandClass !== 'info_memory'
                || $result['memory_peak_bytes'] >= $result['memory_used_bytes'])
            && ($commandClass !== 'info_clients'
                || ($result['maxclients'] > 0 && $result['maxclients'] <= 100000
                    && $result['connected_clients'] <= $result['maxclients']));
    }

    /** @return array{success:bool,version:int,action?:string,audit_logged?:bool,state?:string,username?:string,error?:string}|null */
    public function controlFleetAccount(string $username, string $action): ?array
    {
        if (preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $username) !== 1
            || !in_array($action, ['start', 'stop', 'restart'], true)) {
            return null;
        }
        $request = json_encode(
            ['action' => $action, 'operation' => 'fleet.control', 'username' => $username, 'version' => 1],
            JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR
        ) . "\n";
        $response = $this->exchange === null
            ? $this->exchangeWithLocalBroker($request)
            : ($this->exchange)($request);
        if (!is_string($response) || $response === '' || strlen($response) > self::MAX_RESPONSE_BYTES
            || !str_ends_with($response, "\n") || substr_count($response, "\n") !== 1) {
            return null;
        }
        try {
            $decoded = json_decode(substr($response, 0, -1), true, 4, JSON_THROW_ON_ERROR);
        } catch (Throwable) {
            return null;
        }
        if (!is_array($decoded) || ($decoded['version'] ?? null) !== 1 || !is_bool($decoded['success'] ?? null)) {
            return null;
        }
        $keys = array_keys($decoded);
        sort($keys);
        if ($decoded['success']) {
            if ($keys !== ['action', 'audit_logged', 'state', 'success', 'username', 'version']
                || ($decoded['action'] ?? null) !== $action || ($decoded['username'] ?? null) !== $username
                || !is_bool($decoded['audit_logged'] ?? null)
                || !in_array($decoded['state'] ?? null, ['stopped', 'starting', 'running', 'stopping', 'failed'], true)) {
                return null;
            }
            return $decoded;
        }
        if (!in_array($keys, [['audit_logged', 'error', 'success', 'version'], ['error', 'success', 'version']], true)
            || !in_array($decoded['error'] ?? null, [
                'invalid_request', 'not_authorized', 'operation_failed', 'account_unavailable',
                'instance_unavailable', 'not_configured', 'service_failed', 'rate_limited',
            ], true)) {
            return null;
        }
        if (array_key_exists('audit_logged', $decoded) && !is_bool($decoded['audit_logged'])) {
            return null;
        }
        return [
            'success' => false,
            'error' => $decoded['error'],
            'version' => 1,
            ...(array_key_exists('audit_logged', $decoded) ? ['audit_logged' => $decoded['audit_logged']] : []),
        ];
    }

    /** @return array<string,mixed>|null */
    public function previewFleetSettings(string $username): ?array
    {
        return $this->requestFleetSettings($username, null, null);
    }

    /** @param array<string,mixed> $settings @return array<string,mixed>|null */
    public function applyFleetSettings(string $username, string $revision, array $settings): ?array
    {
        return $this->requestFleetSettings($username, $revision, $settings);
    }

    /** @param array<string,mixed>|null $settings @return array<string,mixed>|null */
    private function requestFleetSettings(string $username, ?string $revision, ?array $settings): ?array
    {
        if (preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $username) !== 1) {
            return null;
        }
        $apply = $revision !== null || $settings !== null;
        if ($apply && ($revision === null || preg_match('/\A[a-f0-9]{64}\z/', $revision) !== 1
            || !self::validFleetSettingsConfig($settings))) {
            return null;
        }
        $request = $apply ? [
            'confirmed' => true,
            'maxclients' => $settings['maxclients'],
            'maxmemory_policy' => $settings['maxmemory_policy'],
            'memory_mib' => $settings['memory_mib'],
            'operation' => 'fleet.settings.apply', 'revision' => $revision,
            'timeout' => $settings['timeout'], 'username' => $username, 'version' => 1,
        ] : ['operation' => 'fleet.settings.preview', 'username' => $username, 'version' => 1];
        $frame = json_encode($request, JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR) . "\n";
        $response = $this->exchange === null
            ? $this->exchangeWithLocalBroker($frame) : ($this->exchange)($frame);
        if (!is_string($response) || $response === '' || strlen($response) > self::MAX_RESPONSE_BYTES
            || !str_ends_with($response, "\n") || substr_count($response, "\n") !== 1) {
            return null;
        }
        try {
            $decoded = json_decode(substr($response, 0, -1), true, 6, JSON_THROW_ON_ERROR);
        } catch (Throwable) {
            return null;
        }
        if (!is_array($decoded) || ($decoded['version'] ?? null) !== 1
            || !is_bool($decoded['success'] ?? null)) {
            return null;
        }
        $keys = array_keys($decoded);
        sort($keys);
        if (!$decoded['success']) {
            $expected = $apply
                ? ['action', 'audit_logged', 'error', 'success', 'username', 'version']
                : ['error', 'success', 'version'];
            if ($keys !== $expected && $keys !== ['error', 'success', 'version']) {
                return null;
            }
            if ($keys === $expected && $apply
                && (($decoded['action'] ?? null) !== 'instance.configure'
                    || ($decoded['username'] ?? null) !== $username
                    || !is_bool($decoded['audit_logged'] ?? null))) {
                return null;
            }
            if (!in_array($decoded['error'] ?? null, [
                'invalid_request', 'not_authorized', 'operation_failed', 'rate_limited',
                'account_unavailable', 'not_configured', 'instance_unavailable',
                'operation_in_progress', 'stale_request', 'provider_policy_unavailable',
                'provider_policy_denied', 'configuration_unavailable',
                'configuration_storage_unavailable', 'configuration_failed',
                'configuration_uncertain',
            ], true)) {
                return null;
            }
            return $decoded;
        }
        if (($decoded['username'] ?? null) !== $username) {
            return null;
        }
        if ($apply) {
            return $keys === ['action', 'audit_logged', 'config', 'state', 'success', 'username', 'version']
                && $decoded['action'] === 'instance.configure'
                && is_bool($decoded['audit_logged'])
                && in_array($decoded['state'], ['running', 'stopped', 'failed'], true)
                && self::validFleetSettingsConfig($decoded['config'] ?? null)
                && $decoded['config']['memory_mib'] === $settings['memory_mib']
                && $decoded['config']['maxmemory_policy'] === $settings['maxmemory_policy']
                && $decoded['config']['maxclients'] === $settings['maxclients']
                && $decoded['config']['timeout'] === $settings['timeout'] ? $decoded : null;
        }
        $limits = $decoded['limits'] ?? null;
        if ($keys !== ['backend', 'config', 'limits', 'preset', 'revision', 'state', 'success', 'username', 'version']
            || !in_array($decoded['backend'], ['redis', 'valkey'], true)
            || !in_array($decoded['preset'], ['wordpress', 'laravel', 'magento', 'session', 'generic'], true)
            || !in_array($decoded['state'], ['running', 'stopped', 'failed'], true)
            || !self::validFleetSettingsConfig($decoded['config'] ?? null)
            || !is_string($decoded['revision'] ?? null)
            || preg_match('/\A[a-f0-9]{64}\z/', $decoded['revision']) !== 1
            || !is_array($limits)) {
            return null;
        }
        $limitKeys = array_keys($limits);
        sort($limitKeys);
        if ($limitKeys !== ['enabled', 'max_clients', 'max_memory_mib', 'mode']
            || !is_bool($limits['enabled'])
            || !is_int($limits['max_clients']) || $limits['max_clients'] < 10 || $limits['max_clients'] > 100
            || !is_int($limits['max_memory_mib']) || $limits['max_memory_mib'] < 8 || $limits['max_memory_mib'] > 64
            || !in_array($limits['mode'], ['report-only', 'warn', 'enforce'], true)) {
            return null;
        }
        return $decoded;
    }

    private static function validFleetSettingsConfig(mixed $settings): bool
    {
        if (!is_array($settings)) {
            return false;
        }
        $keys = array_keys($settings);
        sort($keys);
        return $keys === ['maxclients', 'maxmemory_policy', 'memory_mib', 'timeout']
            && is_int($settings['memory_mib']) && $settings['memory_mib'] >= 8 && $settings['memory_mib'] <= 64
            && is_int($settings['maxclients']) && $settings['maxclients'] >= 10 && $settings['maxclients'] <= 100
            && is_int($settings['timeout']) && $settings['timeout'] >= 0 && $settings['timeout'] <= 300
            && in_array($settings['maxmemory_policy'], [
                'allkeys-lru', 'allkeys-lfu', 'allkeys-random', 'volatile-lru',
                'volatile-lfu', 'volatile-random', 'volatile-ttl', 'noeviction',
            ], true);
    }

    /** @return array{success:bool,version:int,username?:string,action?:string,source_backend?:string,target_backend?:string,state?:string,audit_logged?:bool,safety_backup_id?:string,error?:string}|null */
    public function migrateFleetAccount(string $username, string $targetBackend, bool $writesQuiesced): ?array
    {
        if (preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $username) !== 1
            || $targetBackend !== 'valkey' || !$writesQuiesced) {
            return null;
        }
        $request = json_encode([
            'operation' => 'fleet.migrate',
            'target_backend' => $targetBackend,
            'username' => $username,
            'version' => 1,
            'writes_quiesced' => true,
        ], JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR) . "\n";
        $response = $this->exchange === null
            ? $this->exchangeWithLocalBroker($request, self::BACKUP_OPERATION_TIMEOUT_SECONDS)
            : ($this->exchange)($request);
        if (!is_string($response) || $response === '' || strlen($response) > self::MAX_RESPONSE_BYTES
            || !str_ends_with($response, "\n") || substr_count($response, "\n") !== 1) {
            return null;
        }
        try {
            $decoded = json_decode(substr($response, 0, -1), true, 5, JSON_THROW_ON_ERROR);
        } catch (Throwable) {
            return null;
        }
        if (!is_array($decoded) || ($decoded['version'] ?? null) !== 1 || !is_bool($decoded['success'] ?? null)) {
            return null;
        }
        $keys = array_keys($decoded);
        sort($keys);
        if ($decoded['success']) {
            if ($keys !== ['action', 'audit_logged', 'safety_backup_id', 'source_backend', 'state', 'success', 'target_backend', 'username', 'version']
                || ($decoded['action'] ?? null) !== 'migration.to-valkey'
                || ($decoded['username'] ?? null) !== $username
                || ($decoded['source_backend'] ?? null) !== 'redis' || ($decoded['target_backend'] ?? null) !== 'valkey'
                || ($decoded['state'] ?? null) !== 'running' || !is_bool($decoded['audit_logged'] ?? null)
                || !self::validBackupId($decoded['safety_backup_id'] ?? null)) {
                return null;
            }
            return $decoded;
        }
        $allowedKeySets = [
            ['error', 'success', 'version'],
            ['action', 'audit_logged', 'error', 'safety_backup_id', 'success', 'username', 'version'],
            ['action', 'audit_logged', 'error', 'success', 'username', 'version'],
        ];
        if (!in_array($keys, $allowedKeySets, true)
            || !in_array($decoded['error'] ?? null, [
                'invalid_request', 'not_authorized', 'operation_failed', 'account_unavailable', 'backend_unavailable',
                'backup_storage_unavailable', 'backup_recovery_required', 'migration_failed', 'migration_pause_failed', 'migration_recovery_required',
                'migration_rollback_failed', 'migration_state_unavailable', 'migration_timeout', 'migration_unsupported',
                'migration_validation_failed', 'migration_validation_unavailable', 'migration_snapshot_failed',
                'not_configured', 'not_running', 'operation_in_progress', 'rate_limited',
            ], true)) {
            return null;
        }
        if (isset($decoded['action']) && ($decoded['action'] !== 'migration.to-valkey'
            || ($decoded['username'] ?? null) !== $username || !is_bool($decoded['audit_logged'] ?? null))) {
            return null;
        }
        if (isset($decoded['safety_backup_id']) && !self::validBackupId($decoded['safety_backup_id'])) {
            return null;
        }
        return [
            'success' => false,
            'error' => $decoded['error'],
            'version' => 1,
            ...(isset($decoded['action']) ? [
                'action' => 'migration.to-valkey',
                'username' => $username,
                'audit_logged' => $decoded['audit_logged'],
            ] : []),
            ...(isset($decoded['safety_backup_id']) ? ['safety_backup_id' => $decoded['safety_backup_id']] : []),
        ];
    }

    /** @return array{success:bool,version:int,action?:string,username?:string,audit_logged?:bool,readiness?:string,reason?:string,source_version?:?string,target_version?:?string,error?:string}|null */
    public function requestFleetMigrationPreflight(string $username): ?array
    {
        if (preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $username) !== 1) {
            return null;
        }
        $request = json_encode([
            'operation' => 'fleet.migration.preflight',
            'username' => $username,
            'version' => 1,
        ], JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR) . "\n";
        $response = $this->exchange === null
            ? $this->exchangeWithLocalBroker($request, self::BACKUP_OPERATION_TIMEOUT_SECONDS)
            : ($this->exchange)($request);
        if (!is_string($response) || $response === '' || strlen($response) > self::MAX_RESPONSE_BYTES
            || !str_ends_with($response, "\n") || substr_count($response, "\n") !== 1) {
            return null;
        }
        try {
            $decoded = json_decode(substr($response, 0, -1), true, 5, JSON_THROW_ON_ERROR);
        } catch (Throwable) {
            return null;
        }
        if (!is_array($decoded) || ($decoded['version'] ?? null) !== 1 || !is_bool($decoded['success'] ?? null)) {
            return null;
        }
        $keys = array_keys($decoded);
        sort($keys);
        if ($decoded['success']) {
            if ($keys !== ['action', 'audit_logged', 'readiness', 'reason', 'source_version', 'success', 'target_version', 'username', 'version']
                || ($decoded['action'] ?? null) !== 'migration.preflight'
                || ($decoded['username'] ?? null) !== $username
                || !is_bool($decoded['audit_logged'] ?? null)
                || !in_array($decoded['readiness'] ?? null, ['ready', 'blocked', 'unknown'], true)
                || !in_array($decoded['reason'] ?? null, [
                    'checks_passed', 'not_configured', 'source_backend_unsupported', 'target_unavailable',
                    'service_not_running', 'source_state_unavailable', 'source_version_unsupported',
                    'target_version_unavailable', 'target_version_unsupported', 'keyspace_unavailable',
                ], true)) {
                return null;
            }
            foreach (['source_version', 'target_version'] as $field) {
                if ($decoded[$field] !== null && (!is_string($decoded[$field])
                    || preg_match('/\A[0-9]+\.[0-9]+\.[0-9]+\z/', $decoded[$field]) !== 1)) {
                    return null;
                }
            }
            if (($decoded['readiness'] === 'ready') !== ($decoded['reason'] === 'checks_passed')
                || ($decoded['readiness'] === 'ready'
                    && (!is_string($decoded['source_version']) || !is_string($decoded['target_version'])))) {
                return null;
            }
            return $decoded;
        }
        $allowedKeySets = [
            ['error', 'success', 'version'],
            ['action', 'audit_logged', 'error', 'success', 'username', 'version'],
        ];
        if (!in_array($keys, $allowedKeySets, true)
            || !in_array($decoded['error'] ?? null, [
                'invalid_request', 'not_authorized', 'operation_failed', 'account_unavailable', 'rate_limited',
            ], true)) {
            return null;
        }
        if (array_key_exists('action', $decoded) && ($decoded['action'] !== 'migration.preflight'
            || ($decoded['username'] ?? null) !== $username || !is_bool($decoded['audit_logged'] ?? null))) {
            return null;
        }
        return [
            'success' => false,
            'error' => $decoded['error'],
            'version' => 1,
            ...(isset($decoded['action']) ? [
                'action' => 'migration.preflight',
                'username' => $username,
                'audit_logged' => $decoded['audit_logged'],
            ] : []),
        ];
    }

    /** @return array{success:bool,version:int,action:string,username:string,audit_logged?:bool,backup?:array{id:string,created_at:int,size_bytes:int},backup_id?:string,safety_backup_id?:string,state?:string,error?:string}|null */
    public function backupFleetAccount(string $username, string $action, ?string $backupId = null): ?array
    {
        if (preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $username) !== 1
            || !in_array($action, ['create', 'restore'], true)
            || ($action === 'create' && $backupId !== null)
            || ($action === 'restore' && !self::validBackupId($backupId))) {
            return null;
        }
        $operation = 'fleet.backup.' . $action;
        $payload = $action === 'create'
            ? ['operation' => $operation, 'username' => $username, 'version' => 1]
            : ['backup_id' => $backupId, 'operation' => $operation, 'username' => $username, 'version' => 1];
        $request = json_encode($payload, JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR) . "\n";
        $response = $this->exchange === null
            ? $this->exchangeWithLocalBroker($request, self::BACKUP_OPERATION_TIMEOUT_SECONDS)
            : ($this->exchange)($request);
        if (!is_string($response) || $response === '' || strlen($response) > self::MAX_RESPONSE_BYTES
            || !str_ends_with($response, "\n") || substr_count($response, "\n") !== 1) {
            return null;
        }
        try {
            $decoded = json_decode(substr($response, 0, -1), true, 6, JSON_THROW_ON_ERROR);
        } catch (Throwable) {
            return null;
        }
        if (!is_array($decoded) || ($decoded['version'] ?? null) !== 1 || !is_bool($decoded['success'] ?? null)) {
            return null;
        }
        $expectedAction = 'backup.' . $action;
        $keys = array_keys($decoded);
        sort($keys);
        if (!$decoded['success'] && $keys === ['error', 'success', 'version']
            && in_array($decoded['error'] ?? null, ['invalid_request', 'not_authorized', 'operation_failed', 'rate_limited'], true)) {
            return [
                'action' => $expectedAction,
                'error' => $decoded['error'],
                'success' => false,
                'username' => $username,
                'version' => 1,
            ];
        }
        if ($decoded['success']) {
            if (($decoded['action'] ?? null) !== $expectedAction || ($decoded['username'] ?? null) !== $username
                || !is_bool($decoded['audit_logged'] ?? null)) {
                return null;
            }
            if ($action === 'create') {
                if ($keys !== ['action', 'audit_logged', 'backup', 'success', 'username', 'version']
                    || !self::validBackup($decoded['backup'] ?? null)) {
                    return null;
                }
            } elseif ($keys !== ['action', 'audit_logged', 'backup_id', 'safety_backup_id', 'state', 'success', 'username', 'version']
                || ($decoded['backup_id'] ?? null) !== $backupId
                || !self::validBackupId($decoded['safety_backup_id'] ?? null)
                || ($decoded['state'] ?? null) !== 'running') {
                return null;
            }
            return $decoded;
        }

        $allowedFailures = [
            ['action', 'audit_logged', 'error', 'success', 'username', 'version'],
            ['action', 'audit_logged', 'error', 'safety_backup_id', 'success', 'username', 'version'],
        ];
        $withoutAudit = [
            ['action', 'error', 'success', 'username', 'version'],
            ['action', 'error', 'safety_backup_id', 'success', 'username', 'version'],
        ];
        if (!in_array($keys, [...$allowedFailures, ...$withoutAudit], true)
            || ($decoded['action'] ?? null) !== $expectedAction || ($decoded['username'] ?? null) !== $username
            || !in_array($decoded['error'] ?? null, [
                'invalid_request', 'not_authorized', 'operation_failed', 'account_unavailable', 'not_configured',
                'not_running', 'backup_not_found', 'backup_failed', 'backup_invalid', 'backup_validation_unavailable', 'backup_in_progress',
                'backup_retention_failed', 'backup_recovery_required', 'backup_storage_unavailable', 'restore_validation_unavailable',
                'restore_failed', 'restore_rollback_failed', 'rate_limited',
            ], true)) {
            return null;
        }
        if (array_key_exists('audit_logged', $decoded) && !is_bool($decoded['audit_logged'])) {
            return null;
        }
        if (array_key_exists('safety_backup_id', $decoded) && !self::validBackupId($decoded['safety_backup_id'])) {
            return null;
        }
        return $decoded;
    }

    /** @param list<string> $expected */
    private static function fleetJobKeys(array $value, array $expected): bool
    {
        $keys = array_keys($value);
        sort($keys);
        sort($expected);
        return $keys === $expected;
    }

    private static function fleetJobId(mixed $value): bool
    {
        return is_string($value) && preg_match('/\A[a-f0-9]{32}\z/', $value) === 1;
    }

    private static function fleetJobTime(mixed $value): bool
    {
        return is_int($value) && $value >= 0 && $value <= 9_999_999_999;
    }

    private static function fleetJobState(mixed $value): bool
    {
        return is_string($value) && in_array($value,
            ['queued', 'inventory', 'ready', 'running', 'complete', 'partial', 'unknown'], true);
    }

    private static function fleetJobCounts(mixed $counts): bool
    {
        $keys = ['discovered', 'eligible', 'skipped', 'unknown', 'pending', 'completed',
            'failed', 'in_progress', 'malformed', 'cap_exceeded'];
        if (!is_array($counts) || !self::fleetJobKeys($counts, $keys)) {
            return false;
        }
        foreach ($keys as $key) {
            if (!is_int($counts[$key]) || $counts[$key] < 0 || $counts[$key] > 10000) {
                return false;
            }
        }
        return $counts['cap_exceeded'] <= 1 && $counts['in_progress'] <= 1;
    }

    /** @param array<string,int> $counts */
    private static function fleetJobCoverageComplete(array $counts): bool
    {
        return $counts['discovered'] === $counts['eligible'] && $counts['eligible'] === $counts['completed']
            && $counts['skipped'] === 0 && $counts['unknown'] === 0 && $counts['pending'] === 0
            && $counts['failed'] === 0 && $counts['in_progress'] === 0 && $counts['malformed'] === 0
            && $counts['cap_exceeded'] === 0;
    }

    /** @param list<string> $errors */
    private static function fleetJobFailure(mixed $reply, array $errors): bool
    {
        return is_array($reply) && self::fleetJobKeys($reply, ['error', 'success', 'version'])
            && ($reply['success'] ?? null) === false && ($reply['version'] ?? null) === 1
            && is_string($reply['error'] ?? null) && in_array($reply['error'], $errors, true);
    }

    private function fleetJobExchange(array $payload): ?array
    {
        $request = json_encode($payload, JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR) . "\n";
        $response = $this->exchange === null
            ? $this->exchangeWithLocalBroker($request)
            : ($this->exchange)($request);
        if (!is_string($response) || $response === '' || strlen($response) > self::MAX_RESPONSE_BYTES
            || !str_ends_with($response, "\n") || substr_count($response, "\n") !== 1) {
            return null;
        }
        try {
            $decoded = json_decode(substr($response, 0, -1), true, 8, JSON_THROW_ON_ERROR);
        } catch (Throwable) {
            return null;
        }
        // Associative decoding maps {} to [] and numeric object keys to
        // list indexes. Preserve the wire distinction before trusting coverage.
        if (is_array($decoded) && ($decoded['success'] ?? null) === true) {
            $listField = match ($payload['operation']) {
                'fleet.backup.job.history' => 'jobs',
                'fleet.backup.job.status' => 'entries',
                default => null,
            };
            if ($listField !== null && array_key_exists($listField, $decoded)) {
                $wire = json_decode($response, false, 8);
                if (!is_object($wire) || !is_array($wire->{$listField} ?? null)) {
                    return null;
                }
            }
        }
        return is_array($decoded) ? $decoded : null;
    }

    /** @return array{success:true,version:1,submit_ready:bool,reason:string}|array{success:false,version:1,error:string}|null */
    public function fleetBackupJobCapabilities(): ?array
    {
        $reply = $this->fleetJobExchange(['operation' => 'fleet.backup.job.capabilities', 'version' => 1]);
        if (self::fleetJobFailure($reply, ['invalid_request', 'not_authorized', 'operation_failed', 'rate_limited'])) {
            return $reply;
        }
        return is_array($reply) && self::fleetJobKeys($reply, ['reason', 'submit_ready', 'success', 'version'])
            && ($reply['success'] ?? null) === true && ($reply['version'] ?? null) === 1
            && is_bool($reply['submit_ready'] ?? null)
            && ($reply['reason'] ?? null) === ($reply['submit_ready'] ? 'ready' : 'worker_unavailable')
            ? $reply : null;
    }

    /** @return array{success:true,version:1,job_id:string,state:string}|array{success:false,version:1,error:string}|null */
    public function submitFleetBackupJob(string $requestId, int $issuedAt): ?array
    {
        if (!self::fleetJobId($requestId) || $issuedAt < 1_000_000_000 || $issuedAt > 9_999_999_999) {
            return null;
        }
        $reply = $this->fleetJobExchange([
            'confirmation' => 'partial_results_possible', 'issued_at' => $issuedAt,
            'operation' => 'fleet.backup.job.submit', 'request_id' => $requestId, 'version' => 1,
        ]);
        if (self::fleetJobFailure($reply,
            ['invalid_request', 'not_authorized', 'operation_failed', 'job_active', 'worker_unavailable', 'rate_limited'])) {
            return $reply;
        }
        return is_array($reply) && self::fleetJobKeys($reply, ['job_id', 'state', 'success', 'version'])
            && ($reply['success'] ?? null) === true && ($reply['version'] ?? null) === 1
            && self::fleetJobId($reply['job_id'] ?? null)
            && self::fleetJobState($reply['state'] ?? null) ? $reply : null;
    }

    /** @return array<string,mixed>|null */
    public function fleetBackupJobStatus(?string $jobId = null, int $offset = 0): ?array
    {
        if (($jobId !== null && !self::fleetJobId($jobId)) || $offset < 0 || $offset > 10000) {
            return null;
        }
        $payload = $jobId === null
            ? ['offset' => $offset, 'operation' => 'fleet.backup.job.status', 'version' => 1]
            : ['job_id' => $jobId, 'offset' => $offset, 'operation' => 'fleet.backup.job.status', 'version' => 1];
        $reply = $this->fleetJobExchange($payload);
        if (self::fleetJobFailure($reply,
            ['invalid_request', 'not_authorized', 'operation_failed', 'job_not_found', 'rate_limited'])) {
            return $reply;
        }
        if (!is_array($reply) || ($reply['success'] ?? null) !== true || ($reply['version'] ?? null) !== 1
            || !is_bool($reply['active'] ?? null)) {
            return null;
        }
        if (self::fleetJobKeys($reply, ['active', 'success', 'version'])) {
            return $jobId === null && $reply['active'] === false ? $reply : null;
        }
        if (!self::fleetJobKeys($reply, ['active', 'job_id', 'state', 'created', 'updated',
            'counts', 'entries', 'offset', 'next_offset', 'total_rows', 'success', 'version'])
            || !self::fleetJobId($reply['job_id'] ?? null)
            || ($jobId !== null && $reply['job_id'] !== $jobId)
            || !self::fleetJobState($reply['state'] ?? null)
            || $reply['active'] === in_array($reply['state'], ['complete', 'partial', 'unknown'], true)
            || !self::fleetJobTime($reply['created'] ?? null)
            || !self::fleetJobTime($reply['updated'] ?? null)
            || $reply['updated'] < $reply['created']
            || !self::fleetJobCounts($reply['counts'] ?? null)
            || ($reply['offset'] ?? null) !== $offset
            || !is_int($reply['total_rows'] ?? null) || $reply['total_rows'] < 0
            || $reply['total_rows'] > 10000
            || !is_array($reply['entries'] ?? null) || !array_is_list($reply['entries'])
            || count($reply['entries']) !== min(16, max(0, $reply['total_rows'] - $offset))
            || ($reply['state'] === 'complete' && (!self::fleetJobCoverageComplete($reply['counts'])
                || $reply['counts']['completed'] !== $reply['total_rows']))) {
            return null;
        }
        $next = $offset + count($reply['entries']) < $reply['total_rows']
            ? $offset + count($reply['entries']) : null;
        if (($reply['next_offset'] ?? null) !== $next) {
            return null;
        }
        $seen = [];
        foreach ($reply['entries'] as $entry) {
            if (!is_array($entry) || !self::fleetJobKeys($entry, ['name', 'state', 'reason'])
                || !is_string($entry['name']) || preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $entry['name']) !== 1
                || !is_string($entry['state']) || !in_array($entry['state'],
                    ['pending', 'in_progress', 'completed', 'failed', 'skipped', 'unknown'], true)
                || isset($seen[$entry['name']])
                || ($reply['state'] === 'complete' && ($entry['state'] !== 'completed' || $entry['reason'] !== 'none'))
                || !is_string($entry['reason']) || preg_match('/\A[a-z_]{1,32}\z/', $entry['reason']) !== 1) {
                return null;
            }
            $seen[$entry['name']] = true;
        }
        return $reply;
    }

    /** @return array<string,mixed>|null */
    public function fleetBackupJobHistory(): ?array
    {
        $reply = $this->fleetJobExchange(['operation' => 'fleet.backup.job.history', 'version' => 1]);
        if (self::fleetJobFailure($reply, ['invalid_request', 'not_authorized', 'operation_failed', 'rate_limited'])) {
            return $reply;
        }
        if (!is_array($reply) || !self::fleetJobKeys($reply,
            ['jobs', 'total_jobs', 'truncated', 'success', 'version'])
            || ($reply['success'] ?? null) !== true || ($reply['version'] ?? null) !== 1
            || !is_int($reply['total_jobs']) || $reply['total_jobs'] < 0 || $reply['total_jobs'] > 17
            || !is_bool($reply['truncated']) || !is_array($reply['jobs'])
            || !array_is_list($reply['jobs']) || count($reply['jobs']) > 16
            || ($reply['truncated'] ? $reply['total_jobs'] !== 17 || count($reply['jobs']) !== 16
                : $reply['total_jobs'] !== count($reply['jobs']))) {
            return null;
        }
        $seen = [];
        foreach ($reply['jobs'] as $job) {
            if (!is_array($job) || !self::fleetJobKeys($job,
                ['job_id', 'state', 'created', 'updated', 'counts'])
                || !self::fleetJobId($job['job_id'] ?? null) || isset($seen[$job['job_id']])
                || !self::fleetJobState($job['state'] ?? null)
                || !self::fleetJobTime($job['created'] ?? null)
                || !self::fleetJobTime($job['updated'] ?? null)
                || $job['updated'] < $job['created']
                || !self::fleetJobCounts($job['counts'] ?? null)
                || ($job['state'] === 'complete' && !self::fleetJobCoverageComplete($job['counts']))) {
                return null;
            }
            $seen[$job['job_id']] = true;
        }
        return $reply;
    }

    private function exchangeWithLocalBroker(string $request, int $timeoutSeconds = 35): ?string
    {
        $errno = 0;
        $error = '';
        $stream = @stream_socket_client(
            self::SOCKET_PATH,
            $errno,
            $error,
            5.0,
            STREAM_CLIENT_CONNECT
        );
        if (!is_resource($stream)) {
            return null;
        }

        stream_set_timeout($stream, $timeoutSeconds);
        $written = 0;
        while ($written < strlen($request)) {
            $count = @fwrite($stream, substr($request, $written));
            if (!is_int($count) || $count <= 0) {
                fclose($stream);
                return null;
            }
            $written += $count;
        }
        if (!@stream_socket_shutdown($stream, STREAM_SHUT_WR)) {
            fclose($stream);
            return null;
        }

        $response = @stream_get_contents($stream, self::MAX_RESPONSE_BYTES + 1);
        $metadata = stream_get_meta_data($stream);
        fclose($stream);
        if (($metadata['timed_out'] ?? false) === true) {
            return null;
        }
        return is_string($response) ? $response : null;
    }
}
