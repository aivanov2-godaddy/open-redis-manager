package Orm::Broker::MaintenanceWorker;
use strict;
use warnings;
use Errno qw(EAGAIN EWOULDBLOCK EINTR);
use Fcntl qw(FD_CLOEXEC F_GETFD F_GETFL F_SETFD F_SETFL O_NONBLOCK);
use JSON::PP ();
use POSIX qw(WNOHANG);
use Socket qw(AF_UNIX SOCK_STREAM);
use Orm::Broker::FleetInventory;
use Orm::Broker::Protocol qw(parse_request encode_response);

# The worker is deliberately long-lived: the private FleetInventory job never
# crosses IPC or gets copied back into the broker after a failed page.
my $MAX_REPLY_BYTES = 32768;
my $MAX_REQUEST_BYTES = 128;
my @COUNT_KEYS = qw(identity_unavailable manifest_unavailable metrics_stale
    metrics_unavailable scan_unavailable service_failed service_running
    service_stopped service_transitioning service_unavailable);
my %ALLOWED_FAILURE = map { $_ => 1 } qw(audit_unavailable invalid_request
    inventory_changed inventory_unavailable job_expired job_unavailable operation_failed);

sub spawn {
    my ($class, $factory) = @_;
    return undef if $^O ne 'linux' || ref($factory) ne 'CODE';
    socketpair(my $parent, my $child, AF_UNIX, SOCK_STREAM, 0) or return undef;
    for my $socket ($parent, $child) {
        my $flags = fcntl($socket, F_GETFD, 0);
        if (!defined($flags) || !fcntl($socket, F_SETFD, $flags | FD_CLOEXEC)) {
            close($parent);
            close($child);
            return undef;
        }
    }
    my $pid = fork();
    if (!defined($pid)) {
        close($parent);
        close($child);
        return undef;
    }
    if ($pid == 0) {
        close($parent);
        POSIX::setpgid(0, 0) == 0 or POSIX::_exit(1);
        my $code = eval { _child_main($child, $factory) } ? 0 : 1;
        POSIX::_exit($code);
    }
    close($child);
    my $flags = fcntl($parent, F_GETFL, 0);
    if (!defined($flags) || !fcntl($parent, F_SETFL, $flags | O_NONBLOCK)) {
        kill 9, $pid;
        close($parent);
        return bless { pid => $pid, socket => undef, group_confirmed => 0, dead => 1 }, $class;
    }
    my $group_confirmed = POSIX::setpgid($pid, $pid) == 0
        || (eval { getpgrp($pid) } // -1) == $pid;
    if (!$group_confirmed) {
        kill 9, $pid;
        close($parent);
        return bless { pid => $pid, socket => undef, group_confirmed => 0, dead => 1 }, $class;
    }
    return bless {
        pid => $pid, socket => $parent, group_confirmed => $group_confirmed ? 1 : 0,
        dead => 0, buffer => '',
    }, $class;
}

sub _child_main {
    my ($socket, $factory) = @_;
    local $SIG{PIPE} = 'IGNORE';
    return 0 if !_close_inherited_fds(fileno($socket));
    my $inventory = eval { $factory->() };
    return 0 if !defined($inventory);
    my $buffer = '';
    while (1) {
        my $newline = index($buffer, "\n");
        while ($newline < 0) {
            my $piece = '';
            my $got = sysread($socket, $piece, 128);
            return 1 if defined($got) && $got == 0;
            next if !defined($got) && $! == EINTR;
            return 0 if !defined($got);
            $buffer .= $piece;
            return 0 if length($buffer) > $MAX_REQUEST_BYTES;
            $newline = index($buffer, "\n");
        }
        my $frame = substr($buffer, 0, $newline + 1, '');
        my $request = parse_request($frame);
        return 0 if !$request || $request->{operation} !~ /\Afleet\.maintenance\.(?:start|next|cancel)\z/;
        my $method = $request->{operation} eq 'fleet.maintenance.start' ? 'maintenance_start'
            : $request->{operation} eq 'fleet.maintenance.next' ? 'maintenance_next'
            : 'maintenance_cancel';
        my $result = eval { $inventory->$method($request->{job_id}) };
        $result = { error => 'operation_failed', success => JSON::PP::false, version => 1 }
            if ref($result) ne 'HASH';
        my $reply = encode_response($result);
        return 0 if !defined($reply) || length($reply) > $MAX_REPLY_BYTES;
        while (length($reply)) {
            my $sent = syswrite($socket, $reply);
            next if !defined($sent) && $! == EINTR;
            return 0 if !defined($sent) || !$sent;
            substr($reply, 0, $sent, '');
        }
    }
}

sub _close_inherited_fds {
    my ($keep) = @_;
    opendir(my $directory, '/proc/self/fd') or return 0;
    my @fds = grep { /\A[0-9]+\z/ && $_ > 2 && $_ != $keep } readdir($directory);
    closedir($directory) or return 0;
    for my $fd (@fds) {
        # No Perl handle destruction runs in this fork; exit uses _exit.
        POSIX::close($fd);
    }
    return 1;
}

sub send_request {
    my ($self, $frame) = @_;
    return 0 if $self->{dead} || !defined($self->{socket})
        || !defined($frame) || length($frame) > $MAX_REQUEST_BYTES
        || $frame !~ /\n\z/;
    local $SIG{PIPE} = 'IGNORE';
    my $sent = syswrite($self->{socket}, $frame);
    return defined($sent) && $sent == length($frame) ? 1 : 0;
}

# Called only after select says the socket is readable.  A malformed, oversized,
# or closed stream is fatal; the broker discards the worker and its job state.
sub read_reply {
    my ($self) = @_;
    return ('error', undef) if $self->{dead} || !defined($self->{socket});
    my $piece = '';
    my $got = sysread($self->{socket}, $piece, 8192);
    return ('pending', undef) if !defined($got) && ($! == EAGAIN || $! == EWOULDBLOCK || $! == EINTR);
    return ('error', undef) if !defined($got) || $got == 0;
    $self->{buffer} .= $piece;
    return ('error', undef) if length($self->{buffer}) > $MAX_REPLY_BYTES;
    my $newline = index($self->{buffer}, "\n");
    return ('pending', undef) if $newline < 0;
    return ('error', undef) if $newline != length($self->{buffer}) - 1;
    my $reply = $self->{buffer};
    $self->{buffer} = '';
    return ('ready', $reply);
}

sub reap {
    my ($self) = @_;
    return 1 if !defined($self->{pid});
    my $result = waitpid($self->{pid}, WNOHANG);
    if ($result == $self->{pid} || ($result == -1 && $! != EINTR)) {
        $self->{pid} = undef;
        $self->{dead} = 1;
        if (defined($self->{socket})) {
            close($self->{socket});
            $self->{socket} = undef;
        }
        return 1;
    }
    return 0;
}

sub stop {
    my ($self) = @_;
    $self->{dead} = 1;
    if (defined($self->{socket})) {
        close($self->{socket});
        $self->{socket} = undef;
    }
    if (defined($self->{pid})) {
        kill 9, -$self->{pid} if $self->{group_confirmed};
        kill 9, $self->{pid};
        $self->reap();
    }
}

sub validate_reply {
    my ($class, $raw, $request, $previous) = @_;
    return undef if !defined($raw) || length($raw) > $MAX_REPLY_BYTES || $raw !~ /\n\z/;
    my $value = eval { JSON::PP->new->utf8->decode(substr($raw, 0, -1)) };
    return undef if ref($value) ne 'HASH' || !JSON::PP::is_bool($value->{success})
        || !defined($value->{version}) || ref($value->{version}) || $value->{version} ne '1';
    return undef if (encode_response($value) // '') ne $raw;
    if (!$value->{success}) {
        return undef if _keys($value) ne 'error,success,version'
            || !defined($value->{error}) || ref($value->{error}) || !$ALLOWED_FAILURE{$value->{error}};
        return { raw => $raw, state => undef, retire => 1 };
    }
    if ($request->{operation} eq 'fleet.maintenance.cancel') {
        return undef if _keys($value) ne 'cancelled,success,version'
            || !JSON::PP::is_bool($value->{cancelled}) || !$value->{cancelled};
        return { raw => $raw, state => undef };
    }
    return undef if _keys($value) ne 'audit_logged,counts,coverage,entries,job_id,remaining,scanned,success,total,version'
        || !JSON::PP::is_bool($value->{audit_logged}) || !$value->{audit_logged}
        || !defined($value->{job_id}) || ref($value->{job_id}) || $value->{job_id} !~ /\A[a-f0-9]{32}\z/
        || !defined($value->{coverage}) || ref($value->{coverage}) || $value->{coverage} !~ /\A(?:complete|partial)\z/
        || ref($value->{counts}) ne 'HASH' || _keys($value->{counts}) ne join(',', @COUNT_KEYS)
        || ref($value->{entries}) ne 'ARRAY' || @{$value->{entries}} > 16;
    for my $field (qw(scanned total remaining)) {
        return undef if !_bounded_integer($value->{$field}, 10000);
    }
    return undef if $value->{scanned} > $value->{total}
        || $value->{remaining} != $value->{total} - $value->{scanned}
        || ($value->{coverage} eq 'complete' && $value->{remaining} != 0);
    my $sum = 0;
    for my $key (@COUNT_KEYS) {
        return undef if !_bounded_integer($value->{counts}->{$key}, 10000);
        $sum += $value->{counts}->{$key};
    }
    return undef if $sum != $value->{scanned};
    my %seen = defined($previous) && $previous->{job_id} eq $value->{job_id}
        ? %{$previous->{seen}} : ();
    for my $row (@{$value->{entries}}) {
        return undef if ref($row) ne 'HASH' || !defined($row->{username}) || ref($row->{username})
            || $row->{username} !~ /\A[a-zA-Z0-9_-]{1,16}\z/ || $seen{$row->{username}}++
            || !_public_row($row);
    }
    return undef if $request->{operation} eq 'fleet.maintenance.next'
        && (!defined($previous) || $request->{job_id} ne $value->{job_id});
    my $prior_scanned = 0;
    my $prior_identity_unavailable = 0;
    if (defined($previous) && $previous->{job_id} eq $value->{job_id}) {
        $prior_scanned = $previous->{scanned};
        $prior_identity_unavailable = $previous->{counts}->{identity_unavailable};
        return undef if $value->{total} != $previous->{total}
            || $value->{scanned} < $previous->{scanned}
            || $value->{scanned} - $previous->{scanned} > 16
            || @{$value->{entries}} > $value->{scanned} - $previous->{scanned};
        for my $key (@COUNT_KEYS) {
            return undef if $value->{counts}->{$key} < $previous->{counts}->{$key};
        }
    }
    return undef if @{$value->{entries}}
        != ($value->{scanned} - $prior_scanned)
            - ($value->{counts}->{identity_unavailable} - $prior_identity_unavailable);
    my $state = {
        job_id => $value->{job_id}, total => $value->{total}, scanned => $value->{scanned},
        counts => { %{$value->{counts}} }, seen => \%seen,
    };
    return { raw => $raw, state => $state };
}

sub _keys { return join(',', sort keys %{$_[0]}); }
sub _public_row {
    my ($row) = @_;
    return 0 if _keys($row) ne 'backend,finding,metrics_coverage,state,username';
    if (($row->{finding} // '') eq 'scan_unavailable') {
        return ($row->{backend} // '') eq 'unknown'
            && ($row->{state} // '') eq 'unavailable'
            && ($row->{metrics_coverage} // '') eq 'unknown';
    }
    return Orm::Broker::FleetInventory::_valid_maintenance_row($row, $row->{username});
}
sub _bounded_integer {
    my ($value, $max) = @_;
    return defined($value) && !ref($value) && $value =~ /\A(?:0|[1-9][0-9]{0,4})\z/
        && $value <= $max;
}

1;
