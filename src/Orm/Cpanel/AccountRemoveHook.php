<?php
declare(strict_types=1);

namespace Orm\Cpanel;

/** Parses the verified cPanel Whostmgr::Accounts::Remove post-hook envelope. */
final class AccountRemoveHook
{
    private const MAX_EVENT_BYTES = 16384;

    /** @return array{username:string}|null */
    public static function request(mixed $input): ?array
    {
        if (!is_string($input) || $input === '' || strlen($input) > self::MAX_EVENT_BYTES) {
            return null;
        }
        try {
            $event = json_decode($input, true, 8, JSON_THROW_ON_ERROR);
        } catch (\Throwable) {
            return null;
        }
        $context = is_array($event) ? ($event['context'] ?? null) : null;
        $data = is_array($event) ? ($event['data'] ?? null) : null;
        if (!is_array($context) || ($context['category'] ?? null) !== 'Whostmgr'
            || ($context['event'] ?? null) !== 'Accounts::Remove'
            || ($context['point'] ?? null) !== 'main' || ($context['stage'] ?? null) !== 'post'
            || !is_array($data)) {
            return null;
        }
        $username = $data['user'] ?? null;
        if (!is_string($username) || preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $username) !== 1) {
            return null;
        }
        return ['username' => $username];
    }

    /** @param array{username:string} $request */
    public static function brokerFrame(array $request): ?string
    {
        if (!is_string($request['username'] ?? null)
            || preg_match('/\A[a-zA-Z0-9_-]{1,16}\z/', $request['username']) !== 1) {
            return null;
        }
        try {
            return json_encode([
                'operation' => 'fleet.account_removed',
                'username' => $request['username'],
                'version' => 1,
            ], JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR) . "\n";
        } catch (\Throwable) {
            return null;
        }
    }
}
