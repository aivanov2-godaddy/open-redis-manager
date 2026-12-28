#!/usr/local/cpanel/3rdparty/bin/php -q
<?php
declare(strict_types=1);

require_once '/usr/local/cpanel/3rdparty/orm/src/Orm/Cpanel/AccountCreateHook.php';

const ORM_HOOK_MAX_EVENT_BYTES = 16384;
const ORM_HOOK_MAX_FRAME_BYTES = 4096;

/** Consume the complete event stream while retaining only the bounded prefix. */
function ormReadHookEvent(): ?string
{
    $retained = '';
    $overflow = false;
    while (!feof(STDIN)) {
        $chunk = fread(STDIN, 4096);
        if (!is_string($chunk) || $chunk === '') {
            if (!feof(STDIN)) {
                return null;
            }
            break;
        }
        $remaining = ORM_HOOK_MAX_EVENT_BYTES + 1 - strlen($retained);
        if ($remaining > 0) {
            $retained .= substr($chunk, 0, $remaining);
        }
        if (strlen($chunk) > max(0, $remaining)) {
            $overflow = true;
        }
    }
    return $overflow || strlen($retained) > ORM_HOOK_MAX_EVENT_BYTES ? null : $retained;
}

function ormSendAutoProvision(string $frame, string $username): string
{
    if (strlen($frame) > ORM_HOOK_MAX_FRAME_BYTES || !str_ends_with($frame, "\n")) {
        return 'delivery_unconfirmed';
    }
    $socket = @stream_socket_client('unix:///run/orm/broker.sock', $errorCode, $errorMessage, 1.0, STREAM_CLIENT_CONNECT);
    if (!is_resource($socket)) {
        return 'delivery_unconfirmed';
    }
    stream_set_timeout($socket, 2);
    $offset = 0;
    while ($offset < strlen($frame)) {
        $written = @fwrite($socket, substr($frame, $offset));
        if (!is_int($written) || $written < 1) {
            fclose($socket);
            return 'delivery_unconfirmed';
        }
        $offset += $written;
    }
    @fflush($socket);
    if (!@stream_socket_shutdown($socket, STREAM_SHUT_WR)) {
        fclose($socket);
        return 'delivery_unconfirmed';
    }
    $response = '';
    while (!feof($socket) && strlen($response) <= ORM_HOOK_MAX_FRAME_BYTES) {
        $chunk = @fread($socket, 1024);
        if (!is_string($chunk) || $chunk === '') {
            break;
        }
        $response .= $chunk;
        if (str_contains($response, "\n")) {
            break;
        }
    }
    fclose($socket);
    if (strlen($response) > ORM_HOOK_MAX_FRAME_BYTES || !str_ends_with($response, "\n")) {
        return 'delivery_unconfirmed';
    }
    try {
        $decoded = json_decode($response, true, 8, JSON_THROW_ON_ERROR);
    } catch (Throwable) {
        return 'delivery_unconfirmed';
    }
    if (!is_array($decoded) || ($decoded['version'] ?? null) !== 1 || !is_bool($decoded['success'] ?? null)) {
        return 'delivery_unconfirmed';
    }
    $keys = array_keys($decoded);
    sort($keys);
    if ($decoded['success'] === false && $keys === ['error', 'success', 'version']
        && in_array($decoded['error'], ['rate_limited', 'not_authorized'], true)) {
        return 'broker_rejected';
    }
    if (($decoded['action'] ?? null) !== 'auto_provision' || ($decoded['username'] ?? null) !== $username) {
        return 'outcome_unconfirmed';
    }
    $hasAudit = array_key_exists('audit_logged', $decoded);
    if ($hasAudit && !is_bool($decoded['audit_logged'])) {
        return 'outcome_unconfirmed';
    }
    $fields = array_values(array_filter($keys, static fn ($key): bool => $key !== 'audit_logged'));
    $outcome = $decoded['outcome'] ?? null;
    $normalFields = $decoded['success']
        ? ['action', 'outcome', 'state', 'success', 'username', 'version']
        : ['action', 'error', 'outcome', 'state', 'success', 'username', 'version'];
    $failureFields = ['action', 'error', 'success', 'username', 'version'];
    $normal = $fields === $normalFields
        && in_array($decoded['state'], ['not_configured', 'stopped', 'starting', 'running', 'stopping', 'failed', 'unavailable'], true)
        && ($decoded['success'] ? in_array($outcome, ['disabled', 'already_present', 'provisioned'], true) : $outcome === 'failed');
    $earlyFailure = !$decoded['success'] && $fields === $failureFields;
    $failureErrors = $earlyFailure ? ['account_unavailable', 'operation_failed']
        : ['account_unavailable', 'operation_failed', 'provider_policy_denied', 'provider_policy_unavailable', 'backend_policy_required',
            'backend_unavailable', 'backend_auto_unsupported', 'backend_auto_unknown', 'backend_auto_missing',
            'backend_auto_incomplete', 'backend_auto_ambiguous', 'storage_unavailable', 'service_failed', 'instance_unavailable'];
    if ((!$normal && !$earlyFailure) || (!$decoded['success']
        && !in_array($decoded['error'] ?? null, $failureErrors, true))) {
        return 'outcome_unconfirmed';
    }
    return ($decoded['audit_logged'] ?? null) === true
        ? ($decoded['success'] ? 'completed' : 'confirmed_failure') : 'audit_unconfirmed';
}

function ormReportAutoProvisionHook(string $state): void
{
    try {
        $writer = '/usr/local/cpanel/3rdparty/orm/src/Orm/Security/WhmAuditEventWriter.php';
        if (is_file($writer)) {
            require_once $writer;
            if (\Orm\Security\WhmAuditEventWriter::accountHookEvent('auto_provision', $state)) {
                return;
            }
        }
    } catch (Throwable) {
        // A missing or malformed audit dependency must not break the post hook.
    }
    fwrite(STDERR, "ORM account-create hook status could not be audited.\n");
}

// Account creation must never fail because optional cache provisioning did.
try {
    $event = ormReadHookEvent();
    $request = $event === null ? null : \Orm\Cpanel\AccountCreateHook::request($event);
    $frame = $request === null ? null : \Orm\Cpanel\AccountCreateHook::brokerFrame($request);
    if ($frame !== null) {
        $queue = null;
        $ticket = null;
        try {
            require_once '/usr/local/cpanel/3rdparty/orm/src/Orm/Cpanel/HookRecoveryQueue.php';
            $queue = new \Orm\Cpanel\HookRecoveryQueue();
            $ticket = $queue->enqueue('auto_provision', $request['username']);
        } catch (Throwable) {
            // Provisioning remains best-effort if protected recovery storage is unavailable.
        }
        if (!is_string($ticket)) {
            fwrite(STDERR, "ORM account-create hook recovery record is unavailable.\n");
            ormReportAutoProvisionHook('recovery_unavailable');
        }
        $status = ormSendAutoProvision($frame, $request['username']);
        if ($status === 'completed' && is_string($ticket) && !$queue->complete($ticket)) {
            fwrite(STDERR, "ORM account-create hook recovery record needs review.\n");
            ormReportAutoProvisionHook('recovery_completion_unconfirmed');
        }
        if (!in_array($status, ['completed', 'confirmed_failure'], true)) {
            ormReportAutoProvisionHook($status);
        }
    }
} catch (Throwable) {
    // Account creation has already committed; the hook cannot roll it back.
    fwrite(STDERR, "ORM account-create hook could not complete.\n");
}
exit(0);
