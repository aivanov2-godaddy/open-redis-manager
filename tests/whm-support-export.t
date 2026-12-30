use strict;
use warnings;
use Test::More;
use JSON::PP ();
use lib 'src';
use Orm::Broker::Protocol qw(parse_request);
use Orm::Broker::Handler;
use Orm::Broker::FleetInventory;
use Orm::Broker::Server;

{
    package Local::SupportResolver;
    sub new { return bless {}, shift; }
    sub resolve_name {
        my ($self, $name) = @_;
        return undef if $name ne 'ormfixture';
        return { name => $name, uid => 1001, gid => 1001 };
    }
}
{
    package Local::SupportManager;
    sub new { return bless $_[1], $_[0]; }
    sub status { return $_[0]->{status}; }
    sub backend { return $_[0]->{backend}; }
    sub fleet_usage { return $_[0]->{usage}; }
    sub read_diagnostics { ++$_[0]->{diagnostic_calls}; return $_[0]->{diagnostics}; }
}

my $now = 1_798_000_000;
my $frame = "{\"operation\":\"fleet.support_export\",\"username\":\"ormfixture\",\"version\":1}\n";
is(parse_request($frame)->{username}, 'ormfixture', 'accept only canonical support-export request');
ok(!parse_request("{\"operation\":\"fleet.support_export\",\"username\":\"../root\",\"version\":1}\n"),
    'reject a path-shaped account before broker handling');
ok(!parse_request("{\"operation\":\"fleet.support_export\",\"username\":\"ormfixture\",\"version\":1,\"debug\":true}\n"),
    'reject extra fields before broker handling');

my $status = {
    success => JSON::PP::true, state => 'running', preset => 'generic',
    config => { memory_mib => 32, maxmemory_policy => 'allkeys-lru', maxclients => 100, timeout => 0 },
    auth_password => 'must-not-leak', version => 1,
};
my $usage = {
    state => 'fresh', generation => 'verified', connected_clients => 3, client_limit => 100,
    memory_limit_bytes => 33_554_432, memory_used_bytes => 1024, sampled_at => $now - 30,
};
my $diagnostics = {
    success => JSON::PP::true, state => 'running', version => 1,
    diagnostics => {
        backend => 'redis', server_version => '7.2.1', blocked_clients => 0,
        commands_per_second => 5, connected_clients => 3, database_keys => 12,
        evicted_keys => 0, expired_keys => 2, keyspace_hits => 10, keyspace_misses => 1,
        maxclients => 100, maxmemory_bytes => 33_554_432, memory_peak_bytes => 2048,
        memory_used_bytes => 1024, uptime_seconds => 3600,
    },
};
my $manager = Local::SupportManager->new({
    status => $status, backend => 'redis', usage => $usage,
    diagnostics => $diagnostics, diagnostic_calls => 0,
});
my @audit;
my $fleet = Orm::Broker::FleetInventory->new(
    resolver => Local::SupportResolver->new(), instance_manager => $manager,
    audit => sub { push @audit, [@_]; return 1; }, clock => sub { return $now; },
);
my $success = $fleet->support_export('ormfixture');
open my $fixture_file, '<', 'tests/fixtures/whm-support-export.json' or die "Cannot read support fixture: $!";
local $/;
my $fixture_json = <$fixture_file>;
close $fixture_file;
is_deeply(JSON::PP->new->decode($fixture_json), $success,
    'the broker source matches the cross-language PHP contract fixture');
ok($success->{success} && $success->{audit_logged}, 'return a verified and audited support source');
is($success->{status_coverage}, 'verified', 'mark validated status coverage');
is($success->{diagnostics_coverage}, 'fresh', 'mark successful fixed probes fresh');
is($success->{diagnostics_captured_at}, $now, 'bind diagnostics to a capture time');
is($success->{usage}->{sampled_at}, $now - 30, 'retain the root-owned sample time');
is($success->{configuration}->{memory_mib}, 32, 'include bounded manifest configuration');
ok(!exists($success->{auth_password}) && index(JSON::PP->new->encode($success), 'must-not-leak') < 0,
    'never forward unrecognized status secrets');
is_deeply($audit[-1], [0, 'ormfixture', 'diagnostics.export', 'success', 'running'],
    'audit metadata only for the selected account');

for my $generation ('changed', 'unknown', 'legacy', 'invalid-token') {
    local $manager->{usage} = { %{$usage}, keyspace_hits => 12, keyspace_misses => 1 };
    if ($generation eq 'legacy') {
        delete $manager->{usage}->{generation};
    } else {
        $manager->{usage}->{generation} = $generation;
    }
    my $source = $fleet->support_export('ormfixture');
    my $valid = $generation ne 'invalid-token';
    is_deeply($source->{usage}, {
        client_limit => $valid ? 100 : undef, memory_limit_bytes => $valid ? 33_554_432 : undef,
        connected_clients => undef, memory_used_bytes => undef, sampled_at => undef, state => 'unknown',
    }, "withhold snapshot values and counters for $generation generation");
    is($source->{diagnostics_coverage}, 'fresh', 'retain independent live evidence');
    is_deeply($audit[-1], [0, 'ormfixture', 'diagnostics.export', 'partial', 'running'],
        "audit partial coverage for $generation generation");
}
{
    local $manager->{usage} = { %{$usage}, sampled_at => $now - 900 };
    is($fleet->support_export('ormfixture')->{usage}->{state}, 'fresh', 'accept a verified sample at 15 minutes');
    is($audit[-1]->[3], 'success', 'audit complete coverage at the freshness boundary');
    $manager->{usage}->{sampled_at}--;
    is($fleet->support_export('ormfixture')->{usage}->{state}, 'stale', 'downgrade a sample that expired during probes');
    is($audit[-1]->[3], 'partial', 'audit partial coverage when the verified sample expired');
}

