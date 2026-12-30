package Orm::Broker::FleetBackupStepWorker;
use strict;
use warnings;
use JSON::PP ();
use Scalar::Util qw(blessed);

# One invocation advances at most one audited fleet stage. The stage workers
# re-read the store and enforce their own state, identity, and lock boundaries.
sub new {
    my ($class, %args) = @_;
    return bless {
        store => $args{store},
        names => $args{names},
        preflight => $args{preflight},
        target => $args{target},
        admission_call => $args{admission_call} // sub {
            require Orm::Broker::Server;
            return Orm::Broker::Server::_acquire_maintenance_admission(
                '/var/cpanel/orm/updates/maintenance.lock',
                '/var/cpanel/orm/updates/maintenance.json', 0, 0,
            );
        },
    }, $class;
}

sub _result {
    my ($success, $stage, $outcome) = @_;
    return {
        success => $success ? JSON::PP::true : JSON::PP::false,
        stage => $stage,
        outcome => $outcome,
    };
}

sub run {
    my ($self) = @_;
    return $self->_admitted(sub { $self->_run_under_admission() });
}

# The manual CLIs request exactly one stage and retain its detailed receipt.
# Never fall through to automatic dispatch if that stage is out of sequence.
sub run_stage {
    my ($self, $stage) = @_;
    my $failure = { success => JSON::PP::false, outcome => 'unavailable' };
    return $failure if @_ != 2 || !defined($stage) || ref($stage)
        || $stage !~ /\A(?:names|preflight|target)\z/;
    return $self->_admitted(sub {
        my $result = $self->{$stage}->run();
        return $failure if ref($result) ne 'HASH' || !JSON::PP::is_bool($result->{success})
            || !defined($result->{outcome}) || ref($result->{outcome});
        return $result;
    }, $failure);
}

sub initialize_queue {
    my ($self) = @_;
    return _result(0, 'none', 'unavailable') if @_ != 1;
    return $self->_admitted(sub {
        my ($ready, $state) = $self->{store}->initialize_empty_queue();
        return _result(0, 'none', 'unavailable')
            if !$ready || !defined($state) || $state ne 'ready';
        return _result(1, 'none', 'initialized');
    });
}

sub _admitted {
    my ($self, $action, $failure) = @_;
    $failure //= _result(0, 'none', 'unavailable');
    return $failure
        if $^O ne 'linux' || $> != 0 || !defined($self->{store});
    # A manually started systemd one-shot must share the same admission fence
    # as broker submissions for its entire lifetime, including name/preflight
    # stages that do not call the instance manager's target admission helper.
    my $admission = eval { $self->{admission_call}->() };
    my $admission_failed = $@;
    my $admission_fd = eval { fileno($admission) };
    return $failure
        if $admission_failed || $@ || !defined($admission_fd);
    my $result = eval { $action->() };
    my $failed = $@;
    my $closed = close($admission);
    return $failure
        if $failed || !$closed || ref($result) ne 'HASH';
    return $result;
}

sub _run_under_admission {
    my ($self) = @_;
    my ($job, $status) = eval { $self->{store}->read_active() };
    return _result(0, 'none', 'unavailable')
        if $@ || !defined($status) || ref($status);
    return _result(1, 'none', 'idle')
        if $status eq 'absent' && !defined($job);
    return _result(0, 'none', 'unavailable')
        if $status ne 'valid' || ref($job) ne 'HASH'
        || !defined($job->{id}) || ref($job->{id})
        || $job->{id} !~ /\A[a-f0-9]{32}\z/
        || !defined($job->{state}) || ref($job->{state});

    my ($stage, $worker);
    if ($job->{state} eq 'queued') {
        ($stage, $worker) = ('names', $self->{names});
    } elsif ($job->{state} eq 'inventory') {
        ($stage, $worker) = ('preflight', $self->{preflight});
    } elsif ($job->{state} eq 'ready' || $job->{state} eq 'running') {
        ($stage, $worker) = ('target', $self->{target});
    } else {
        return _result(0, 'none', 'unavailable');
    }
    return _result(0, $stage, 'unavailable')
        if !blessed($worker) || !$worker->can('run');
    my $stage_result = eval { $worker->run() };
    return _result(0, $stage, 'unavailable')
        if $@ || ref($stage_result) ne 'HASH'
        || !JSON::PP::is_bool($stage_result->{success})
        || !defined($stage_result->{outcome})
        || ref($stage_result->{outcome});

    my %completed = (
        names => { names_sealed => 1 },
        preflight => { preflight_progress => 1, inventory_sealed => 1 },
        target => { target_recorded => 1, job_finished => 1 },
    );
    my $outcome = $stage_result->{outcome};
    return _result(1, $stage, $outcome)
        if $stage_result->{success} && $completed{$stage}{$outcome};
    return _result(1, $stage, 'deferred')
        if !$stage_result->{success} && $stage eq 'target'
        && ($outcome eq 'rate_limited' || $outcome eq 'busy');
    return _result(0, $stage, 'inventory_unknown')
        if !$stage_result->{success} && $stage ne 'target'
        && $outcome eq 'inventory_unknown';
    return _result(0, $stage, 'unavailable');
}

1;
