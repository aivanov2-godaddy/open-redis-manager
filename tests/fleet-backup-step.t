use strict;
use warnings;
use Test::More;
use JSON::PP ();
use File::Spec;
use Fcntl qw(O_CREAT O_EXCL O_WRONLY LOCK_EX LOCK_NB LOCK_UN);
use lib 'src';
use Orm::Broker::FleetBackupJobStore;
use Orm::Broker::FleetBackupStepWorker;
use Orm::Broker::Server;

plan skip_all => 'requires isolated Linux root fixture' if $^O ne 'linux' || $> != 0;
require File::Temp;

sub admitted {
    open my $handle, '<', '/dev/null' or die 'fixture admission unavailable';
    return $handle;
}

{
    package Local::StepStore;
    sub new { my ($class, $job, $status) = @_; bless { job => $job, status => $status }, $class }
    sub read_active { return ($_[0]->{job}, $_[0]->{status}) }
}
{
    package Local::Stage;
    sub new { my ($class, $result) = @_; bless { result => $result, calls => 0 }, $class }
    sub run {
        my ($self) = @_;
        ++$self->{calls};
        die 'injected stage exception' if $self->{result} eq 'die';
        return $self->{result};
    }
}

my $id = 'a' x 32;
sub fixture {
    my ($state, $result) = @_;
    my $store = Local::StepStore->new({ id => $id, state => $state }, 'valid');
    my $names = Local::Stage->new($result);
    my $preflight = Local::Stage->new($result);
    my $target = Local::Stage->new($result);
    my $step = Orm::Broker::FleetBackupStepWorker->new(
        store => $store, names => $names, preflight => $preflight, target => $target,
        admission_call => \&admitted,
    );
    return ($step, $names, $preflight, $target);
}

my ($queued, $queued_names, $queued_preflight, $queued_target) = fixture(
    'queued', { success => JSON::PP::true, outcome => 'names_sealed',
        target => 'must-not-leak' });
my $queued_result = $queued->run();
ok($queued_result->{success} && $queued_result->{stage} eq 'names'
    && $queued_result->{outcome} eq 'names_sealed', 'queued job dispatches name seal');
is($queued_names->{calls}, 1, 'one name stage runs');
is($queued_preflight->{calls} + $queued_target->{calls}, 0, 'later stages do not run in same activation');
ok(!exists($queued_result->{target}), 'stage output fields cannot leak through step receipt');

my ($inventory, $inv_names, $inv_preflight, $inv_target) = fixture(
    'inventory', { success => JSON::PP::true, outcome => 'preflight_progress' });
is($inventory->run()->{outcome}, 'preflight_progress', 'inventory advances one bounded unit');
is($inv_preflight->{calls}, 1, 'one preflight stage runs');
is($inv_names->{calls} + $inv_target->{calls}, 0, 'other stages remain idle');

for my $state (qw(ready running)) {
    my ($step, $names, $preflight, $target) = fixture(
        $state, { success => JSON::PP::true, outcome => 'target_recorded',
            target => 'private-name' });
    my $receipt = $step->run();
    is($receipt->{outcome}, 'target_recorded', "$state dispatches one target step");
    is($target->{calls}, 1, "$state invokes target worker once");
    is($names->{calls} + $preflight->{calls}, 0, "$state does not repeat inventory stages");
    ok(!exists($receipt->{target}), "$state receipt excludes account name");
}

for my $reason (qw(rate_limited busy)) {
    my ($step) = fixture('ready', { success => JSON::PP::false, outcome => $reason });
    my $receipt = $step->run();
    ok($receipt->{success} && $receipt->{outcome} eq 'deferred',
        "$reason leaves the target pending without failing the activation");
}
my ($unknown) = fixture('queued', {
    success => JSON::PP::false, outcome => 'inventory_unknown' });
ok(!$unknown->run()->{success}, 'terminal inventory uncertainty is not success');
my ($forged) = fixture('ready', { success => JSON::PP::true, outcome => 'done',
    secret => 'must-not-leak' });
is($forged->run()->{outcome}, 'unavailable', 'unexpected success cannot be passed through');
my ($scalar_success) = fixture('ready', { success => 1, outcome => 'target_recorded' });
is($scalar_success->run()->{outcome}, 'unavailable', 'non-boolean stage receipt is rejected');
my ($thrown) = fixture('queued', 'die');
is($thrown->run()->{outcome}, 'unavailable', 'stage exception fails closed');

