package Orm::Broker::MaintenanceWorker;
use strict;
use warnings;
use Errno qw(EAGAIN EWOULDBLOCK EINTR);
use Fcntl qw(FD_CLOEXEC F_GETFD F_GETFL F_SETFD F_SETFL O_NONBLOCK);
use IO::Select;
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
    my ($class, $factory, $admit) = @_;
    # No caller may construct a scan worker without a shared update fence.
    return undef if $^O ne 'linux' || ref($factory) ne 'CODE' || ref($admit) ne 'CODE';
    return _spawn_private_worker($class, sub { _child_main($_[0], $factory, $admit) });
}

# Shared process-group bootstrap for the scan worker and the audit-only worker.
# No client descriptor is inherited by a released child, including the listener
# when the audit worker is pre-spawned after broker bind.
sub _spawn_private_worker {
    my ($class, $child_main) = @_;
    return undef if $^O ne 'linux' || ref($child_main) ne 'CODE';
    socketpair(my $parent, my $child, AF_UNIX, SOCK_STREAM, 0) or return undef;
    my ($gate_reader, $gate_writer);
    if (!pipe($gate_reader, $gate_writer)) {
        close($parent);
        close($child);
        return undef;
    }
    for my $socket ($parent, $child, $gate_reader, $gate_writer) {
        my $flags = fcntl($socket, F_GETFD, 0);
        if (!defined($flags) || !fcntl($socket, F_SETFD, $flags | FD_CLOEXEC)) {
            close($parent);
            close($child);
            close($gate_reader);
            close($gate_writer);
            return undef;
        }
    }
    my $pid = fork();
    if (!defined($pid)) {
        close($parent);
        close($child);
        close($gate_reader);
        close($gate_writer);
        return undef;
    }
    if ($pid == 0) {
        close($parent);
        close($gate_writer);
        POSIX::_exit(1) if !_close_inherited_fds(fileno($child), fileno($gate_reader));
        POSIX::setpgid(0, 0) == 0 or POSIX::_exit(1);
        # Tell the parent that even a timer-driven respawn with connected
        # clients has closed every inherited listener/client descriptor.
        my $ready = syswrite($child, 'R');
        POSIX::_exit(1) if !defined($ready) || $ready != 1;
        # A failed parent-side group confirmation can only kill an idle child.
        # Never construct an inventory or spawn a CLI until the parent releases
        # this gate after it has a safe process-group target for timeouts.
        my $release = '';
        my $got;
        do { $got = sysread($gate_reader, $release, 1) }
            while !defined($got) && $! == EINTR;
        POSIX::_exit(1) if !defined($got) || $got != 1 || $release ne 'G';
        close($gate_reader);
        my $code = eval { $child_main->($child) } ? 0 : 1;
        POSIX::_exit($code);
    }
    close($child);
    close($gate_reader);
    my $flags = fcntl($parent, F_GETFL, 0);
    if (!defined($flags) || !fcntl($parent, F_SETFL, $flags | O_NONBLOCK)) {
        kill 9, $pid;
        close($parent);
        close($gate_writer);
        return bless { pid => $pid, socket => undef, group_confirmed => 0, dead => 1 }, $class;
    }
    my $ready = IO::Select->new($parent)->can_read(0.5);
    my $ready_byte = '';
    my $ready_length = $ready ? sysread($parent, $ready_byte, 1) : undef;
    if (!defined($ready_length) || $ready_length != 1 || $ready_byte ne 'R') {
        kill 9, $pid;
        close($parent);
        close($gate_writer);
        return bless { pid => $pid, socket => undef, group_confirmed => 0, dead => 1 }, $class;
    }
    my $group_confirmed = POSIX::setpgid($pid, $pid) == 0
        || (eval { getpgrp($pid) } // -1) == $pid;
    if (!$group_confirmed) {
        kill 9, $pid;
        close($parent);
        close($gate_writer);
        return bless { pid => $pid, socket => undef, group_confirmed => 0, dead => 1 }, $class;
    }
    my $identity = _leader_fields($pid);
    if (!defined($identity) || $identity->{group} != $pid) {
        kill 9, $pid;
        close($parent);
        close($gate_writer);
        return bless { pid => $pid, socket => undef, group_confirmed => 0, dead => 1 }, $class;
    }
    my $released;
    {
        local $SIG{PIPE} = 'IGNORE';
        $released = syswrite($gate_writer, 'G');
    }
    close($gate_writer);
    if (!defined($released) || $released != 1) {
        kill 9, -$pid;
        kill 9, $pid;
        close($parent);
        return bless {
            pid => $pid, socket => undef, group_confirmed => 1,
            start_ticks => $identity->{start}, dead => 1,
        }, $class;
    }
    return bless {
        pid => $pid, socket => $parent, group_confirmed => $group_confirmed ? 1 : 0,
        start_ticks => $identity->{start}, dead => 0, buffer => '',
    }, $class;
}

sub _child_main {
    my ($socket, $factory, $admit) = @_;
    local $SIG{PIPE} = 'IGNORE';
    return 0 if !_close_inherited_fds(fileno($socket));
    my $inventory;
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
        my $lock = eval { $admit->() };
        my $admitted = defined($lock) && defined(fileno($lock));
        if ($admitted) {
            my $flags = fcntl($lock, F_GETFD, 0);
            $admitted = defined($flags) && fcntl($lock, F_SETFD, $flags | FD_CLOEXEC);
        }
        $inventory = eval { $factory->() } if $admitted && !defined($inventory);
        my $method = $request->{operation} eq 'fleet.maintenance.start' ? 'maintenance_start'
            : $request->{operation} eq 'fleet.maintenance.next' ? 'maintenance_next'
            : 'maintenance_cancel';
        my @args = $request->{operation} eq 'fleet.maintenance.next'
            ? ($request->{job_id}, $request->{after_scanned}) : ($request->{job_id});
        my $result = $admitted && defined($inventory)
            ? eval { $inventory->$method(@args) } : undef;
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
        # The broker ACKs only after it has validated and handled the client
        # reply. The update admission lease stays held until that point.
        my $ack = '';
        my $got;
        do { $got = sysread($socket, $ack, 1) }
            while !defined($got) && $! == EINTR;
        return 0 if !defined($got) || $got != 1 || $ack ne 'A';
        return 0 if !defined($lock) || !close($lock);
    }
}

