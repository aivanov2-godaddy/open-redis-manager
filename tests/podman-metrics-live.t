use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use IO::Socket::UNIX;
use JSON::PP ();
use lib 'src';
use Orm::Broker::PodmanMetricsCollector;
use Socket qw(SOCK_STREAM);

if ($^O ne 'linux') {
    plan skip_all => 'live Redis-compatible Unix-socket probes require Linux';
}

my $backend = $ENV{ORM_LIVE_METRICS_BACKEND};
my $home = $ENV{ORM_LIVE_METRICS_HOME};
my $container = $ENV{ORM_LIVE_METRICS_CONTAINER};
my $account = $ENV{ORM_LIVE_METRICS_ACCOUNT} // 'ormtest';
if (!defined($backend) || !defined($home) || !defined($container)) {
    plan skip_all => 'set the live metrics environment to run the service integration probe';
}

die "invalid live metrics account name\n" if $account !~ /\A[a-zA-Z0-9_-]{1,16}\z/;
my $container_pattern = $backend eq 'redis'
    ? qr/\Aea-redis[0-9]{2,4}\.\Q$account\E\.[0-9]{2,3}\z/
    : $backend eq 'valkey'
        ? qr/\Aea-valkey[0-9]{2,4}\.\Q$account\E\.[0-9]{2,3}\z/
        : undef;
die "invalid live metrics backend\n" if !defined($container_pattern);
die "invalid live metrics container name\n" if $container !~ $container_pattern;
die "invalid live metrics home path\n" if $home !~ m{\A/[^\0]*\z};

my $uid = $<;
my $gid = $(;
$gid =~ s/ .*//;
my $account_root = tempdir('orm-live-metrics-users-XXXXXX', TMPDIR => 1, CLEANUP => 1);
my $state_dir = tempdir('orm-live-metrics-state-XXXXXX', TMPDIR => 1, CLEANUP => 1);
chmod 0700, $account_root, $state_dir;

my $socket_name = $backend eq 'redis' ? 'redis.sock' : 'valkey.sock';
my $socket_path = "$home/ea-podman.d/$container/$socket_name";
ok(-S $socket_path, 'the real service exposes the expected Unix socket');

my $resolver = bless { name => $account, uid => $uid, gid => $gid }, 'OrmLiveMetricsTestResolver';
my $collector = Orm::Broker::PodmanMetricsCollector->new(
    account_root => $account_root,
    snapshot_path => "$state_dir/summary.json",
    resolver => $resolver,
    expected_owner_uid => $uid,
    expected_owner_gid => $gid,
    read_names => sub { return ($account) },
    lookup_home => sub { return $home },
);
my $snapshot = $collector->collect();
my $other_backend = $backend eq 'redis' ? 'valkey' : 'redis';

ok($snapshot->{success}, 'produce a successful bounded snapshot');
ok($snapshot->{scan_complete} && !$snapshot->{partial}, 'complete the live one-account probe');
is($snapshot->{discovered_count}, 1, 'discover exactly the configured test instance');
is($snapshot->{reachable_count}, 1, 'connect to the live service and parse its INFO response');
is($snapshot->{unmeasured_count}, 0, 'measure the live service without an unverified path');
is($snapshot->{backend_counts}->{$backend}, 1, 'attribute the live instance to its configured backend');
is($snapshot->{backend_counts}->{$other_backend}, 0, 'do not attribute it to the other backend');
ok($snapshot->{metrics}->{memory_used_bytes} > 0, 'accept the service memory metric without exposing its value');
ok($snapshot->{counter_window}->{status} eq 'unknown', 'keep the first live counter window unknown');

sleep 1;
for (1 .. 20) {
    my $socket = IO::Socket::UNIX->new(Type => SOCK_STREAM, Peer => $socket_path)
        or die "could not open the isolated live service socket\n";
    my $request = "*1\r\n\$4\r\nPING\r\n";
    my $written = syswrite($socket, $request, length($request));
    if (!defined($written) || $written != length($request)) {
        close($socket);
        die "could not submit fixed keyless service probe\n";
    }
    my $reply = '';
    while (length($reply) < 7) {
        my $read = sysread($socket, my $chunk, 7 - length($reply));
        if (!defined($read) || !$read) {
            close($socket);
            die "the isolated live service did not complete its fixed PING response\n";
        }
        $reply .= $chunk;
    }
    close($socket);
    die "the isolated live service returned an unexpected fixed PING response\n" if $reply ne "+PONG\r\n";
}
pass('generate keyless command-counter traffic without reading or writing keys');

my $measured = $collector->collect();
ok($measured->{success} && $measured->{scan_complete} && !$measured->{partial},
    'produce a second complete live snapshot');
is($measured->{counter_window}->{status}, 'measured', 'measure counters only after two complete samples');
is($measured->{counter_window}->{process_count}, 1, 'match exactly the isolated service process');
ok($measured->{counter_window}->{window_seconds} >= 1
    && $measured->{counter_window}->{max_operations_per_second} > 0,
    'derive a bounded nonzero operation rate from live service counters');

my $payload = JSON::PP->new->canonical(1)->encode($measured);
unlike($payload, qr/\Q$account\E|\Q$container\E|\Q$home\E|\Q$socket_path\E/,
    'keep account, container, home, and socket identifiers out of the report input');
my $php_status;
{
    local $SIG{PIPE} = 'IGNORE';
    open(my $report_runner, '|-', 'php', 'tests/whm-security-report-podman-live.php')
        or die "PHP CLI is required for the live report integration\n";
    binmode($report_runner);
    print {$report_runner} $payload or die "could not pass the anonymous live snapshot to the report check\n";
    close($report_runner);
    $php_status = $? >> 8;
}
is($php_status, 0, 'build a complete report-only WHM finding from the live collector snapshot');

done_testing();

{
    package OrmLiveMetricsTestResolver;
    sub resolve_name {
        my ($self, $username) = @_;
        return undef if !defined($username) || $username ne $self->{name};
        return { name => $username, uid => $self->{uid}, gid => $self->{gid} };
    }
}