my $invalid = Orm::Broker::FleetBackupStepWorker->new(
    store => Local::StepStore->new({ id => $id, state => 'unknown' }, 'valid'),
    admission_call => \&admitted);
is($invalid->run()->{outcome}, 'unavailable', 'invalid active state cannot dispatch');
my $unsafe = Orm::Broker::FleetBackupStepWorker->new(
    store => Local::StepStore->new(undef, 'unsafe'), admission_call => \&admitted);
is($unsafe->run()->{outcome}, 'unavailable', 'unsafe queue cannot dispatch');

my $base = File::Temp::tempdir('orm-fleet-step-XXXXXXXX', DIR => '/root', CLEANUP => 1);
my $directory = File::Spec->catdir($base, 'jobs');
my $store = Orm::Broker::FleetBackupJobStore->new(directory => $directory);
my $real = Orm::Broker::FleetBackupStepWorker->new(
    store => $store, admission_call => \&admitted);
is($real->run()->{outcome}, 'unavailable', 'uninitialized queue read fails closed');
ok(!-e $directory, 'uninitialized read does not create job directory');
my ($created, $created_state) = $store->create_job('b' x 32, time());
is($created_state, 'valid', 'isolated root fixture creates one metadata-only job');
my ($terminal, $terminal_state) = $store->mark_inventory_unknown($created->{id}, 0);
is($terminal_state, 'valid', 'fixture settles job without account work');
my $idle = $real->run();
ok($idle->{success} && $idle->{outcome} eq 'idle' && $idle->{stage} eq 'none',
    'initialized queue without active job is an explicit no-op');

my $admission_dir = File::Spec->catdir($base, 'admission');
mkdir($admission_dir, 0700) or die 'could not create admission fixture';
my $lock_path = File::Spec->catfile($admission_dir, 'maintenance.lock');
my $marker_path = File::Spec->catfile($admission_dir, 'maintenance.json');
sysopen(my $created_lock, $lock_path, O_WRONLY | O_CREAT | O_EXCL, 0600)
    or die 'could not create admission lock';
close($created_lock);
my $acquire = sub {
    return Orm::Broker::Server::_acquire_maintenance_admission(
        $lock_path, $marker_path, 0, 0);
};
{
    package Local::AdmissionStage;
    sub new { bless { lock_path => $_[1], calls => 0 }, $_[0] }
    sub run {
        my ($self) = @_;
        ++$self->{calls};
        open my $probe, '<', $self->{lock_path} or die 'admission probe unavailable';
        $self->{exclusive_during_run} = flock($probe, Fcntl::LOCK_EX() | Fcntl::LOCK_NB());
        close($probe);
        return { success => JSON::PP::true, outcome => 'names_sealed' };
    }
}
my $admission_stage = Local::AdmissionStage->new($lock_path);
my $admission_step = Orm::Broker::FleetBackupStepWorker->new(
    store => Local::StepStore->new({ id => $id, state => 'queued' }, 'valid'),
    names => $admission_stage, admission_call => $acquire,
);
open my $exclusive, '<', $lock_path or die 'could not open admission lock';
flock($exclusive, LOCK_EX | LOCK_NB) or die 'could not hold exclusive admission';
is($admission_step->run()->{outcome}, 'unavailable',
    'one-shot refuses to start while package mutation owns admission');
is($admission_stage->{calls}, 0, 'occupied admission prevents all stage work');
flock($exclusive, LOCK_UN) or die 'could not release admission';
open my $marker, '>', $marker_path or die 'could not create maintenance marker';
close($marker);
is($admission_step->run()->{outcome}, 'unavailable',
    'one-shot refuses a present maintenance marker');
is($admission_stage->{calls}, 0, 'maintenance marker prevents all stage work');
unlink($marker_path) or die 'could not clear maintenance marker';
is($admission_step->run()->{outcome}, 'names_sealed',
    'one-shot advances after exclusive admission is released');
ok(!$admission_stage->{exclusive_during_run},
    'shared admission remains held through the entire stage');
ok(flock($exclusive, LOCK_EX | LOCK_NB),
    'one-shot releases shared admission after stage completion');
close($exclusive);
my $failed_admission = Orm::Broker::FleetBackupStepWorker->new(
    store => Local::StepStore->new({ id => $id, state => 'queued' }, 'valid'),
    names => Local::Stage->new({ success => JSON::PP::true, outcome => 'names_sealed' }),
    admission_call => sub { die 'injected admission failure' },
);
is($failed_admission->run()->{outcome}, 'unavailable',
    'admission failure cannot begin a one-shot stage');

done_testing();
