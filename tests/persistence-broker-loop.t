use strict;
use warnings;
use Test::More;
use Cwd qw(realpath);
use Fcntl qw(O_CREAT O_EXCL O_NOFOLLOW O_RDONLY O_WRONLY :mode :flock);
use File::Temp qw(tempdir);
use IO::Select;
use IO::Socket::UNIX;
use JSON::PP ();
use POSIX qw(WNOHANG);
use Socket qw(SOCK_STREAM);
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC sleep);
use lib 'src';
use Orm::Broker::Protocol qw(encode_response);
use Orm::Broker::Server;

# This test forks the real root broker and a deliberately stuck mock worker.
# It must run only in a freshly isolated Linux guest with no cPanel/ORM tree.
plan skip_all => 'actual broker loop requires an opt-in isolated Linux guest'
    if $^O ne 'linux' || ($ENV{ORM_ISOLATED_LINUX_TEST} // '') ne '1';
plan skip_all => 'actual broker loop requires root uid and gid in the isolated guest'
    if $> != 0 || 0 + $) != 0;
for my $path (qw(
    /usr/local/cpanel /var/cpanel /etc/orm-instances /var/lib/orm-instances
    /var/lib/orm-events /run/orm /etc/orm-provider-events.json
    /etc/systemd/system/orm-broker.service
)) {
    BAIL_OUT('refusing broker-loop fixture on a host with cPanel or ORM footprints')
        if -e $path || -l $path;
}

umask(0077);
my $fixture_root = tempdir('orm-persistence-loop-XXXXXXXX', DIR => '/tmp', CLEANUP => 0);
my $test_pid = $$;
BAIL_OUT('unsafe temporary fixture path')
    if !defined(realpath($fixture_root)) || realpath($fixture_root) ne $fixture_root;
my @fixture_stat = lstat($fixture_root);
BAIL_OUT('unsafe temporary fixture ownership')
    if !@fixture_stat || !S_ISDIR($fixture_stat[2]) || $fixture_stat[4] != 0
    || $fixture_stat[5] != 0 || ($fixture_stat[2] & 07777) != 0700;
my $runtime = "$fixture_root/runtime";
my $maintenance = "$fixture_root/maintenance";
my $accounts = "$fixture_root/accounts";
for my $directory ($runtime, $maintenance, $accounts) {
    mkdir($directory, 0700) or BAIL_OUT('could not create isolated fixture directory');
    my @stat = lstat($directory);
    BAIL_OUT('unsafe isolated fixture directory')
        if !@stat || $stat[4] != 0 || $stat[5] != 0 || ($stat[2] & 07777) != 0700;
}
my $lock_path = "$maintenance/maintenance.lock";
sysopen(my $lock, $lock_path, O_WRONLY | O_CREAT | O_EXCL, 0600)
    or BAIL_OUT('could not create isolated maintenance lock');
close($lock) or BAIL_OUT('could not close isolated maintenance lock');
my $socket_path = "$runtime/broker.sock";
my $marker_path = "$fixture_root/worker-pids";
my $marker_part_path = "$fixture_root/worker-pids.part";
my $stall_path = "$fixture_root/blocked-admission";
my $stall_requested = 0;
my $broker_pid;
my $broker_was_launched = 0;

sub proc_identity {
    my ($pid) = @_;
    return undef if !defined($pid) || $pid !~ /\A[1-9][0-9]{0,9}\z/;
    open(my $stat, '<', "/proc/$pid/stat") or return undef;
    my $line = <$stat> // '';
    close($stat);
    my ($recorded_pid, $state, $rest) = $line =~ /\A([1-9][0-9]*) \(.*\) ([A-Za-z]) (.*)\n\z/;
    return undef if !defined($recorded_pid) || $recorded_pid ne $pid;
    my @fields = split(/ /, $rest);
    return undef if @fields < 19 || $fields[0] !~ /\A[0-9]+\z/
        || $fields[1] !~ /\A[0-9]+\z/ || $fields[18] !~ /\A[0-9]+\z/;
    return { pid => $pid, state => $state, ppid => $fields[0],
        pgid => $fields[1], start => $fields[18] };
}

