use strict;
use warnings;
use Test::More;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use Fcntl qw(:flock);
use IO::Select;
use JSON::PP ();
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC sleep);
use lib 'src';
use Orm::Broker::FleetInventory;
use Orm::Broker::MaintenanceWorker;
use Orm::Broker::Protocol qw(parse_request encode_response);

our $id = 'a' x 32;
my $start_frame = "{\"operation\":\"fleet.maintenance.start\",\"version\":1}\n";
my $next_frame = "{\"after_scanned\":1,\"job_id\":\"$id\",\"operation\":\"fleet.maintenance.next\",\"version\":1}\n";
our %counts = map { $_ => 0 } qw(identity_unavailable manifest_unavailable
    metrics_stale metrics_unavailable scan_unavailable service_failed service_running
    service_stopped service_transitioning service_unavailable);

my %partial_counts = %counts;
$partial_counts{identity_unavailable} = 1;
$partial_counts{scan_unavailable} = 1;
my $partial_reply = {
    success => JSON::PP::true, version => 1, job_id => $id,
    coverage => 'partial', scanned => 2, total => 2, remaining => 0,
    counts => \%partial_counts, entries => [{
        username => 'acct01', backend => 'unknown', state => 'unavailable',
        metrics_coverage => 'unknown', finding => 'scan_unavailable',
    }], audit_logged => JSON::PP::true,
};
ok(Orm::Broker::MaintenanceWorker->validate_reply(encode_response($partial_reply),
    { operation => 'fleet.maintenance.start' }, undef),
    'partial page accepts bounded scan failure and omits unverified identity');
my $missing_entry = JSON::PP->new->decode(encode_response($partial_reply));
$missing_entry->{entries} = [];
ok(!Orm::Broker::MaintenanceWorker->validate_reply(encode_response($missing_entry),
    { operation => 'fleet.maintenance.start' }, undef),
    'page cannot hide a verified candidate');
my $exposed_identity = JSON::PP->new->decode(encode_response($partial_reply));
$exposed_identity->{entries}->[0]->{finding} = 'identity_unavailable';
ok(!Orm::Broker::MaintenanceWorker->validate_reply(encode_response($exposed_identity),
    { operation => 'fleet.maintenance.start' }, undef),
    'page cannot disclose an unverified candidate identity');

my $first_page = {
    success => JSON::PP::true, version => 1, job_id => $id,
    coverage => 'partial', scanned => 1, total => 2, remaining => 1,
    counts => { %counts, service_running => 1 }, entries => [{
        username => 'acct01', backend => 'redis', state => 'running',
        metrics_coverage => 'fresh', finding => 'service_running',
    }], audit_logged => JSON::PP::true,
};
my $second_page = {
    success => JSON::PP::true, version => 1, job_id => $id,
    coverage => 'complete', scanned => 2, total => 2, remaining => 0,
    counts => { %counts, service_running => 2 }, entries => [{
        username => 'acct02', backend => 'redis', state => 'running',
        metrics_coverage => 'fresh', finding => 'service_running',
    }], audit_logged => JSON::PP::true,
};
my $first_validated = Orm::Broker::MaintenanceWorker->validate_reply(
    encode_response($first_page), { operation => 'fleet.maintenance.start' }, undef);
my $replayed_start = Orm::Broker::MaintenanceWorker->validate_reply(
    encode_response($first_page), { operation => 'fleet.maintenance.start' },
    $first_validated->{state});
is_deeply($replayed_start->{state}, $first_validated->{state},
    'lost Start response replays without counting the first account twice');
ok(!Orm::Broker::MaintenanceWorker->validate_reply(encode_response($first_page),
    { operation => 'fleet.maintenance.next', job_id => $id, after_scanned => 0 },
    $first_validated->{state}), 'Next with zero cannot masquerade as a first-page retry');
