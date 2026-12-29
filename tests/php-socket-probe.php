<?php
declare(strict_types=1);

require dirname(__DIR__) . '/scripts/lib/php-socket-probe.php';

final class ProbeFixture
{
    public bool $closed = false;
    public array $calls = [];

    public function __construct(private string $failure = '') {}

    public function connect(...$args): bool
    {
        $this->calls[] = ['connect', $args];
        if ($this->failure === 'connect') {
            throw new RuntimeException('private socket detail');
        }
        return true;
    }

    public function auth(string $password): bool
    {
        $this->calls[] = ['auth'];
        if ($this->failure === 'auth') {
            throw new RuntimeException('private credential');
        }
        return true;
    }

    public function ping(): string
    {
        $this->calls[] = ['ping'];
        return $this->failure === 'ping' ? 'unexpected' : '+PONG';
    }

    public function close(): void
    {
        $this->closed = true;
    }
}

$assert = static function (bool $ok, string $message): void {
    if (!$ok) {
        throw new RuntimeException($message);
    }
};
$assert(ormProbePhpSocket('/fixture.sock', null, false, static fn () => throw new RuntimeException())
    === 'extension_unavailable', 'Missing extension must not attempt a connection.');
foreach (['' => 'connected', 'connect' => 'connection_failed', 'auth' => 'authentication_failed',
    'ping' => 'ping_failed'] as $failure => $expected) {
    $fixture = new ProbeFixture($failure);
    ob_start();
    $result = ormProbePhpSocket('/fixture.sock', 'fixture-secret', true, static fn () => $fixture);
    $output = ob_get_clean();
    $assert($result === $expected && $output === '', 'Only fixed outcomes may escape the probe.');
    $assert($fixture->calls[0] === ['connect', ['/fixture.sock', 0, 1.0, null, 0, 1.0]],
        'Use bounded socket connection parameters.');
    $assert($fixture->closed === ($failure !== 'connect'), 'Close every established connection.');
    if ($failure === 'auth') {
        $assert(count($fixture->calls) === 2, 'Never ping after failed authentication.');
    }
}
echo "PHP socket probe checks passed.\n";