sub read_worker_marker {
    my $path = shift // $marker_path;
    return undef if !defined($path);
    my @path = lstat($path);
    return undef if !@path || !S_ISREG($path[2]) || $path[4] != 0
        || $path[5] != 0 || $path[3] != 1 || ($path[2] & 07777) != 0600
        || $path[7] > 128;
    sysopen(my $marker, $path, O_RDONLY | O_NOFOLLOW) or return undef;
    my @opened = stat($marker);
    if (!@opened || $opened[0] != $path[0] || $opened[1] != $path[1]) {
        close($marker);
        return undef;
    }
    my $line = '';
    my $read = read($marker, $line, 129);
    my $closed = close($marker);
    return undef if !defined($read) || !$closed || $read > 128;
    my ($worker, $descendant, $worker_start, $descendant_start) =
        $line =~ /\A([1-9][0-9]{0,9}) ([1-9][0-9]{0,9}) ([1-9][0-9]*) ([1-9][0-9]*)\n\z/;
    return undef if !defined($worker);
    return { worker => $worker, descendant => $descendant,
        worker_start => $worker_start, descendant_start => $descendant_start };
}

# Freeze the direct child broker before signaling its worker group. If the
# worker still has that broker as parent with the marker's kernel start time,
# the stopped broker cannot reap it. Its PID/PGID stays reserved through the
# group signal, even if the worker itself becomes a zombie in the meantime.
sub stop_broker {
    my @markers = @_;
    return 1 if !defined($broker_pid) || $broker_pid <= 0;
    my $pid = $broker_pid;
    my $waited = waitpid($pid, WNOHANG);
    if ($waited == $pid) {
        $broker_pid = undef;
        return 1;
    }
    return 0 if $waited != 0;
    if ($waited == 0) {
        my $stopped = kill('STOP', $pid);
        my $stop_deadline = clock_gettime(CLOCK_MONOTONIC) + 1;
        my $broker_state;
        while ($stopped && clock_gettime(CLOCK_MONOTONIC) < $stop_deadline) {
            $broker_state = proc_identity($pid);
            last if defined($broker_state) && $broker_state->{state} =~ /\A[Tt]\z/;
            sleep(0.01);
        }
        for my $marker (@markers) {
            next if !defined($marker) || !defined($broker_state)
                || $broker_state->{state} !~ /\A[Tt]\z/;
            my $worker = proc_identity($marker->{worker});
            if (defined($worker) && $worker->{ppid} == $pid
                && $worker->{pgid} == $marker->{worker}
                && $worker->{start} eq $marker->{worker_start}) {
                kill('KILL', -$marker->{worker});
            }
        }
        kill('CONT', $pid) if $stopped;
        kill('TERM', $pid);
        my $end = clock_gettime(CLOCK_MONOTONIC) + 1;
        do {
            sleep(0.02);
            $waited = waitpid($pid, WNOHANG);
        } while ($waited == 0 && clock_gettime(CLOCK_MONOTONIC) < $end);
        if ($waited == 0) {
            kill('KILL', $pid);
            my $kill_deadline = clock_gettime(CLOCK_MONOTONIC) + 1;
            do {
                sleep(0.02);
                $waited = waitpid($pid, WNOHANG);
            } while ($waited == 0 && clock_gettime(CLOCK_MONOTONIC) < $kill_deadline);
        }
    }
    $broker_pid = undef if $waited == $pid;
    return $waited == $pid;
}

sub fixture_process_is_live {
    my ($pid, $start) = @_;
    my $identity = proc_identity($pid);
    return 1 if !defined($identity) && kill(0, $pid);
    return 0 if !defined($identity) || $identity->{start} ne $start;
    return $identity->{state} ne 'Z';
}