my $denied = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $frame, 1001, undef, undef, $fleet,
));
is($denied->{error}, 'not_authorized', 'deny a non-root broker peer');
is_deeply($audit[-1], [1001, 'ormfixture', 'diagnostics.export', 'not_authorized', 'unavailable'],
    'audit the non-root denial without report content');
my $allowed = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $frame, 0, undef, undef, $fleet,
));
ok($allowed->{success} && $allowed->{username} eq 'ormfixture',
    'route an authenticated root request to the selected account');

$manager->{status} = { %{$status}, state => 'stopped' };
$manager->{usage} = { %{$usage}, state => 'stale' };
my $before_calls = $manager->{diagnostic_calls};
my $stopped = $fleet->support_export('ormfixture');
is($stopped->{state}, 'stopped', 'report a stopped managed service');
is($stopped->{diagnostics_coverage}, 'not_running', 'mark live diagnostics unavailable while stopped');
is($stopped->{usage}->{state}, 'stale', 'retain stale snapshot coverage');
is($manager->{diagnostic_calls}, $before_calls, 'do not query a stopped Redis service');

$manager->{status} = { success => JSON::PP::false, error => 'private-service-error', version => 1 };
$manager->{usage} = { %{$usage}, state => 'unknown', connected_clients => undef,
    memory_used_bytes => undef, sampled_at => undef };
my $unavailable = $fleet->support_export('ormfixture');
is($unavailable->{status_coverage}, 'unavailable', 'keep unavailable status explicit');
is($unavailable->{state}, 'unavailable', 'do not invent a service state');
ok(!defined($unavailable->{configuration}) && !defined($unavailable->{diagnostics}),
    'omit unverifiable configuration and live diagnostics');
ok(index(JSON::PP->new->encode($unavailable), 'private-service-error') < 0,
    'do not forward raw service errors');

$manager->{status} = $status;
$manager->{usage} = $usage;
$manager->{diagnostics} = { %{$diagnostics}, diagnostics => {
    %{$diagnostics->{diagnostics}}, raw_socket => '/private/path',
} };
my $invalid_diagnostics = $fleet->support_export('ormfixture');
is($invalid_diagnostics->{diagnostics_coverage}, 'unavailable',
    'reject a diagnostic result with an extra field');
ok(index(JSON::PP->new->encode($invalid_diagnostics), '/private/path') < 0,
    'never include raw paths from invalid diagnostics');

$manager->{diagnostics} = $diagnostics;
$manager->{usage} = { %{$usage}, account_home => '/private/path' };
my $invalid_usage = $fleet->support_export('ormfixture');
is($invalid_usage->{usage}->{state}, 'unknown', 'reject a snapshot with an extra field');
ok(index(JSON::PP->new->encode($invalid_usage), '/private/path') < 0,
    'never include raw paths from invalid snapshots');

is($fleet->support_export('otherfixture')->{error}, 'account_unavailable',
    'reject an account that the cPanel resolver cannot verify');
$manager->{status} = { success => JSON::PP::true, state => 'not_configured', version => 1 };
is($fleet->support_export('ormfixture')->{error}, 'not_configured',
    'reject an account without a managed direct instance');
$manager->{status} = $status;
$manager->{backend} = undef;
is($fleet->support_export('ormfixture')->{error}, 'instance_unavailable',
    'reject an unverified managed-instance manifest');

my $bucket = Orm::Broker::Server::_rate_bucket_for(parse_request($frame), 10);
is($bucket, 'fleet.support_export:ormfixture', 'scope the report rate bucket to one account');
my %rates;
ok(Orm::Broker::Server::_rate_allowed(\%rates, 0, 100, 1, 1, 10, $bucket),
    'admit the first root report request');
ok(!Orm::Broker::Server::_rate_allowed(\%rates, 0, 101, 1, 1, 10, $bucket),
    'reject a repeated root report within ten seconds');
ok(Orm::Broker::Server::_rate_allowed(\%rates, 0, 110, 1, 1, 10, $bucket),
    'admit a new request after the rate window');

my $counted_usage = { %{$usage}, keyspace_hits => 90, keyspace_misses => 10 };
ok(Orm::Broker::FleetInventory::_valid_fleet_usage($counted_usage),
    'accept paired bounded hit counters from a protected snapshot');
delete $counted_usage->{keyspace_misses};
ok(!Orm::Broker::FleetInventory::_valid_fleet_usage($counted_usage), 'reject an incomplete counter pair');
$counted_usage->{keyspace_misses} = -1;
ok(!Orm::Broker::FleetInventory::_valid_fleet_usage($counted_usage), 'reject a negative counter');
$counted_usage->{keyspace_misses} = 0;
$counted_usage->{state} = 'unknown';
ok(!Orm::Broker::FleetInventory::_valid_fleet_usage($counted_usage), 'reject counters on an unknown sample');

done_testing();
