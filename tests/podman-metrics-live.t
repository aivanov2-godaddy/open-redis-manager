use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use lib 'src';
use Orm::Broker::PodmanMetricsCollector;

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

done_testing();

{
    package OrmLiveMetricsTestResolver;
    sub resolve_name {
        my ($self, $username) = @_;
        return undef if !defined($username) || $username ne $self->{name};
        return { name => $username, uid => $self->{uid}, gid => $self->{gid} };
    }
}
