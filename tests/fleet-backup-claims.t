use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../src";
use File::Spec;
use POSIX ();
use Errno qw(EIO);
use Orm::Broker::FleetBackupJobStore;

my $digest = 'a' x 64;
my $eligible_alpha = {
    name => 'alpha', classification => 'eligible', reason => 'none',
    uid => 1001, gid => 1001, dev => 8, ino => 42, backend => 'redis',
    manifest_sha256 => $digest, retention => 2, effective_retention => 3,
};
my $eligible_bravo = {
    %$eligible_alpha, name => 'bravo', uid => 1002, gid => 1002, ino => 43,
};
my $skipped = {
    name => 'bravo', classification => 'skipped', reason => 'stopped',
    uid => undef, gid => undef, dev => undef, ino => undef, backend => undef,
    manifest_sha256 => undef, retention => undef, effective_retention => undef,
};
my $valid = \&Orm::Broker::FleetBackupJobStore::_valid_outcomes;
ok($valid->([['pending', 'none', undef, undef, undef]], [$eligible_alpha]),
    'pending outcome shape accepted');
ok(!$valid->([['pending', 'none', 'snapshot-0000000001-aaaaaaaa.rdb', undef, undef]],
    [$eligible_alpha]), 'pending outcome cannot carry a snapshot');
ok(!$valid->([['completed', 'none', 'snapshot-0000000001-aaaaaaaa.rdb',
    'b' x 32, 'snapshot-0000000002-bbbbbbbb.rdb']], [$eligible_alpha]),
    'completion must verify the exact planned snapshot');
ok(!$valid->([['unknown', 'backup_failed', 'snapshot-0000000001-aaaaaaaa.rdb',
    'b' x 32, undef]], [$eligible_alpha]), 'uncertain result cannot be mislabeled');
ok(!$valid->([
    ['in_progress', 'none', 'snapshot-0000000001-aaaaaaaa.rdb', 'b' x 32, undef],
    ['in_progress', 'none', 'snapshot-0000000002-bbbbbbbb.rdb', 'c' x 32, undef],
], [$eligible_alpha, $eligible_bravo]), 'two simultaneous claims rejected');

