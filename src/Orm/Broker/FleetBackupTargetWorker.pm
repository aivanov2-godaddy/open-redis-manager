package Orm::Broker::FleetBackupTargetWorker;
use strict;
use warnings;
use JSON::PP ();
use Orm::Broker::FleetBackupJobStore;

sub new {
    my ($class, %args) = @_;
    return bless {
        store => $args{store}, manager => $args{manager}, resolver => $args{resolver},
    }, $class;
}

sub _result {
    my ($success, $outcome, %extra) = @_;
    return { success => $success ? JSON::PP::true : JSON::PP::false,
        outcome => $outcome, %extra };
}

sub _planned_id {
    my ($self, $backups) = @_;
    return undef if ref($backups) ne 'ARRAY' || @$backups > 3;
    my $latest = '';
    for my $item (@$backups) {
        return undef if ref($item) ne 'HASH' || !defined($item->{id})
            || ref($item->{id})
            || $item->{id} !~ /\Asnapshot-[0-9]{10}-[a-f0-9]{8}[.]rdb\z/;
        $latest = $item->{id} if $item->{id} gt $latest;
    }
    for (1 .. 16) {
        my $random = Orm::Broker::FleetBackupJobStore::_random_id();
        return undef if !defined($random) || $random !~ /\A[a-f0-9]{32}\z/;
        my $candidate = sprintf('snapshot-%010d-%s.rdb', time(), substr($random, 0, 8));
        return $candidate if $candidate gt $latest;
    }
    return undef;
}

sub _claimed_outcome {
    my ($self, $job, $row, $worker, $planned, $result, $reason) = @_;
    my ($claim, $state) = $self->{store}->claim_target(
        $job->{id}, $row->{name}, $planned, $worker);
    return _result(0, 'unavailable') if $state ne 'valid';
    return { claim => $claim, result => $result, reason => $reason };
}