my $second_validated = Orm::Broker::MaintenanceWorker->validate_reply(
    encode_response($second_page),
    { operation => 'fleet.maintenance.next', job_id => $id, after_scanned => 1 },
    $first_validated->{state});
ok($second_validated, 'next page advances only from the known cursor');
my $replayed = Orm::Broker::MaintenanceWorker->validate_reply(
    encode_response($second_page),
    { operation => 'fleet.maintenance.next', job_id => $id, after_scanned => 1 },
    $second_validated->{state});
is_deeply($replayed->{state}, $second_validated->{state},
    'lost final response replays without counting names twice');
ok(!Orm::Broker::MaintenanceWorker->validate_reply(encode_response($second_page),
    { operation => 'fleet.maintenance.next', job_id => $id, after_scanned => 0 },
    $second_validated->{state}), 'stale cursor cannot replay a later page');
ok(!Orm::Broker::MaintenanceWorker->validate_reply(encode_response($second_page),
    { operation => 'fleet.maintenance.start' }, $second_validated->{state}),
    'repeated Start cannot return an already advanced page');
ok(!Orm::Broker::MaintenanceWorker->validate_reply(encode_response($second_page),
    { operation => 'fleet.maintenance.next', job_id => $id, after_scanned => 2 },
    $first_validated->{state}), 'future cursor cannot advance the scan');

my $current = { operation => 'fleet.maintenance.next', job_id => $id, after_scanned => 2 };
for my $error (qw(job_expired inventory_changed audit_unavailable operation_failed job_unavailable invalid_request)) {
    my $failure = encode_response({ error => $error, success => JSON::PP::false, version => 1 });
    is_deeply(Orm::Broker::MaintenanceWorker->validate_reply($failure, $current, $second_validated->{state}),
        { raw => $failure, state => undef, retire => 1 },
        "a matching cursor's $error still retires the worker");
}
my $invalid = encode_response({ error => 'invalid_request', success => JSON::PP::false, version => 1 });
is(Orm::Broker::MaintenanceWorker->validate_reply($invalid, parse_request($next_frame),
    $second_validated->{state})->{retire}, 1, 'a rejected exact replay is not a stale cursor');
my $old_cancel = { operation => 'fleet.maintenance.cancel', job_id => 'b' x 32 };
my $unexpected = encode_response({ error => 'operation_failed', success => JSON::PP::false, version => 1 });
is(Orm::Broker::MaintenanceWorker->validate_reply($unexpected, $old_cancel, $first_validated->{state})->{retire},
    1, 'worker failure still retires the scan even for a request from another job');
my $extra = encode_response({ success => JSON::PP::false, version => 1, error => 'job_unavailable', entries => [] });
ok(!Orm::Broker::MaintenanceWorker->validate_reply($extra, $old_cancel, $first_validated->{state}),
    'a stale tab never relaxes the fixed error frame shape');

if ($^O ne 'linux') {
    note('fork and /proc descriptor isolation require Linux');
    done_testing();
    exit 0;
}

{
    package Local::WorkerPages;
    sub new { bless { page => 0 }, $_[0] }
    sub maintenance_start {
        my ($self) = @_;
        return $self->{last} if $self->{page} == 1;
        return $self->_page();
    }
    sub maintenance_next {
        my ($self, $id, $after) = @_;
        return $self->{last} if $after == $self->{last_before};
        return { error => 'invalid_request', success => JSON::PP::false, version => 1 }
            if $after != $self->{last}->{scanned};
        return $self->_page();
    }
    sub maintenance_cancel {
        return { success => JSON::PP::true, version => 1, cancelled => JSON::PP::true };
    }
    sub _page {
        my ($self) = @_;
        $self->{last_before} = $self->{page};
        ++$self->{page};
        my $number = $self->{page};
        my %counts = %::counts;
        $counts{service_running} = $number;
        $self->{last} = {
            success => JSON::PP::true, version => 1, job_id => $::id,
            coverage => $number == 2 ? 'complete' : 'partial',
            scanned => $number, total => 2, remaining => 2 - $number,
            counts => \%counts, entries => [{
                username => "acct0$number", backend => 'redis', state => 'running',
                metrics_coverage => 'fresh', finding => 'service_running',
            }], audit_logged => JSON::PP::true,
        };
        return $self->{last};
    }
}

