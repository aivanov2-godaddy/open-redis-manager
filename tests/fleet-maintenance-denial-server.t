use strict;
use warnings;
use Test::More;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use Fcntl qw(O_APPEND O_CREAT O_EXCL O_NOFOLLOW O_RDONLY O_WRONLY :mode);
use IO::Select;
use IO::Socket::UNIX;
use JSON::PP ();
use POSIX qw(WNOHANG);
use Socket qw(SOCK_STREAM);
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC sleep);
use lib 'src';
use Orm::Broker::Server;
use Orm::Broker::MaintenanceDenialAudit;
use Orm::Broker::FleetInventory;
use Orm::Broker::Protocol qw(encode_response);

# Only a disposable Linux root guest may execute the real broker and process
# group fixture. It must not be run on a cPanel or installed ORM host.
if ($^O ne 'linux' || $> != 0
    || ($ENV{ORM_ISOLATED_LINUX_QA} // '') ne '1'
    || -e '/usr/local/cpanel' || -l '/usr/local/cpanel'
    || -e '/var/cpanel' || -l '/var/cpanel'
    || -e '/run/orm' || -l '/run/orm'
    || -e '/etc/orm-instances' || -l '/etc/orm-instances'
    || -e '/var/lib/orm-instances' || -l '/var/lib/orm-instances') {
    plan skip_all => 'requires explicit isolated Linux root QA without cPanel or ORM host state';
}

umask(0077);
my $root = tempdir('orm-denial-audit-XXXXXX', TMPDIR => 1, CLEANUP => 0);
my $test_pid = $$;
my $runtime = "$root/runtime";
my $accounts = "$root/accounts";
my $maintenance = "$root/maintenance";
make_path($runtime, $accounts, $maintenance);
# An unprivileged peer may traverse only to the 0666 broker socket.
chmod(0711, $root, $runtime) or die 'fixture socket traversal mode failed';
chmod(0700, $accounts, $maintenance) or die 'fixture private mode failed';
my $lock_path = "$maintenance/maintenance.lock";
open(my $lock, '>', $lock_path) or die 'fixture maintenance lock failed';
close($lock) or die 'fixture maintenance lock close failed';
chmod(0600, $lock_path) or die 'fixture maintenance lock mode failed';

my $socket_path = "$runtime/broker.sock";
my $worker_pid_path = "$root/audit-worker.pid";
my $descendant_pid_path = "$root/audit-descendant.pid";
my $audit_log = "$root/audit.log";
my $stall_marker = "$root/stall-audit";
my $parent_admission_marker = "$root/parent-admission";
my $inventory_marker = "$root/inventory-call";
my $accepted_scan_marker = "$root/accepted-scan";
my $broker_pid;
my $broker_identity;
my $maintenance_frame = "{\"operation\":\"fleet.maintenance.start\",\"version\":1}\n";
my $not_authorized = encode_response({
    error => 'not_authorized', success => JSON::PP::false, version => 1,
});
my $rate_limited = encode_response({
    error => 'rate_limited', success => JSON::PP::false, version => 1,
});

sub monotonic { clock_gettime(CLOCK_MONOTONIC) }

sub process_fields {
    my ($pid) = @_;
    return undef if !defined($pid) || $pid !~ /\A[1-9][0-9]{0,8}\z/;
    open(my $file, '<', "/proc/$pid/stat") or return undef;
    my $stat = <$file>;
    close($file);
    return undef if !defined($stat) || $stat !~ /\A[0-9]+ \(.*\) (.*)\z/s;
    my @fields = split(/\s+/, $1);
    return undef if @fields < 20 || $fields[1] !~ /\A[0-9]+\z/
        || $fields[2] !~ /\A[0-9]+\z/ || $fields[19] !~ /\A[0-9]+\z/;
    return { state => $fields[0], parent => 0 + $fields[1],
        group => 0 + $fields[2], start => $fields[19] };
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

sub read_pid {
    my ($path) = @_;
    my @stat = lstat($path);
    return undef if !@stat || !S_ISREG($stat[2]) || $stat[4] != 0
        || $stat[5] != 0 || $stat[3] != 1 || ($stat[2] & 07777) != 0600
        || $stat[7] > 64;
    sysopen(my $file, $path, O_RDONLY | O_NOFOLLOW) or return undef;
    my $value = <$file>;
    close($file);
    return undef if !defined($value) || $value !~ /\A([1-9][0-9]{0,8}) ([0-9]+)\n\z/;
    return { pid => 0 + $1, start => $2 };
}

sub live_process {
    my ($identity) = @_;
    return 0 if !$identity;
    my $current = process_fields($identity->{pid});
    return $current && $current->{start} eq $identity->{start}
        && $current->{state} !~ /\A(?:Z|X)\z/;
}

sub audit_contains {
    my ($expected) = @_;
    open(my $file, '<', $audit_log) or return 0;
    while (my $line = <$file>) {
        if ($line eq $expected) { close($file); return 1 }
    }
    close($file);
    return 0;
}

END {
    # waitpid below records the broker's intentional SIGKILL in $?. Preserve
    # the test's entry status so cleanup cannot turn passing TAP into exit 9.
    my $entry_status = $?;
    if (defined($test_pid) && $$ == $test_pid && defined($broker_pid) && $broker_pid > 0) {
        my $current_broker = process_fields($broker_pid);
        if (!$broker_identity || !$current_broker
            || $current_broker->{start} ne $broker_identity->{start}
            || $current_broker->{parent} != $test_pid) {
            # Do not signal a reused PID or a process we cannot prove is the
            # direct child of this test. Disposable-guest teardown owns it.
            $? = $entry_status;
            return;
        }
        # Freeze the direct child before checking the leader's kernel identity.
        # The worker group is signaled before its leader can be reaped.
        my $stopped = kill 'STOP', $broker_pid;
        my $until = monotonic() + 1;
        my $broker_state;
        while ($stopped && monotonic() < $until) {
            $broker_state = process_fields($broker_pid);
            last if $broker_state && $broker_state->{state} =~ /\A[Tt]\z/;
            sleep(0.01);
        }
        my $worker = read_pid($worker_pid_path);
        my $current = $worker ? process_fields($worker->{pid}) : undef;
        if ($worker && $current && $broker_state
            && $broker_state->{state} =~ /\A[Tt]\z/
            && $current->{start} eq $worker->{start}
            && $current->{group} == $worker->{pid}
            && $current->{parent} == $broker_pid) {
            kill 9, -$worker->{pid};
        }
        my $still_ours = process_fields($broker_pid);
        kill 9, $broker_pid if $still_ours
            && $still_ours->{start} eq $broker_identity->{start}
            && $still_ours->{parent} == $test_pid;
        my $wait_until = monotonic() + 2;
        while (monotonic() < $wait_until) {
            last if waitpid($broker_pid, WNOHANG) == $broker_pid;
            sleep(0.02);
        }
    }
    $? = $entry_status;
}

sub peer_frame {
    my ($uid, $frame) = @_;
    pipe(my $reader, my $writer) or die 'peer result pipe failed';
    my $pid = fork();
    die 'peer fork failed' if !defined($pid);
    if (!$pid) {
        close($reader);
        if (defined($uid) && $uid != 0) {
            POSIX::setgid($uid) == 0 or POSIX::_exit(2);
            POSIX::setuid($uid) == 0 or POSIX::_exit(2);
        }
        my $client = IO::Socket::UNIX->new(Peer => $socket_path, Type => SOCK_STREAM)
            or POSIX::_exit(2);
        my $sent = syswrite($client, $frame);
        POSIX::_exit(2) if !defined($sent) || $sent != length($frame)
            || !shutdown($client, 1);
        my $ready = IO::Select->new($client)->can_read(2);
        POSIX::_exit(2) if !$ready;
        my $got = sysread($client, my $response, 4096);
        POSIX::_exit(2) if !defined($got) || !$got;
        print {$writer} $response;
        close($writer);
        POSIX::_exit(0);
    }
    close($writer);
    my $response = do { local $/; <$reader> };
    close($reader);
    waitpid($pid, 0);
    return $response;
}

$broker_pid = fork();
die 'broker fixture fork failed' if !defined($broker_pid);
if (!$broker_pid) {
    no warnings 'redefine';
    my $initial_pid = $$;
    my $original_spawn = Orm::Broker::MaintenanceDenialAudit->can('spawn');
    local *Orm::Broker::MaintenanceDenialAudit::spawn = sub {
        my $worker = $original_spawn->(@_);
        if ($worker && !$worker->{dead} && !write_pid($worker_pid_path, $worker->{pid})) {
            $worker->stop();
            return undef;
        }
        return $worker;
    };
    my $original_admission = Orm::Broker::Server->can('_acquire_maintenance_admission');
    local *Orm::Broker::Server::_acquire_maintenance_admission = sub {
        my @args = @_;
        if (!$args[4] && $$ == $initial_pid) {
            sysopen(my $file, $parent_admission_marker,
                O_WRONLY | O_CREAT | O_NOFOLLOW, 0600) or POSIX::_exit(3);
            close($file);
        }
        return $original_admission->(@args);
    };
    local *Orm::Broker::FleetInventory::audit_denial = sub {
        sysopen(my $file, $inventory_marker, O_WRONLY | O_CREAT | O_NOFOLLOW, 0600);
        close($file) if $file;
        die 'parent inventory denial audit called';
    };
    local *Orm::Broker::FleetInventory::audit_rate_limited = sub {
        sysopen(my $file, $inventory_marker, O_WRONLY | O_CREAT | O_NOFOLLOW, 0600);
        close($file) if $file;
        die 'parent inventory rate audit called';
    };
    local *Orm::Broker::FleetInventory::maintenance_start = sub {
        sysopen(my $file, $accepted_scan_marker,
            O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0600) or POSIX::_exit(3);
        print {$file} "accepted\n";
        close($file) or POSIX::_exit(3);
        return { error => 'operation_failed', success => JSON::PP::false, version => 1 };
    };
    local *Orm::Broker::MaintenanceDenialAudit::_write_audit = sub {
        my ($uid, $kind) = @_;
        if (-f $stall_marker) {
            my $descendant = fork();
            POSIX::_exit(2) if !defined($descendant);
            if (!$descendant) { sleep(60); POSIX::_exit(0) }
            write_pid($descendant_pid_path, $descendant) or POSIX::_exit(3);
            sleep(60);
            return 0;
        }
        sysopen(my $file, $audit_log,
            O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0600) or return 0;
        my $printed = print {$file} "$kind:$uid\n";
        return $printed && close($file);
    };
    eval {
        Orm::Broker::Server->run(
            socket_path => $socket_path, account_root => $accounts,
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
    last if -S $socket_path && -f $worker_pid_path;
    sleep(0.05);
}
ok(-S $socket_path && -f $worker_pid_path,
    'real broker pre-spawned the private audit worker');
BAIL_OUT('isolated broker did not start') if !-S $socket_path || !-f $worker_pid_path;

my $first_start = monotonic();
is(peer_frame(15001, $maintenance_frame), $not_authorized,
    'non-root maintenance receives fixed denial');
cmp_ok(monotonic() - $first_start, '<', 4,
    'denial reply does not wait for child admission or syslog');
is(peer_frame(15001, $maintenance_frame), $rate_limited,
    'exhausted non-root bucket receives fixed rate limit');
is(peer_frame(0, $maintenance_frame), encode_response({
    error => 'operation_failed', success => JSON::PP::false, version => 1,
}), 'one accepted root request primes the root maintenance rate bucket');
sleep(0.1);
is(peer_frame(0, $maintenance_frame), $rate_limited,
    'exhausted root bucket receives fixed rate limit');
is(peer_frame(0, "{\"operation\":\"invalid-operation\",\"version\":1}\n"),
    encode_response({ error => 'invalid_request', success => JSON::PP::false, version => 1 }),
    'unrelated requests remain responsive');

for my $uid (15002 .. 15020) {
    my $response = peer_frame($uid, $maintenance_frame);
    is($response, $not_authorized, "distinct peer $uid receives fixed denial");
}
for (1 .. 120) {
    last if audit_contains("R:0\n");
    sleep(0.05);
}
my @audits;
if (open(my $file, '<', $audit_log)) {
    @audits = <$file>;
    close($file);
}
cmp_ok(scalar(@audits), '<=', int((monotonic() - $first_start) / 5) + 1,
    'distinct-UID denial flood is coalesced by one global slot per five seconds');
is(scalar(grep { $_ eq "R:0\n" } @audits), 1,
    'root rate-limit audit takes priority over non-root denial flood');
my @accepted_scans;
if (open(my $file, '<', $accepted_scan_marker)) {
    @accepted_scans = <$file>;
    close($file);
}
is(scalar(@accepted_scans), 1,
    'only the one admitted root scan touched the inventory method');
ok(!-e $parent_admission_marker,
    'parent took no shared maintenance admission for denials');
ok(!-e $inventory_marker,
    'denials did not call parent FleetInventory audit or scan');

sleep(5.1);
open(my $stall, '>', $stall_marker) or BAIL_OUT('could not start audit stall');
close($stall) or BAIL_OUT('could not close audit stall marker');
my $stall_start = monotonic();
is(peer_frame(16001, $maintenance_frame), $not_authorized,
    'stalled audit still yields immediate fixed denial');
cmp_ok(monotonic() - $stall_start, '<', 4,
    'stalled audit cannot hold the denial reply');
my $descendant;
for (1 .. 100) {
    $descendant = read_pid($descendant_pid_path);
    last if $descendant;
    sleep(0.05);
}
ok($descendant, 'audit worker created a controlled blocking descendant');
BAIL_OUT('audit stall did not reach controlled descendant') if !$descendant;
my $worker = read_pid($worker_pid_path);
my $descendant_fields = process_fields($descendant->{pid});
is($descendant_fields->{group}, $worker->{pid},
    'audit descendant belongs to the confirmed worker group');
is(peer_frame(16001, $maintenance_frame), $rate_limited,
    'rate-limited reply stays prompt while audit is stalled');
is(peer_frame(0, "{\"operation\":\"invalid-operation\",\"version\":1}\n"),
    encode_response({ error => 'invalid_request', success => JSON::PP::false, version => 1 }),
    'unrelated request remains responsive during stalled audit');
sleep(13);
ok(!live_process($worker), 'deadline terminated stalled audit worker');
ok(!live_process($descendant), 'deadline terminated audit descendant');
is(peer_frame(16002, $maintenance_frame), $not_authorized,
    'fixed denial still works when audit worker is unavailable');
ok(!-e $parent_admission_marker && !-e $inventory_marker,
    'no parent admission or inventory access appeared after timeout');

unlink($stall_marker) or BAIL_OUT('could not stop synthetic audit stall');
# Keep one accepted socket open across the timer-driven restart. The worker
# bootstrap must prove it closed that inherited client FD before release.
while (monotonic() < $stall_start + 70) { sleep(0.1) }
my $held = IO::Socket::UNIX->new(Peer => $socket_path, Type => SOCK_STREAM);
ok($held, 'held client connected before the cooldown retry');
BAIL_OUT('could not hold a broker client during worker restart') if !$held;
my $restarted;
while (monotonic() < $stall_start + 78) {
    $restarted = read_pid($worker_pid_path);
    last if $restarted && $restarted->{pid} != $worker->{pid}
        && live_process($restarted);
    sleep(0.05);
}
ok($restarted && $restarted->{pid} != $worker->{pid} && live_process($restarted),
    'audit worker restarts after cooldown with a client connected');
if ($restarted && $restarted->{pid} != $worker->{pid} && live_process($restarted)) {
    opendir(my $fds, "/proc/$restarted->{pid}/fd")
        or BAIL_OUT('cannot inspect restarted worker descriptors');
    my @open = grep { /\A[0-9]+\z/ && $_ > 2 } readdir($fds);
    closedir($fds);
    is(scalar(@open), 1,
        'released audit worker holds only private IPC, not listener or client FDs');
}
close($held);
is(peer_frame(17001, $maintenance_frame), $not_authorized,
    'fixed denial remains available after worker restart');
for (1 .. 40) {
    last if audit_contains("D:17001\n");
    sleep(0.05);
}
ok(audit_contains("D:17001\n"),
    'best-effort audit resumes after a confirmed worker restart');

done_testing();