sub cleanup_fixture {
    # waitpid in stop_broker records the child signal in $?. This helper is
    # called both by a TAP assertion and by END, so retain the caller's status
    # on every normal return without masking a genuine die.
    my $entry_status = $?;
    my $cleaned = _cleanup_fixture();
    $? = $entry_status;
    return $cleaned;
}

sub _cleanup_fixture {
    return 1 if $$ != $test_pid || !defined($fixture_root);
    my $marker = read_worker_marker();
    if (!defined($marker) && $broker_was_launched) {
        my $marker_deadline = clock_gettime(CLOCK_MONOTONIC) + 0.5;
        sleep(0.02) while !($marker = read_worker_marker())
            && clock_gettime(CLOCK_MONOTONIC) < $marker_deadline;
    }
    my $stall = read_worker_marker($stall_path);
    my $broker_stopped = stop_broker($marker, $stall);
    my $safe = $broker_stopped && (defined($marker) || !$broker_was_launched)
        && (defined($stall) || !$stall_requested);
    for my $marker ($marker, $stall) {
        next if !defined($marker);
        my $end = clock_gettime(CLOCK_MONOTONIC) + 2;
        while (clock_gettime(CLOCK_MONOTONIC) < $end
            && (fixture_process_is_live($marker->{worker}, $marker->{worker_start})
                || fixture_process_is_live($marker->{descendant}, $marker->{descendant_start}))) {
            sleep(0.02);
        }
        $safe &&= !fixture_process_is_live($marker->{worker}, $marker->{worker_start})
            && !fixture_process_is_live($marker->{descendant}, $marker->{descendant_start});
    }
    # Unknown or still-running work keeps its private fixture root intact for
    # the isolated guest teardown. Never remove a path beneath a live worker.
    my @current_root = lstat($fixture_root);
    return 0 if !$safe || !@fixture_stat || !@current_root
        || !S_ISDIR($current_root[2]) || $current_root[0] != $fixture_stat[0]
        || $current_root[1] != $fixture_stat[1] || $current_root[4] != 0
        || $current_root[5] != 0 || ($current_root[2] & 07777) != 0700
        || !defined(realpath($fixture_root)) || realpath($fixture_root) ne $fixture_root;
    unlink($socket_path) if -S $socket_path;
    unlink($lock_path) if -f $lock_path && !-l $lock_path;
    unlink($marker_path) if -f $marker_path && !-l $marker_path;
    unlink($marker_part_path) if -f $marker_part_path && !-l $marker_part_path;
    unlink($stall_path) if -f $stall_path && !-l $stall_path;
    unlink("$stall_path.part") if -f "$stall_path.part" && !-l "$stall_path.part";
    my $removed = rmdir($runtime) && rmdir($maintenance) && rmdir($accounts)
        && rmdir($fixture_root);
    $fixture_root = undef if $removed;
    return $removed;
}

END {
    my $entry_status = $?;
    if ($^O eq 'linux' && defined($test_pid) && $$ == $test_pid
        && defined($fixture_root)) {
        warn "isolated broker fixture cleanup incomplete\n" if !cleanup_fixture();
    }
    $? = $entry_status;
}

sub connect_broker {
    my ($path, $seconds) = @_;
    my $end = clock_gettime(CLOCK_MONOTONIC) + $seconds;
    while (clock_gettime(CLOCK_MONOTONIC) < $end) {
        my $socket = IO::Socket::UNIX->new(Type => SOCK_STREAM, Peer => $path);
        return $socket if defined($socket);
        sleep(0.02);
    }
    return undef;
}

sub send_request {
    my ($socket, $frame) = @_;
    local $SIG{PIPE} = 'IGNORE';
    my $sent = syswrite($socket, $frame);
    return 0 if !defined($sent) || $sent != length($frame);
    return shutdown($socket, 1);
}