sub read_page {
    my ($worker) = @_;
    my $selector = IO::Select->new($worker->{socket});
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + 2;
    while (clock_gettime(CLOCK_MONOTONIC) < $deadline) {
        next if !$selector->can_read(0.05);
        my ($status, $reply) = $worker->read_reply();
        return $reply if $status eq 'ready';
        return undef if $status eq 'error';
    }
    return undef;
}

my $root = tempdir(CLEANUP => 1);
ok(!Orm::Broker::MaintenanceWorker->spawn(sub { Local::WorkerPages->new() }),
    'worker refuses to run without a per-page admission callback');
my $page_lock_path = "$root/page-admission.lock";
open(my $created_page_lock, '>', $page_lock_path) or die 'cannot create page admission fixture';
close($created_page_lock) or die 'cannot close page admission fixture';
my $admit_page = sub {
    open(my $lease, '<', $page_lock_path) or return undef;
    if (!flock($lease, LOCK_SH | LOCK_NB)) {
        close($lease);
        return undef;
    }
    return $lease;
};
open(my $lock, '>', "$root/admission.lock") or die 'cannot create fixture lock';
flock($lock, LOCK_SH) or die 'cannot hold fixture lock';
my $worker = Orm::Broker::MaintenanceWorker->spawn(
    sub { Local::WorkerPages->new() }, $admit_page
);
ok($worker && !$worker->{dead}, 'spawned isolated worker');
ok($worker->send_request($start_frame), 'sent bounded start frame');
my $first_raw = read_page($worker);
ok(defined($first_raw), 'first page returned');
my $first = Orm::Broker::MaintenanceWorker->validate_reply($first_raw,
    { operation => 'fleet.maintenance.start' }, undef);
ok($first, 'first page validated');
is($first->{state}->{scanned}, 1, 'first count committed once');
close($lock);
open(my $exclusive, '+<', "$root/admission.lock") or die 'cannot reopen fixture lock';
ok(flock($exclusive, LOCK_EX | LOCK_NB), 'worker closed inherited admission descriptor');
close($exclusive);
ok($worker->acknowledge_reply(), 'parent releases first verified page');
ok($worker->send_request($start_frame), 'retry a lost Start after parent ACK');
my $replayed_first_raw = read_page($worker);
is($replayed_first_raw, $first_raw, 'worker replays the exact first page');
my $replayed_first = Orm::Broker::MaintenanceWorker->validate_reply(
    $replayed_first_raw, { operation => 'fleet.maintenance.start' }, $first->{state});
is_deeply($replayed_first->{state}, $first->{state},
    'parent replay validation does not add the first account again');
ok($worker->acknowledge_reply(), 'parent releases replayed first page');

ok($worker->send_request($next_frame), 'sent next frame');
my $second_raw = read_page($worker);
my $second = Orm::Broker::MaintenanceWorker->validate_reply($second_raw,
    { operation => 'fleet.maintenance.next', job_id => $id, after_scanned => 1 }, $first->{state});
ok($second, 'next page validated');
is($second->{state}->{scanned}, 2, 'counts advance without duplicate processing');

my $duplicate = JSON::PP->new->decode($second_raw);
$duplicate->{entries}->[0]->{username} = 'acct01';
ok(!Orm::Broker::MaintenanceWorker->validate_reply(encode_response($duplicate),
    { operation => 'fleet.maintenance.next', job_id => $id, after_scanned => 1 }, $first->{state}),
    'repeated account across pages is rejected');