sub _close_inherited_fds {
    my %keep = map { $_ => 1 } @_;
    opendir(my $directory, '/proc/self/fd') or return 0;
    my $directory_fd = fileno($directory);
    my @fds = grep { /\A[0-9]+\z/ && $_ > 2 && !$keep{$_}
        && $_ != $directory_fd } readdir($directory);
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

sub acknowledge_reply {
    my ($self) = @_;
    return 0 if $self->{dead} || !defined($self->{socket});
    local $SIG{PIPE} = 'IGNORE';
    my $sent = syswrite($self->{socket}, 'A');
    return defined($sent) && $sent == 1 ? 1 : 0;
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
    # Do not reap a worker leader before its descendants have been signalled:
    # once waitpid consumes that PID, its process-group ID is no longer a safe
    # cleanup target. A healthy idle worker stays alive with its scan cursor.
    if ($self->{group_confirmed}) {
        my $fields = _leader_fields($self->{pid});
        return 0 if !defined($fields) || $fields->{group} != $self->{pid}
            || $fields->{start} ne $self->{start_ticks}
            || $fields->{state} !~ /\A(?:Z|X)\z/;
        kill 9, -$self->{pid};
    }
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
        my $fields = _leader_fields($self->{pid});
        kill 9, -$self->{pid} if $self->{group_confirmed}
            && defined($fields) && $fields->{group} == $self->{pid}
            && $fields->{start} eq $self->{start_ticks};
        # This is still our direct, unreaped child in the supported broker.
        # A future caller with an independent SIGCHLD reaper must not use this
        # module without an equivalent child-ownership contract.
        kill 9, $self->{pid};
        $self->reap();
    }
}

