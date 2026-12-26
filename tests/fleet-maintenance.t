use strict;
use warnings;
use Test::More;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use JSON::PP ();
use lib 'src';
use Orm::Broker::FleetInventory;
use Orm::Broker::Handler;
use Orm::Broker::InstanceManager;
use Orm::Broker::Protocol qw(parse_request);
use Orm::Broker::Server;

plan skip_all => 'fleet inventory ownership tests require Linux permissions' if $^O ne 'linux';

{
    package Local::MaintenanceResolver;
    sub new { bless {}, $_[0] }
    sub resolve_account {
        my ($self, $uid) = @_;
        my $number = $uid - 10000;
        return undef if $number < 1 || $number > 18;
        my $name = sprintf('acct%02d', $number);
        $name = 'reused' if $number == 17;
        return { name => $name, uid => $uid, gid => 1000, owner => 'root' };
    }

    package Local::MaintenanceRows;
    our @BATCHES;
    sub new { bless {}, $_[0] }
    sub maintenance_rows {
        my ($self, $accounts) = @_;
        push @BATCHES, [map { $_->{name} } @{$accounts}];
        return [map {
            my $name = $_->{name};
            my ($finding, $state, $coverage, $backend) =
                $name eq 'acct01' ? ('service_stopped', 'stopped', 'unknown', 'redis') :
                $name eq 'acct02' ? ('metrics_stale', 'running', 'stale', 'valkey') :
                $name eq 'acct03' ? ('manifest_unavailable', 'unavailable', 'unknown', 'unknown') :
                ('service_running', 'running', 'fresh', 'redis');
            { username => $name, backend => $backend, state => $state,
                metrics_coverage => $coverage, finding => $finding }
        } @{$accounts}];
    }

    package Local::MaintenanceInstanceManager;
    our @ISA = ('Orm::Broker::InstanceManager');
    our @BATCHES;
    our @METRICS_CALLS;
    our $TIMEOUT = 0;
    sub _read_maintenance_manifest {
        my ($self, $account) = @_;
        return undef if $account->{name} eq 'acct03';
        return { backend => 'redis' };
    }
    sub _read_manifest { die 'general manifest reader may read AUTH config'; }
    sub _fleet_systemctl_states {
        my ($self, $names) = @_;
        push @BATCHES, [@{$names}];
        return undef if $TIMEOUT;
        return { map { $_ => ($_ eq 'acct01' ? 'inactive' : 'active') }
            grep { $_ ne 'acct05' } @{$names} };
    }
    sub _read_metrics_snapshot {
        my ($self, $account, $preserve_expired) = @_;
        push @METRICS_CALLS, [$account->{name}, $preserve_expired];
        return { sampled_at => time - 901 } if $account->{name} eq 'acct02';
        return { sampled_at => time - 60 } if $account->{name} eq 'acct04';
        return undef;
    }
    sub recovery_health_check { die 'live Redis probe must not run'; }
}

my $root = tempdir(CLEANUP => 1);
make_path("$root/acct$_", { mode => 0700 }) for map { sprintf('%02d', $_) } 1 .. 17;
symlink("$root/acct01", "$root/link01") or die 'cannot create isolated symlink fixture';
my @candidates = ((map { sprintf('acct%02d', $_) } 1 .. 18), 'link01', 'bad.name');
my @audit;
my $clock = 1000;
my $next_id = 1;
my $inventory = Orm::Broker::FleetInventory->new(
    instance_root => $root, expected_owner_uid => $<,
    resolver => Local::MaintenanceResolver->new(),
    instance_manager => Local::MaintenanceRows->new(),
    read_names => sub { @candidates },
    lookup_name => sub {
        my ($name) = @_;
        return undef if $name !~ /\Aacct([0-9]{2})\z/;
        return { uid => 10000 + $1 };
    },
    maintenance_clock => sub { $clock },
    maintenance_id => sub { sprintf('%032x', $next_id++) },
    audit => sub { push @audit, [@_]; 1 },
);

