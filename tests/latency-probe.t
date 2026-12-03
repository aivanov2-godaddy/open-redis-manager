use strict;
use warnings;
use Test::More;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use IO::Socket::UNIX;
use POSIX ();
use Socket qw(SOCK_STREAM);
use Time::HiRes qw(sleep);
use lib 'src';
use Orm::Broker::InstanceManager;

plan skip_all => 'bounded Unix-socket timer fixture requires Linux' if $^O ne 'linux';

my $base = tempdir('orm-latency-XXXXXX', TMPDIR => 1, CLEANUP => 1);
make_path("$base/ormtest");
my $socket = "$base/ormtest/redis.sock";
my $account = { name => 'ormtest', uid => 1001, gid => 1001 };
my $manager = bless { data_root => $base }, 'Orm::Broker::InstanceManager';

sub read_exact {
    my ($client, $length) = @_;
    my $buffer = '';
    while (length($buffer) < $length) {
        my $received = sysread($client, my $chunk, $length - length($buffer));
        return undef if !defined($received) || $received == 0;
        $buffer .= $chunk;
    }
    return $buffer;
}

sub probe_case {
    my ($backend, $reply, $auth_secret, $delay) = @_;
    my $listener = IO::Socket::UNIX->new(Type => SOCK_STREAM, Local => $socket, Listen => 1)
        or die "create latency socket fixture: $!";
    my $pid = fork();
    die 'fork latency socket fixture' if !defined($pid);
    if ($pid == 0) {
        $SIG{PIPE} = 'IGNORE';
        $SIG{ALRM} = sub { POSIX::_exit(8) };
        alarm(3);
        my $client = $listener->accept() or POSIX::_exit(2);
        if (defined($auth_secret)) {
            my $auth_request = Orm::Broker::InstanceManager::_redis_resp_command('AUTH', $auth_secret);
            my $seen_auth = read_exact($client, length($auth_request));
            POSIX::_exit(3) if !defined($seen_auth) || $seen_auth ne $auth_request;
            print {$client} "+OK\r\n" or POSIX::_exit(4);
        }
        my $ping_request = Orm::Broker::InstanceManager::_redis_resp_command('PING');
        my $seen_ping = read_exact($client, length($ping_request));
        POSIX::_exit(5) if !defined($seen_ping) || $seen_ping ne $ping_request;
        sleep($delay) if $delay;
        print {$client} $reply;
        alarm(0);
        close($client);
        POSIX::_exit(0);
    }
    my $result;
    {
        no warnings 'redefine';
        local *Orm::Broker::InstanceManager::_auth_secret_for_socket = sub { return (1, $auth_secret) };
        $result = $manager->_ping_latency_us($account, { backend => $backend, socket => $socket });
    }
    waitpid($pid, 0);
    my $exit_code = $? >> 8;
    close($listener);
    unlink($socket) or die "remove latency socket fixture: $!";
    return ($result, $exit_code);
}

my ($redis_us, $redis_server_exit) = probe_case('redis', "+PONG\r\n", undef, 0);
ok(defined($redis_us) && $redis_us >= 1 && $redis_us <= 250_000,
    'measure a bounded Redis Unix-socket PING round trip');
is($redis_server_exit, 0, 'Redis fixture received only the expected PING command');

my ($valkey_us, $valkey_server_exit) = probe_case('valkey', "+PONG\r\n", undef, 0);
ok(defined($valkey_us) && $valkey_us >= 1 && $valkey_us <= 250_000,
    'measure the same fixed PING on a Valkey-selected instance');
is($valkey_server_exit, 0, 'Valkey fixture received only the expected PING command');

my ($auth_us, $auth_server_exit) = probe_case('redis', "+PONG\r\n", 'fixture-only-secret', 0);
ok(defined($auth_us) && $auth_us >= 1 && $auth_us <= 250_000,
    'measure a local authenticated PING without exposing its secret');
is($auth_server_exit, 0, 'authenticated fixture received only AUTH followed by PING');

my ($bad_reply, $bad_server_exit) = probe_case('redis', "+WRONG\r\n", undef, 0);
ok(!defined($bad_reply), 'reject any response other than a complete PONG');
is($bad_server_exit, 0, 'malformed-response fixture completed');

my ($timed_out, $slow_server_exit) = probe_case('redis', "+PONG\r\n", undef, 0.35);
ok(!defined($timed_out), 'report a PING that exceeds the 250 ms deadline as unavailable');
is($slow_server_exit, 0, 'slow fixture completed without a lingering process');

ok(!defined($manager->_ping_latency_us($account, { backend => 'other', socket => $socket })),
    'reject a backend outside the fixed Redis/Valkey set before opening a socket');
ok(!defined($manager->_ping_latency_us($account, { backend => 'redis', socket => "$base/ormother/redis.sock" })),
    'reject a socket belonging to another account before opening it');

done_testing();
