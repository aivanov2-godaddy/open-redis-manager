#!/usr/local/cpanel/3rdparty/bin/php -q
<?php
declare(strict_types=1);

require_once '/usr/local/cpanel/3rdparty/orm/src/Orm/Cpanel/AccountRemoveHook.php';

const ORM_REMOVE_HOOK_MAX_EVENT_BYTES = 16384;
const ORM_REMOVE_HOOK_MAX_FRAME_BYTES = 4096;

function ormReadRemovalHookEvent(): ?string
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
        $remaining = ORM_REMOVE_HOOK_MAX_EVENT_BYTES + 1 - strlen($retained);
        if ($remaining > 0) {
            $retained .= substr($chunk, 0, $remaining);
        }
        if (strlen($chunk) > max(0, $remaining)) {
            $overflow = true;
        }
    }
    return $overflow || strlen($retained) > ORM_REMOVE_HOOK_MAX_EVENT_BYTES ? null : $retained;
}

function ormSendRemovalRequest(string $frame, string $username): string
{
    if (strlen($frame) > ORM_REMOVE_HOOK_MAX_FRAME_BYTES || !str_ends_with($frame, "\n")) {
        return 'delivery_unconfirmed';
    }
    $socket = @stream_socket_client('unix:///run/orm/broker.sock', $errorCode, $errorMessage, 1.0, STREAM_CLIENT_CONNECT);
    if (!is_resource($socket)) {
        return 'delivery_unconfirmed';
    }
    stream_set_timeout($socket, 90);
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
    while (!feof($socket) && strlen($response) <= ORM_REMOVE_HOOK_MAX_FRAME_BYTES) {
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
    if (strlen($response) > ORM_REMOVE_HOOK_MAX_FRAME_BYTES || !str_ends_with($response, "\n")) {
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
    if (($decoded['action'] ?? null) !== 'account.remove.cleanup' || ($decoded['username'] ?? null) !== $username) {
        return 'outcome_unconfirmed';
    }
    $hasAudit = array_key_exists('audit_logged', $decoded);
    if ($hasAudit && !is_bool($decoded['audit_logged'])) {
        return 'outcome_unconfirmed';
    }
    $fields = array_values(array_filter($keys, static fn ($key): bool => $key !== 'audit_logged'));
    $outcome = $decoded['outcome'] ?? null;
    $normalFields = $decoded['success']
        ? ['action', 'outcome', 'success', 'username', 'version']
        : ['action', 'error', 'outcome', 'success', 'username', 'version'];
    $failureFields = ['action', 'error', 'success', 'username', 'version'];
    $normal = $fields === $normalFields && in_array($outcome,
        $decoded['success'] ? ['removed', 'not_managed', 'already_clean']
            : ['removed', 'not_managed', 'already_clean', 'cleanup_pending'], true);
    $earlyFailure = !$decoded['success'] && $fields === $failureFields;
    $failureErrors = $earlyFailure ? ['operation_failed'] : ['account_still_present', 'identity_reused',
        'service_unavailable', 'operation_in_progress', 'manifest_unavailable', 'storage_unavailable', 'cleanup_pending'];
    if ((!$normal && !$earlyFailure) || (!$decoded['success']
        && !in_array($decoded['error'] ?? null, $failureErrors, true))) {
        return 'outcome_unconfirmed';
    }
    return ($decoded['audit_logged'] ?? null) === true
        ? ($decoded['success'] ? 'completed' : 'confirmed_failure') : 'audit_unconfirmed';
}

function ormReportRemovalHook(string $state): void
{
    try {
        $writer = '/usr/local/cpanel/3rdparty/orm/src/Orm/Security/WhmAuditEventWriter.php';
        if (is_file($writer)) {
            require_once $writer;
            if (\Orm\Security\WhmAuditEventWriter::accountHookEvent('account.remove.cleanup', $state)) {
                return;
            }
        }
    } catch (Throwable) {
        // A missing or malformed audit dependency must not break the post hook.
    }
    fwrite(STDERR, "ORM account-removal hook status could not be audited.\n");
}

// Account deletion is already committed at this post stage. Never make cleanup
// failure a reason to interrupt cPanel's removal flow.
try {
    $event = ormReadRemovalHookEvent();
    $request = $event === null ? null : \Orm\Cpanel\AccountRemoveHook::request($event);
    $frame = $request === null ? null : \Orm\Cpanel\AccountRemoveHook::brokerFrame($request);
    if ($frame !== null) {
        $queue = null;
        $ticket = null;
        try {
            require_once '/usr/local/cpanel/3rdparty/orm/src/Orm/Cpanel/HookRecoveryQueue.php';
            $queue = new \Orm\Cpanel\HookRecoveryQueue();
            $ticket = $queue->enqueue('account.remove.cleanup', $request['username']);
        } catch (Throwable) {
            // cPanel has already committed removal; still attempt the broker request.
        }
        if (!is_string($ticket)) {
            fwrite(STDERR, "ORM account-removal hook recovery record is unavailable.\n");
            ormReportRemovalHook('recovery_unavailable');
        }
        $status = ormSendRemovalRequest($frame, $request['username']);
        if ($status === 'completed' && is_string($ticket) && !$queue->complete($ticket)) {
            fwrite(STDERR, "ORM account-removal hook recovery record needs review.\n");
            ormReportRemovalHook('recovery_completion_unconfirmed');
        }
        if (!in_array($status, ['completed', 'confirmed_failure'], true)) {
            ormReportRemovalHook($status);
        }
    }
} catch (Throwable) {
    // Account removal has already committed; the hook cannot roll it back.
    fwrite(STDERR, "ORM account-removal hook could not complete.\n");
}
exit(0);
