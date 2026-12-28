use strict;
use warnings;
use Test::More;
use JSON::PP ();
use FindBin;
use lib "$FindBin::Bin/../src";
use Orm::Broker::Protocol qw(parse_request);
use Orm::Broker::Handler;
use Orm::Broker::Server;
use Orm::Broker::FleetBackupJobStore;

my $request_id = 'e' x 32;
my $issued_at = time();
my $submit = '{"confirmation":"partial_results_possible","issued_at":' . $issued_at
    . ',"operation":"fleet.backup.job.submit","request_id":"' . $request_id
    . '","version":1}' . "\n";
my $active_status = '{"offset":0,"operation":"fleet.backup.job.status","version":1}' . "\n";
my $capabilities = '{"operation":"fleet.backup.job.capabilities","version":1}' . "\n";
is(parse_request($submit)->{operation}, 'fleet.backup.job.submit',
    'canonical fixed-confirmation submit is parsed');
is(parse_request($submit)->{request_id}, $request_id, 'opaque request ID is parsed');
is(parse_request($submit)->{issued_at}, $issued_at, 'issued timestamp is parsed');
is(parse_request($active_status)->{offset}, 0, 'active-job status uses a bounded offset');
is(parse_request($capabilities)->{operation}, 'fleet.backup.job.capabilities',
    'exact read-only capability probe is parsed');
ok(!parse_request('{"account":"alpha","operation":"fleet.backup.job.capabilities","version":1}' . "\n"),
    'capability probe accepts no account or path');
for my $invalid (
    '{"operation":"fleet.backup.job.submit","version":1}',
    '{"confirmation":"partial_results_possible","operation":"fleet.backup.job.submit","targets":["alpha"],"version":1}',
    '{"confirmation":"partial_results_possible","operation":"fleet.backup.job.submit","path":"/tmp/x","version":1}',
    '{"confirmation":"partial_results_possible","operation":"fleet.backup.job.submit","version":2}',
    '{"confirmation":"partial_results_possible","operation":"fleet.backup.job.submit","version":1,"username":"alpha"}',
    '{"offset":10001,"operation":"fleet.backup.job.status","version":1}',
    '{"offset":0,"operation":"fleet.backup.job.status","username":"alpha","version":1}',
    '{"job_id":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","offset":0,"operation":"fleet.backup.job.status","version":1}',
) {
    ok(!parse_request($invalid . "\n"), 'extra, forged, or oversized fleet job frame is rejected');
}
my $with_target = $submit;
$with_target =~ s/,"version":1/,"targets":["alpha"],"version":1/;
ok(!parse_request($with_target), 'submit cannot carry a browser-selected account list');
my $with_path = $submit;
$with_path =~ s/,"version":1/,"path":"\/tmp\/x","version":1/;
ok(!parse_request($with_path), 'submit cannot carry a filesystem path');
my $uppercase_nonce = $submit;
$uppercase_nonce =~ s/$request_id/('E' x 32)/e;
ok(!parse_request($uppercase_nonce), 'submit rejects uppercase request IDs');
my $id = 'a' x 32;
my $specific = '{"job_id":"' . $id . '","offset":16,"operation":"fleet.backup.job.status","version":1}' . "\n";
is(parse_request($specific)->{job_id}, $id, 'exact opaque job ID is accepted');
is(parse_request($specific)->{offset}, 16, 'status offset is parsed');
is(Orm::Broker::Server::_rate_bucket_for({ operation => 'fleet.backup.job.submit' }, 5),
    'fleet.backup.job.submit', 'submit has its own broker rate bucket');
is(Orm::Broker::Server::_rate_bucket_for({ operation => 'fleet.backup.job.status' }, 1),
    'fleet.backup.job.status', 'status has a separate broker rate bucket');
ok(Orm::Broker::Server::_root_operation_allowed('fleet.backup.job.submit')
    && Orm::Broker::Server::_root_operation_allowed('fleet.backup.job.status')
    && Orm::Broker::Server::_root_operation_allowed('fleet.backup.job.capabilities'),
    'broker admits root peer to exact job operations');
is(Orm::Broker::Server::_rate_bucket_for({ operation => 'fleet.backup.job.capabilities' }, 1),
    'fleet.backup.job.capabilities', 'capability probe has a separate read rate bucket');
ok(!Orm::Broker::Server::_root_operation_allowed('fleet.backup.job.remove')
    && !Orm::Broker::Server::_root_operation_allowed('instance.start'),
    'broker does not broaden root access to arbitrary operations');

{
    package LocalBombJobStore;
    sub new { bless {}, shift }
    sub create_job { die 'non-root reached submit store' }
    sub read_active { die 'non-root reached status store' }
    sub read_seals { die 'non-root reached status store' }
}
sub response {
    my ($frame, $uid, $store) = @_;
    return JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
        $frame, $uid, undef, undef, undef, undef, undef, undef, $store,
    ));
}
my $bomb = LocalBombJobStore->new();
is(response($submit, 1001, $bomb)->{error}, 'not_authorized',
    'non-root submit is denied before store access');
