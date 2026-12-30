#!/usr/bin/perl
use strict;
use warnings;
use Fcntl qw(:DEFAULT :mode :flock);
use Errno qw(EAGAIN EWOULDBLOCK);
use JSON::PP qw(decode_json);
use Digest::SHA qw(sha256_hex);
use IO::Handle;
use File::Basename qw(dirname);
use POSIX qw(strftime);
use Time::HiRes qw(sleep time);

my $verify_complete = 0;
if (($ARGV[0] // '') eq '--verify-complete') {
    shift @ARGV;
    $verify_complete = 1;
}
my $job_id = shift @ARGV // '';
my @expected_identity;
if ($verify_complete) {
    @ARGV >= 4 or die "ORM maintenance recovery: verification requires the recorded release identity.\n";
    @expected_identity = splice @ARGV, 0, 4;
}
my $fixture = @ARGV == 1 && $ARGV[0] eq '--fixture' ? (shift @ARGV, 1) : 0;
@ARGV == 0 && $job_id =~ /\A[a-f0-9]{32}\z/
    or die "ORM maintenance recovery: provide one valid update job identifier.\n";
if ($verify_complete) {
    my ($installed_version, $candidate_version, $artifact_digest, $plan_digest) = @expected_identity;
    my $version = qr/(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?/;
    defined($installed_version) && $installed_version =~ /\A$version\z/
        && defined($candidate_version) && $candidate_version =~ /\A$version\z/
        && defined($artifact_digest) && $artifact_digest =~ /\A[a-f0-9]{64}\z/
        && defined($plan_digest) && $plan_digest =~ /\A[a-f0-9]{64}\z/
        or die "ORM maintenance recovery: the recorded release identity is invalid.\n";
}
$> == 0 && $^O eq 'linux' or die "ORM maintenance recovery: Linux root is required.\n";
$fixture && ($ENV{ORM_MAINTENANCE_TESTING} // '') ne '1'
    and die "ORM maintenance recovery: fixture mode is unavailable.\n";

my $root = '';
if ($fixture) {
    $root = $ENV{ORM_MAINTENANCE_TEST_ROOT} // '';
    $root =~ m{\A/[A-Za-z0-9._/-]+\z} && $root !~ m{(?:\A|/)\.\.?(/|\z)}
        or die "ORM maintenance recovery: fixture root is invalid.\n";
    my @root_stat = lstat($root);
    @root_stat && S_ISDIR($root_stat[2]) && $root_stat[4] == 0
        && ($root_stat[2] & 07777) == 0700
        or die "ORM maintenance recovery: fixture root must be root-owned mode 0700.\n";
}

sub under_root {
    my ($path) = @_;
    return $fixture ? "$root$path" : $path;
}

my $state_root = under_root('/var/cpanel/orm/updates');
my $jobs_root = "$state_root/jobs";
my $journal_path = "$state_root/maintenance.journal.json";
my $marker_path = "$state_root/maintenance.json";
my $admission_path = "$state_root/maintenance.lock";
my $journal_tool = $fixture
    ? under_root('/usr/local/cpanel/3rdparty/orm/bin/orm-maintenance-journal.pl')
    : '/usr/local/cpanel/3rdparty/orm/bin/orm-maintenance-journal.pl';
my $package_lib = under_root('/usr/local/cpanel/3rdparty/orm/packaging/lib.sh');
my $manifest_path = under_root('/usr/local/cpanel/3rdparty/orm/install-manifest');
my $broker_socket = under_root('/run/orm/broker.sock');
my $hook_queue = under_root('/var/lib/orm-hook-recovery');
my $lifecycle_lock = $ENV{ORM_LIFECYCLE_LOCK} // under_root('/run/lock/orm-lifecycle.lock');
my $systemctl = $fixture ? ($ENV{ORM_MAINTENANCE_TEST_SYSTEMCTL} // '') : '/usr/bin/systemctl';
my $journal_started = 0;
my $journal;
my $admission;
my $admission_fd;
my $coordinator_pid = $$;

sub fail {
    my ($message) = @_;
    if ($journal_started && ref($journal) eq 'HASH' && $journal->{phase} ne 'complete'
        && $journal->{phase} ne 'recovery_required') {
        eval { set_phase('recovery_required') };
        $journal->{phase} = 'recovery_required';
    }
    die "ORM maintenance recovery: $message\n";
}

sub safe_dir {
    my ($path, $mode) = @_;
    my @st = lstat($path);
    @st && S_ISDIR($st[2]) && !S_ISLNK($st[2]) && $st[4] == 0 && ($st[2] & 07777) == $mode;
}

sub safe_parent_chain {
    my ($path) = @_;
    my @parts = grep { length } split m{/}, $path;
    my $current = '';
    for my $part (@parts) {
        $current .= "/$part";
        my @st = lstat($current);
        @st && S_ISDIR($st[2]) && !S_ISLNK($st[2]) && $st[4] == 0
            && (($st[2] & 0022) == 0 || ($st[2] & 01000) != 0)
            or return 0;
    }
    return 1;
}

sub safe_regular {
    my ($path, $mode, $limit) = @_;
    my @st = lstat($path);
    @st && S_ISREG($st[2]) && !S_ISLNK($st[2]) && $st[4] == 0 && $st[5] == 0
        && $st[3] == 1 && ($st[2] & 07777) == $mode && $st[7] <= $limit;
}

sub read_json {
    my ($path, $mode, $limit, $schema) = @_;
    safe_regular($path, $mode, $limit) or return;
    sysopen(my $fh, $path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or return;
    my @opened = stat($fh);
    my @named = lstat($path);
    if (!@opened || !@named || !S_ISREG($opened[2]) || $opened[0] != $named[0] || $opened[1] != $named[1]
        || $opened[4] != 0 || $opened[5] != 0 || $opened[3] != 1 || ($opened[2] & 07777) != $mode
        || $opened[7] > $limit) {
        close($fh);
        return;
    }
    my $bytes = '';
    while (1) {
        my $n = sysread($fh, my $chunk, 4096);
        if (!defined($n)) { close($fh); return }
        last if $n == 0;
        $bytes .= $chunk;
        if (length($bytes) > $limit) { close($fh); return }
    }
    close($fh) or return;
    my $value = eval { decode_json($bytes) };
    return if $@ || ref($value) ne 'HASH' || ($value->{schema} // '') ne $schema;
    return $value;
}

sub proc_start_ticks {
    my ($pid) = @_;
    open my $stat, '<', "/proc/$pid/stat" or return;
    my $line = <$stat>;
    close($stat);
    return if !defined($line) || $line !~ /\A[0-9]+ \(.*\) (.*)\z/s;
    my @fields = split /\s+/, $1;
    return if @fields < 20 || $fields[19] !~ /\A[1-9][0-9]{0,20}\z/;
    return $fields[19];
}

sub capture {
    my ($seconds, @command) = @_;
    local %ENV = (HOME => '/root', LANG => 'C', LC_ALL => 'C', PATH => '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin', SYSTEMD_COLORS => '0');
    if ($fixture) {
        $ENV{ORM_MAINTENANCE_TESTING} = '1';
        $ENV{ORM_MAINTENANCE_STATE_ROOT} = $state_root;
        $ENV{ORM_MAINTENANCE_TEST_ROOT} = $root;
        $ENV{ORM_MAINTENANCE_TEST_SYSTEMCTL} = $systemctl;
    }
    open my $pipe, '-|', '/usr/bin/timeout', '--signal=TERM', '--kill-after=5s', "${seconds}s", @command
        or return (undef, 127);
    binmode($pipe);
    my $output = '';
    while (1) {
        my $n = read($pipe, my $chunk, 4096);
        if (!defined($n)) { close($pipe); return (undef, 127) }
        last if $n == 0;
        $output .= $chunk;
        if (length($output) > 65536) { close($pipe); return (undef, 127) }
    }
    my $closed = close($pipe);
    return ($output, $closed ? ($? >> 8) : ($? >> 8 || 1));
}

sub journal_command {
    my (@args) = @_;
    local %ENV = (HOME => '/root', LANG => 'C', LC_ALL => 'C', PATH => '/usr/bin:/bin', ORM_LIFECYCLE_LOCK => $lifecycle_lock);
    if ($fixture) {
        $ENV{ORM_MAINTENANCE_TESTING} = '1';
        $ENV{ORM_MAINTENANCE_STATE_ROOT} = $state_root;
        $ENV{ORM_MAINTENANCE_TEST_ROOT} = $root;
        $ENV{ORM_MAINTENANCE_TEST_SYSTEMCTL} = $systemctl;
    }
    open my $pipe, '-|', '/usr/bin/timeout', '--signal=TERM', '--kill-after=2s', '10s',
        '/usr/bin/perl', $journal_tool, @args or return (undef, 127);
    binmode($pipe);
    my $output = '';
    while (1) {
        my $n = read($pipe, my $chunk, 4096);
        if (!defined($n)) { close($pipe); return (undef, 127) }
        last if $n == 0;
        $output .= $chunk;
        if (length($output) > 8192) { close($pipe); return (undef, 127) }
    }
    my $closed = close($pipe);
    return ($output, $closed ? ($? >> 8) : ($? >> 8 || 1));
}

sub set_phase {
    my ($next, @extra) = @_;
    my ($out, $status) = journal_command('phase', $next, @extra);
    $status == 0 or die "ORM maintenance recovery: journal transition to $next failed.\n";
    $journal->{phase} = $next;
}

sub read_journal {
    my ($out, $status) = journal_command('show');
    $status == 0 && defined($out) or fail('the durable maintenance journal is unavailable or invalid.');
    my $value = eval { decode_json($out) };
    $@ && fail('the durable maintenance journal is malformed.');
    ref($value) eq 'HASH' && ($value->{schema} // '') eq 'orm-maintenance-journal-v1'
        && ($value->{job_id} // '') eq $job_id
        or fail('the durable maintenance journal belongs to another job or has an unknown schema.');
    return $value;
}

sub acquire_admission_lock {
    safe_regular($admission_path, 0600, 0) or fail('the persistent maintenance admission lock is unsafe.');
    sysopen(my $fh, $admission_path, O_RDWR | O_NOFOLLOW | O_NONBLOCK)
        or fail('the persistent maintenance admission lock could not be opened.');
    my @opened = stat($fh);
    my @named = lstat($admission_path);
    @opened && @named && $opened[0] == $named[0] && $opened[1] == $named[1]
        && S_ISREG($opened[2]) && $opened[4] == 0 && $opened[5] == 0 && $opened[3] == 1
        && ($opened[2] & 07777) == 0600 && $opened[7] == 0
        or fail('the persistent maintenance lock identity changed while opening it.');
    $admission = $fh;
    $admission_fd = fileno($admission);
    my $deadline = time() + 60;
    while (time() < $deadline) {
        return 1 if flock($admission, LOCK_EX | LOCK_NB);
        sleep(0.1);
    }
    fail('active broker or WHM operations did not drain before the recovery deadline.');
}

sub verify_lifecycle_lock {
    my $fd = $ENV{ORM_LIFECYCLE_LOCK_FD} // '';
    ($ENV{ORM_LIFECYCLE_LOCK_HELD} // '') eq '1' && $fd =~ /\A[0-9]{1,4}\z/
        && safe_regular($lifecycle_lock, 0600, 0)
        or fail('the inherited lifecycle lock handoff is missing or unsafe.');
    my @path = stat($lifecycle_lock);
    my @fd = stat("/proc/$$/fd/$fd");
    @path && @fd && $path[0] == $fd[0] && $path[1] == $fd[1]
        or fail('the inherited lifecycle descriptor does not match the protected lock path.');
    open my $duplicate, "<&$fd" or fail('the lifecycle lock descriptor cannot be duplicated.');
    flock($duplicate, LOCK_EX | LOCK_NB) or fail('the lifecycle lock is not held exclusively.');
    close($duplicate) or fail('the lifecycle lock descriptor could not be closed.');
    return $fd;
}

sub unit_enablement_digest {
    my ($out, $status) = capture(10, $systemctl, 'list-unit-files', '--type=timer', '--no-legend', '--no-pager', 'orm-*');
    return if $status != 0 || !defined($out) || length($out) > 65536;
    my @records;
    for my $line (split /\n/, $out) {
        next if $line =~ /\A\s*\z/;
        my ($unit, $state) = split /\s+/, $line;
        defined($state) && valid_timer_unit($unit, 1)
            && $state =~ /\A(?:enabled|enabled-runtime|disabled|static|indirect|generated|transient|linked|masked|masked-runtime|alias)\z/
            or return;
        push @records, "$unit $state";
    }
    @records = sort @records;
    return sha256_hex(join("\n", @records) . "\n");
}

sub valid_timer_unit {
    my ($unit, $allow_template) = @_;
    return 0 if !defined($unit);
    return 1 if $unit =~ /\A(?:orm-(?:provider-events|podman-metrics|fleet-backup-step)\.timer|orm-metrics-collect\@[A-Za-z0-9_.-]+\.timer)\z/;
    return $allow_template && $unit eq 'orm-metrics-collect@.timer';
}

sub timer_states {
    my ($out, $status) = capture(10, $systemctl, 'list-units', '--all', '--type=timer', '--no-legend', '--no-pager', '--plain', 'orm-*');
    $status == 0 && defined($out) && length($out) <= 65536 or return;
    my %states;
    for my $line (split /\n/, $out) {
        next if $line =~ /\A\s*\z/;
        my ($unit, $load, $active, $sub) = split /\s+/, $line, 5;
        defined($sub) && valid_timer_unit($unit) && $load eq 'loaded'
            && $active =~ /\A(?:active|inactive)\z/ && !exists($states{$unit}) or return;
        $states{$unit} = $active;
    }
    return \%states;
}

sub active_timers {
    my ($states) = @_;
    return [sort grep { $states->{$_} eq 'active' } keys %{$states}];
}

sub systemd_idle {
    my ($require_fleet_idle) = @_;
    my ($out, $status) = capture(10, $systemctl, 'list-jobs', '--no-legend', '--no-pager', '--plain');
    $status == 0 && defined($out) && length($out) <= 65536 or return 0;
    for my $line (split /\n/, $out) {
        next if $line =~ /\A\s*\z/;
        my @fields = split /\s+/, $line;
        @fields >= 4 && $fields[0] =~ /\A[0-9]+\z/ && $fields[1] =~ /\A[!-~]+\z/
            or return 0;
        return 0 if index($fields[1], 'orm-') == 0;
    }
    my ($units, $units_status) = capture(10, $systemctl, 'list-units', '--all', '--type=service,timer', '--no-legend', '--no-pager', '--plain', 'orm-*');
    $units_status == 0 && defined($units) && length($units) <= 65536 or return 0;
    my $fleet_seen = 0;
    for my $line (split /\n/, $units) {
        next if $line =~ /\A\s*\z/;
        my ($unit, $load, $active, $sub) = split /\s+/, $line, 5;
        defined($sub) && $unit =~ /\Aorm-[!-~]+\z/ && $load eq 'loaded'
            && $active =~ /\A(?:active|inactive|failed|activating|deactivating|reloading|maintenance|refreshing)\z/
            or return 0;
        # A manual start can leave an active worker without a queued job.
        # Only the pre-reopen checks require quiescence. After timers resume,
        # a new activation can legitimately be running during status checks.
        if ($require_fleet_idle && $unit eq 'orm-fleet-backup-step.service') {
            return 0 if $fleet_seen++ || $active ne 'inactive' || $sub ne 'dead';
        }
        return 0 if $active =~ /\A(?:activating|deactivating|reloading|maintenance|refreshing)\z/;
    }
    return 1;
}

sub no_active_apply_units {
    my ($out, $status) = capture(10, $systemctl, 'list-units', '--all', '--type=service',
        '--no-legend', '--no-pager', '--plain', 'orm-release-apply-*');
    $status == 0 && defined($out) && length($out) <= 65536 or return 0;
    for my $line (split /\n/, $out) {
        next if $line =~ /\A\s*\z/;
        my ($unit, $load, $active, $sub) = split /\s+/, $line;
        defined($sub) && $unit =~ /\Aorm-release-apply-[a-f0-9]{32}\.service\z/
            && $load eq 'loaded' && $active =~ /\A(?:active|inactive|failed)\z/
            && $sub =~ /\A[A-Za-z0-9_-]+\z/ or return 0;
        return 0 if $active eq 'active';
    }
    return 1;
}

sub broker_state {
    my ($out, $status) = capture(10, $systemctl, 'is-active', 'orm-broker.service');
    return 'active' if defined($out) && $status == 0 && $out =~ /\Aactive\s*\z/;
    return 'inactive' if defined($out) && $status == 3 && $out =~ /\Ainactive\s*\z/;
    return 'unknown';
}

sub broker_active_verified {
    if ($fixture) {
        my $identity = read_json("$root/broker-identity.json", 0600, 4096,
            'orm-broker-maintenance-fixture-v1');
        ref($identity) eq 'HASH'
            && ($identity->{broker_pid} // '') =~ /\A[1-9][0-9]{0,9}\z/
            && ($identity->{broker_start_ticks} // '') =~ /\A[1-9][0-9]{0,20}\z/
            && ($identity->{broker_netns} // '') =~ /\Anet:\[[0-9]+\]\z/
            && ($identity->{socket_dev} // '') =~ /\A[0-9]+\z/
            && ($identity->{socket_ino} // '') =~ /\A[1-9][0-9]*\z/
            && ($identity->{socket_mode} // '') eq '0:666'
            or return 0;
        my @socket = lstat($broker_socket);
        return @socket && S_ISSOCK($socket[2]) && $socket[4] == 0
            && ($socket[2] & 0777) == 0666
            && "$socket[0]" eq $identity->{socket_dev} && "$socket[1]" eq $identity->{socket_ino};
    }
    my ($out, $status) = capture(10, $systemctl, 'show', '--no-pager', '--property=MainPID',
        '--property=ControlGroup', '--property=ActiveState', 'orm-broker.service');
    $status == 0 && defined($out) or return 0;
    my %values;
    for my $line (split /\n/, $out) {
        next if $line eq '';
        my ($key, $value) = split /=/, $line, 2;
        defined($value) && $key =~ /\A(?:MainPID|ControlGroup|ActiveState)\z/ && !exists($values{$key})
            or return 0;
        $values{$key} = $value;
    }
    ($values{MainPID} // '') =~ /\A[1-9][0-9]{0,9}\z/
        && ($values{ControlGroup} // '') =~ m{\A/(?:system\.slice/)?orm-broker\.service\z}
        && ($values{ActiveState} // '') eq 'active'
        or return 0;
    my $pid = $values{MainPID};
    my $netns = readlink("/proc/$pid/ns/net");
    my $host_netns = readlink('/proc/1/ns/net');
    defined($netns) && $netns =~ /\Anet:\[[0-9]+\]\z/ && defined($host_netns)
        && $netns ne $host_netns or return 0;
    my @runtime = lstat('/run/orm');
    @runtime && S_ISDIR($runtime[2]) && !S_ISLNK($runtime[2]) && $runtime[4] == 0
        && ($runtime[2] & 07777) == 0755 or return 0;
    my @socket = lstat($broker_socket);
    @socket && S_ISSOCK($socket[2]) && !S_ISLNK($socket[2]) && $socket[4] == 0
        && ($socket[2] & 0777) == 0666 or return 0;
    my $cgroup;
    if (!open($cgroup, '<', "/proc/$pid/cgroup")) { return 0 }
    my $cgroup_text = do { local $/; <$cgroup> };
    close($cgroup) or return 0;
    defined($cgroup_text) && $cgroup_text =~ m{(?:\A|\n)(?:[0-9]+:[^\n]*:)?/system\.slice/orm-broker\.service(?:\n|\z)}
        or return 0;
    open my $cmdline, '<', "/proc/$pid/cmdline" or return 0;
    my $command = do { local $/; <$cmdline> };
    close($cmdline) or return 0;
    defined($command) && index($command, 'orm-broker.pl') >= 0 or return 0;
    open my $table, '<', "/proc/$pid/net/unix" or return 0;
    my $inode;
    while (my $line = <$table>) {
        chomp $line;
        my @fields = split /\s+/, $line, 8;
        next if @fields < 8 || $fields[7] ne $broker_socket;
        my ($flags, $type, $socket_inode) = @fields[3, 4, 6];
        $type eq '0001' && (hex($flags) & 0x10000) && $socket_inode =~ /\A[1-9][0-9]*\z/
            or do { close($table); return 0 };
        defined($inode) and do { close($table); return 0 };
        $inode = $socket_inode;
    }
    close($table) or return 0;
    defined($inode) or return 0;
    opendir my $fds, "/proc/$pid/fd" or return 0;
    my $matches = 0;
    while (defined(my $fd = readdir($fds))) {
        next if $fd !~ /\A[0-9]+\z/;
        my $target = readlink("/proc/$pid/fd/$fd");
        ++$matches if defined($target) && $target eq "socket:[$inode]";
    }
    closedir($fds) or return 0;
    return $matches == 1;
}

sub wait_for_started_broker {
    my $deadline = time() + 30;
    while (time() < $deadline) {
        return 1 if broker_state() eq 'active' && broker_active_verified();
        sleep(0.1);
    }
    return 0;
}

sub hook_ticket_count {
    return 0 if !-e $hook_queue && !-l $hook_queue;
    safe_dir($hook_queue, 0700) or fail('the account-hook recovery queue is unsafe.');
    opendir my $dir, $hook_queue or fail('the account-hook recovery queue is unreadable.');
    my $count = 0;
    while (defined(my $name = readdir($dir))) {
        next if $name eq '.' || $name eq '..' || $name eq '.lock';
        $name =~ /\A[a-f0-9]{32}\.json\z/ or fail('the account-hook queue contains an unexpected entry.');
        safe_regular("$hook_queue/$name", 0600, 512) or fail('an account-hook recovery ticket is unsafe.');
        ++$count;
    }
    closedir($dir) or fail('could not finish the account-hook queue inventory.');
    return $count;
}

sub read_installed_version {
    safe_regular($manifest_path, 0600, 1048576) or fail('the installed release manifest is unsafe.');
    open my $fh, '<', $manifest_path or fail('the installed release manifest is unreadable.');
    my $header = <$fh> // '';
    my $version = <$fh> // '';
    close($fh) or fail('the installed release manifest could not be closed.');
    $header eq "orm-install-manifest-v3\n"
        && $version =~ /\Aversion\|((?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?)\n\z/
        or fail('the installed release manifest has an unsupported identity.');
    return $1;
}

sub validate_installed_manifest {
    my ($version) = @_;
    return 1 if $fixture;
    local %ENV = (HOME => '/root', LANG => 'C', LC_ALL => 'C', PATH => '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin');
    my ($out, $status) = capture(30, '/usr/bin/bash', '-c',
        'set -Eeuo pipefail; source "$1"; orm_validate_install_manifest "$2" strict; orm_current_install_directory_inventory_matches; orm_install_manifest_version "$2"',
        '_', $package_lib, $manifest_path);
    return $status == 0 && defined($out) && $out =~ /\A\Q$version\E\s*\z/;
}

sub acquire_verification_lock {
    my ($path, $kind) = @_;
    safe_regular($path, 0600, 0) or fail('a protected maintenance lock is unsafe.');
    sysopen(my $fh, $path, O_RDWR | O_NOFOLLOW | O_NONBLOCK)
        or fail('a protected maintenance lock could not be opened.');
    my @opened = stat($fh);
    my @named = lstat($path);
    @opened && @named && $opened[0] == $named[0] && $opened[1] == $named[1]
        && S_ISREG($opened[2]) && $opened[4] == 0 && $opened[5] == 0 && $opened[3] == 1
        && ($opened[2] & 07777) == 0600 && $opened[7] == 0
        or fail('a protected maintenance lock changed while opening it.');
    my $mode = $kind eq 'shared' ? LOCK_SH : LOCK_EX;
    flock($fh, $mode | LOCK_NB) or fail('maintenance is still active; the job remains unresolved.');
    return $fh;
}

sub verify_completed_recovery {
    safe_parent_chain($state_root) && safe_dir($state_root, 0700) && safe_dir($jobs_root, 0700)
        or fail('the protected updater state directories are unsafe.');
    safe_regular($journal_tool, 0755, 1048576) && safe_regular($package_lib, 0644, 1048576)
        && safe_parent_chain(dirname($journal_tool)) && safe_parent_chain(dirname($package_lib))
        or fail('the installed recovery toolchain is incomplete or unsafe.');

    my $lifecycle = acquire_verification_lock($lifecycle_lock, 'exclusive');
    my $admission = acquire_verification_lock($admission_path, 'shared');
    (-e $marker_path || -l $marker_path) and fail('the maintenance marker is still present.');

    $journal = read_journal();
    my ($installed_version, $candidate_version, $artifact_digest, $plan_digest) = @expected_identity;
    $journal->{phase} eq 'complete'
        && ($journal->{updater_outcome} // '') =~ /\A(?:success|rolled_back)\z/
        && $journal->{installed_version} eq $installed_version
        && $journal->{candidate_version} eq $candidate_version
        && $journal->{artifact_sha256} eq $artifact_digest
        && $journal->{preview_plan_sha256} eq $plan_digest
        or fail('the completed maintenance journal does not match the update job.');

    no_retained_transactions() or fail('a signed-update transaction workspace remains.');
    my $installed = read_installed_version();
    my $outcome = $journal->{updater_outcome};
    (($outcome eq 'success' && $installed eq $candidate_version)
        || ($outcome eq 'rolled_back' && $installed eq $installed_version))
        or fail('the installed release does not match the recorded maintenance outcome.');
    validate_installed_manifest($installed)
        or fail('the installed manifest or managed file inventory does not validate.');

    systemd_idle() && no_active_apply_units()
        or fail('ORM systemd jobs or update units are active or could not be verified.');
    my ($enabled_out, $enabled_status) = capture(10, $systemctl, 'is-enabled', 'orm-broker.service');
    defined($enabled_out) or fail('broker enablement state could not be verified.');
    $enabled_out =~ s/\s+\z//;
    $enabled_out eq $journal->{broker_enabled}
        && $enabled_status == ($enabled_out eq 'disabled' ? 1 : 0)
        or fail('broker enablement differs from the completed maintenance journal.');
    my $current_broker = broker_state();
    $current_broker eq $journal->{broker_active}
        or fail('broker activity differs from the completed maintenance journal.');
    if ($current_broker eq 'active') {
        broker_active_verified() or fail('the active broker does not match its service and socket identity.');
    } elsif (-e $broker_socket || -l $broker_socket) {
        fail('an unexpected broker socket exists while the broker is inactive.');
    }
    my $enablement = unit_enablement_digest();
    defined($enablement) && $enablement eq $journal->{timer_enablement_sha256}
        or fail('ORM timer enablement differs from the completed maintenance journal.');
    my $states = timer_states();
    defined($states) && join("\n", @{active_timers($states)}) eq join("\n", @{$journal->{active_timers}})
        or fail('ORM timer activity differs from the completed maintenance journal.');

    close($admission) or fail('the admission verification lock could not be closed.');
    close($lifecycle) or fail('the lifecycle verification lock could not be closed.');
    print "$outcome\n";
}

sub no_retained_transactions {
    my @transactions = glob "$state_root/transaction.*";
    return @transactions == 0;
}

sub set_recovery_phase {
    my $phase = $journal->{phase} // '';
    $phase eq 'complete' and fail('the journal is already complete; no recovery action is needed.');
    if ($phase ne 'recovery_required') {
        set_phase('recovery_required');
        $journal->{phase} = 'recovery_required';
    }
}

sub start_broker_if_needed {
    return if $journal->{broker_active} eq 'inactive';
    my $state = broker_state();
    if ($state eq 'active') {
        broker_active_verified() or fail('the active broker does not match its service, namespace, and socket identity.');
        return;
    }
    $state eq 'inactive' or fail('broker state is ambiguous; no service state was changed.');
    set_phase('broker_starting');
    flock($admission, LOCK_UN) or fail('could not release admission lock for fenced broker startup.');
    my ($out, $status) = capture(30, $systemctl, 'start', 'orm-broker.service');
    $status == 0 && wait_for_started_broker() or fail('broker startup failed its service and socket checks.');
    my $deadline = time() + 30;
    while (time() < $deadline) {
        if (flock($admission, LOCK_EX | LOCK_NB)) {
            return;
        }
        sleep(0.1);
    }
    fail('broker startup did not release its shared admission lock before the deadline.');
}

sub restore_timers {
    my ($initial) = @_;
    my $states = timer_states();
    defined($states) or fail('ORM timer activity could not be verified during recovery.');
    my %wanted = map { $_ => 1 } @{$initial};
    my @active = @{active_timers($states)};
    for my $unit (@active) {
        $wanted{$unit} or fail('an ORM timer became active outside the original snapshot.');
    }
    for my $unit (@{$initial}) {
        valid_timer_unit($unit) or fail('the journal contains an invalid active timer identity.');
        next if ($states->{$unit} // '') eq 'active';
        ($states->{$unit} // '') eq 'inactive' or fail('an originally active timer is not in a restorable state.');
        my ($out, $status) = capture(30, $systemctl, 'start', $unit);
        $status == 0 or fail('an originally active ORM timer could not be restored.');
    }
    my $deadline = time() + 30;
    while (time() < $deadline) {
        $states = timer_states();
        defined($states) or fail('ORM timer activity became unverifiable after restoration.');
        return 1 if join("\n", @{active_timers($states)}) eq join("\n", @{$initial});
        sleep(0.2);
    }
    fail('the original active ORM timer set was not restored.');
}

$SIG{INT} = sub { fail('interrupted by SIGINT; recovery evidence was retained.') };
$SIG{TERM} = sub { fail('interrupted by SIGTERM; recovery evidence was retained.') };

if ($verify_complete) {
    verify_completed_recovery();
    exit 0;
}

safe_parent_chain($state_root) && safe_dir($state_root, 0700) && safe_dir($jobs_root, 0700)
    or fail('the protected updater state directories are unsafe.');
safe_regular($journal_tool, 0755, 1048576) && safe_regular($package_lib, 0644, 1048576)
    && safe_parent_chain(dirname($journal_tool)) && safe_parent_chain(dirname($package_lib))
    or fail('the installed recovery toolchain is incomplete or unsafe.');
verify_lifecycle_lock();
$journal = read_journal();
$journal->{phase} eq 'complete' and fail('the journal is already complete; no recovery action is needed.');
defined($journal->{active_timers}) && ref($journal->{active_timers}) eq 'ARRAY'
    or fail('the journal lacks a verified timer snapshot.');
acquire_admission_lock();
$journal = read_journal();
$journal->{phase} eq 'complete' and fail('the journal is already complete; no recovery action is needed.');

my $existing_marker = read_json($marker_path, 0600, 4096, 'orm-maintenance-marker-v1');
if (!defined($existing_marker) && (-e $marker_path || -l $marker_path)) {
    fail('an unsafe or mismatched maintenance marker prevents recovery.');
}
if (defined($existing_marker) && ($existing_marker->{job_id} // '') ne $job_id) {
    fail('the maintenance marker belongs to another update job.');
}
$journal_started = 1;
set_recovery_phase();

my $start = proc_start_ticks($coordinator_pid);
defined($start) or fail('the recovery process identity could not be verified.');
my $life_fd = $ENV{ORM_LIFECYCLE_LOCK_FD} // '';
($life_fd =~ /\A[0-9]{1,4}\z/) or fail('the lifecycle lock descriptor is invalid.');
my ($claim_out, $claim_status) = journal_command('recovery-claim', "$coordinator_pid", $start, $life_fd, "$admission_fd");
$claim_status == 0 or fail('the recovery process could not claim the fenced maintenance journal.');
$journal = read_journal();
$journal->{phase} eq 'recovery_required' or fail('the maintenance journal did not enter recovery-required state.');

no_retained_transactions() or fail('a retained signed-update transaction needs explicit release recovery first.');
my $installed = read_installed_version();
($installed eq $journal->{installed_version} || $installed eq $journal->{candidate_version})
    or fail('the installed manifest version matches neither the recorded old nor candidate release.');
validate_installed_manifest($installed)
    or fail('the installed manifest or managed files do not validate as a complete signed release.');
my $outcome = $installed eq $journal->{candidate_version} ? 'success' : 'rolled_back';
my ($resolve_out, $resolve_status) = journal_command('recovery-resolve', $job_id, $outcome);
$resolve_status == 0 or fail('the verified release identity could not be recorded for recovery.');
$journal->{updater_outcome} = $outcome;
set_phase('restore_intent');
systemd_idle(1) or fail('ORM jobs, unit transitions or fleet backup activity prevent service restoration.');

my ($enabled_out, $enabled_status) = capture(10, $systemctl, 'is-enabled', 'orm-broker.service');
defined($enabled_out) or fail('broker enablement state could not be verified.');
$enabled_out =~ s/\s+\z//;
$enabled_out eq $journal->{broker_enabled}
    && $enabled_status == ($enabled_out eq 'disabled' ? 1 : 0)
    or fail('broker enabled state differs from the original journal; no change was made.');
my $current_broker = broker_state();
($journal->{broker_active} eq 'active' || $current_broker eq 'inactive')
    && $current_broker ne 'unknown'
    or fail('broker active state is incompatible with the journal; no service state was changed.');
if ($current_broker eq 'active') {
    broker_active_verified() or fail('the active broker does not match its service, namespace, and socket identity.');
}
if ($journal->{broker_active} eq 'inactive' && (-e $broker_socket || -l $broker_socket)) {
    fail('an unexpected broker socket exists while the service was originally inactive.');
}
my $enablement_before = unit_enablement_digest();
defined($enablement_before) && $enablement_before eq $journal->{timer_enablement_sha256}
    or fail('ORM timer enablement differs from the original snapshot.');

if ($journal->{broker_active} eq 'active') {
    start_broker_if_needed();
}
set_phase('broker_restored');
set_phase('admission_reopen_intent');
my $ticket_count = hook_ticket_count();
systemd_idle(1) or fail('ORM jobs, unit transitions or fleet backup activity prevent admission reopening.');
set_phase('admission_reopened');
flock($admission, LOCK_UN) or fail('could not release the admission lock after restoring the broker.');

set_phase('timers_restore_intent');
restore_timers($journal->{active_timers});
systemd_idle() or fail('ORM systemd jobs did not settle after restoring timers.');
my $enablement_after = unit_enablement_digest();
defined($enablement_after) && $enablement_after eq $journal->{timer_enablement_sha256}
    or fail('ORM timer enablement changed during recovery.');
my $final_broker = broker_state();
$final_broker eq $journal->{broker_active}
    or fail('the original broker active state was not restored.');
set_phase('timers_restored');
set_phase('complete', "$ticket_count");
flock($admission, LOCK_UN);
close($admission);
print $outcome eq 'success'
    ? "Maintenance recovery completed; the verified candidate release and original service states are active.\n"
    : "Maintenance recovery completed; the verified original release and original service states are active.\n";
exit 0;
