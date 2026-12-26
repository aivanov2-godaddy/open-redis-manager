package Orm::Broker::MaintenanceDenialAudit;
use strict;
use warnings;
use Errno qw(EINTR);
use Fcntl qw(FD_CLOEXEC F_GETFD F_SETFD);
use Sys::Syslog qw(openlog syslog closelog LOG_NOTICE);
use Orm::Broker::MaintenanceWorker ();

# Rejected fleet maintenance requests have best-effort audit telemetry. The
# broker never waits for admission, syslog, or a fork to answer a rejection.
# An attempt spends both budgets even if the private IPC write fails.
my $UID_INTERVAL = 60;
my $GLOBAL_INTERVAL = 5;
my $ROOT_PENDING_INTERVAL = 120;
my $MAX_UIDS = 32;
my $MAX_COMMAND_BYTES = 16;

sub new {
    return bless { next_uid => {}, next_global => 0, cooldown_until => 0,
        root_pending_until => 0 }, shift;
}

sub spawn {
    my ($class, $admit) = @_;
    return undef if ref($admit) ne 'CODE';
    return Orm::Broker::MaintenanceWorker::_spawn_private_worker(
        'Orm::Broker::MaintenanceWorker', sub { _child_main($_[0], $admit) }
    );
}

sub queue {
    my ($self, $worker, $uid, $kind, $now, $busy) = @_;
    return 0 if !defined($worker) || $worker->{dead} || $busy
        || !defined($now) || $now < $self->{cooldown_until}
        || !defined($kind) || $kind !~ /\A[DR]\z/
        || !defined($uid) || $uid !~ /\A(?:0|[1-9][0-9]{0,9})\z/
        || $uid > 4294967295;
    return 0 if $uid != 0 && $self->root_pending($now);
    for my $old_uid (keys %{$self->{next_uid}}) {
        delete $self->{next_uid}->{$old_uid}
            if $self->{next_uid}->{$old_uid} <= $now;
    }
    return 0 if $now < $self->{next_global}
        || exists($self->{next_uid}->{$uid})
        || scalar(keys %{$self->{next_uid}}) >= $MAX_UIDS;
    $self->{next_global} = $now + $GLOBAL_INTERVAL;
    $self->{next_uid}->{$uid} = $now + $UID_INTERVAL;
    my $sent = eval { $worker->send_request("$kind:$uid\n") };
    return $sent ? 1 : -1;
}

# A root rate-limit audit gets one fixed, expiring slot. It never writes a
# second command while another audit is in flight, and non-root floods cannot
# consume the next global slot while this root audit is waiting.
sub reserve_root {
    my ($self, $now) = @_;
    return 0 if !defined($now) || $now < 0;
    return 1 if $self->root_pending($now);
    return 0 if ($self->{next_uid}->{0} // 0) > $now;
    $self->{root_pending_until} = $now + $ROOT_PENDING_INTERVAL;
    return 1;
}

sub root_pending {
    my ($self, $now) = @_;
    if ($self->{root_pending_until} <= $now) {
        $self->{root_pending_until} = 0;
        return 0;
    }
    return 1;
}

sub queue_root {
    my ($self, $worker, $now, $busy) = @_;
    return 0 if !$self->root_pending($now);
    my $queued = $self->queue($worker, 0, 'R', $now, $busy);
    $self->{root_pending_until} = 0 if $queued != 0;
    return $queued;
}

sub cooldown {
    my ($self, $now) = @_;
    $self->{cooldown_until} = $now + $UID_INTERVAL;
}

sub _child_main {
    my ($socket, $admit) = @_;
    local $SIG{PIPE} = 'IGNORE';
    my $buffer = '';
    while (1) {
        while (index($buffer, "\n") < 0) {
            my $piece = '';
            my $got = sysread($socket, $piece, $MAX_COMMAND_BYTES);
            return 1 if defined($got) && $got == 0 && $buffer eq '';
            next if !defined($got) && $! == EINTR;
            return 0 if !defined($got) || $got == 0;
            $buffer .= $piece;
            return 0 if length($buffer) > $MAX_COMMAND_BYTES;
        }
        my $newline = index($buffer, "\n");
        my $command = substr($buffer, 0, $newline + 1, '');
        return 0 if $command !~ /\A([DR]):(0|[1-9][0-9]{0,9})\n\z/
            || $2 > 4294967295;
        my ($kind, $uid) = ($1, $2);
        my $lock = eval { $admit->() };
        my $admitted = defined($lock) && defined(fileno($lock));
        if ($admitted) {
            my $flags = fcntl($lock, F_GETFD, 0);
            $admitted = defined($flags) && fcntl($lock, F_SETFD, $flags | FD_CLOEXEC);
        }
        my $logged = $admitted && eval { _write_audit($uid, $kind) };
        my $reply = $logged ? "A\n" : "F\n";
        my $sent = syswrite($socket, $reply);
        return 0 if !defined($sent) || $sent != length($reply);
        # Keep admission until the parent consumes the internal result. A
        # timeout kills the confirmed group and releases the lock with it.
        my $ack = '';
        my $got;
        do { $got = sysread($socket, $ack, 1) }
            while !defined($got) && $! == EINTR;
        return 0 if !defined($got) || $got != 1 || $ack ne 'A';
        return 0 if defined($lock) && !close($lock);
    }
}

sub _write_audit {
    my ($uid, $kind) = @_;
    my $outcome = $kind eq 'D' ? 'not_authorized' : 'rate_limited';
    my $logged = eval {
        openlog('orm-broker', 'pid', 'authpriv');
        syslog(LOG_NOTICE,
            'fleet_operation actor_uid=%s account=%s action=%s result=%s state=%s',
            $uid, 'global', 'maintenance.scan', $outcome, 'unavailable') or die 'audit unavailable';
        closelog();
        1;
    };
    eval { closelog(); };
    return $logged ? 1 : 0;
}

1;