my $start = $inventory->maintenance_start();
ok($start->{success}, 'start returns a verified bounded page');
is($start->{total}, 20, 'total includes malformed inventory candidates');
is($start->{scanned}, 17, 'first page processes at most 16 names plus malformed candidate');
is($start->{remaining}, 3, 'remaining names require a separate request');
is($start->{coverage}, 'partial', 'unfinished scan is partial');
is(scalar @{$start->{entries}}, 16, 'response rows have a hard page cap');
is($start->{counts}->{identity_unavailable}, 1, 'malformed candidate counted without disclosure');
is($start->{counts}->{metrics_stale}, 1, 'stale snapshot is distinct from running');
is($start->{counts}->{manifest_unavailable}, 1, 'manifest uncertainty is counted');
is($start->{counts}->{service_running}, 13, 'running observation is not labelled healthy');
unlike(JSON::PP->new->encode($start), qr/bad\.name/, 'invalid candidate name is never emitted');
is_deeply($audit[0], [0, 'global', 'maintenance.scan', 'started', 'unavailable'],
    'start audit has fixed metadata and no account name');
is(scalar @Local::MaintenanceRows::BATCHES, 1, 'one manager call per page');
is(scalar @{$Local::MaintenanceRows::BATCHES[0]}, 16, 'manager batch is capped');
my $lost_start = $inventory->maintenance_start();
is_deeply($lost_start, $start, 'retrying a lost Start replays the first page');
is(scalar @Local::MaintenanceRows::BATCHES, 1, 'replayed Start does not rescan accounts');

my $wrong = $inventory->maintenance_next('f' x 32, $start->{scanned});
is($wrong->{error}, 'job_unavailable', 'another job ID cannot advance this scan');
my $future = $inventory->maintenance_next($start->{job_id}, $start->{scanned} + 1);
is($future->{error}, 'invalid_request', 'future cursor cannot advance the scan');
unlike(JSON::PP->new->encode($future), qr/acct0[1-9]/,
    'a rejected cursor discloses no candidate rows');
my $end = $inventory->maintenance_next($start->{job_id}, $start->{scanned});
is($end->{scanned}, 20, 'second page finishes the bounded inventory');
is($end->{counts}->{identity_unavailable}, 4, 'reused, missing, and symlinked accounts remain unknown');
is_deeply($end->{entries}, [], 'unverified identities do not appear in account rows');
unlike(JSON::PP->new->encode($end), qr/link01/, 'symlink candidate name is never emitted');
is($end->{coverage}, 'partial', 'completed scan with evidence gaps remains partial');
is_deeply($audit[-1], [0, 'global', 'maintenance.scan', 'partial', 'unavailable'],
    'completion audit contains only fixed outcome');
my $completed_audits = scalar @audit;
is_deeply($inventory->maintenance_next($start->{job_id}, $start->{scanned}), $end,
    'retrying a lost final page returns the exact page');
is(scalar @audit, $completed_audits, 'final-page replay does not repeat the audit');
is($inventory->maintenance_next($start->{job_id}, 0)->{error}, 'invalid_request',
    'stale cursor cannot skip to a later page');

my $restart = $inventory->maintenance_start();
isnt($restart->{job_id}, $start->{job_id}, 'finished scan yields a fresh job');
my $resumed = $inventory->maintenance_start();
is_deeply($resumed, $restart, 'concurrent first-page Start replays without advancement');
my $cancel = $inventory->maintenance_cancel($restart->{job_id});
ok($cancel->{cancelled}, 'cancel clears only the in-memory job');
is($inventory->maintenance_next($restart->{job_id}, $restart->{scanned})->{error}, 'job_unavailable',
    'cancelled job cannot be reused');

my $expiring = $inventory->maintenance_start();
$clock += 3601;
is($inventory->maintenance_next($expiring->{job_id}, $expiring->{scanned})->{error}, 'job_expired',
    'expired job fails closed');