is(response($active_status, 1001, $bomb)->{error}, 'not_authorized',
    'non-root status is denied before store access');
is(response($capabilities, 1001, $bomb)->{error}, 'not_authorized',
    'non-root capability probe is denied before store access');
is(response($submit, 0, undef)->{error}, 'operation_failed',
    'root submit fails closed without a store');
is(response($active_status, 0, undef)->{error}, 'operation_failed',
    'root status fails closed without a store');
is(response($capabilities, 0, $bomb)->{error}, 'operation_failed',
    'capability probe fails closed with an older store');
{
    package LocalCapableStore;
    sub new { return bless { calls => 0 }, shift }
    sub supports_idempotent_submit { return 1 }
    sub create_job { ++$_[0]->{calls}; die 'unready broker must not create a job' }
}
my $ready_store = LocalCapableStore->new();
is_deeply(response($capabilities, 0, $ready_store), {
    reason => 'worker_unavailable', submit_ready => JSON::PP::false,
    success => JSON::PP::true, version => 1,
}, 'new broker reports worker unavailable without opening the job queue');
is(response($submit, 0, $ready_store)->{error}, 'worker_unavailable',
    'root submit is denied by the same worker readiness predicate');
is($ready_store->{calls}, 0, 'unready root submit never calls create_job');
is(response('{"operation":"fleet.backup.job.submit","version":1}' . "\n", 0, $bomb)->{error},
    'invalid_request', 'missing confirmation is rejected before store access');

{
    package LocalSnapshotStore;
    sub new { my ($class, $record, $rows) = @_; bless { record => $record, rows => $rows }, $class }
    sub read_active { return ($_[0]->{record}, 'valid') }
    sub read_seals { return ({ record => $_[0]->{record}, rows => $_[0]->{rows} }, 'valid') }
}
my @snapshot_rows = map { {
    name => sprintf('acct%02d', $_), classification => 'skipped', reason => 'stopped',
    private_marker => 'do-not-emit',
} } 1 .. 20;
my $snapshot_counts = { map { $_ => 0 } qw(
    discovered eligible skipped unknown pending completed failed in_progress malformed cap_exceeded
) };
$snapshot_counts->{discovered} = 20;
$snapshot_counts->{skipped} = 20;
my $snapshot_record = {
    schema => 'orm-fleet-backup-job-v1', id => $id, state => 'ready',
    created => 1, updated => 1, names_sha256 => ('b' x 64),
    inventory_sha256 => ('c' x 64), outcomes_sha256 => undef,
    counts => $snapshot_counts,
};
{
    package LocalLegacyCreateStore;
    sub create_job { ++$_[0]->{calls}; return ($_[0]->{record}, 'valid') }
}
my $legacy = bless { record => $snapshot_record, calls => 0 }, 'LocalLegacyCreateStore';
is(response($submit, 0, $legacy)->{error}, 'operation_failed',
    'broker rejects a legacy store before it can ignore idempotency arguments');
is($legacy->{calls}, 0, 'legacy create_job was never called');
my $snapshot_store = LocalSnapshotStore->new($snapshot_record, \@snapshot_rows);
my $first_page = response('{"job_id":"' . $id
    . '","offset":0,"operation":"fleet.backup.job.status","version":1}' . "\n",
    0, $snapshot_store);
is(scalar(@{$first_page->{entries}}), 16, 'status page is capped at sixteen rows');
is($first_page->{next_offset}, 16, 'status continuation offset is bounded');
is($first_page->{total_rows}, 20, 'status reports all sealed rows without truncating coverage');
unlike(JSON::PP->new->encode($first_page), qr/do-not-emit/,
    'status does not copy unrecognized private row fields');
my $last_page = response('{"job_id":"' . $id
    . '","offset":16,"operation":"fleet.backup.job.status","version":1}' . "\n",
    0, $snapshot_store);
is(scalar(@{$last_page->{entries}}), 4, 'second status page contains the remainder');
ok(!defined($last_page->{next_offset}), 'final status page has no continuation');

