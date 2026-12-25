use strict;
use warnings;
use Test::More;
use Cwd qw(realpath);
use Fcntl qw(O_CREAT O_EXCL O_WRONLY);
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
my $fixture_root = tempdir('orm-persistence-loop-XXXXXXXX', DIR => '/tmp', CLEANUP => 1);
BAIL_OUT('unsafe temporary fixture path')
    if !defined(realpath($fixture_root)) || realpath($fixture_root) ne $fixture_root;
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
my $broker_pid;

sub stop_broker {
    return if !defined($broker_pid) || $broker_pid <= 0;
    my $pid = $broker_pid;
    $broker_pid = undef;
    my $waited = waitpid($pid, WNOHANG);
    if ($waited == 0) {
        kill('TERM', $pid);
        my $end = clock_gettime(CLOCK_MONOTONIC) + 1;
        do {
            sleep(0.02);
            $waited = waitpid($pid, WNOHANG);
        } while ($waited == 0 && clock_gettime(CLOCK_MONOTONIC) < $end);
        if ($waited == 0) {
            kill('KILL', $pid);
            waitpid($pid, 0);
        }
    }
}

END { stop_broker() if $^O eq 'linux' }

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

sub process_is_live {
    my ($pid) = @_;
    return 0 if !defined($pid) || $pid !~ /\A[1-9][0-9]{0,9}\z/;
    my $proc_path = "/proc/$pid/stat";
    return 0 if !-e $proc_path && !kill(0, $pid);
    open(my $stat, '<', $proc_path) or return 1;
    my $line = <$stat> // '';
    close($stat);
    return 0 if $line =~ /\) Z /;
    return 1;
}

$broker_pid = fork();
BAIL_OUT('could not start isolated broker child') if !defined($broker_pid);
if ($broker_pid == 0) {
    $broker_pid = undef;
    # The only injected operation is a read-only synthetic callback. It never
    # resolves a real account, launches a service or opens an installed path.
    {
        no warnings 'redefine';
        *Orm::Broker::FleetInventory::page = sub {
            return { entries => [], offset => 0, success => JSON::PP::true,
                total => 0, version => 1 };
        };
        *Orm::Broker::FleetInventory::persistence_status = sub {
            my ($self, $username) = @_;
            return { error => 'invalid_request', success => JSON::PP::false, version => 1 }
                if $username ne 'ormfixture';
            my $descendant = fork();
            return { error => 'operation_failed', success => JSON::PP::false, version => 1 }
                if !defined($descendant);
            if ($descendant == 0) {
                sleep(17);
                POSIX::_exit(0);
            }
            sysopen(my $marker, $marker_path, O_WRONLY | O_CREAT | O_EXCL, 0600)
                or POSIX::_exit(2);
            print {$marker} "$$ $descendant\n";
            close($marker) or POSIX::_exit(2);
            sleep(17);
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

my $slow = connect_broker($socket_path, 3);
ok(defined($slow), 'actual broker starts on the isolated socket');
if (defined($slow)) {
    my $slow_frame = "{\"operation\":\"fleet.persistence.status\",\"username\":\"ormfixture\",\"version\":1}\n";
    my $persistence_started = clock_gettime(CLOCK_MONOTONIC);
    ok(send_request($slow, $slow_frame), 'root persistence request reaches the broker loop');
    my $marker_deadline = clock_gettime(CLOCK_MONOTONIC) + 3;
    sleep(0.02) while !-e $marker_path && clock_gettime(CLOCK_MONOTONIC) < $marker_deadline;
    ok(-e $marker_path, 'the persistence worker entered the slow callback');
    my ($worker_pid, $descendant_pid);
    if (-e $marker_path && open(my $marker, '<', $marker_path)) {
        my $line = <$marker> // '';
        close($marker);
        ($worker_pid, $descendant_pid) = $line =~ /\A([1-9][0-9]*) ([1-9][0-9]*)\n\z/;
    }
    ok(defined($worker_pid) && defined($descendant_pid),
        'the callback recorded worker and descendant process identities');
    is(getpgrp($descendant_pid), $worker_pid,
        'the synthetic descendant starts in the worker process group')
        if defined($worker_pid) && defined($descendant_pid);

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

    if (defined($descendant_pid)) {
        my $gone_deadline = clock_gettime(CLOCK_MONOTONIC) + 2;
        sleep(0.02) while process_is_live($descendant_pid)
            && clock_gettime(CLOCK_MONOTONIC) < $gone_deadline;
        ok(!process_is_live($descendant_pid),
            'timeout terminates the worker descendant as well as the leader');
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
stop_broker();
done_testing();
