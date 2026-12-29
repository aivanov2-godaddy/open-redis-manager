<?php
declare(strict_types=1);

/** Probe only the supplied socket with bounded connect/read timeouts. */
function ormProbePhpSocket(string $path, ?string $password, bool $available, callable $factory): string
{
    if (!$available) {
        return 'extension_unavailable';
    }
    $status = 'connection_failed';
    try {
        $redis = $factory();
        if (@$redis->connect($path, 0, 1.0, null, 0, 1.0)) {
            try {
                if ($password !== null) {
                    $status = 'authentication_failed';
                    if (!@$redis->auth($password)) {
                        return $status;
                    }
                }
                $status = 'ping_failed';
                $pong = @$redis->ping();
                $status = in_array($pong, [true, 'PONG', '+PONG'], true) ? 'connected' : 'ping_failed';
            } finally {
                try { @$redis->close(); } catch (Throwable) {}
            }
        }
    } catch (Throwable) {
        // Never return exception messages, socket paths or credentials.
    }
    return $status;
}