if ($^O eq 'linux' && $> == 0) {
    require File::Temp;
    require File::Spec;
    my $base = File::Temp::tempdir('orm-fleet-broker-XXXXXXXX', DIR => '/root', CLEANUP => 1);
    my $store = Orm::Broker::FleetBackupJobStore->new(
        directory => File::Spec->catdir($base, 'jobs'));
    my $absent = response($active_status, 0, $store);
    is($absent->{error}, 'operation_failed',
        'uninitialized store fails closed without a read-side directory mutation');
    is(response($submit, 0, $store)->{error}, 'worker_unavailable',
        'root broker cannot create an orphaned job without a worker schedule');
    is(response($active_status, 0, $store)->{error}, 'operation_failed',
        'denied submit did not initialize a queue directory');
    my ($created_record, $created_state) = $store->create_job($request_id, $issued_at);
    my $created = { job_id => $created_record->{id}, state => $created_record->{state} };
    is($created_state, 'valid', 'direct Store fixture creates a synthetic job for read-side tests');
    my ($replayed_record, $replayed_state) = $store->create_job($request_id, $issued_at);
    is($replayed_record->{id}, $created->{job_id},
        'Store itself replays the original active job');
    my $second_submit = $submit;
    $second_submit =~ s/$request_id/('d' x 32)/e;
    is(response($second_submit, 0, $store)->{error}, 'worker_unavailable',
        'different request ID cannot bypass worker admission during an active job');
    my $queued = response($active_status, 0, $store);
    is($queued->{state}, 'queued', 'active status exposes the queued state');
    is($queued->{counts}{discovered}, 0, 'queued status has zero discovered count');
    is($queued->{total_rows}, 0, 'queued status has no account rows');
    is(response('{"job_id":"' . ('b' x 32)
        . '","offset":0,"operation":"fleet.backup.job.status","version":1}' . "\n",
        0, $store)->{error}, 'job_not_found', 'unknown ID has a fixed error');

    my @names = qw(alpha bravo);
    my ($named, $named_state) = $store->seal_names($created->{job_id}, \@names, 0);
    is($named_state, 'valid', 'test job seals a name list');
    my $eligible = { name => 'alpha', classification => 'eligible', reason => 'none',
        uid => 1001, gid => 1001, dev => 8, ino => 42, backend => 'redis',
        manifest_sha256 => ('f' x 64), retention => 2, effective_retention => 2 };
    my $skipped = { name => 'bravo', classification => 'skipped', reason => 'stopped',
        uid => undef, gid => undef, dev => undef, ino => undef, backend => undef,
        manifest_sha256 => undef, retention => undef, effective_retention => undef };
    my ($sealed, $seal_state) = $store->seal_inventory($created->{job_id}, [$eligible, $skipped]);
    is($seal_state, 'valid', 'test job seals typed inventory');
    my $page = response('{"job_id":"' . $created->{job_id}
        . '","offset":0,"operation":"fleet.backup.job.status","version":1}' . "\n",
        0, $store);
    is($page->{state}, 'ready', 'status reports preflight-ready state');
    is_deeply($page->{entries}, [
        { name => 'alpha', state => 'pending', reason => 'none' },
        { name => 'bravo', state => 'skipped', reason => 'stopped' },
    ], 'status maps sealed inventory to fixed account outcomes');
    is($page->{counts}{pending}, 1, 'status exposes reconciled pending count');
    is($page->{total_rows}, 2, 'status reports sealed row count');
    ok(!defined($page->{next_offset}), 'short page has no next offset');
    my $encoded = JSON::PP->new->canonical->encode($page);
    unlike($encoded, qr/manifest_sha256|backend|retention|socket|password|uid|gid|snapshot-|request_id|issued_at|\/root\/|\/var\//,
        'status omits private identities, request nonce, internals, and snapshot IDs');
    my $second_page = response('{"job_id":"' . $created->{job_id}
        . '","offset":1,"operation":"fleet.backup.job.status","version":1}' . "\n",
        0, $store);
    is_deeply($second_page->{entries}, [
        { name => 'bravo', state => 'skipped', reason => 'stopped' },
    ], 'offset pagination returns only the requested bounded row');
    is(response('{"job_id":"' . $created->{job_id}
        . '","offset":10000,"operation":"fleet.backup.job.status","version":1}' . "\n",
        0, $store)->{total_rows}, 2, 'high bounded offset does not invent coverage');

    my $replay_store = Orm::Broker::FleetBackupJobStore->new(
        directory => File::Spec->catdir($base, 'replay-jobs'));
    my ($first_record, $first_state) = $replay_store->create_job($request_id, $issued_at);
    my $first = { job_id => $first_record->{id} };
    is($first_state, 'valid', 'separate Store fixture accepts one synthetic queued job');
    my ($terminal, $terminal_state) = $replay_store->mark_inventory_unknown($first->{job_id}, 0);
    is($terminal_state, 'valid', 'test job becomes terminal without touching an account');
    my ($terminal_replay, $terminal_replay_state) = $replay_store->create_job($request_id, $issued_at);
    is($terminal_replay->{id}, $first->{job_id},
        'same request ID in Store after terminal state returns original job');
    is($terminal_replay->{state}, 'unknown',
        'terminal replay does not claim that a new job was queued');
    ok(!response($active_status, 0, $replay_store)->{active},
        'status no longer claims an active job after terminal transition');
} else {
    note('root-owned job store fixture runs only on isolated Linux root');
}

done_testing();