sub _run_target {
    my ($self, $job, $row, $worker) = @_;
    my $claim;
    my $response = $self->{manager}->with_fleet_backup_admission(sub {
        my ($admission) = @_;
        my $account = eval { $self->{resolver}->resolve_name($row->{name}) };
        if (ref($account) ne 'HASH' || ($account->{name} // '') ne $row->{name}
            || ($account->{uid} // '') ne $row->{uid}
            || ($account->{gid} // '') ne $row->{gid}
            || !$self->{manager}->_fleet_instance_matches($row)) {
            my $planned = $self->_planned_id([]);
            return _result(0, 'unavailable') if !defined($planned);
            my $result = $self->_claimed_outcome($job, $row, $worker,
                $planned, 'skipped', 'target_changed');
            $claim = $result->{claim} if ref($result->{claim}) eq 'HASH';
            return $result;
        }
        my $backups = $self->{manager}->backups($account);
        if (ref($backups) ne 'HASH' || !$backups->{success}
            || ref($backups->{backups}) ne 'ARRAY') {
            my $planned = $self->_planned_id([]);
            return _result(0, 'unavailable') if !defined($planned);
            my $result = $self->_claimed_outcome($job, $row, $worker,
                $planned, 'unknown', 'outcome_unverified');
            $claim = $result->{claim} if ref($result->{claim}) eq 'HASH';
            return $result;
        }
        my $planned = $self->_planned_id($backups->{backups});
        return _result(0, 'unavailable') if !defined($planned);
        my $reserved = $self->{manager}->reserve_fleet_backup_target($account, $admission);
        return _result(0, 'rate_limited') if ref($reserved) eq 'HASH'
            && ($reserved->{status} // '') eq 'rate_limited';
        return _result(0, 'unavailable') if ref($reserved) ne 'HASH'
            || ($reserved->{status} // '') ne 'ok'
            || ref($reserved->{tokens}) ne 'HASH'
            || !defined($reserved->{tokens}{$row->{name}});
        my $token = $reserved->{tokens}{$row->{name}};
        my $claimed = $self->_claimed_outcome($job, $row, $worker,
            $planned, 'unknown', 'outcome_unverified');
        $claim = $claimed->{claim} if ref($claimed->{claim}) eq 'HASH';
        if (!defined($claim)) {
            $self->{manager}->release_backup_reservation($token);
            return $claimed;
        }
        my $created = $self->{manager}->create_fleet_backup_target(
            $row, $planned, $token, $admission);
        return { claim => $claim, result => 'unknown', reason => 'outcome_unverified' }
            if ref($created) ne 'HASH';
        if (JSON::PP::is_bool($created->{success}) && $created->{success}) {
            my $proof = $self->{manager}->prove_fleet_backup_retained(
                $row, $planned, $admission);
            return { claim => $claim, result => 'completed', reason => 'none',
                verified => $planned } if ref($proof) eq 'HASH'
                && JSON::PP::is_bool($proof->{success}) && $proof->{success}
                && JSON::PP::is_bool($proof->{retained}) && $proof->{retained}
                && ref($proof->{backup}) eq 'HASH'
                && ($proof->{backup}{id} // '') eq $planned;
            return { claim => $claim, result => 'unknown', reason => 'outcome_unverified' };
        }
        my $error = $created->{error} // '';
        return { claim => $claim, result => 'skipped', reason => 'target_changed' }
            if $error eq 'target_changed';
        my %known_failure = (
            backup_failed => 'backup_failed', backup_invalid => 'backup_invalid',
            backup_validation_unavailable => 'validation_unavailable',
        );
        return { claim => $claim, result => 'failed', reason => $known_failure{$error} }
            if exists($known_failure{$error});
        return { claim => $claim, result => 'unknown', reason => 'outcome_unverified' };
    });
    return ref($response) eq 'HASH' && defined($response->{outcome})
        ? $response : _result(0, 'unavailable') if !defined($claim);
    my $result = ref($response) eq 'HASH' ? ($response->{result} // '') : '';
    my ($record, $state);
    if ($result eq 'unknown' || $result !~ /\A(?:completed|failed|skipped)\z/) {
        ($record, $state) = $self->{store}->mark_claim_unknown(
            $job->{id}, $row->{name}, $claim->{operation_id}, $worker);
    } else {
        ($record, $state) = $self->{store}->record_target_result(
            $job->{id}, $row->{name}, $claim->{operation_id}, $result,
            $response->{reason}, $response->{verified}, $worker);
    }
    return _result(0, 'unavailable') if $state ne 'valid';
    return _result(1, 'target_recorded', target => $row->{name}, state => $record->{state});
}

sub _run_locked {
    my ($self, $worker) = @_;
    my ($job, $state) = $self->{store}->read_active();
    return _result(0, 'unavailable') if $state ne 'valid' || ref($job) ne 'HASH';
    return _result(0, 'not_ready') if $job->{state} !~ /\A(?:ready|running)\z/;
    if ($job->{state} eq 'running') {
        my (undef, $interrupted) = $self->{store}->mark_interrupted_unknown($job->{id}, $worker);
        return _result(0, 'unavailable') if $interrupted ne 'valid';
    }
    my ($seals, $seal_state) = $self->{store}->read_seals($job->{id});
    return _result(0, 'unavailable') if $seal_state ne 'valid'
        || ref($seals) ne 'HASH' || ref($seals->{rows}) ne 'ARRAY';
    my $outcomes = $seals->{outcomes};
    my $eligible = 0;
    for my $row (@{$seals->{rows}}) {
        next if $row->{classification} ne 'eligible';
        my $pending = !defined($outcomes) || $outcomes->[$eligible][0] eq 'pending';
        ++$eligible;
        next if !$pending;
        return $self->_run_target($job, $row, $worker);
    }
    my ($finished, $finish_state) = $self->{store}->finish_job($job->{id}, $worker);
    return _result(0, 'unavailable') if $finish_state ne 'valid';
    return _result(1, 'job_finished', state => $finished->{state},
        completed => 0 + $finished->{counts}{completed},
        unknown => 0 + $finished->{counts}{unknown});
}

sub run {
    my ($self) = @_;
    return _result(0, 'unavailable') if $^O ne 'linux' || $> != 0
        || !defined($self->{store}) || !defined($self->{manager})
        || !defined($self->{resolver});
    my ($result, $state) = $self->{store}->with_worker_lock(sub {
        my ($worker) = @_;
        return ($self->_run_locked($worker), 'valid');
    });
    return _result(0, $state eq 'busy' ? 'busy' : 'unavailable')
        if $state ne 'valid' || ref($result) ne 'HASH';
    return $result;
}

1;
