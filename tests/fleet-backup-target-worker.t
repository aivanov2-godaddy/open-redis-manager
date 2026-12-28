use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../src";
use File::Spec;
use JSON::PP ();
use Orm::Broker::FleetBackupJobStore;
use Orm::Broker::FleetBackupTargetWorker;

if ($^O ne 'linux' || $> != 0) {
    plan skip_all => 'requires isolated Linux root fixture';
}
require File::Temp;
my $base = File::Temp::tempdir('orm-fleet-target-XXXXXXXX', DIR => '/root', CLEANUP => 1);

{
    package LocalTargetResolver;
    sub new { bless { changed => 0 }, shift }
    sub resolve_name {
        my ($self, $name) = @_;
        return { name => $name, uid => $self->{changed} ? 9999 : 1001, gid => 1001 };
    }
}

{
    package LocalTargetManager;
    sub new { my ($class, %args) = @_; bless { %args, calls => 0, proofs => 0 }, $class }
    sub with_fleet_backup_admission { my ($self, $callback) = @_; return $callback->('admitted') }
    sub _fleet_instance_matches { 1 }
    sub backups {
        my ($self) = @_;
        return { success => JSON::PP::false, error => 'backup_recovery_required' }
            if $self->{backup_blocked};
        return { success => JSON::PP::true, backups => $self->{existing} // [] };
    }
    sub reserve_fleet_backup_target {
        my ($self, $account, $admission) = @_;
        return { status => 'rate_limited' } if $self->{limited};
        return { status => 'ok', tokens => { $account->{name} => bless {}, 'LocalRateToken' } };
    }
    sub release_backup_reservation { ++$_[0]->{releases}; return 1 }
    sub create_fleet_backup_target {
        my ($self, $row, $planned, $token, $admission) = @_;
        ++$self->{calls};
        my ($seal, $state) = $self->{store}->read_seals($self->{id});
        $self->{claimed_before_cli} = $state eq 'valid'
            && $seal->{record}{counts}{in_progress} == 1
            && $seal->{outcomes}[0][2] eq $planned;
        return { success => JSON::PP::false, error => $self->{create_error} }
            if $self->{create_error};
        return { success => JSON::PP::true, backup => { id => $planned } };
    }
    sub prove_fleet_backup_retained {
        my ($self, $row, $planned, $admission) = @_;
        ++$self->{proofs};
        return { success => JSON::PP::false } if $self->{proof_fails};
        return { success => 'yes', retained => 'yes', backup => { id => $planned } }
            if $self->{proof_forged};
        return { success => JSON::PP::true, retained => JSON::PP::true,
            backup => { id => $planned } };
    }
}

{
    package LocalFaultTargetStore;
    our @ISA = ('Orm::Broker::FleetBackupJobStore');
    sub claim_target {
        my ($self, @args) = @_;
        return (undef, 'unsafe') if $self->{fail_claim_write};
        return $self->SUPER::claim_target(@args);
    }
    sub record_target_result {
        my ($self, @args) = @_;
        return (undef, 'unsafe') if $self->{fail_receipt_write};
        return $self->SUPER::record_target_result(@args);
    }
}

my $digest = 'a' x 64;
sub row {
    my ($name) = @_;
    return { name => $name, classification => 'eligible', reason => 'none',
        uid => 1001, gid => 1001, dev => '8', ino => '42', backend => 'redis',
        manifest_sha256 => $digest, retention => 2, effective_retention => 3 };
}

sub fixture {
    my ($label, @names) = @_;
    my $store = Orm::Broker::FleetBackupJobStore->new(
        directory => File::Spec->catdir($base, $label));
    my ($job, $created) = $store->create_job();
    is($created, 'valid', "$label job created");
    is(($store->seal_names($job->{id}, \@names, 0))[1], 'valid', "$label names sealed");
    my $rows = [map { row($_) } @names];
    is(($store->append_preflight_rows($job->{id}, $rows))[1], 'valid', "$label preflight sealed");
    is(($store->seal_inventory($job->{id}, $rows))[1], 'valid', "$label inventory ready");
    my $resolver = LocalTargetResolver->new();
    my $manager = LocalTargetManager->new(store => $store, id => $job->{id});
    my $worker = Orm::Broker::FleetBackupTargetWorker->new(
        store => $store, resolver => $resolver, manager => $manager);
    return ($store, $job->{id}, $resolver, $manager, $worker);
}

my ($store, $id, $resolver, $manager, $worker) = fixture('complete', 'alpha');
my $first = $worker->run();
is($first->{outcome}, 'target_recorded', 'one target processed per invocation');
is($first->{state}, 'completed', 'exact retained proof recorded completion');
ok($manager->{claimed_before_cli}, 'durable in-progress claim preceded backup CLI');
is($manager->{calls}, 1, 'one backup CLI call');
is($manager->{proofs}, 1, 'independent retention proof called');
my $second = $worker->run();
is($second->{outcome}, 'job_finished', 'next invocation finishes settled job');
is($second->{state}, 'complete', 'complete only with proven snapshot');
is($manager->{calls}, 1, 'finished job never retries target');

my ($proof_store, $proof_id, undef, $proof_manager, $proof_worker) = fixture('proof', 'alpha');
$proof_manager->{proof_fails} = 1;
is($proof_worker->run()->{state}, 'unknown', 'failed proof records unknown');
is($proof_worker->run()->{state}, 'unknown', 'unknown target yields unknown job');
is($proof_manager->{calls}, 1, 'unknown target is not retried');

my ($forged_store, $forged_id, undef, $forged_manager, $forged_worker) =
    fixture('forged', 'alpha');
$forged_manager->{proof_forged} = 1;
is($forged_worker->run()->{state}, 'unknown',
    'truthy non-boolean proof cannot complete a job');

my ($rate_store, $rate_id, undef, $rate_manager, $rate_worker) = fixture('rate', 'alpha');
$rate_manager->{limited} = 1;
is($rate_worker->run()->{outcome}, 'rate_limited', 'rate limit defers without claim');
is(($rate_store->read_job($rate_id))[0]{state}, 'ready', 'rate limited job stays ready');
is($rate_manager->{calls}, 0, 'rate limit prevents CLI');
$rate_manager->{limited} = 0;
is($rate_worker->run()->{state}, 'completed', 'eligible target can run after cooldown');

my ($restart_store, $restart_id, undef, $restart_manager, $restart_worker) =
    fixture('restart', 'alpha', 'bravo');
my ($seed, $seed_state) = $restart_store->with_worker_lock(sub {
    my ($token) = @_;
    return $restart_store->claim_target($restart_id, 'alpha',
        sprintf('snapshot-%010d-aaaaaaaa.rdb', time()), $token);
});
is($seed_state, 'valid', 'interrupted claim seeded');
my $resumed = $restart_worker->run();
is($resumed->{target}, 'bravo', 'restart only processes untouched next target');
is($resumed->{state}, 'completed', 'second target completed');
is($restart_manager->{calls}, 1, 'interrupted target was not retried');
is($restart_worker->run()->{state}, 'unknown', 'interrupted target keeps job unknown');

my ($collision_store, $collision_id, undef, $collision_manager, $collision_worker) =
    fixture('collision', 'alpha');
$collision_manager->{existing} = [{ id => sprintf(
    'snapshot-%010d-ffffffff.rdb', time() + 300) }];
is($collision_worker->run()->{outcome}, 'unavailable',
    'newer existing snapshot prevents planned ID claim');
is($collision_manager->{calls}, 0, 'collision path did not call backup CLI');
is(($collision_store->read_job($collision_id))[0]{state}, 'ready',
    'collision path leaves target pending');

my ($blocked_store, $blocked_id, undef, $blocked_manager, $blocked_worker) =
    fixture('blocked', 'alpha');
$blocked_manager->{backup_blocked} = 1;
is($blocked_worker->run()->{state}, 'unknown',
    'untrusted pre-claim backup state is fenced as unknown');
is($blocked_manager->{calls}, 0, 'blocked backup state never calls CLI');

my ($changed_store, $changed_id, $changed_resolver, $changed_manager, $changed_worker) =
    fixture('changed', 'alpha');
$changed_resolver->{changed} = 1;
is($changed_worker->run()->{state}, 'skipped',
    'changed account is skipped without backup');
is($changed_manager->{calls}, 0, 'changed account never calls CLI');

my ($failure_store, $failure_id, undef, $failure_manager, $failure_worker) =
    fixture('failed', 'alpha');
$failure_manager->{create_error} = 'backup_invalid';
is($failure_worker->run()->{state}, 'failed', 'verified prepublication failure recorded');
is($failure_worker->run()->{state}, 'partial', 'failed target prevents complete job');

my ($uncertain_store, $uncertain_id, undef, $uncertain_manager, $uncertain_worker) =
    fixture('uncertain', 'alpha');
$uncertain_manager->{create_error} = 'fleet_backup_outcome_unknown';
is($uncertain_worker->run()->{state}, 'unknown', 'ambiguous manager result recorded unknown');
is($uncertain_worker->run()->{state}, 'unknown', 'ambiguous target yields unknown job');
is($uncertain_manager->{calls}, 1, 'ambiguous result not retried');

my ($claim_store, $claim_id, undef, $claim_manager, $claim_worker) =
    fixture('claim-fault', 'alpha');
bless $claim_store, 'LocalFaultTargetStore';
$claim_store->{fail_claim_write} = 1;
is($claim_worker->run()->{outcome}, 'unavailable',
    'claim write failure prevents target execution');
is(($claim_store->read_job($claim_id))[0]{state}, 'ready',
    'failed claim leaves target pending');
is($claim_manager->{calls}, 0, 'failed claim never invokes backend CLI');
is($claim_manager->{releases}, 1, 'unconsumed process rate token released');

my ($receipt_store, $receipt_id, undef, $receipt_manager, $receipt_worker) =
    fixture('receipt-fault', 'alpha');
bless $receipt_store, 'LocalFaultTargetStore';
$receipt_store->{fail_receipt_write} = 1;
is($receipt_worker->run()->{outcome}, 'unavailable',
    'failed completion receipt is not reported as success');
my ($stalled, $stalled_state) = $receipt_store->read_job($receipt_id);
is($stalled_state, 'valid', 'interrupted receipt remains auditable');
is($stalled->{counts}{in_progress}, 1, 'claim remains durable after receipt failure');
is($receipt_manager->{calls}, 1, 'backend CLI ran only for claimed target');
$receipt_store->{fail_receipt_write} = 0;
is($receipt_worker->run()->{state}, 'unknown',
    'next worker marks interrupted receipt unknown');
is($receipt_manager->{calls}, 1, 'interrupted receipt never retries backup');

my ($busy_store, $busy_id, undef, $busy_manager, $busy_worker) = fixture('busy', 'alpha');
my ($busy, $busy_state) = $busy_store->with_worker_lock(sub {
    is($busy_worker->run()->{outcome}, 'busy', 'second worker denied while lock held');
    return (1, 'valid');
});
is($busy_state, 'valid', 'outer worker scope completed');

done_testing();