sub _leader_fields {
    my ($pid) = @_;
    return undef if !defined($pid) || $pid !~ /\A[1-9][0-9]{0,9}\z/;
    open(my $file, '<', "/proc/$pid/stat") or return undef;
    my $line = <$file>;
    close($file);
    return undef if !defined($line) || $line !~ /\A[0-9]+ \(.*\) (.*)\z/s;
    my @fields = split /\s+/, $1;
    return undef if @fields < 20 || $fields[2] !~ /\A[0-9]+\z/
        || $fields[19] !~ /\A[1-9][0-9]{0,20}\z/;
    return { state => $fields[0], group => 0 + $fields[2], start => $fields[19] };
}

# FleetInventory rejects an obsolete job ID before touching the current scan.
# A cursor mismatch also leaves it intact, but expiry and inventory changes
# take precedence in the child. Keep only the already validated parent state
# for those two precise rejections so the server can ACK the error normally.
sub _rejected_stale_request {
    my ($request, $previous, $error) = @_;
    return 0 if !defined($previous) || !defined($request->{job_id}) || ref($request->{job_id})
        || $request->{job_id} !~ /\A[a-f0-9]{32}\z/;
    my $next = $request->{operation} eq 'fleet.maintenance.next';
    return 0 if !$next && $request->{operation} ne 'fleet.maintenance.cancel';
    return 0 if $next && !_bounded_integer($request->{after_scanned}, 10000);
    return $error eq 'job_unavailable' if $request->{job_id} ne $previous->{job_id};
    return 0 if !$next || $error ne 'invalid_request';
    my $cursor = $request->{after_scanned};
    return $cursor != $previous->{scanned}
        && !($previous->{before_scanned} > 0 && $cursor == $previous->{before_scanned});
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
        return { raw => $raw, state => $previous }
            if _rejected_stale_request($request, $previous, $value->{error});
        return { raw => $raw, state => undef, retire => 1 };
    }
    if ($request->{operation} eq 'fleet.maintenance.cancel') {
        return undef if _keys($value) ne 'cancelled,success,version'
            || !JSON::PP::is_bool($value->{cancelled}) || !$value->{cancelled};
        return { raw => $raw, state => undef };
    }
    # A worker may have completed a page even when WHM never received it.
    # Only the exact previously validated frame may be replayed for the same
    # client cursor; otherwise a repeated request cannot advance invisibly.
    if (defined($previous) && defined($previous->{raw}) && $raw eq $previous->{raw}) {
        return { raw => $raw, state => $previous }
            if $request->{operation} eq 'fleet.maintenance.start'
                && $previous->{before_scanned} == 0;
        return { raw => $raw, state => $previous }
            if $request->{operation} eq 'fleet.maintenance.next'
                && ($request->{job_id} // '') eq $previous->{job_id}
                && _bounded_integer($request->{after_scanned}, 10000)
                && $previous->{before_scanned} > 0
                && $request->{after_scanned} == $previous->{before_scanned};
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
        && (!defined($previous) || $request->{job_id} ne $value->{job_id}
            || !_bounded_integer($request->{after_scanned}, 10000)
            || $request->{after_scanned} != $previous->{scanned});
    return undef if $request->{operation} eq 'fleet.maintenance.start'
        && defined($previous) && $previous->{job_id} eq $value->{job_id};
    my $prior_scanned = 0;
    my $prior_identity_unavailable = 0;
    if (defined($previous) && $previous->{job_id} eq $value->{job_id}) {
        $prior_scanned = $previous->{scanned};
        $prior_identity_unavailable = $previous->{counts}->{identity_unavailable};
        return undef if $value->{total} != $previous->{total}
            || $value->{scanned} <= $previous->{scanned}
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
        counts => { %{$value->{counts}} }, seen => \%seen, raw => $raw,
        before_scanned => $request->{operation} eq 'fleet.maintenance.next'
            ? $previous->{scanned} : 0,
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
