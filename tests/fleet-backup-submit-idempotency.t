use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../src";
use File::Spec;
use Orm::Broker::FleetBackupJobStore;

plan skip_all => 'requires isolated Linux root fixture' if $^O ne 'linux' || $> != 0;
require File::Temp;
my $base = File::Temp::tempdir('orm-fleet-submit-XXXXXXXX', DIR => '/root', CLEANUP => 1);
my $path = File::Spec->catdir($base, 'jobs');
my $store = Orm::Broker::FleetBackupJobStore->new(directory => $path);
my $request = 'a' x 32;
my $issued = time();

is(($store->create_job('bad-id', $issued))[1], 'invalid', 'malformed request ID rejected');
is(($store->create_job($request, "0$issued"))[1], 'invalid', 'noncanonical timestamp rejected');
is(($store->create_job($request, $issued - 901))[1], 'invalid', 'stale new request rejected');
is(($store->create_job($request, $issued + 60))[1], 'invalid', 'future request rejected');
my ($first, $created) = $store->create_job($request, $issued);
is($created, 'valid', 'fresh request created under queue lock');
is($first->{schema}, 'orm-fleet-backup-job-v2', 'new replay-safe record has strict v2 schema');
is($first->{request_id}, $request, 'record retains exact request ID');
my ($replay, $replayed) = $store->create_job($request, $issued);
is($replayed, 'valid', 'active duplicate returns a valid record');
is($replay->{id}, $first->{id}, 'active duplicate returns the same job ID');
is(($store->create_job($request, $issued - 1))[1], 'invalid',
    'same request ID with another timestamp is not a replay');
is(($store->create_job('b' x 32, $issued))[1], 'active',
    'different request cannot bypass active job');

is(($store->seal_names($first->{id}, [], 0))[1], 'valid', 'empty fixture name seal persisted');
is(($store->seal_inventory($first->{id}, []))[1], 'valid', 'empty fixture inventory persisted');
my ($finished, $finish_state) = $store->with_worker_lock(sub {
    my ($worker) = @_;
    return $store->finish_job($first->{id}, $worker);
});
is($finish_state, 'valid', 'fast fixture job reached terminal state');
is($finished->{state}, 'complete', 'terminal fixture is complete');
my ($late_replay, $late_state) = $store->create_job($request, $issued);
is($late_state, 'valid', 'duplicate after fast completion remains idempotent');
is($late_replay->{id}, $first->{id}, 'terminal duplicate does not create another job');
is($late_replay->{state}, 'complete', 'terminal duplicate returns existing result');
is(($store->create_job($request, $issued - 1))[1], 'invalid',
    'terminal request ID cannot be rebound to a different timestamp');
is(($store->read_active())[1], 'absent', 'terminal replay does not activate a new job');
my ($second, $second_state) = $store->create_job('b' x 32, time());
is($second_state, 'valid', 'new request can create the next job');
isnt($second->{id}, $first->{id}, 'new request gets a distinct job ID');
my ($old_replay, $old_replay_state) = $store->create_job($request, $issued);
is($old_replay_state, 'valid', 'retained replay resolves while another job is active');
is($old_replay->{id}, $first->{id},
    'old retained replay resolves before checking another active job');

{
    package LocalSubmitFaultStore;
    our @ISA = ('Orm::Broker::FleetBackupJobStore');
    sub _write_json {
        my ($self, $name, @args) = @_;
        if ($name eq 'index.json' && $self->{fail_index_after_init}) {
            return 0 if ++$self->{index_writes} >= 2;
        }
        return 0 if $name =~ /\Ajob-/ && $self->{fail_record};
        return $self->SUPER::_write_json($name, @args);
    }
}
my $crash_path = File::Spec->catdir($base, 'index-fault');
my $crash = Orm::Broker::FleetBackupJobStore->new(directory => $crash_path);
bless $crash, 'LocalSubmitFaultStore';
$crash->{fail_index_after_init} = 1;
is(($crash->create_job('c' x 32, time()))[1], 'unsafe',
    'lost index publication refuses to report submission success');
is(($crash->create_job('c' x 32, time()))[1], 'unsafe',
    'orphan record after lost index blocks replay and another enqueue');

my $record_path = File::Spec->catdir($base, 'record-fault');
my $record_fault = Orm::Broker::FleetBackupJobStore->new(directory => $record_path);
bless $record_fault, 'LocalSubmitFaultStore';
$record_fault->{fail_record} = 1;
my $record_request = 'd' x 32;
my $record_issued = time();
is(($record_fault->create_job($record_request, $record_issued))[1], 'unsafe',
    'record write failure refuses to claim a submission');
$record_fault->{fail_record} = 0;
is(($record_fault->create_job($record_request, $record_issued))[1], 'valid',
    'failed prepublication record write can be retried with same request');

done_testing();