my $regressed = JSON::PP->new->decode($second_raw);
$regressed->{counts}->{service_running} = 1;
ok(!Orm::Broker::MaintenanceWorker->validate_reply(encode_response($regressed),
    { operation => 'fleet.maintenance.next', job_id => $id, after_scanned => 1 }, $first->{state}),
    'inconsistent cumulative counts are rejected');
ok($worker->acknowledge_reply(), 'parent releases second verified page');
ok($worker->send_request($next_frame), 'retry a lost final Next after parent ACK');
my $replayed_second_raw = read_page($worker);
is($replayed_second_raw, $second_raw, 'worker replays the exact final page');
my $replayed_second = Orm::Broker::MaintenanceWorker->validate_reply(
    $replayed_second_raw,
    { operation => 'fleet.maintenance.next', job_id => $id, after_scanned => 1 },
    $second->{state});
is_deeply($replayed_second->{state}, $second->{state},
    'parent replay validation does not add the final account again');
ok($worker->acknowledge_reply(), 'parent releases replayed final page');
$worker->stop();

# The lease remains held until the parent acknowledges its handled reply.
my $admitted_worker = Orm::Broker::MaintenanceWorker->spawn(
    sub { Local::WorkerPages->new() }, $admit_page
);
ok($admitted_worker && !$admitted_worker->{dead}, 'spawned admission-bound worker');
ok($admitted_worker->send_request($start_frame), 'sent admission-bound page');
my $admitted_raw = read_page($admitted_worker);
ok(defined($admitted_raw), 'admission-bound page returned');
ok(Orm::Broker::MaintenanceWorker->validate_reply($admitted_raw,
    { operation => 'fleet.maintenance.start' }, undef), 'admission-bound page validated');
open(my $exclusive_page, '+<', $page_lock_path) or die 'cannot inspect page admission fixture';
ok(!flock($exclusive_page, LOCK_EX | LOCK_NB),
    'worker keeps shared admission while parent handles its reply');
ok($admitted_worker->acknowledge_reply(), 'parent acknowledges handled reply');
my $released = 0;
my $until_release = clock_gettime(CLOCK_MONOTONIC) + 2;
while (clock_gettime(CLOCK_MONOTONIC) < $until_release) {
    if (flock($exclusive_page, LOCK_EX | LOCK_NB)) { $released = 1; last }
    sleep(0.01);
}
ok($released, 'worker releases shared admission after acknowledgement');
close($exclusive_page);
my $future_frame = $next_frame =~ s/"after_scanned":1/"after_scanned":9/r;
ok($admitted_worker->send_request($future_frame), 'send an out-of-window cursor over real IPC');
my $rejected_raw = read_page($admitted_worker);
my $rejected_page = Orm::Broker::MaintenanceWorker->validate_reply(
    $rejected_raw, parse_request($future_frame), $first_validated->{state});
is($rejected_raw, $invalid, 'a stale tab receives only the invalid-request receipt');
ok($rejected_page && !$rejected_page->{retire} && $rejected_page->{state} == $first_validated->{state},
    'parent preserves the verified cursor for a rejected page');
ok($admitted_worker->acknowledge_reply(), 'parent acknowledges a stale request to release its shared lease');
ok($admitted_worker->send_request($next_frame), 'admitted worker accepts resumed page');
my $resumed_raw = read_page($admitted_worker);
ok(Orm::Broker::MaintenanceWorker->validate_reply($resumed_raw,
    { operation => 'fleet.maintenance.next', job_id => $id, after_scanned => 1 },
    $rejected_page->{state}),
    'worker preserves its private scan cursor across admissions');
ok($admitted_worker->acknowledge_reply(), 'parent acknowledges resumed page');
$admitted_worker->stop();

my $denied_worker = Orm::Broker::MaintenanceWorker->spawn(
    sub { Local::WorkerPages->new() }, sub { return undef }
);
ok($denied_worker && !$denied_worker->{dead}, 'spawned denied-admission worker');
ok($denied_worker->send_request($start_frame), 'sent request to denied-admission worker');
is(read_page($denied_worker), encode_response({
    error => 'operation_failed', success => JSON::PP::false, version => 1,
}), 'denied update admission cannot inspect accounts');
$denied_worker->stop();

