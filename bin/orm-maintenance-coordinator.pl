#!/usr/bin/perl
use strict;
use warnings;
use Fcntl qw(:DEFAULT :mode :flock);
use FindBin qw($Bin);
use JSON::PP qw(decode_json encode_json);
use Digest::SHA qw(sha256_hex);
use IO::Handle;
use POSIX qw(strftime);
use Time::HiRes qw(sleep time);

my $job_id = shift @ARGV // '';
my $fixture = @ARGV == 1 && shift @ARGV eq '--fixture' ? 1 : 0;
@ARGV == 0 && $job_id =~ /\A[a-f0-9]{32}\z/
    or die "ORM maintenance coordinator: invalid job identifier.\n";
$> == 0 or die "ORM maintenance coordinator: root is required.\n";
$fixture && ($ENV{ORM_MAINTENANCE_TESTING} // '') ne '1'
    and die "ORM maintenance coordinator: fixture mode is unavailable.\n";

my $root = '';
if ($fixture) {
    $root = $ENV{ORM_MAINTENANCE_TEST_ROOT} // '';
    $root =~ m{\A/[A-Za-z0-9._/-]+\z} && $root !~ m{(?:\A|/)\.\.?(/|\z)}
        or die "ORM maintenance coordinator: fixture root is invalid.\n";
    my @root_stat = lstat($root);
    @root_stat && S_ISDIR($root_stat[2]) && $root_stat[4] == 0
        && ($root_stat[2] & 07777) == 0700
        or die "ORM maintenance coordinator: fixture root must be root-owned mode 0700.\n";
}

sub under_root {
    my ($path) = @_;
    return $fixture ? "$root$path" : $path;
}

my $state_root = under_root('/var/cpanel/orm/updates');
my $jobs_root = "$state_root/jobs";
my $record_path = "$jobs_root/$job_id.json";
my $admission_path = "$state_root/maintenance.lock";
my $journal_tool = $fixture
    ? "$root/usr/local/cpanel/3rdparty/orm/bin/orm-maintenance-journal.pl"
    : "$Bin/orm-maintenance-journal.pl";
my $preview_script = under_root('/usr/local/cpanel/3rdparty/orm/packaging/preview-release.sh');
my $apply_script = under_root('/usr/local/cpanel/3rdparty/orm/packaging/apply-release.sh');
my $package_lib = under_root('/usr/local/cpanel/3rdparty/orm/packaging/lib.sh');
my $manifest_path = under_root('/usr/local/cpanel/3rdparty/orm/install-manifest');
my $staged_root = "$state_root/staged";
my $keys_root = under_root('/etc/orm/release-keys');
my $broker_socket = under_root('/run/orm/broker.sock');
my $quota_lock = under_root('/run/orm/reseller-quota.lock');
my $hook_queue = under_root('/var/lib/orm-hook-recovery');
my $lifecycle_lock = $ENV{ORM_LIFECYCLE_LOCK} // under_root('/run/lock/orm-lifecycle.lock');
my $systemctl = $fixture ? ($ENV{ORM_MAINTENANCE_TEST_SYSTEMCTL} // '') : '/usr/bin/systemctl';
my $coordinator_pid = $$;
my $phase = 'prepared';
my $journal_started = 0;
my $admission;
my $admission_fd = '';
my $timer_enablement_digest = '';
my $timer_states = {};
my $broker_state = {};
my $current_unit = "orm-release-apply-$job_id.service";
my $preview;
my $job;

sub fail {
    my ($message) = @_;
    if ($journal_started && $phase ne 'complete' && $phase ne 'recovery_required') {
        eval { set_phase('recovery_required') };
        $phase = 'recovery_required';
    }
    die "ORM maintenance coordinator: $message\n";
}

sub safe_dir {
    my ($path, $mode) = @_;
    my @st = lstat($path);
    @st && S_ISDIR($st[2]) && !S_ISLNK($st[2]) && $st[4] == 0
        && ($st[2] & 07777) == $mode;
}

sub safe_file {
    my ($path, $mode, $max_size) = @_;
    my @st = lstat($path);
    @st && S_ISREG($st[2]) && !S_ISLNK($st[2]) && $st[4] == 0 && $st[3] == 1
        && ($st[2] & 07777) == $mode && $st[7] <= $max_size;
}

sub read_safe_file {
    my ($path, $mode, $max_size) = @_;
    sysopen(my $fh, $path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or return;
    my @opened = stat($fh);
    my @named = lstat($path);
    if (!@opened || !@named || !S_ISREG($opened[2]) || !S_ISREG($named[2])
        || $opened[0] != $named[0] || $opened[1] != $named[1]
        || $opened[4] != 0 || $opened[3] != 1 || ($opened[2] & 07777) != $mode
        || $opened[7] > $max_size) {
        close($fh);
        return;
    }
    my $value = '';
    while (1) {
        my $n = sysread($fh, my $chunk, 4096);
        if (!defined($n)) { close($fh); return }
        last if $n == 0;
        $value .= $chunk;
        if (length($value) > $max_size) { close($fh); return }
    }
    close($fh) or return;
    return $value;
}

sub read_proc_file {
    my ($path, $max_size) = @_;
    open my $fh, '<', $path or return;
    binmode($fh);
    my $value = '';
    while (1) {
        my $n = read($fh, my $chunk, 4096);
        if (!defined($n)) { close($fh); return }
        last if $n == 0;
        $value .= $chunk;
        if (length($value) > $max_size) { close($fh); return }
    }
    close($fh) or return;
    return $value;
}

sub read_json_file {
    my ($path, $mode, $max_size) = @_;
    my $bytes = read_safe_file($path, $mode, $max_size);
    return if !defined($bytes);
    my $object = eval { decode_json($bytes) };
    return if $@ || ref($object) ne 'HASH';
    return $object;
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

sub protected_lock {
    my ($path) = @_;
    my @st = lstat($path);
    @st && S_ISREG($st[2]) && !S_ISLNK($st[2]) && $st[4] == 0 && $st[5] == 0
        && $st[3] == 1 && ($st[2] & 07777) == 0600 && $st[7] == 0;
}

sub verify_lifecycle_lock {
    my $fd = $ENV{ORM_LIFECYCLE_LOCK_FD} // '';
    ($ENV{ORM_LIFECYCLE_LOCK_HELD} // '') eq '1'
        && $fd =~ /\A[0-9]{1,4}\z/ && protected_lock($lifecycle_lock)
        or fail('the lifecycle lock handoff is missing or unsafe.');
    my @path = stat($lifecycle_lock);
    my @fd = stat("/proc/$$/fd/$fd");
    @path && @fd && $path[0] == $fd[0] && $path[1] == $fd[1]
        or fail('the inherited lifecycle descriptor does not match its protected path.');
    open my $lock_handle, "<&$fd" or fail('the inherited lifecycle descriptor could not be duplicated.');
    flock($lock_handle, LOCK_EX | LOCK_NB) or fail('the lifecycle lock is not held exclusively.');
    return $fd;
}

sub sanitized_env {
    %ENV = (
        HOME => '/root', LANG => 'C', LC_ALL => 'C',
        PATH => '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin',
        SYSTEMD_COLORS => '0',
    );
    if ($fixture) {
        $ENV{ORM_MAINTENANCE_TESTING} = '1';
        $ENV{ORM_MAINTENANCE_STATE_ROOT} = $state_root;
        $ENV{ORM_MAINTENANCE_TEST_ROOT} = $root;
        $ENV{ORM_MAINTENANCE_TEST_SYSTEMCTL} = $systemctl;
    }
}

sub capture {
    my ($seconds, @command) = @_;
    my $child_environment = ref($command[0]) eq 'HASH' ? shift @command : undef;
    my $output = '';
    local %ENV = %ENV;
    sanitized_env();
    if (defined $child_environment) {
        my %allowed = map { $_ => 1 } qw(
            ORM_LIFECYCLE_LOCK_HELD ORM_LIFECYCLE_LOCK_FD ORM_LIFECYCLE_LOCK
        );
        my @keys = keys %{$child_environment};
        return (undef, 127) if @keys != 3 || grep { !$allowed{$_} } @keys;
        return (undef, 127)
            if ($child_environment->{ORM_LIFECYCLE_LOCK_HELD} // '') ne '1'
            || ($child_environment->{ORM_LIFECYCLE_LOCK_FD} // '') !~ /\A[0-9]{1,4}\z/
            || ($child_environment->{ORM_LIFECYCLE_LOCK} // '') ne $lifecycle_lock;
        @ENV{@keys} = @{$child_environment}{@keys};
    }
    open my $pipe, '-|', '/usr/bin/timeout', '--signal=TERM', '--kill-after=5s', "${seconds}s", @command or return (undef, 127);
    binmode($pipe);
    while (1) {
        my $n = read($pipe, my $chunk, 4096);
        if (!defined($n)) { close($pipe); return (undef, 127) }
        last if $n == 0;
        $output .= $chunk;
        if (length($output) > 65536) { close($pipe); return (undef, 127) }
    }
    my $closed = close($pipe);
    my $status = $closed ? ($? >> 8) : ($? >> 8 || 1);
    return ($output, $status);
}

sub systemctl {
    return capture(10, $systemctl, @_);
}

sub run_journal {
    my (@args) = @_;
    my ($out, $status) = capture(10, '/usr/bin/perl', $journal_tool, @args);
    return ($status == 0, $out // '');
}

sub init_journal {
    my ($state) = @_;
    local %ENV = %ENV;
    sanitized_env();
    open my $pipe, '|-', '/usr/bin/perl', $journal_tool, 'init' or fail('could not start the journal writer.');
    binmode($pipe);
    my $bytes = JSON::PP->new->canonical->utf8->encode($state) . "\n";
    print {$pipe} $bytes or fail('could not send the initial journal state.');
    close($pipe) or fail('could not persist the initial maintenance journal.');
    $journal_started = 1;
    $phase = 'prepared';
}

sub set_phase {
    my ($next, @extra) = @_;
    my ($ok, $out) = run_journal('phase', $next, @extra);
    $ok or die "ORM maintenance coordinator: journal transition to $next failed.\n";
    $phase = $next;
}

sub read_job {
    safe_dir($jobs_root, 0700) or fail('the protected update job directory is unsafe.');
    my $record = read_json_file($record_path, 0600, 8192);
    defined($record) or fail('the update job record is missing or unsafe.');
    ($record->{schema} // '') eq 'orm-update-job-v2'
        && ($record->{id} // '') eq $job_id && ($record->{state} // '') eq 'running'
        && ($record->{installedVersion} // '') =~ /\A(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?\z/
        && ($record->{candidateVersion} // '') =~ /\A(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?\z/
        && ($record->{artifactSha256} // '') =~ /\A[a-f0-9]{64}\z/
        && ($record->{previewPlanSha256} // '') =~ /\A[a-f0-9]{64}\z/
        or fail('the update job identity or reviewed preview is invalid.');
    return $record;
}

sub run_preview {
    my ($record) = @_;
    my $metadata = "$staged_root/release.metadata";
    my $signature = "$staged_root/release.sig";
    my $archive = "$staged_root/release.tar.gz";
    my @args = ($preview_script, $metadata, $signature, $archive, $keys_root,
        $record->{installedVersion}, $manifest_path);
    push @args, $root if $fixture;
    my ($bytes, $status) = capture(30, '/usr/bin/bash', @args);
    $status == 0 && defined($bytes) or fail('the signed release preview could not be reverified.');
    my $value = eval { decode_json($bytes) };
    $@ && fail('the signed release preview output is invalid.');
    ref($value) eq 'HASH' && ($value->{schema} // '') eq 'orm-update-preview-v2'
        && $value->{verified} && $value->{signatureVerified}
        && !$value->{mutationsApplied}
        && ($value->{targetComparison} // '') eq ($fixture ? 'test-fixture' : 'verified')
        && ($value->{attestationStatus} // '') eq 'verified'
        && ($value->{candidateVersion} // '') eq $record->{candidateVersion}
        && ($value->{installedVersion} // '') eq $record->{installedVersion}
        && ref($value->{release}) eq 'HASH'
        && ($value->{release}->{artifactSha256} // '') eq $record->{artifactSha256}
        && ref($value->{summary}) eq 'HASH' && ref($value->{fileActions}) eq 'ARRAY'
        or fail('the signed release no longer matches the confirmed preview identity.');
    for my $field (qw(add adopt normalize replace unchanged move conflict retire)) {
        defined($value->{summary}->{$field}) && !ref($value->{summary}->{$field})
            && $value->{summary}->{$field} =~ /\A(?:0|[1-9][0-9]{0,5})\z/
            or fail('the signed release preview contains an invalid file summary.');
    }
    for my $field (qw(move conflict retire)) {
        ($value->{summary}->{$field} // -1) == 0
            or fail('the signed release preview now contains an unresolved file action.');
    }
    my $plan = {
        installedVersion => $value->{installedVersion},
        candidateVersion => $value->{candidateVersion},
        release => $value->{release},
        summary => $value->{summary},
        fileActions => $value->{fileActions},
    };
    my $digest = sha256_hex(JSON::PP->new->canonical->utf8->encode($plan));
    $digest eq $record->{previewPlanSha256}
        or fail('the signed release file plan changed after operator confirmation.');
    return $value;
}

sub requires_maintenance {
    my ($preview) = @_;
    for my $action (@{$preview->{fileActions}}) {
        ref($action) eq 'HASH' or fail('the release preview contains an invalid file action.');
        my $key = $action->{key} // '';
        my $target = $action->{target} // '';
        my $changed = ($action->{action} // '') !~ /\A(?:unchanged|adopt)\z/;
        next if !$changed;
        return 1 if $key =~ /\Abroker_/ || $key =~ /\A(?:broker_bin|broker_unit|instance_unit|metrics_service|metrics_timer)\z/;
        return 1 if $target eq '/usr/local/cpanel/3rdparty/orm/bin/orm-broker.pl'
            || $target =~ m{\A/usr/local/cpanel/3rdparty/orm/lib/Orm/Broker/}
            || $target =~ m{\A/usr/local/cpanel/3rdparty/orm/src/Orm/Cpanel/Broker}
            || $target =~ m{\A/etc/systemd/system/orm-};
    }
    # Even a display-only update must quiesce an installed fleet timer. The
    # apply path cannot safely mutate release files while that timer can fire.
    return fleet_timer_requires_maintenance();
}

sub is_version { defined($_[0]) && $_[0] =~ /\A(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?\z/ }

sub run_apply {
    my ($record) = @_;
    my $metadata = "$staged_root/release.metadata";
    my $signature = "$staged_root/release.sig";
    my $archive = "$staged_root/release.tar.gz";
    my $worker_env = {
        HOME => '/root', LANG => 'C', LC_ALL => 'C',
        PATH => '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin',
        ORM_MAINTENANCE_COORDINATOR_PID => "$coordinator_pid",
        ORM_MAINTENANCE_COORDINATOR_START_TICKS => proc_start_ticks($coordinator_pid),
        ORM_MAINTENANCE_JOB_ID => $job_id,
        ORM_MAINTENANCE_ADMISSION_FD => "$admission_fd",
        ORM_MAINTENANCE_LOCK_PATH => $admission_path,
        ORM_MAINTENANCE_JOURNAL_PATH => "$state_root/maintenance.journal.json",
        ORM_MAINTENANCE_PLAN_SHA256 => $record->{previewPlanSha256},
        ORM_MAINTENANCE_ARTIFACT_SHA256 => $record->{artifactSha256},
        ORM_MAINTENANCE_EXPECTED_CANDIDATE => $record->{candidateVersion},
        ORM_MAINTENANCE_PHASE => 'apply_running',
        ORM_MAINTENANCE_COORDINATOR_LIFECYCLE_FD => $ENV{ORM_LIFECYCLE_LOCK_FD},
        ORM_LIFECYCLE_LOCK_HELD => '1',
        ORM_LIFECYCLE_LOCK_FD => $ENV{ORM_LIFECYCLE_LOCK_FD},
        ORM_LIFECYCLE_LOCK => $lifecycle_lock,
    };
    if ($fixture) {
        $worker_env->{ORM_MAINTENANCE_TESTING} = '1';
        $worker_env->{ORM_MAINTENANCE_STATE_ROOT} = $state_root;
        $worker_env->{ORM_MAINTENANCE_TEST_ROOT} = $root;
        $worker_env->{ORM_MAINTENANCE_TEST_SYSTEMCTL} = $systemctl;
    }
    local %ENV = %{$worker_env};
    $ENV{ORM_MAINTENANCE_ADMISSION_FD} = "$admission_fd";
    $ENV{ORM_UPDATE_STATE_ROOT} = $state_root if $fixture;
    my $test_target_root = $fixture ? $root : '';
    my $status = system('/usr/bin/timeout', '--signal=TERM', '--kill-after=30s', '900s',
        '/usr/bin/bash', $apply_script, $metadata, $signature, $archive, $keys_root,
        $record->{installedVersion}, $manifest_path, $test_target_root, $record->{candidateVersion},
        $record->{artifactSha256}, $record->{previewPlanSha256});
    return $status == -1 ? 127 : ($status & 127) ? 128 + ($status & 127) : ($status >> 8);
}

sub read_manifest_version {
    my $bytes = read_safe_file($manifest_path, 0600, 1048576);
    return if !defined($bytes) || $bytes !~ /\Aorm-install-manifest-v3\nversion\|([0-9A-Za-z.+-]+)\n/;
    return $1;
}

sub validate_installed_manifest {
    my ($version) = @_;
    return 0 if !is_version($version) || (read_manifest_version() // '') ne $version;
    return 1 if $fixture;
    my ($output, $status) = capture(15, '/usr/bin/bash', '-c',
        'set -Eeuo pipefail; source "$1"; orm_validate_install_manifest "$2" allow-known-subset',
        '_', $package_lib, $manifest_path);
    return $status == 0;
}

sub no_retained_transactions {
    my @transactions = glob "$state_root/transaction.*";
    return @transactions == 0;
}

sub timer_enablement_states {
    my ($output, $status) = systemctl('list-unit-files', '--type=timer', '--no-legend', '--no-pager', 'orm-*');
    return if $status != 0 || !defined($output) || length($output) > 65536;
    my %states;
    for my $line (split /\n/, $output) {
        next if $line =~ /\A\s*\z/;
        my ($unit, $state) = split /\s+/, $line;
        return if !defined($state) || !valid_timer_unit($unit, 1)
            || exists($states{$unit})
            || $state !~ /\A(?:enabled|enabled-runtime|disabled|static|indirect|generated|transient|linked|masked|masked-runtime|alias)\z/;
        $states{$unit} = $state;
    }
    return \%states;
}

sub unit_enablement_digest {
    my $states = timer_enablement_states();
    return if !defined($states);
    my @records = map { "$_ $states->{$_}" } sort keys %{$states};
    return sha256_hex(join("\n", @records) . "\n");
}

sub fleet_timer_requires_maintenance {
    my $enablement = timer_enablement_states();
    my $activity = timer_states();
    defined($enablement) && defined($activity)
        or fail('fleet timer state could not be verified before release routing.');
    my $unit = 'orm-fleet-backup-step.timer';
    my $enabled = $enablement->{$unit};
    my $active = $activity->{$unit};
    if (defined($enabled) && $enabled !~ /\A(?:enabled|enabled-runtime|disabled)\z/) {
        fail('fleet timer enablement is unsafe for release routing.');
    }
    if (defined($active) && $active !~ /\A(?:active|inactive)\z/) {
        fail('fleet timer activity is unsafe for release routing.');
    }
    return 1 if (defined($enabled) && ($enabled eq 'enabled' || $enabled eq 'enabled-runtime'))
        || (defined($active) && $active eq 'active');
    return 0 if (!defined($enabled) || $enabled eq 'disabled')
        && (!defined($active) || $active eq 'inactive');
    fail('fleet timer enablement or activity is unsafe for release routing.');
}

sub valid_timer_unit {
    my ($unit, $allow_template) = @_;
    return 0 if !defined($unit);
    return 1 if $unit =~ /\A(?:orm-(?:provider-events|podman-metrics|fleet-backup-step)\.timer|orm-metrics-collect\@[A-Za-z0-9_.-]+\.timer)\z/;
    return $allow_template && $unit eq 'orm-metrics-collect@.timer';
}

sub timer_states {
    my ($output, $status) = systemctl('list-units', '--all', '--type=timer', '--no-legend', '--no-pager', '--plain', 'orm-*');
    $status == 0 && defined($output) && length($output) <= 65536 or return;
    my %states;
    for my $line (split /\n/, $output) {
        next if $line =~ /\A\s*\z/;
        my ($unit, $load, $active, $sub) = split /\s+/, $line, 5;
        return if !defined($sub) || !valid_timer_unit($unit) || $load ne 'loaded'
            || $active !~ /\A(?:active|inactive)\z/;
        exists($states{$unit}) and return;
        $states{$unit} = $active;
    }
    return \%states;
}

sub active_timers {
    my ($states) = @_;
    return [sort grep { $states->{$_} eq 'active' } keys %{$states}];
}

sub systemd_idle {
    my ($jobs, $jobs_status) = systemctl('list-jobs', '--no-legend', '--no-pager', '--plain');
    $jobs_status == 0 && defined($jobs) && length($jobs) <= 65536 or return 0;
    for my $line (split /\n/, $jobs) {
        next if $line =~ /\A\s*\z/;
        my @fields = split /\s+/, $line;
        @fields >= 4 && $fields[0] =~ /\A[0-9]+\z/ && $fields[1] =~ /\A[!-~]+\z/
            or return 0;
        next if $fields[1] eq $current_unit;
        return 0 if index($fields[1], 'orm-') == 0;
    }
    my ($units, $unit_status) = systemctl('list-units', '--all', '--type=service,timer', '--no-legend', '--no-pager', '--plain', 'orm-*');
    $unit_status == 0 && defined($units) && length($units) <= 65536 or return 0;
    for my $line (split /\n/, $units) {
        next if $line =~ /\A\s*\z/;
        my ($unit, $load, $active, $sub) = split /\s+/, $line, 5;
        defined($sub) && $unit =~ /\Aorm-[!-~]+\z/ && $load eq 'loaded'
            && $active =~ /\A(?:active|inactive|failed|activating|deactivating|reloading|maintenance|refreshing)\z/
            or return 0;
        next if $unit eq $current_unit;
        return 0 if $active =~ /\A(?:activating|deactivating|reloading|maintenance|refreshing)\z/;
    }
    return 1;
}

sub wait_for_oneshots {
    my ($seconds) = @_;
    my $deadline = time() + $seconds;
    while (time() < $deadline) {
        my ($units, $status) = systemctl('list-units', '--all', '--type=service', '--no-legend', '--no-pager', '--plain', 'orm-*');
        $status == 0 && defined($units) or return 0;
        my $busy = 0;
        for my $line (split /\n/, $units) {
            next if $line =~ /\A\s*\z/;
            my ($unit, $load, $active, $sub) = split /\s+/, $line, 5;
            defined($sub) && $load eq 'loaded' or return 0;
            if ($unit eq 'orm-provider-events.service' || $unit eq 'orm-podman-metrics.service'
                || $unit eq 'orm-fleet-backup-step.service'
                || $unit =~ /\Aorm-metrics-collect\@[A-Za-z0-9_.-]+\.service\z/) {
                return 0 if $active =~ /\A(?:failed|activating|deactivating|reloading|maintenance|refreshing)\z/;
                $busy = 1 if $active eq 'active';
            }
        }
        return 1 if !$busy;
        sleep(1);
    }
    return 0;
}

sub wait_idle_lock {
    my ($seconds) = @_;
    my $deadline = time() + $seconds;
    while (time() < $deadline) {
        return 1 if flock($admission, LOCK_EX | LOCK_NB);
        sleep(0.1);
    }
    return 0;
}

sub verify_admission_lock {
    sysopen(my $lock, $admission_path, O_RDWR | O_NOFOLLOW) or fail('the persistent maintenance lock is unavailable.');
    my @opened = stat($lock);
    my @named = lstat($admission_path);
    @opened && @named && S_ISREG($opened[2]) && S_ISREG($named[2])
        && $opened[0] == $named[0] && $opened[1] == $named[1]
        && $opened[4] == 0 && $opened[5] == 0 && $opened[3] == 1
        && ($opened[2] & 07777) == 0600 && $opened[7] == 0
        or fail('the persistent maintenance lock has unsafe ownership or identity.');
    $admission = $lock;
    $admission_fd = fileno($admission);
    my @fd = stat("/proc/$$/fd/$admission_fd");
    @fd && $fd[0] == $opened[0] && $fd[1] == $opened[1]
        or fail('the maintenance lock descriptor does not match its protected path.');
}

sub wait_for_lock_users {
    wait_idle_lock(30) or fail('active broker or WHM operations did not drain before the deadline.');
}

sub broker_service_state {
    my ($enabled_out, $enabled_status) = systemctl('is-enabled', 'orm-broker.service');
    defined($enabled_out) && ($enabled_status == 0 || $enabled_status == 1)
        or fail('broker enablement state could not be verified.');
    my $enabled = $enabled_out; $enabled =~ s/\s+\z//;
    $enabled =~ /\A(?:enabled|disabled|enabled-runtime)\z/ or fail('broker enablement state is ambiguous.');
    my ($active_out, $active_status) = systemctl('is-active', 'orm-broker.service');
    defined($active_out) or fail('broker activity state could not be verified.');
    my $active = $active_out; $active =~ s/\s+\z//;
    if ($active eq 'active' && $active_status == 0) {
        return ($enabled, 'active', broker_process_identity());
    }
    $active eq 'inactive' && $active_status == 3
        or fail('broker service is failed or transitional; maintenance was not started.');
    if (-e $broker_socket || -l $broker_socket) {
        fail('an inactive broker has an unexpected socket path.');
    }
    return ($enabled, 'inactive', undef);
}

sub broker_process_identity {
    if ($fixture) {
        my $identity = read_json_file("$root/broker-identity.json", 0600, 4096);
        ref($identity) eq 'HASH'
            && ($identity->{schema} // '') eq 'orm-broker-maintenance-fixture-v1'
            && ($identity->{broker_pid} // '') =~ /\A[1-9][0-9]{0,9}\z/
            && ($identity->{broker_start_ticks} // '') =~ /\A[1-9][0-9]{0,20}\z/
            && ($identity->{broker_netns} // '') =~ /\Anet:\[[0-9]+\]\z/
            && ($identity->{socket_dev} // '') =~ /\A[0-9]+\z/
            && ($identity->{socket_ino} // '') =~ /\A[1-9][0-9]*\z/
            && ($identity->{socket_mode} // '') eq '0:666'
            or fail('the fixture broker identity is missing or malformed.');
        my @socket = lstat($broker_socket);
        @socket && S_ISSOCK($socket[2]) && $socket[4] == 0 && ($socket[2] & 0777) == 0666
            && "$socket[0]" eq $identity->{socket_dev} && "$socket[1]" eq $identity->{socket_ino}
            or fail('the fixture broker socket identity is missing or changed.');
        return { map { $_ => "$identity->{$_}" } qw(
            broker_pid broker_start_ticks broker_netns socket_dev socket_ino socket_mode
        ) };
    }
    my ($out, $status) = systemctl('show', '--no-pager', '--property=MainPID', '--property=ControlGroup', '--property=ActiveState', 'orm-broker.service');
    $status == 0 && defined($out) or fail('broker process identity could not be queried.');
    my %values;
    for my $line (split /\n/, $out) {
        next if $line eq '';
        my ($key, $value) = split /=/, $line, 2;
        defined($value) && $key =~ /\A(?:MainPID|ControlGroup|ActiveState)\z/ && !exists($values{$key})
            or fail('broker process state output is malformed.');
        $values{$key} = $value;
    }
    ($values{MainPID} // '') =~ /\A[1-9][0-9]{0,9}\z/
        && ($values{ControlGroup} // '') =~ m{\A/(?:system\.slice/)?orm-broker\.service\z}
        && ($values{ActiveState} // '') eq 'active'
        or fail('broker systemd process identity is ambiguous.');
    my $pid = $values{MainPID};
    my $start = proc_start_ticks($pid);
    defined($start) or fail('broker process start identity is unreadable.');
    my $netns = readlink("/proc/$pid/ns/net");
    defined($netns) && $netns =~ /\Anet:\[[0-9]+\]\z/ or fail('broker network namespace identity is unreadable.');
    my $host_netns = readlink('/proc/1/ns/net');
    defined($host_netns) && $host_netns =~ /\Anet:\[[0-9]+\]\z/ && $netns ne $host_netns
        or fail('the broker is not isolated in its expected private network namespace.');
    my $cgroup = read_proc_file("/proc/$pid/cgroup", 65536);
    defined($cgroup) && $cgroup =~ m{(?:\A|\n)(?:[0-9]+:[^\n]*:)?/system\.slice/orm-broker\.service(?:\n|\z)}
        or fail('broker PID is not inside the expected systemd unit.');
    my $cmdline = read_proc_file("/proc/$pid/cmdline", 8192);
    defined($cmdline) && index($cmdline, 'orm-broker.pl') >= 0
        or fail('broker executable identity does not match the ORM service.');
    my @runtime = lstat(under_root('/run/orm'));
    @runtime && S_ISDIR($runtime[2]) && !S_ISLNK($runtime[2]) && $runtime[4] == 0
        && ($runtime[2] & 07777) == 0755
        or fail('broker runtime directory is unsafe.');
    my @socket = lstat($broker_socket);
    @socket && S_ISSOCK($socket[2]) && !S_ISLNK($socket[2]) && $socket[4] == 0
        && ($socket[2] & 0777) == 0666
        or fail('broker socket type, owner, or mode is invalid.');
    verify_listener_fd($pid);
    verify_quota_lock_unused();
    return {
        broker_pid => "$pid", broker_start_ticks => "$start", broker_netns => $netns,
        socket_dev => "$socket[0]", socket_ino => "$socket[1]", socket_mode => '0:666',
    };
}

sub verify_listener_fd {
    my ($pid) = @_;
    open my $table, '<', "/proc/$pid/net/unix" or fail('broker private-network socket table is unreadable.');
    my $found_inode;
    while (my $line = <$table>) {
        chomp $line;
        my @fields = split /\s+/, $line, 8;
        next if @fields < 8 || $fields[7] ne $broker_socket;
        my ($flags, $type, $state, $inode) = @fields[3, 4, 5, 6];
        $type eq '0001' && hex($flags) & 0x10000 && $inode =~ /\A[1-9][0-9]*\z/
            or fail('the broker listener is not positively identified in its own network namespace.');
        defined($found_inode) and fail('the broker namespace has duplicate listener paths.');
        $found_inode = $inode;
    }
    close($table) or fail('could not finish reading the broker namespace socket table.');
    defined($found_inode) or fail('the broker listener is missing from its own network namespace.');
    opendir my $fds, "/proc/$pid/fd" or fail('broker file descriptors are unreadable.');
    my $found_fd = 0;
    while (defined(my $fd = readdir($fds))) {
        next if $fd !~ /\A[0-9]+\z/;
        my $target = readlink("/proc/$pid/fd/$fd");
        $found_fd++ if defined($target) && $target eq "socket:[$found_inode]";
    }
    closedir($fds) or fail('could not finish reading broker file descriptors.');
    $found_fd == 1 or fail('the broker listener descriptor does not match its private-network listener.');
}

sub verify_quota_lock_unused {
    return if !-e $quota_lock && !-l $quota_lock;
    safe_file($quota_lock, 0600, 0) or fail('the volatile quota lock has unsafe metadata.');
    my @target = stat($quota_lock);
    opendir my $proc, '/proc' or fail('process inventory is unavailable for the quota lock check.');
    while (defined(my $pid = readdir($proc))) {
        next if $pid !~ /\A[0-9]+\z/;
        my $fds;
        if (!opendir($fds, "/proc/$pid/fd")) {
            next if !-e "/proc/$pid";
            fail('a process descriptor table could not be inspected during quota-lock validation.');
        }
        while (defined(my $fd = readdir($fds))) {
            next if $fd !~ /\A[0-9]+\z/;
            my @candidate = stat("/proc/$pid/fd/$fd");
            if (@candidate && $candidate[0] == $target[0] && $candidate[1] == $target[1]) {
                closedir($fds); closedir($proc);
                fail('the volatile quota lock is still open by a process.');
            }
        }
        closedir($fds) or fail('could not finish inspecting a process descriptor table.');
    }
    closedir($proc) or fail('could not finish the process inventory.');
}

sub hook_ticket_count {
    return 0 if !-e $hook_queue && !-l $hook_queue;
    safe_dir($hook_queue, 0700) or fail('the account-hook recovery queue is unsafe.');
    opendir my $dir, $hook_queue or fail('the account-hook recovery queue is unreadable.');
    my $count = 0;
    while (defined(my $name = readdir($dir))) {
        next if $name eq '.' || $name eq '..' || $name eq '.lock';
        $name =~ /\A[a-f0-9]{32}\.json\z/ or fail('the account-hook recovery queue contains an unexpected entry.');
        safe_file("$hook_queue/$name", 0600, 512) or fail('an account-hook recovery ticket is unsafe.');
        ++$count;
    }
    closedir($dir) or fail('could not finish the account-hook queue inventory.');
    return $count;
}

sub capture_initial_state {
    my ($record) = @_;
    my ($enabled, $active, $process) = broker_service_state();
    my $timers = timer_states();
    defined($timers) or fail('ORM timer state could not be verified.');
    my $enablement = unit_enablement_digest();
    defined($enablement) or fail('ORM timer enablement could not be verified.');
    my $tickets = hook_ticket_count();
    return {
        job_id => $job_id,
        installed_version => $record->{installedVersion},
        candidate_version => $record->{candidateVersion},
        artifact_sha256 => $record->{artifactSha256},
        preview_plan_sha256 => $record->{previewPlanSha256},
        broker_enabled => $enabled,
        broker_active => $active,
        active_timers => active_timers($timers),
        timer_enablement_sha256 => $enablement,
        hook_ticket_count_before => $tickets,
        coordinator_pid => "$coordinator_pid",
        coordinator_start_ticks => proc_start_ticks($coordinator_pid),
        lifecycle_fd => $ENV{ORM_LIFECYCLE_LOCK_FD} // '',
        admission_fd => "$admission_fd",
        %{$process // {}},
    };
}

sub verify_original_identity_unchanged {
    my ($initial) = @_;
    my ($enabled, $active, $identity) = broker_service_state();
    $enabled eq $initial->{broker_enabled} && $active eq $initial->{broker_active}
        or fail('broker state changed unexpectedly while admissions were being closed.');
    return 1 if $active eq 'inactive';
    for my $key (qw(broker_pid broker_start_ticks broker_netns socket_dev socket_ino socket_mode)) {
        ($identity->{$key} // '') eq ($initial->{$key} // '')
            or fail('broker process, namespace, or socket identity changed during maintenance preflight.');
    }
    return 1;
}

sub wait_for_stopped_broker {
    my ($seconds) = @_;
    my $deadline = time() + $seconds;
    while (time() < $deadline) {
        my ($out, $status) = systemctl('is-active', 'orm-broker.service');
        if (defined($out) && $status == 3 && $out =~ /\Ainactive\s*\z/) {
            return 0 if -e $broker_socket || -l $broker_socket;
            return 1;
        }
        sleep(0.1);
    }
    return 0;
}

sub wait_for_started_broker {
    my ($seconds) = @_;
    my $deadline = time() + $seconds;
    while (time() < $deadline) {
        my ($out, $status) = systemctl('is-active', 'orm-broker.service');
        if (defined($out) && $status == 0 && $out =~ /\Aactive\s*\z/) {
            my $identity = eval { broker_process_identity() };
            return $identity if defined($identity) && ref($identity) eq 'HASH';
        }
        sleep(0.1);
    }
    return;
}

sub restore_timer_activity {
    my ($initial_names) = @_;
    my $current = timer_states();
    defined($current) or fail('timer activity could not be verified before restoration.');
    my @current_active = @{active_timers($current)};
    !@current_active or fail('a timer was started unexpectedly before timer restoration.');
    for my $unit (@{$initial_names}) {
        my ($out, $status) = systemctl('start', $unit);
        $status == 0 or fail('an originally active ORM timer could not be restored.');
        my ($check, $check_status) = systemctl('is-active', $unit);
        defined($check) && $check_status == 0 && $check =~ /\Aactive\s*\z/
            or fail('an originally active ORM timer did not return to active state.');
    }
    my $digest = unit_enablement_digest();
    defined($digest) && $digest eq $timer_enablement_digest
        or fail('ORM timer enablement changed while maintenance was in progress.');
    my $restored = timer_states();
    defined($restored) && join("\n", @{active_timers($restored)}) eq join("\n", @{$initial_names})
        or fail('the active ORM timer set differs from its original snapshot.');
}

sub abort_handler {
    my ($signal) = @_;
    if ($journal_started && $phase ne 'complete' && $phase ne 'recovery_required') {
        eval { set_phase('recovery_required') };
        $phase = 'recovery_required';
    }
    die "ORM maintenance coordinator: interrupted by $signal; recovery evidence was retained.\n";
}

$SIG{INT} = sub { abort_handler('INT') };
$SIG{TERM} = sub { abort_handler('TERM') };

verify_lifecycle_lock();
safe_dir($state_root, 0700) && safe_dir($jobs_root, 0700)
    or fail('the protected updater state directories are unsafe.');
protected_lock($admission_path) or fail('the persistent maintenance admission lock is unsafe.');
verify_admission_lock();
$job = read_job();
$preview = run_preview($job);

if (!requires_maintenance($preview)) {
    my $lifecycle_environment = {
        ORM_LIFECYCLE_LOCK_HELD => $ENV{ORM_LIFECYCLE_LOCK_HELD} // '',
        ORM_LIFECYCLE_LOCK_FD => $ENV{ORM_LIFECYCLE_LOCK_FD} // '',
        ORM_LIFECYCLE_LOCK => $lifecycle_lock,
    };
    my ($out, $status) = capture(900, $lifecycle_environment, '/usr/bin/bash', $apply_script,
        "$staged_root/release.metadata", "$staged_root/release.sig", "$staged_root/release.tar.gz",
        $keys_root, $job->{installedVersion}, $manifest_path, ($fixture ? $root : ''), $job->{candidateVersion},
        $job->{artifactSha256}, $job->{previewPlanSha256});
    $status == 0 or fail('the verified non-maintenance release apply did not complete.');
    print "Open Redis Manager signed update completed without a broker maintenance window.\n";
    exit 0;
}

no_retained_transactions() or fail('a retained updater transaction requires explicit recovery before another update.');
validate_installed_manifest($job->{installedVersion})
    or fail('the installed manifest or one of its managed files does not match the queued release identity.');
$preview->{signatureVerified} or fail('the signed release preview was not independently verified.');
systemd_idle() or fail('ORM systemd jobs or transitional units are active or unavailable before maintenance.');

my $state = capture_initial_state($job);
$timer_enablement_digest = $state->{timer_enablement_sha256};
$broker_state = $state;
my $life_fd = $ENV{ORM_LIFECYCLE_LOCK_FD};
defined($state->{coordinator_start_ticks}) or fail('coordinator process identity is unavailable.');
init_journal($state);
set_phase('admission_closed');

set_phase('timers_stop_intent');
my $current_timers = timer_states();
defined($current_timers) or fail('ORM timer state changed or became unverifiable after admission closed.');
my $current_enablement = unit_enablement_digest();
defined($current_enablement) && $current_enablement eq $timer_enablement_digest
    or fail('ORM timer enablement changed after the maintenance snapshot.');
my @active_before = @{active_timers($current_timers)};
my %expected_active = map { $_ => 1 } @{$state->{active_timers}};
join("\n", @active_before) eq join("\n", sort keys %expected_active)
    or fail('ORM timer activity changed after the maintenance snapshot.');
for my $unit (@active_before) {
    my ($out, $status) = systemctl('stop', $unit);
    $status == 0 or fail('an active ORM timer could not be stopped.');
}
my $after_stop = timer_states();
defined($after_stop) && !@{active_timers($after_stop)} or fail('an ORM timer remained active after quiescence.');
set_phase('timers_stopped');
wait_for_oneshots(360) or fail('an ORM one-shot service did not finish inside its drain deadline.');
systemd_idle() or fail('ORM systemd jobs changed during timer quiescence.');

set_phase('drain_intent');
wait_for_lock_users();
set_phase('drained');
verify_original_identity_unchanged($state);
systemd_idle() or fail('ORM systemd jobs or transitional units did not drain.');

set_phase('rate_window_intent');
my $rate_wait = $fixture ? 0 : 60;
sleep($rate_wait) if $rate_wait > 0;
set_phase('rate_window_elapsed');

if ($state->{broker_active} eq 'active') {
    set_phase('broker_stop_intent');
    verify_original_identity_unchanged($state);
    my ($out, $status) = systemctl('stop', 'orm-broker.service');
    $status == 0 && wait_for_stopped_broker(30)
        or fail('the broker did not stop cleanly; the updater was not started.');
    set_phase('broker_stopped');
} else {
    set_phase('broker_stopped');
}

systemd_idle() or fail('ORM systemd jobs or transitions remain before signed apply.');
my $pre_apply_enablement = unit_enablement_digest();
defined($pre_apply_enablement) && $pre_apply_enablement eq $timer_enablement_digest
    or fail('ORM timer enablement changed before signed apply.');
set_phase('apply_intent');
set_phase('apply_running');
my $apply_status = run_apply($job);
my $installed = read_manifest_version();
my $resolved = $apply_status == 0 && $installed eq $job->{candidateVersion}
    && validate_installed_manifest($job->{candidateVersion}) && no_retained_transactions();
my $rolled_back = $apply_status != 0 && $installed eq $job->{installedVersion}
    && validate_installed_manifest($job->{installedVersion}) && no_retained_transactions();
($resolved || $rolled_back)
    or fail('the signed apply result, installed manifest, or retained updater transaction is ambiguous; broker remains stopped.');
set_phase('apply_resolved', $resolved ? 'success' : 'rolled_back');

set_phase('restore_intent');
if ($state->{broker_active} eq 'active') {
    set_phase('broker_starting');
    flock($admission, LOCK_UN) or fail('could not release admission lock for the fenced broker startup.');
    my $lifecycle_fd = $ENV{ORM_LIFECYCLE_LOCK_FD};
    $ENV{ORM_MAINTENANCE_COORDINATOR_PID} = "$coordinator_pid";
    $ENV{ORM_MAINTENANCE_COORDINATOR_START_TICKS} = proc_start_ticks($coordinator_pid);
    $ENV{ORM_MAINTENANCE_JOB_ID} = $job_id;
    $ENV{ORM_MAINTENANCE_ADMISSION_FD} = "$admission_fd";
    $ENV{ORM_MAINTENANCE_PHASE} = 'broker_starting';
    my ($out, $status) = systemctl('start', 'orm-broker.service');
    $status == 0 or fail('the broker could not be started inside the fenced restoration phase.');
    my $identity = wait_for_started_broker(30);
    defined($identity) or fail('the broker failed post-update identity and socket readiness checks.');
    wait_idle_lock(30) or fail('broker startup admission did not drain for final restoration.');
    $admission = $admission;
    set_phase('broker_restored');
} else {
    my ($out, $status) = systemctl('is-active', 'orm-broker.service');
    defined($out) && $status == 3 && $out =~ /\Ainactive\s*\z/
        && !-e $broker_socket && !-l $broker_socket
        or fail('the originally inactive broker changed state during update.');
    set_phase('broker_restored');
}

set_phase('admission_reopen_intent');
my $ticket_count_after = hook_ticket_count();
set_phase('admission_reopened');
flock($admission, LOCK_UN) or fail('could not release the admission lock after restoring broker state.');

set_phase('timers_restore_intent');
restore_timer_activity($state->{active_timers});
wait_for_oneshots(30) or fail('an ORM timer restored a service that did not settle.');
systemd_idle() or fail('ORM systemd jobs did not settle after restoring timers.');

my ($final_enabled_output, $final_enabled_status) = systemctl('is-enabled', 'orm-broker.service');
my ($final_active_output, $final_active_status) = systemctl('is-active', 'orm-broker.service');
defined($final_enabled_output) && defined($final_active_output)
    or fail('final broker service state could not be queried.');
$final_enabled_output =~ s/\s+\z//;
$final_active_output =~ s/\s+\z//;
my $enabled_status_expected = $state->{broker_enabled} eq 'disabled' ? 1 : 0;
my $active_restored = $state->{broker_active} eq 'active'
    ? ($final_active_status == 0 && $final_active_output eq 'active')
    : ($final_active_status == 3 && $final_active_output eq 'inactive');
$final_enabled_output eq $state->{broker_enabled}
    && $final_enabled_status == $enabled_status_expected && $active_restored
    or fail('the original broker enabled or active state was not restored.');
my $final_timer_digest = unit_enablement_digest();
defined($final_timer_digest) && $final_timer_digest eq $timer_enablement_digest
    or fail('timer enablement differs from the original state.');

set_phase('timers_restored');
set_phase('complete', "$ticket_count_after");
flock($admission, LOCK_UN);
close($admission);
print $resolved
    ? "Open Redis Manager signed update completed; broker and ORM timer states were restored and verified.\n"
    : "Open Redis Manager update was rolled back cleanly; broker and ORM timer states were restored and verified.\n";
exit($resolved ? 0 : 1);