sub read_reply {
    my ($socket, $seconds) = @_;
    my $selector = IO::Select->new($socket);
    my $end = clock_gettime(CLOCK_MONOTONIC) + $seconds;
    my $reply = '';
    while (clock_gettime(CLOCK_MONOTONIC) < $end && length($reply) <= 1024) {
        next if !$selector->can_read(0.05);
        my $piece = '';
        my $read = sysread($socket, $piece, 1024);
        last if !defined($read) || $read == 0;
        $reply .= $piece;
        last if $reply =~ /\n\z/;
    }
    return $reply;
}

# Both synthetic stalls publish process identities using the same protections.
# Cleanup can only signal a confirmed group while its direct parent is stopped.
sub stall_worker_group {
    my ($published, $part) = @_;
    my $descendant = fork();
    POSIX::_exit(2) if !defined($descendant);
    if ($descendant == 0) {
        sleep(17);
        POSIX::_exit(0);
    }
    my $worker_identity = proc_identity($$);
    my $descendant_identity = proc_identity($descendant);
    my $valid = defined($worker_identity) && defined($descendant_identity)
        && $worker_identity->{pgid} == $$
        && $descendant_identity->{ppid} == $$
        && $descendant_identity->{pgid} == $$;
    if ($valid) {
        $valid = sysopen(my $marker, $part,
            O_WRONLY | O_CREAT | O_EXCL, 0600);
        if ($valid) {
            my $printed = print {$marker} "$$ $descendant ",
                "$worker_identity->{start} $descendant_identity->{start}\n";
            my $closed = close($marker);
            $valid = $printed && $closed;
            $valid &&= rename($part, $published);
        }
    }
    if (!$valid) {
        kill('KILL', $descendant);
        waitpid($descendant, 0);
        POSIX::_exit(2);
    }
    sleep(17);
}

$broker_pid = fork();
BAIL_OUT('could not start isolated broker child') if !defined($broker_pid);
if ($broker_pid == 0) {
    $broker_pid = undef;
    POSIX::setsid() >= 0 or POSIX::_exit(1);
    # The callbacks below use only the private fixture. No account is resolved
    # and no installed path or service is opened.
    {
        no warnings 'redefine';
        my $broker = $$;
        my $admit = Orm::Broker::Server->can('_acquire_maintenance_admission');
        *Orm::Broker::Server::_acquire_maintenance_admission = sub {
            # Once the first observation is stuck with a real shared lease,
            # stall the next persistence worker before it can acquire its own.
            # Startup and unrelated broker requests keep the real fence.
            if ($$ != $broker && !$_[4] && -f $marker_path && !-e $stall_path) {
                stall_worker_group($stall_path, "$stall_path.part");
                POSIX::_exit(3);
            }
            return $admit->(@_);
        };
        *Orm::Broker::FleetInventory::page = sub {
            return { entries => [], offset => 0, success => JSON::PP::true,
                total => 0, version => 1 };
        };
        *Orm::Broker::FleetInventory::persistence_status = sub {
            my ($self, $username) = @_;
            return { error => 'not_configured', success => JSON::PP::false, version => 1 }
                if $username eq 'ormclean';
            return { error => 'invalid_request', success => JSON::PP::false, version => 1 }
                if $username ne 'ormfixture';
            stall_worker_group($marker_path, $marker_part_path);
            return {
                backend => 'redis', config_path => '/private/fixture',
                live_aof => 'matched', live_databases => 'matched',
                live_scheduled_rdb => 'matched', sampled_at => time,
                saved_databases => 8, service_state => 'running',
                success => JSON::PP::true, username => 'ormfixture', version => 1,
            };
        };
    }
    eval {
        Orm::Broker::Server->run(
            socket_path => $socket_path,
            account_root => $accounts,
            maintenance_lock_path => $lock_path,
            maintenance_marker_path => "$maintenance/maintenance.json",
            lifecycle_lock_path => "$maintenance/lifecycle.lock",
        );
    };
    POSIX::_exit(1);
}
$broker_was_launched = 1;

