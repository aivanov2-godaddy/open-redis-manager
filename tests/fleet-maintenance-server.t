use strict;
use warnings;
use Test::More;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use Fcntl qw(O_CREAT O_EXCL O_NOFOLLOW O_RDONLY O_WRONLY :mode);
use IO::Select;
use IO::Socket::UNIX;
use JSON::PP ();
use POSIX qw(WNOHANG);
use Socket qw(SOCK_STREAM);
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC sleep);
use lib 'src';
use Orm::Broker::Server;
use Orm::Broker::MaintenanceWorker;
use Orm::Broker::FleetInventory;
use Orm::Broker::Protocol qw(encode_response);

# This test starts the real root broker and deliberately hangs a worker. It is
# never an appropriate fixture for a cPanel host, even one with test accounts.
if ($^O ne 'linux' || $> != 0
    || ($ENV{ORM_ISOLATED_LINUX_QA} // '') ne '1'
    || -e '/usr/local/cpanel' || -l '/usr/local/cpanel'
    || -e '/var/cpanel' || -l '/var/cpanel'
    || -e '/run/orm' || -l '/run/orm'
    || -e '/etc/orm-instances' || -l '/etc/orm-instances'
    || -e '/var/lib/orm-instances' || -l '/var/lib/orm-instances') {
    plan skip_all => 'requires explicit isolated Linux root QA without cPanel or ORM host state';
}

# An unproven early failure retains this private tree for disposable-guest
# teardown instead of deleting files beneath a possibly live worker.
umask(0077);
my $root = tempdir('orm-fleet-deadline-XXXXXX', TMPDIR => 1, CLEANUP => 0);
my $test_pid = $$;
my $runtime = "$root/runtime";
my $accounts = "$root/accounts";
my $maintenance = "$root/maintenance";
make_path($runtime, $accounts, $maintenance);
chmod(0700, $runtime, $accounts, $maintenance) or die 'fixture directory mode failed';
my $lock_path = "$maintenance/maintenance.lock";
open(my $lock, '>', $lock_path) or die 'fixture maintenance lock failed';
close($lock) or die 'fixture maintenance lock close failed';
chmod(0600, $lock_path) or die 'fixture maintenance lock mode failed';

my $socket_path = "$runtime/broker.sock";
my $worker_pid_path = "$root/worker.pid";
my $descendant_pid_path = "$root/descendant.pid";
my $admission_block_path = "$root/block-admission";
my $admission_entered_path = "$root/admission-entered";
my $broker_pid;
my $broker_identity;

sub process_fields {
    my ($pid) = @_;
    return undef if !defined($pid) || $pid !~ /\A[1-9][0-9]{0,8}\z/;
    open(my $file, '<', "/proc/$pid/stat") or return undef;
    my $stat = <$file>;
    close($file);
    chomp($stat) if defined($stat);
    return undef if !defined($stat) || $stat !~ /\A[0-9]+ \(.*\) (.*)\z/;
    my @fields = split(/\s+/, $1);
    return undef if @fields < 20 || $fields[1] !~ /\A[0-9]+\z/
        || $fields[2] !~ /\A[0-9]+\z/
        || $fields[19] !~ /\A[0-9]+\z/;
    return { state => $fields[0], parent => 0 + $fields[1],
        group => 0 + $fields[2], start => $fields[19] };
}

sub read_pid {
    my ($path) = @_;
    my @path = lstat($path);
    return undef if !@path || !S_ISREG($path[2]) || $path[4] != 0
        || $path[5] != 0 || $path[3] != 1 || ($path[2] & 07777) != 0600
        || $path[7] > 64;
    sysopen(my $file, $path, O_RDONLY | O_NOFOLLOW) or return undef;
    my @opened = stat($file);
    if (!@opened || $opened[0] != $path[0] || $opened[1] != $path[1]) {
        close($file);
        return undef;
    }
    my $value = <$file>;
    close($file);
    return undef if !defined($value) || $value !~ /\A([1-9][0-9]{0,8}) ([0-9]+)\n\z/;
    return { pid => 0 + $1, start => $2 };
}

sub live_process {
    my ($identity) = @_;
    return 0 if !defined($identity);
    my $current = process_fields($identity->{pid});
    return $current && $current->{start} eq $identity->{start}
        && $current->{state} ne 'Z' && $current->{state} ne 'X';
}

END {
    # waitpid records the intentionally killed broker child in $?. Keep the
    # test's original success or failure status after fixture cleanup.
    my $entry_status = $?;
    if (defined($test_pid) && $$ == $test_pid) {
        my $current_broker = defined($broker_pid) ? process_fields($broker_pid) : undef;
        if (defined($broker_pid) && (!$broker_identity || !$current_broker
            || $current_broker->{start} ne $broker_identity->{start}
            || $current_broker->{parent} != $test_pid)) {
            # A reused or unproven PID is owned by disposable-guest teardown.
            $? = $entry_status;
            return;
        }
        # Freeze the direct child broker before signaling a verified worker
        # group. It cannot reap and release the leader PID while stopped.
        my $worker = defined($worker_pid_path) ? read_pid($worker_pid_path) : undef;
        if (defined($broker_pid) && $broker_pid > 0) {
            my $stopped = kill 'STOP', $broker_pid;
            my $until = clock_gettime(CLOCK_MONOTONIC) + 1;
            my $broker_state;
            while ($stopped && clock_gettime(CLOCK_MONOTONIC) < $until) {
                $broker_state = process_fields($broker_pid);
                last if $broker_state && $broker_state->{state} =~ /\A[Tt]\z/;
                sleep(0.01);
            }
            if ($worker && $broker_state && $broker_state->{state} =~ /\A[Tt]\z/
                && $broker_state->{start} eq $broker_identity->{start}
                && $broker_state->{parent} == $test_pid) {
                my $current_worker = process_fields($worker->{pid});
                kill 9, -$worker->{pid} if $current_worker
                    && $current_worker->{start} eq $worker->{start}
                    && $current_worker->{group} == $worker->{pid}
                    && $current_worker->{parent} == $broker_pid;
            }
            my $still_ours = process_fields($broker_pid);
            kill 9, $broker_pid if $still_ours
                && $still_ours->{start} eq $broker_identity->{start}
                && $still_ours->{parent} == $test_pid;
            my $wait_until = clock_gettime(CLOCK_MONOTONIC) + 2;
            my $waited;
            while (1) {
                $waited = waitpid($broker_pid, WNOHANG);
                last if $waited == $broker_pid || $waited == -1
                    || clock_gettime(CLOCK_MONOTONIC) >= $wait_until;
                sleep(0.02);
            }
            warn "isolated broker fixture child did not reap\n"
                if $waited != $broker_pid;
        }
    }
    $? = $entry_status;
}

sub write_pid {
    my ($path, $pid) = @_;
    my $current = process_fields($pid);
    return 0 if !$current;
    my $part = "$path.part.$$";
    sysopen(my $file, $part, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600)
        or return 0;
    my $printed = print {$file} "$pid $current->{start}\n";
    my $closed = close($file);
    if (!$printed || !$closed || !rename($part, $path)) {
        unlink($part);
        return 0;
    }
    return 1;
}

sub monotonic { return clock_gettime(CLOCK_MONOTONIC); }

sub send_frame {
    my ($frame) = @_;
    my $client = IO::Socket::UNIX->new(Peer => $socket_path, Type => SOCK_STREAM)
        or return undef;
    my $sent = syswrite($client, $frame);
    if (!defined($sent) || $sent != length($frame) || !shutdown($client, 1)) {
        close($client);
        return undef;
    }
    return $client;
}

sub read_frame {
    my ($client, $seconds) = @_;
    return undef if !$client;
    my $selector = IO::Select->new($client);
    my $until = monotonic() + $seconds;
    my $buffer = '';
    while (monotonic() < $until) {
        next if !$selector->can_read(0.1);
        my $read = sysread($client, my $piece, 4096);
        return undef if !defined($read) || !$read;
        $buffer .= $piece;
        return undef if length($buffer) > 4096;
        return $buffer if $buffer =~ /\n\z/;
    }
    return undef;
}

$broker_pid = fork();
die 'broker fixture fork failed' if !defined($broker_pid);
if (!$broker_pid) {
    no warnings 'redefine';
    my $original_admission = Orm::Broker::Server->can('_acquire_maintenance_admission');
    local *Orm::Broker::Server::_acquire_maintenance_admission = sub {
        my @args = @_;
        if (!$args[4] && -f $admission_block_path) {
            sysopen(my $entered, $admission_entered_path,
                O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600) or POSIX::_exit(3);
            close($entered) or POSIX::_exit(3);
            sleep(60);
        }
        return $original_admission->(@args);
    };
    my $original_spawn = Orm::Broker::MaintenanceWorker->can('spawn');
    local *Orm::Broker::MaintenanceWorker::spawn = sub {
        my $worker = $original_spawn->(@_);
        if ($worker && defined($worker->{pid}) && !$worker->{dead}
            && !write_pid($worker_pid_path, $worker->{pid})) {
            $worker->stop();
            return undef;
        }
        return $worker;
    };
    local *Orm::Broker::FleetInventory::maintenance_start = sub {
        my $descendant = fork();
        POSIX::_exit(2) if !defined($descendant);
        if (!$descendant) {
            sleep(60);
            POSIX::_exit(0);
        }
        if (!write_pid($descendant_pid_path, $descendant)) {
            kill 9, $descendant;
            waitpid($descendant, 0);
            return undef;
        }
        sleep(60);
        return undef;
    };
    eval {
        Orm::Broker::Server->run(
            socket_path => $socket_path,
            account_root => $accounts,
            maintenance_lock_path => $lock_path,
            maintenance_marker_path => "$maintenance/maintenance.json",
            lifecycle_lock_path => "$root/lifecycle.lock",
        );
    };
    POSIX::_exit(1);
}
$broker_identity = process_fields($broker_pid);
BAIL_OUT('could not pin broker fixture child identity')
    if !$broker_identity || $broker_identity->{parent} != $test_pid;

for (1 .. 100) {
    last if -S $socket_path;
    sleep(0.05);
}
ok(-S $socket_path, 'real root broker bound the synthetic socket');
BAIL_OUT('broker did not start') if !-S $socket_path;

sysopen(my $block_admission, $admission_block_path,
    O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600)
    or BAIL_OUT('could not enable isolated admission stall');
close($block_admission) or BAIL_OUT('could not close isolated admission stall marker');
my $admission_started = monotonic();
my $stalled = send_frame("{\"operation\":\"fleet.maintenance.start\",\"version\":1}\n");
ok($stalled, 'sent a real broker request with stalled worker admission');
BAIL_OUT('stalled admission request could not be sent') if !$stalled;
for (1 .. 100) {
    last if -f $admission_entered_path;
    sleep(0.05);
}
ok(-f $admission_entered_path, 'worker entered synthetic admission stall');
BAIL_OUT('worker did not enter admission stall') if !-f $admission_entered_path;
my $during_admission = send_frame("{\"operation\":\"fleet.maintenance.start\",\"version\":1}\n");
is(read_frame($during_admission, 2), encode_response({
    error => 'operation_in_progress', success => JSON::PP::false, version => 1,
}), 'broker serves fixed rejection while child admission is stalled');
close($during_admission) if $during_admission;
is(read_frame($stalled, 17), encode_response({
    error => 'operation_failed', success => JSON::PP::false, version => 1,
}), 'parent deadline terminates a stalled admission child');
my $admission_elapsed = monotonic() - $admission_started;
cmp_ok($admission_elapsed, '>=', 11.5, 'admission stall reaches the configured deadline');
cmp_ok($admission_elapsed, '<', 16, 'admission stall cannot hold the broker indefinitely');
close($stalled);
unlink($admission_block_path) or BAIL_OUT('could not disable isolated admission stall');

my $start = monotonic();
my $first = send_frame("{\"operation\":\"fleet.maintenance.start\",\"version\":1}\n");
ok($first, 'sent a maintenance request to the real broker');
BAIL_OUT('maintenance request could not be sent') if !$first;

my ($worker_pid, $descendant_pid);
for (1 .. 100) {
    $worker_pid = read_pid($worker_pid_path);
    $descendant_pid = read_pid($descendant_pid_path);
    last if defined($worker_pid) && defined($descendant_pid);
    sleep(0.05);
}
ok(defined($worker_pid) && defined($descendant_pid), 'worker and descendant started');
BAIL_OUT('maintenance worker did not reach the blocking stage')
    if !defined($worker_pid) || !defined($descendant_pid);
is(process_fields($descendant_pid->{pid})->{group}, $worker_pid->{pid},
    'descendant belongs to worker process group');

my $second = send_frame("{\"operation\":\"fleet.maintenance.start\",\"version\":1}\n");
my $busy = read_frame($second, 2);
is($busy, encode_response({
    error => 'operation_in_progress', success => JSON::PP::false, version => 1,
}), 'broker serves a fixed rejection while its worker is blocked');
close($second) if $second;

my $failure = read_frame($first, 17);
my $elapsed = monotonic() - $start;
is($failure, encode_response({
    error => 'operation_failed', success => JSON::PP::false, version => 1,
}), 'real broker deadline returns only the fixed failure response');
cmp_ok($elapsed, '>=', 11.5, 'failure occurs after the configured 12-second deadline');
cmp_ok($elapsed, '<', 16, 'failure does not wait for the blocked worker');
close($first);

for my $pair ([worker => $worker_pid], [descendant => $descendant_pid]) {
    my ($label, $identity) = @{$pair};
    for (1 .. 40) {
        last if !live_process($identity);
        sleep(0.05);
    }
    ok(!live_process($identity), "$label is no longer running after timeout");
}

my $later = send_frame("{\"operation\":\"invalid-operation\",\"version\":1}\n");
is(read_frame($later, 2), encode_response({
    error => 'invalid_request', success => JSON::PP::false, version => 1,
}), 'broker remains responsive after terminating the blocked worker');
close($later) if $later;

done_testing();