my $slow_admission = Orm::Broker::MaintenanceWorker->spawn(
    sub { Local::WorkerPages->new() }, sub { sleep(5); return undef }
);
ok($slow_admission && !$slow_admission->{dead}, 'spawned stalled-admission worker');
ok($slow_admission->send_request($start_frame), 'sent request to stalled admission');
ok(!IO::Select->new($slow_admission->{socket})->can_read(0.2),
    'stalled admission stays off the parent event loop');
$slow_admission->stop();

sub assert_hang_bounded {
    my ($label, $factory) = @_;
    my $hung = Orm::Broker::MaintenanceWorker->spawn($factory, $admit_page);
    ok($hung && !$hung->{dead}, "$label worker spawned");
    ok($hung->send_request($start_frame), "$label request dispatched without waiting");
    my $selector = IO::Select->new($hung->{socket});
    my $before = clock_gettime(CLOCK_MONOTONIC);
    ok(!$selector->can_read(0.2), "$label cannot block the parent event loop");
    $hung->stop();
    my $until = clock_gettime(CLOCK_MONOTONIC) + 2;
    sleep(0.01) until $hung->reap() || clock_gettime(CLOCK_MONOTONIC) >= $until;
    ok(!defined($hung->{pid}), "$label worker killed and reaped");
    cmp_ok(clock_gettime(CLOCK_MONOTONIC) - $before, '<', 2.5,
        "$label parent deadline remains bounded");
}

my $inventory_root = "$root/instances";
make_path("$inventory_root/acct01", { mode => 0700 });
assert_hang_bounded('enumeration', sub {
    return Orm::Broker::FleetInventory->new(
        instance_root => $inventory_root, expected_owner_uid => $<,
        read_names => sub { sleep(5); return ('acct01') },
        audit => sub { 1 },
    );
});
assert_hang_bounded('identity lookup', sub {
    return Orm::Broker::FleetInventory->new(
        instance_root => $inventory_root, expected_owner_uid => $<,
        read_names => sub { return ('acct01') },
        lookup_name => sub { sleep(5); return { uid => 10001 } },
        audit => sub { 1 },
    );
});

{
    package Local::SlowAccountResolver;
    sub new { return bless {}, $_[0] }
    sub resolve_account { Time::HiRes::sleep(5); return { name => 'acct01', uid => 10001 } }
}
{
    package Local::ReadyAccountResolver;
    sub new { return bless {}, $_[0] }
    sub resolve_account { return { name => 'acct01', uid => 10001 } }
}
{
    package Local::SlowManagedRows;
    sub new { return bless {}, $_[0] }
    sub maintenance_rows { Time::HiRes::sleep(5); return [] }
}

assert_hang_bounded('account resolution', sub {
    return Orm::Broker::FleetInventory->new(
        instance_root => $inventory_root, expected_owner_uid => $<,
        read_names => sub { return ('acct01') },
        lookup_name => sub { return { uid => 10001 } },
        resolver => Local::SlowAccountResolver->new(),
        audit => sub { 1 },
    );
});

# Manifest, systemd, and metrics reads are reached through maintenance_rows.
# This synthetic stall proves worker isolation at that boundary, while the
# installed substeps still require separate source-matched Linux validation.
assert_hang_bounded('managed row reads', sub {
    return Orm::Broker::FleetInventory->new(
        instance_root => $inventory_root, expected_owner_uid => $<,
        read_names => sub { return ('acct01') },
        lookup_name => sub { return { uid => 10001 } },
        resolver => Local::ReadyAccountResolver->new(),
        instance_manager => Local::SlowManagedRows->new(),
        audit => sub { 1 },
    );
});

done_testing();