my $slow = connect_broker($socket_path, 3);
ok(defined($slow), 'actual broker starts on the isolated socket');
if (defined($slow)) {
    my $slow_frame = "{\"operation\":\"fleet.persistence.status\",\"username\":\"ormfixture\",\"version\":1}\n";
    # A refused shared lock closes the connection without an account lookup
    # or a typed frame. Use a distinct synthetic account for each rate bucket.
    sysopen(my $exclusive, $lock_path, O_WRONLY | O_NOFOLLOW)
        or BAIL_OUT('could not open isolated lock for independent probing');
    flock($exclusive, LOCK_EX | LOCK_NB) or BAIL_OUT('cannot fence the idle broker fixture');
    my $refused = connect_broker($socket_path, 1);
    my $denied_frame = $slow_frame =~ s/ormfixture/ormdenied/r;
    ok(defined($refused) && send_request($refused, $denied_frame), 'send request during exclusive maintenance');
    if (defined($refused)) {
        ok(scalar(IO::Select->new($refused)->can_read(3)), 'maintenance refusal closes promptly');
        is(read_reply($refused, 1), '', 'maintenance refusal emits no account response');
        close($refused);
    }
    flock($exclusive, LOCK_UN) or BAIL_OUT('could not release private exclusive lock');
    my $persistence_started = clock_gettime(CLOCK_MONOTONIC);
    ok(send_request($slow, $slow_frame), 'root persistence request reaches the broker loop');
    my $marker_deadline = clock_gettime(CLOCK_MONOTONIC) + 3;
    my $marker;
    sleep(0.02) while !($marker = read_worker_marker())
        && clock_gettime(CLOCK_MONOTONIC) < $marker_deadline;
    ok(defined($marker), 'the persistence worker atomically published its process identities');
    my ($worker_pid, $descendant_pid) = defined($marker)
        ? @{$marker}{qw(worker descendant)} : (undef, undef);
    ok(defined($worker_pid) && defined($descendant_pid),
        'the callback recorded worker and descendant process identities');
    is(getpgrp($descendant_pid), $worker_pid,
        'the synthetic descendant starts in the worker process group')
        if defined($worker_pid) && defined($descendant_pid);

    ok(!flock($exclusive, LOCK_EX | LOCK_NB) && ($!{EAGAIN} || $!{EWOULDBLOCK}),
        'the worker retains shared admission during the observation');
    my $blocked = connect_broker($socket_path, 1);
    my $admission_started = clock_gettime(CLOCK_MONOTONIC);
    my $blocked_frame = $slow_frame =~ s/ormfixture/ormadmission/r;
    $stall_requested = defined($blocked) && send_request($blocked, $blocked_frame);
    ok($stall_requested, 'a second request reaches maintenance admission');
    my $admission_deadline = $admission_started + 3;
    my $stalled;
    sleep(0.02) while !($stalled = read_worker_marker($stall_path))
        && clock_gettime(CLOCK_MONOTONIC) < $admission_deadline;
    ok(defined($stalled), 'the second isolated worker blocks inside admission before the handler');
    if (defined($stalled)) {
        my $limited = connect_broker($socket_path, 1);
        ok(defined($limited) && send_request($limited, $blocked_frame), 'repeat the blocked request');
        if (defined($limited)) {
            is(read_reply($limited, 2), encode_response({
                error => 'rate_limited', success => JSON::PP::false, version => 1,
            }), 'parent rate limit applies before a second admission');
            close($limited);
        }
    }

    my $unrelated_started = clock_gettime(CLOCK_MONOTONIC);
    my $unrelated = connect_broker($socket_path, 1);
    ok(defined($unrelated), 'the broker accepts an unrelated concurrent client');
    if (defined($unrelated)) {
        ok(send_request($unrelated, "{\"offset\":0,\"operation\":\"fleet.list\",\"version\":1}\n"),
            'the unrelated read-only fleet request is sent');
        my $reply = read_reply($unrelated, 4);
        is($reply, encode_response({
            entries => [], offset => 0, success => JSON::PP::true,
            total => 0, version => 1,
        }), 'the actual broker loop serves the unrelated request during the slow observation');
        close($unrelated);
    }
    cmp_ok(clock_gettime(CLOCK_MONOTONIC) - $unrelated_started, '<', 5,
        'unrelated broker response arrives before the persistence deadline');

    my $slow_reply = read_reply($slow, 16);
    is($slow_reply, encode_response({
        error => 'operation_failed', success => JSON::PP::false, version => 1,
    }), 'timeout returns only the fixed public error');
    unlike($slow_reply, qr/private|fixture_token|config_path/,
        'the timed-out worker leaks no private field or raw value');
    cmp_ok(clock_gettime(CLOCK_MONOTONIC) - $persistence_started, '<', 15,
        'the entire blocked observation finishes before its mock sleeps end');
    close($slow);

    if (defined($blocked)) {
        is(read_reply($blocked, 5), encode_response({
            error => 'operation_failed', success => JSON::PP::false, version => 1,
        }), 'a stalled admission returns only the fixed timeout error');
        cmp_ok(clock_gettime(CLOCK_MONOTONIC) - $admission_started, '<', 15,
            'the deadline includes admission before account resolution');
        close($blocked);
    }
    if (defined($stalled)) {
        my $end = clock_gettime(CLOCK_MONOTONIC) + 2;
        sleep(0.02) while (fixture_process_is_live($stalled->{worker}, $stalled->{worker_start})
            || fixture_process_is_live($stalled->{descendant}, $stalled->{descendant_start}))
            && clock_gettime(CLOCK_MONOTONIC) < $end;
        ok(!fixture_process_is_live($stalled->{worker}, $stalled->{worker_start})
            && !fixture_process_is_live($stalled->{descendant}, $stalled->{descendant_start}),
            'the blocked admission group is gone before its sleeps end');
    }
    if (defined($descendant_pid)) {
        my $gone_deadline = clock_gettime(CLOCK_MONOTONIC) + 2;
        sleep(0.02) while fixture_process_is_live($descendant_pid, $marker->{descendant_start})
            && clock_gettime(CLOCK_MONOTONIC) < $gone_deadline;
        ok(!fixture_process_is_live($descendant_pid, $marker->{descendant_start}),
            'timeout terminates the worker descendant as well as the leader');
    }
    ok(flock($exclusive, LOCK_EX | LOCK_NB), 'timeout releases shared maintenance admission');
    close($exclusive);
    my $clean = connect_broker($socket_path, 1);
    my $clean_frame = $slow_frame =~ s/ormfixture/ormclean/r;
    ok(defined($clean) && send_request($clean, $clean_frame), 'send a fresh status after both timeouts');
    if (defined($clean)) {
        is(read_reply($clean, 3), encode_response({
            error => 'not_configured', success => JSON::PP::false, version => 1,
        }), 'the acknowledged worker forwards a validated account result');
        close($clean);
    }
    my $after_timeout = connect_broker($socket_path, 1);
    ok(defined($after_timeout), 'the broker remains available after worker timeout');
    if (defined($after_timeout)) {
        ok(send_request($after_timeout,
            "{\"offset\":0,\"operation\":\"fleet.list\",\"version\":1}\n"),
            'a subsequent read-only request is sent');
        is(read_reply($after_timeout, 2), encode_response({
            entries => [], offset => 0, success => JSON::PP::true,
            total => 0, version => 1,
        }), 'the broker still serves requests after terminating the worker group');
        close($after_timeout);
    }
}
ok(cleanup_fixture(), 'isolated broker processes and temporary files are cleaned');
done_testing();