$clock = 1000;
my $changing = $inventory->maintenance_start();
make_path("$root/new_candidate", { mode => 0700 });
is($inventory->maintenance_next($changing->{job_id}, 0)->{error}, 'inventory_changed',
    'changed protected inventory invalidates the job');
my $changing_start = $inventory->maintenance_start();
make_path("$root/another_candidate", { mode => 0700 });
is($inventory->maintenance_start()->{error}, 'inventory_changed',
    'cached Start page is not replayed after inventory fingerprint changes');

my $advance_id = 100;
my $many = Orm::Broker::FleetInventory->new(
    instance_root => $root, expected_owner_uid => $<,
    read_names => sub { map { sprintf('missing%02d', $_) } 1 .. 33 },
    maintenance_id => sub { sprintf('%032x', $advance_id++) },
    audit => sub { 1 },
);
my $first_many = $many->maintenance_start();
my $second_many = $many->maintenance_next($first_many->{job_id}, $first_many->{scanned});
is($second_many->{scanned}, 32, 'second page advances the job only with its cursor');
my $fresh_many = $many->maintenance_start();
isnt($fresh_many->{job_id}, $first_many->{job_id},
    'Start after another page begins a fresh scan rather than skipping earlier rows');
is($fresh_many->{scanned}, 16, 'fresh scan begins at its first page');
is($many->maintenance_next($first_many->{job_id}, $first_many->{scanned})->{error},
    'job_unavailable', 'old job cannot advance after a fresh Start');

my $complete = Orm::Broker::FleetInventory->new(
    instance_root => $root, expected_owner_uid => $<,
    resolver => Local::MaintenanceResolver->new(),
    instance_manager => Local::MaintenanceRows->new(),
    read_names => sub { 'acct01' },
    lookup_name => sub { { uid => 10001 } },
    maintenance_id => sub { 'a' x 32 },
    audit => sub { 1 },
)->maintenance_start();
is($complete->{coverage}, 'complete', 'all verified candidates produce complete metadata coverage');

my $duplicate = Orm::Broker::FleetInventory->new(
    instance_root => $root, expected_owner_uid => $<,
    read_names => sub { 'acct01', 'acct01' },
    audit => sub { 1 },
)->maintenance_start();
is($duplicate->{error}, 'inventory_unavailable', 'duplicate inventory candidate fails closed');
my $audit_failed = Orm::Broker::FleetInventory->new(
    instance_root => $root, expected_owner_uid => $<,
    read_names => sub { 'acct01' },
    maintenance_id => sub { 'b' x 32 },
    audit => sub { 0 },
)->maintenance_start();
is($audit_failed->{error}, 'audit_unavailable', 'unrecorded scan cannot return account rows');

my $metadata_root = tempdir(CLEANUP => 1);
my $owner_group = (stat($metadata_root))[5];
make_path("$metadata_root/acct01", { mode => 0700 });
make_path("$metadata_root/acct02", { mode => 0700 });
my $manifest_path = "$metadata_root/acct01/manifest.json";
open(my $manifest_file, '>', $manifest_path) or die 'cannot write isolated manifest fixture';
print {$manifest_file} JSON::PP->new->canonical->encode({
    backend => 'redis', config => "$metadata_root/acct01/redis.conf",
    data => "$metadata_root-data/acct01", gid => $owner_group,
    socket => "$metadata_root-data/acct01/redis.sock", uid => 10001, version => 1,
});
close($manifest_file) or die 'cannot close isolated manifest fixture';
chmod(0600, $manifest_path) or die 'cannot protect isolated manifest fixture';
my $real_manager = bless {
    etc_root => $metadata_root, data_root => "$metadata_root-data",
    expected_owner_uid => $<,
}, 'Orm::Broker::InstanceManager';
my $real_manifest = $real_manager->_read_maintenance_manifest({
    name => 'acct01', uid => 10001, gid => $owner_group,
});
is_deeply($real_manifest, { backend => 'redis' },
    'maintenance metadata reader validates a manifest without opening missing AUTH config');
