use strict;
use warnings;
use Test::More;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use IO::Select;
use IO::Socket::UNIX;
use JSON::PP ();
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

my $root = tempdir('orm-fleet-deadline-XXXXXX', TMPDIR => 1, CLEANUP => 1);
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
my $broker_pid;

sub process_fields {
    my ($pid) = @_;
    return undef if !defined($pid) || $pid !~ /\A[1-9][0-9]{0,8}\z/;
    open(my $file, '<', "/proc/$pid/stat") or return undef;
    my $stat = <$file>;
    close($file);
    chomp($stat) if defined($stat);
    return undef if !defined($stat) || $stat !~ /\A[0-9]+ \(.*\) (.*)\z/;
    my @fields = split(/\s+/, $1);
    return undef if @fields < 20 || $fields[2] !~ /\A[0-9]+\z/
        || $fields[19] !~ /\A[0-9]+\z/;
    return { state => $fields[0], group => 0 + $fields[2], start => $fields[19] };
}

sub read_pid {
    my ($path) = @_;
    return undef if !-f $path;
    open(my $file, '<', $path) or return undef;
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
    # Cleanup also runs when a test assertion aborts. Never target a process
    # group unless it is still the exact synthetic worker group we recorded.
    my $worker = defined($worker_pid_path) ? read_pid($worker_pid_path) : undef;
    my $descendant = defined($descendant_pid_path) ? read_pid($descendant_pid_path) : undef;
    if ($worker) {
        my $current_worker = process_fields($worker->{pid});
        my $current_descendant = $descendant ? process_fields($descendant->{pid}) : undef;
        my $group_still_ours = $current_worker
            && $current_worker->{start} eq $worker->{start}
            && $current_worker->{group} == $worker->{pid};
        $group_still_ours ||= $current_descendant
            && $current_descendant->{start} eq $descendant->{start}
            && $current_descendant->{group} == $worker->{pid};
        kill 9, -$worker->{pid} if $group_still_ours;
    }
    if (defined($broker_pid)) {
        kill 9, $broker_pid;
        waitpid($broker_pid, 0);
    }
}

sub write_pid {
    my ($path, $pid) = @_;
    my $current = process_fields($pid);
    return 0 if !$current;
    open(my $file, '>', $path) or return 0;
    my $printed = print {$file} "$pid $current->{start}\n";
    my $closed = close($file);
    return $printed && $closed ? 1 : 0;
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

for (1 .. 100) {
    last if -S $socket_path;
    sleep(0.05);
}
ok(-S $socket_path, 'real root broker bound the synthetic socket');
BAIL_OUT('broker did not start') if !-S $socket_path;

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
