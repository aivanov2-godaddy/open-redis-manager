use strict;
use warnings;
use Test::More;
use File::Spec;
use FindBin;
use JSON::PP ();
use lib "$FindBin::Bin/../src";
use Orm::Broker::Protocol qw(parse_request);
use Orm::Broker::Handler;
use Orm::Broker::Server;
use Orm::Broker::FleetBackupJobStore;

my $frame = '{"operation":"fleet.backup.job.history","version":1}' . "\n";
is(parse_request($frame)->{operation}, 'fleet.backup.job.history',
    'canonical history frame is accepted');
ok(!parse_request('{"offset":0,"operation":"fleet.backup.job.history","version":1}' . "\n")
    && !parse_request('{"operation":"fleet.backup.job.history","path":"/tmp/x","version":1}' . "\n"),
    'history accepts no caller-supplied offset or path');
ok(Orm::Broker::Server::_root_operation_allowed('fleet.backup.job.history'),
    'broker admits only root peers to history');
is(Orm::Broker::Server::_rate_bucket_for({ operation => 'fleet.backup.job.history' }, 1),
    'fleet.backup.job.history', 'history has its own read rate bucket');

sub response {
    my ($uid, $store) = @_;
    return JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
        $frame, $uid, undef, undef, undef, undef, undef, undef, $store,
    ));
}
{
    package LocalHistoryBomb;
    sub list_recent { die 'non-root reached history store' }
}
my $bomb = bless {}, 'LocalHistoryBomb';
is(response(1001, $bomb)->{error}, 'not_authorized',
    'non-root history is denied before store access');
is(response(0, undef)->{error}, 'operation_failed',
    'missing store fails closed');

my $counts = { map { $_ => 0 } qw(
    discovered eligible skipped unknown pending completed failed in_progress malformed cap_exceeded
) };
{
    package LocalHistoryMock;
    sub list_recent { return ($_[0]->{view}, 'valid') }
}
my $id = 'a' x 32;
my $mock = bless { view => { jobs => [{
    job_id => $id, state => 'unknown', created => 1, updated => 2,
    counts => $counts, request_id => 'b' x 32, private_path => '/root/private',
}], total_jobs => 1, truncated => 0, private_marker => 'do-not-emit' } }, 'LocalHistoryMock';
my $page = response(0, $mock);
ok($page->{success} && $page->{jobs}[0]{job_id} eq $id,
    'history returns a fixed opaque job ID and state');
unlike(JSON::PP->new->encode($page), qr/request_id|private_path|private_marker|do-not-emit|\/root\//,
    'history reconstructs fixed fields without leaking store metadata');
$mock->{view}{jobs} = [($mock->{view}{jobs}[0]) x 17];
$mock->{view}{total_jobs} = 17;
$mock->{view}{truncated} = 1;
is(response(0, $mock)->{error}, 'operation_failed',
    'history refuses more than sixteen rows');
$mock->{view}{jobs} = [map { {
    job_id => sprintf('%032x', $_), state => 'complete', created => 1, updated => 2,
    counts => $counts,
} } 1 .. 16];
my $bounded = response(0, $mock);
ok($bounded->{success} && @{$bounded->{jobs}} == 16 && $bounded->{truncated},
    'a valid truncated history remains capped at sixteen');
$mock->{view}{jobs}[1]{job_id} = $mock->{view}{jobs}[0]{job_id};
is(response(0, $mock)->{error}, 'operation_failed',
    'duplicate history identifiers fail closed');
$mock->{view}{jobs} = [];
$mock->{view}{total_jobs} = 1;
$mock->{view}{truncated} = 0;
is(response(0, $mock)->{error}, 'operation_failed',
    'history refuses inconsistent totals');

if ($^O eq 'linux' && $> == 0) {
    require File::Temp;
    my $base = File::Temp::tempdir('orm-fleet-history-XXXXXXXX', DIR => '/root', CLEANUP => 1);
    my $store = Orm::Broker::FleetBackupJobStore->new(
        directory => File::Spec->catdir($base, 'jobs'));
    is(response(0, $store)->{error}, 'operation_failed',
        'uninitialized queue remains unavailable without a read-side write');
    ok(!-e File::Spec->catdir($base, 'jobs'), 'history did not provision storage');
    is(($store->initialize_empty_queue())[1], 'ready', 'root provisions queue without submitting');
    is_deeply(response(0, $store), { success => JSON::PP::true, version => 1,
        total_jobs => 0, jobs => [], truncated => JSON::PP::false },
        'first verified empty history is distinct from storage failure');
    my ($created, $state) = $store->create_job('c' x 32, time());
    is($state, 'valid', 'root fixture creates one replay-safe job');
    my ($recent, $recent_state) = $store->list_recent();
    is($recent_state, 'valid', 'store returns an audited active history view');
    is_deeply([map { $_->{job_id} } @{$recent->{jobs}}], [$created->{id}],
        'active job is discoverable without a remembered ID');
    ok(!exists($recent->{jobs}[0]{request_id}) && !exists($recent->{jobs}[0]{issued_at}),
        'store history excludes replay fields');
    my $active = response(0, $store);
    ok($active->{success} && $active->{jobs}[0]{state} eq 'queued',
        'broker exposes the bounded active job metadata');
    my (undef, $terminal_state) = $store->mark_inventory_unknown($created->{id}, 0);
    is($terminal_state, 'valid', 'fixture makes a terminal job without account work');
    my $terminal = response(0, $store);
    ok($terminal->{success} && $terminal->{jobs}[0]{state} eq 'unknown'
        && $terminal->{jobs}[0]{job_id} eq $created->{id},
        'fresh session can discover retained terminal job');
    my $orphan = File::Spec->catfile($base, 'jobs', '.fleet-job-orphan.tmp');
    open(my $file, '>', $orphan) or die $!;
    print {$file} "orphan\n";
    close($file) or die $!;
    is(response(0, $store)->{error}, 'operation_failed',
        'unreferenced queue file blocks partial history');
} else {
    note('root-owned history fixture runs only on isolated Linux root');
}

done_testing();