symlink($manifest_path, "$metadata_root/acct02/manifest.json")
    or die 'cannot create isolated manifest symlink';
ok(!defined($real_manager->_read_maintenance_manifest({
    name => 'acct02', uid => 10002, gid => $owner_group,
})), 'symlinked manifest is refused');

my $manager = bless {}, 'Local::MaintenanceInstanceManager';
my @accounts = map { { name => sprintf('acct%02d', $_), uid => 10000 + $_, gid => 1000 } } 1 .. 5;
my $rows = $manager->maintenance_rows(\@accounts);
is(scalar @{$rows}, 5, 'instance manager returns one bounded row per verified account');
is_deeply($Local::MaintenanceInstanceManager::BATCHES[0],
    ['acct01', 'acct02', 'acct04', 'acct05'], 'valid manifests enter one service-state batch');
is($rows->[0]->{finding}, 'service_stopped', 'inactive systemd state is a fixed finding');
is($rows->[1]->{finding}, 'metrics_stale', 'stale metrics are reported explicitly');
is($rows->[2]->{finding}, 'manifest_unavailable', 'unverified manifest is unavailable');
is($rows->[3]->{finding}, 'service_running', 'fresh stored sample remains a running observation');
is($rows->[4]->{finding}, 'service_unavailable', 'missing systemd state is unavailable');
$Local::MaintenanceInstanceManager::TIMEOUT = 1;
my $timeout_rows = $manager->maintenance_rows([@accounts[0, 1]]);
is_deeply([map { $_->{finding} } @{$timeout_rows}],
    ['service_unavailable', 'service_unavailable'],
    'a timed-out state batch cannot be reported as stopped or healthy');
$Local::MaintenanceInstanceManager::TIMEOUT = 0;
is(scalar(grep { $_->[1] != 1 } @Local::MaintenanceInstanceManager::METRICS_CALLS), 0,
    'every metrics read preserves expired stored files');
ok(!defined($manager->maintenance_rows([@accounts, @accounts, @accounts, @accounts])),
    'instance manager rejects more than 16 accounts');

my $start_frame = "{\"operation\":\"fleet.maintenance.start\",\"version\":1}\n";
my $next_frame = "{\"after_scanned\":17,\"job_id\":\"" . ('a' x 32)
    . "\",\"operation\":\"fleet.maintenance.next\",\"version\":1}\n";
is(parse_request($start_frame)->{operation}, 'fleet.maintenance.start', 'fixed start frame parses');
is(parse_request($next_frame)->{job_id}, 'a' x 32, 'fixed resume frame parses');
is(parse_request($next_frame)->{after_scanned}, 17, 'resume binds a canonical page cursor');
ok(!parse_request("{\"job_id\":\"" . ('a' x 32)
    . "\",\"operation\":\"fleet.maintenance.next\",\"version\":1}\n"),
    'cursorless legacy Next is rejected');
ok(!parse_request("{\"after_scanned\":017,\"job_id\":\"" . ('a' x 32)
    . "\",\"operation\":\"fleet.maintenance.next\",\"version\":1}\n"),
    'noncanonical leading-zero cursor is rejected');
ok(!parse_request("{\"operation\":\"fleet.maintenance.start\",\"username\":\"acct01\",\"version\":1}\n"),
    'account-targeted start frame is rejected');
ok(!parse_request("{\"after_scanned\":17,\"job_id\":\"../bad\",\"operation\":\"fleet.maintenance.next\",\"version\":1}\n"),
    'malformed job ID is rejected');
like(Orm::Broker::Handler->handle_frame($start_frame, 10001, undef, undef, $inventory),
    qr/"error":"not_authorized"/, 'non-root peer cannot start a scan');
is(Orm::Broker::Server::_rate_bucket_for({ operation => 'fleet.maintenance.next' }),
    'fleet.maintenance', 'all maintenance pages share the rate bucket');

done_testing();