if ($^O eq 'linux' && $> == 0) {
    require File::Temp;
    my $base = File::Temp::tempdir('orm-fleet-claims-XXXXXXXX', DIR => '/root', CLEANUP => 1);

    sub ready_store {
        my ($base_path, $directory, $rows) = @_;
        my $store = Orm::Broker::FleetBackupJobStore->new(
            directory => File::Spec->catdir($base_path, $directory));
        my ($job, $created) = $store->create_job();
        is($created, 'valid', 'created isolated root job');
        my @names = map { $_->{name} } @$rows;
        is(($store->seal_names($job->{id}, \@names, 0))[1], 'valid', 'sealed target names');
        is(($store->append_preflight_rows($job->{id}, $rows))[1], 'valid', 'sealed preflight prefix');
        is(($store->seal_inventory($job->{id}, $rows))[1], 'valid', 'sealed target inventory');
        return ($store, $job->{id});
    }

    my ($store, $id) = ready_store($base, 'restart',
        [$eligible_alpha, $eligible_bravo]);
    my $planned_a = sprintf('snapshot-%010d-aaaaaaaa.rdb', time());
    my $planned_b = sprintf('snapshot-%010d-bbbbbbbb.rdb', time());
    is(($store->claim_target($id, 'alpha', $planned_a, undef))[1], 'invalid',
        'claim requires live worker token');
    my ($claim, $scope_state) = $store->with_worker_lock(sub {
        my ($worker) = @_;
        my $other = Orm::Broker::FleetBackupJobStore->new(
            directory => File::Spec->catdir($base, 'restart'));
        is(($other->with_worker_lock(sub { return (1, 'valid') }))[1], 'busy',
            'second worker cannot enter the active job');
        my ($claimed, $claim_state) = $store->claim_target(
            $id, 'alpha', $planned_a, $worker);
        is($claim_state, 'valid', 'claim persisted before external work');
        is(($store->claim_target($id, 'bravo', $planned_b, $worker))[1], 'stale',
            'second simultaneous target refused');
        pipe(my $reader, my $writer) or die "pipe failed: $!";
        my $child = fork();
        die "fork failed: $!" if !defined($child);
        if (!$child) {
            close($reader);
            my (undef, $child_state) = $store->claim_target(
                $id, 'bravo', $planned_b, $worker);
            print {$writer} $child_state;
            close($writer);
            POSIX::_exit(0);
        }
        close($writer);
        my $child_state = <$reader>;
        close($reader);
        waitpid($child, 0);
        is($child_state, 'invalid', 'forked child cannot reuse inherited worker token');
        is(($store->finish_job($id, $worker))[1], 'pending',
            'job cannot terminate while a claim is active');
        my ($read, $read_state) = $store->read_job($id);
        is($read_state, 'valid', 'claimed job audits under queue lock');
        is($read->{counts}{in_progress}, 1, 'exactly one in-progress target persisted');
        return ($claimed, 'valid');
    });
    is($scope_state, 'valid', 'first worker scope closed');
    is($claim->{planned_id}, $planned_a, 'planned ID is part of durable claim');

    my $restarted = Orm::Broker::FleetBackupJobStore->new(
        directory => File::Spec->catdir($base, 'restart'));
    my ($terminal, $restart_state) = $restarted->with_worker_lock(sub {
        my ($worker) = @_;
        my ($settled, $settled_state) = $restarted->mark_interrupted_unknown($id, $worker);
        is($settled_state, 'valid', 'restart settles previous claim');
        ok($settled->{changed}, 'interrupted target becomes unknown');
        is(($restarted->claim_target($id, 'alpha', $planned_a, $worker))[1], 'stale',
            'unknown target cannot be retried automatically');
        my ($second, $claim_state) = $restarted->claim_target(
            $id, 'bravo', $planned_b, $worker);
        is($claim_state, 'valid', 'untouched pending target may proceed');
        is(($restarted->record_target_result($id, 'bravo', $second->{operation_id},
            'completed', 'none', $planned_a, $worker))[1], 'invalid',
            'different snapshot cannot prove completion');
        is(($restarted->record_target_result($id, 'bravo', $second->{operation_id},
            'completed', 'none', $planned_b, $worker))[1], 'valid',
            'verified planned snapshot receipt persisted');
        my ($finished, $finish_state) = $restarted->finish_job($id, $worker);
        is($finish_state, 'valid', 'job terminates after all eligible targets settle');
        return ($finished, 'valid');
    });
    is($restart_state, 'valid', 'restart worker scope closed');
    is($terminal->{state}, 'unknown', 'interrupted outcome keeps terminal job unknown');
    is($terminal->{counts}{unknown}, 1, 'unknown count reconciles');
    is($terminal->{counts}{completed}, 1, 'completed count reconciles');
    is(($restarted->create_job())[1], 'unresolved',
        'unresolved terminal history blocks new job');

    my ($complete_store, $complete_id) = ready_store($base, 'complete', [$eligible_alpha]);
    my ($completed, $complete_state) = $complete_store->with_worker_lock(sub {
        my ($worker) = @_;
        my ($one, $claim_state) = $complete_store->claim_target(
            $complete_id, 'alpha', $planned_a, $worker);
        is($claim_state, 'valid', 'complete-path claim persisted');
        is(($complete_store->record_target_result($complete_id, 'alpha',
            $one->{operation_id}, 'completed', 'none', $planned_a, $worker))[1],
            'valid', 'complete-path result persisted');
        return $complete_store->finish_job($complete_id, $worker);
    });
    is($complete_state, 'valid', 'complete job finalized');
    is($completed->{state}, 'complete', 'all verified eligible targets yield complete');
    is(($complete_store->create_job())[1], 'valid',
        'new job allowed after verified complete history');

    my ($uncertain_store, $uncertain_id) = ready_store($base, 'uncertain', [$eligible_alpha]);
    my ($uncertain, $uncertain_state) = $uncertain_store->with_worker_lock(sub {
        my ($worker) = @_;
        my ($one) = $uncertain_store->claim_target(
            $uncertain_id, 'alpha', $planned_a, $worker);
        is(($uncertain_store->mark_claim_unknown($uncertain_id, 'alpha',
            $one->{operation_id}, $worker))[1], 'valid',
            'uncertain publication records unknown, not failure');
        return $uncertain_store->finish_job($uncertain_id, $worker);
    });
    is($uncertain_state, 'valid', 'uncertain job finalized');
    is($uncertain->{state}, 'unknown', 'uncertain target blocks a complete claim');

    my ($partial_store, $partial_id) = ready_store($base, 'partial',
        [$eligible_alpha, $skipped]);
    my ($partial, $partial_state) = $partial_store->with_worker_lock(sub {
        my ($worker) = @_;
        my ($one) = $partial_store->claim_target($partial_id, 'alpha', $planned_a, $worker);
        is(($partial_store->record_target_result($partial_id, 'alpha',
            $one->{operation_id}, 'failed', 'backup_invalid', undef, $worker))[1],
            'valid', 'fixed safe failure receipt persisted');
        return $partial_store->finish_job($partial_id, $worker);
    });
    is($partial_state, 'valid', 'partial job finalized');
    is($partial->{state}, 'partial', 'skipped and failed coverage is partial');

    {
        package LocalFaultStore;
        our @ISA = ('Orm::Broker::FleetBackupJobStore');
        sub _write_json {
            my ($self, $name, @rest) = @_;
            return 0 if $self->{fail_record} && $name =~ /\Ajob-/;
            return 0 if $self->{fail_index} && $name eq 'index.json';
            return $self->SUPER::_write_json($name, @rest);
        }
    }
    my ($fault_store, $fault_id) = ready_store($base, 'fault', [$eligible_alpha]);
    bless $fault_store, 'LocalFaultStore';
    my (undef, $fault_state) = $fault_store->with_worker_lock(sub {
        my ($worker) = @_;
        $fault_store->{fail_record} = 1;
        return $fault_store->claim_target($fault_id, 'alpha', $planned_a, $worker);
    });
    is($fault_state, 'unsafe', 'interrupted outcome-to-record write fails closed');
    is(($fault_store->read_job($fault_id))[1], 'unsafe',
        'orphan outcome seal blocks retry after lost record write');

    my ($index_store, $index_id) = ready_store($base, 'index-fault', [$eligible_alpha]);
    bless $index_store, 'LocalFaultStore';
    my (undef, $index_state) = $index_store->with_worker_lock(sub {
        my ($worker) = @_;
        my ($one) = $index_store->claim_target($index_id, 'alpha', $planned_a, $worker);
        is(($index_store->record_target_result($index_id, 'alpha',
            $one->{operation_id}, 'completed', 'none', $planned_a, $worker))[1],
            'valid', 'result durable before index fault');
        $index_store->{fail_index} = 1;
        return $index_store->finish_job($index_id, $worker);
    });
    is($index_state, 'unsafe', 'terminal record to index interruption fails closed');
    is(($index_store->read_job($index_id))[1], 'unsafe',
        'active terminal record cannot be mistaken for completed index transition');

    {
        package LocalReadFaultStore;
        our @ISA = ('Orm::Broker::FleetBackupJobStore');
        sub _next_directory_entry {
            my ($self, $handle) = @_;
            if ($self->{fail_read} && ++$self->{reads} >= 4) {
                $! = Errno::EIO();
                return undef;
            }
            return $self->SUPER::_next_directory_entry($handle);
        }
    }
    my ($read_store, $read_id) = ready_store($base, 'read-fault', [$eligible_alpha]);
    bless $read_store, 'LocalReadFaultStore';
    $read_store->{fail_read} = 1;
    $read_store->{reads} = 0;
    is(($read_store->read_job($read_id))[1], 'unsafe',
        'mid-enumeration EIO cannot hide an orphan or unsafe entry');
    $read_store->{fail_read} = 0;
    is(($read_store->read_job($read_id))[1], 'valid',
        'same fixture audits after read error clears');
    my $initial = Orm::Broker::FleetBackupJobStore->new(
        directory => File::Spec->catdir($base, 'initial-read-fault'));
    bless $initial, 'LocalReadFaultStore';
    $initial->{fail_read} = 1;
    $initial->{reads} = 0;
    is(($initial->create_job())[1], 'unsafe',
        'initial index creation refuses interrupted directory enumeration');
} else {
    diag('root filesystem claim tests run only in isolated Linux fixture');
}

done_testing();
