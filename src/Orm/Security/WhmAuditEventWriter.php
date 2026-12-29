<?php
declare(strict_types=1);

namespace Orm\Security;

/** Emits only the fixed, metadata-only WHM audit event schemas. */
final class WhmAuditEventWriter
{
    private const PROVIDER_ACTIONS = [
        'default' => 'provider.default',
        'save-package' => 'provider.package.save',
        'remove-package' => 'provider.package.remove',
        'save-reseller' => 'provider.reseller.save',
        'remove-reseller' => 'provider.reseller.remove',
        'save-branding' => 'provider.branding.save',
    ];

    public static function providerPolicyChanged(string $inputAction): bool
    {
        $action = self::PROVIDER_ACTIONS[$inputAction] ?? null;
        return is_string($action) && self::write('provider_policy actor_uid=0 account=global action=' . $action . ' result=success state=updated');
    }

    public static function backendSelection(string $backend, bool $success): bool
    {
        if (!in_array($backend, ['redis', 'valkey', 'unavailable'], true)) {
            return false;
        }
        return self::write('backend_policy actor_uid=0 account=global action=backend.select result='
            . ($success ? 'success' : 'failure') . ' state=' . $backend);
    }

    public static function providerEventsChanged(bool $success, bool $enabled, bool $keyRotated): bool
    {
        $state = $success ? ($enabled ? 'enabled' : 'disabled') . ($keyRotated ? ',key_rotated' : '') : 'rejected';
        return self::write('provider_events actor_uid=0 account=global action=provider.events.configure result='
            . ($success ? 'success' : 'failure') . ' state=' . $state);
    }

    public static function securityReportGenerated(): bool
    {
        return self::write('security_report actor_uid=0 account=global action=security.report result=success state=generated');
    }

    public static function securityReportPolicyChanged(bool $success): bool
    {
        return self::write('security_report_policy actor_uid=0 account=global action=security.thresholds.update result='
            . ($success ? 'success' : 'failure') . ' state=' . ($success ? 'updated' : 'rejected'));
    }

    public static function updateDiscovery(bool $verified, ?callable $testWriter = null): bool
    {
        return self::write('update_operation actor_uid=0 account=global action=update.discovery result='
            . ($verified ? 'success' : 'failure') . ' state=' . ($verified ? 'verified' : 'rejected'), $testWriter);
    }

    public static function updatePreview(bool $verified, ?callable $testWriter = null): bool
    {
        return self::write('update_operation actor_uid=0 account=global action=update.preview result='
            . ($verified ? 'success' : 'failure') . ' state=' . ($verified ? 'verified' : 'rejected'), $testWriter);
    }

    public static function updateApplyRequest(bool $queued, ?callable $testWriter = null): bool
    {
        return self::write('update_operation actor_uid=0 account=global action=update.apply result='
            . ($queued ? 'success' : 'failure') . ' state=' . ($queued ? 'queued' : 'rejected'), $testWriter);
    }

    public static function updateStatusReconciled(string $state, ?callable $testWriter = null): bool
    {
        if (!in_array($state, ['interrupted', 'recovery_required', 'succeeded', 'failed'], true)) {
            return false;
        }
        return self::write('update_operation actor_uid=0 account=global action=update.status.reconcile result=success state='
            . $state, $testWriter);
    }

    /** Records a bounded hook response or audit uncertainty without account data. */
    public static function accountHookEvent(string $action, string $state, ?callable $testWriter = null): bool
    {
        if (!in_array($action, ['auto_provision', 'account.remove.cleanup'], true)
            || !in_array($state, ['delivery_unconfirmed', 'outcome_unconfirmed', 'audit_unconfirmed',
                'broker_rejected', 'recovery_unavailable', 'recovery_completion_unconfirmed'], true)) {
            return false;
        }
        return self::write('account_hook actor_uid=0 account=global action=' . $action
            . ' result=' . ($state === 'broker_rejected' ? 'failure' : 'unknown') . ' state=' . $state, $testWriter);
    }

    private static function write(string $message, ?callable $testWriter = null): bool
    {
        if ($testWriter !== null) {
            try {
                return $testWriter('orm-whm', $message) === true;
            } catch (\Throwable) {
                return false;
            }
        }
        if (!function_exists('openlog') || !function_exists('syslog') || !function_exists('closelog')
            || !defined('LOG_PID') || !defined('LOG_AUTHPRIV') || !defined('LOG_NOTICE')) {
            return false;
        }
        $opened = @openlog('orm-whm', LOG_PID, LOG_AUTHPRIV);
        if ($opened === false) {
            return false;
        }
        try {
            return @syslog(LOG_NOTICE, $message);
        } finally {
            @closelog();
        }
    }
}
