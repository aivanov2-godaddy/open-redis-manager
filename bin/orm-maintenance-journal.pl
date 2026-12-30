#!/usr/bin/perl
use strict;
use warnings;
use Fcntl qw(:DEFAULT :mode :flock);
use Errno qw(EAGAIN EWOULDBLOCK);
use IO::Handle;
use JSON::PP qw(decode_json encode_json);
use POSIX qw(strftime);

my $command = shift @ARGV // '';
my $state_root = $ENV{ORM_MAINTENANCE_TESTING} && defined($ENV{ORM_MAINTENANCE_STATE_ROOT})
    ? $ENV{ORM_MAINTENANCE_STATE_ROOT}
    : '/var/cpanel/orm/updates';
my $journal_path = "$state_root/maintenance.journal.json";
my $marker_path = "$state_root/maintenance.json";
my $max_bytes = 65536;

my %phase_next = (
    prepared => { admission_closed => 1, recovery_required => 1 },
    admission_closed => { timers_stop_intent => 1, recovery_required => 1 },
    timers_stop_intent => { timers_stopped => 1, recovery_required => 1 },
    timers_stopped => { drain_intent => 1, recovery_required => 1 },
    drain_intent => { drained => 1, recovery_required => 1 },
    drained => { rate_window_intent => 1, broker_stop_intent => 1, broker_stopped => 1, recovery_required => 1 },
    rate_window_intent => { rate_window_elapsed => 1, recovery_required => 1 },
    rate_window_elapsed => { broker_stop_intent => 1, broker_stopped => 1, recovery_required => 1 },
    broker_stop_intent => { broker_stopped => 1, recovery_required => 1 },
    broker_stopped => { apply_intent => 1, recovery_required => 1 },
    apply_intent => { apply_running => 1, recovery_required => 1 },
    apply_running => { apply_resolved => 1, recovery_required => 1 },
    apply_resolved => { restore_intent => 1, recovery_required => 1 },
    restore_intent => { broker_starting => 1, broker_restored => 1, recovery_required => 1 },
    broker_starting => { broker_restored => 1, recovery_required => 1 },
    broker_restored => { admission_reopen_intent => 1, recovery_required => 1 },
    admission_reopen_intent => { admission_reopened => 1, recovery_required => 1 },
    admission_reopened => { timers_restore_intent => 1, recovery_required => 1 },
    timers_restore_intent => { timers_restored => 1, recovery_required => 1 },
    timers_restored => { complete => 1, recovery_required => 1 },
    recovery_required => { restore_intent => 1 },
);

sub fail {
    my ($message) = @_;
    print STDERR "ORM maintenance journal: $message\n";
    exit 1;
}

sub safe_directory {
    my ($path, $mode) = @_;
    my @st = lstat($path);
    @st && S_ISDIR($st[2]) && !S_ISLNK($st[2]) && $st[4] == 0
        && ($st[2] & 07777) == $mode or return 0;
    return 1;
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

sub validate_root {
    $state_root =~ m{\A/(?:[A-Za-z0-9._-]+/)*[A-Za-z0-9._-]+\z}
        && $state_root !~ m{(?:\A|/)\.\.?(/|\z)}
        or fail('the state path is invalid.');
    safe_parent_chain($state_root) or fail('the state parent chain is unsafe.');
    safe_directory($state_root, 0700) or fail('the state directory must be root-owned mode 0700.');
}

sub sync_directory {
    my ($directory) = @_;
    sysopen(my $dir, $directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        or return 0;
    my @st = stat($dir);
    my $ok = @st && S_ISDIR($st[2]) && $st[4] == 0 && $dir->sync();
    close($dir) or $ok = 0;
    return $ok ? 1 : 0;
}

sub lock_initialization {
    # Serialize the complete read/archive/replace sequence, including the first
    # initialization when no history directory exists yet.
    sysopen(my $dir, $state_root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        or fail('the maintenance state directory could not be opened.');
    my @opened = stat($dir);
    my @named = lstat($state_root);
    @opened && @named && $opened[0] == $named[0] && $opened[1] == $named[1]
        && flock($dir, LOCK_EX | LOCK_NB) or fail('maintenance initialization is already active or unsafe.');
    return $dir;
}

sub safe_read_json {
    my ($path, $expected_schema, $limit) = @_;
    sysopen(my $file, $path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or return;
    my @opened = stat($file);
    my @named = lstat($path);
    if (!@opened || !@named || !S_ISREG($opened[2]) || !S_ISREG($named[2])
        || $opened[0] != $named[0] || $opened[1] != $named[1]
        || $opened[4] != 0 || $named[4] != 0 || $opened[3] != 1 || $named[3] != 1
        || ($opened[2] & 07777) != 0600 || ($named[2] & 07777) != 0600
        || $opened[7] > $limit) {
        close($file);
        return;
    }
    my $content = '';
    while (1) {
        my $read = sysread($file, my $chunk, 4096);
        if (!defined($read)) { close($file); return }
        last if $read == 0;
        $content .= $chunk;
        if (length($content) > $limit) { close($file); return }
    }
    close($file) or return;
    my $record = eval { decode_json($content) };
    return if $@ || ref($record) ne 'HASH' || ($record->{schema} // '') ne $expected_schema;
    return $record;
}

sub write_json_atomic {
    my ($path, $value, $limit) = @_;
    my $directory = $state_root;
    my $bytes = eval { JSON::PP->new->canonical->utf8->encode($value) . "\n" };
    return 0 if $@ || !defined($bytes) || length($bytes) > $limit;
    my $temporary = "$directory/.maintenance.$$-" . unpack('H*', pack('N3', time, rand(0x7fffffff), $$)) . '.tmp';
    sysopen(my $file, $temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600) or return 0;
    binmode($file);
    my $offset = 0;
    while ($offset < length($bytes)) {
        my $written = syswrite($file, $bytes, length($bytes) - $offset, $offset);
        if (!defined($written) || $written <= 0) {
            close($file);
            unlink($temporary);
            return 0;
        }
        $offset += $written;
    }
    my @st = stat($file);
    my $synced = $file->sync();
    my $closed = close($file);
    if (!@st || $st[4] != 0 || !S_ISREG($st[2]) || ($st[2] & 07777) != 0600
        || !$synced || !$closed) {
        unlink($temporary);
        return 0;
    }
    my @tmp = lstat($temporary);
    if (!@tmp || !S_ISREG($tmp[2]) || $tmp[4] != 0 || $tmp[3] != 1
        || ($tmp[2] & 07777) != 0600 || !rename($temporary, $path)) {
        unlink($temporary);
        return 0;
    }
    return sync_directory($directory);
}

# Archive only a validated, completed journal before init replaces the live
# singleton. The private directory itself is the serialization lock. A fixed
# pending name lets a later init finish an interrupted publication safely.
sub archive_completed_journal {
    my ($journal, $next_id) = @_;
    my $history = "$state_root/maintenance-history";
    my $id = $journal->{job_id};
    my $bytes = JSON::PP->new->canonical->utf8->encode($journal) . "\n";
    length($bytes) <= $max_bytes or fail('the completed journal exceeds the archive limit.');
    if (!-e $history && !-l $history) {
        mkdir($history, 0700) or fail('the maintenance history directory could not be created.');
        sync_directory($state_root) or fail('the maintenance history directory could not be persisted.');
    }
    safe_directory($history, 0700) or fail('the maintenance history directory is unsafe.');
    sysopen(my $dir, $history, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        or fail('the maintenance history directory could not be opened.');
    my @opened = stat($dir);
    my @named = lstat($history);
    @opened && @named && $opened[0] == $named[0] && $opened[1] == $named[1]
        && flock($dir, LOCK_EX | LOCK_NB) or fail('the maintenance history directory is busy or unsafe.');

    my $final = "$history/$id.json";
    my $pending = "$history/.pending-$id";
    # A crash after link() can leave two names for the same private inode.
    # Remove only the pending name after checking both identities and content.
    if (-e $pending || -l $pending) {
        sysopen(my $fh, $pending, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            or fail('an interrupted journal archive is unsafe.');
        my @st = stat($fh);
        my @path = lstat($pending);
        my @target = lstat($final);
        @st && @path && S_ISREG($st[2]) && $st[4] == 0 && $st[5] == 0
            && ($st[2] & 07777) == 0600 && $st[7] <= length($bytes)
            && $st[0] == $path[0] && $st[1] == $path[1]
            && (($st[3] == 1 && !@target) || ($st[3] == 2 && @target
                && $st[0] == $target[0] && $st[1] == $target[1]))
            or fail('an interrupted journal archive has an unexpected identity.');
        my $partial = '';
        while (1) {
            my $n = sysread($fh, my $chunk, 4096);
            defined($n) or fail('an interrupted journal archive could not be read.');
            last if !$n;
            $partial .= $chunk;
            length($partial) <= length($bytes) or fail('an interrupted journal archive is oversized.');
        }
        close($fh) or fail('an interrupted journal archive could not be closed.');
        index($bytes, $partial) == 0 && (!@target || $partial eq $bytes)
            or fail('an interrupted journal archive differs from the completed journal.');
        unlink($pending) && $dir->sync() or fail('the interrupted journal archive could not be retired.');
    }

    opendir(my $entries, $history) or fail('the maintenance history inventory could not be read.');
    my $count = 0;
    while (defined(my $name = readdir($entries))) {
        next if $name eq '.' || $name eq '..';
        $name =~ /\A([a-f0-9]{32})\.json\z/
            or fail('the maintenance history contains an unexpected entry.');
        my $entry_id = $1;
        $entry_id ne $next_id or fail('the maintenance job identifier was reused.');
        my $entry = safe_read_json("$history/$name", 'orm-maintenance-journal-v1', $max_bytes);
        defined($entry) && validate_journal($entry) && $entry->{phase} eq 'complete'
            && $entry->{job_id} eq $entry_id or fail('a retained maintenance journal is unsafe or invalid.');
        ++$count <= 256 or fail('the maintenance history exceeds its limit.');
    }
    closedir($entries) or fail('the maintenance history inventory could not be closed.');
    if (-e $final || -l $final) {
        my $existing = safe_read_json($final, 'orm-maintenance-journal-v1', $max_bytes);
        defined($existing) && JSON::PP->new->canonical->utf8->encode($existing) . "\n" eq $bytes
            or fail('a retained journal conflicts with the completed journal.');
        close($dir) or fail('the maintenance history lock could not be closed.');
        return;
    }
    $count < 256 or fail('the maintenance history is full; preserve and review it before continuing.');
    sysopen(my $fh, $pending, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600)
        or fail('the journal archive could not be prepared.');
    binmode($fh);
    my $offset = 0;
    while ($offset < length($bytes)) {
        my $n = syswrite($fh, $bytes, length($bytes) - $offset, $offset);
        defined($n) && $n > 0 or fail('the journal archive could not be written.');
        $offset += $n;
    }
    $fh->sync() && close($fh) && $dir->sync()
        or fail('the journal archive could not be persisted.');
    # link() never replaces an existing destination. The source remains
    # recoverable until both the publication and its retirement are durable.
    link($pending, $final) && $dir->sync()
        or fail('the journal archive could not be published without replacement.');
    unlink($pending) && $dir->sync() && close($dir)
        or fail('the journal archive could not be finalized.');
}

sub valid_unit {
    my ($unit) = @_;
    return defined($unit) && !ref($unit) && length($unit) <= 160
        && $unit =~ m{\A(?:orm-(?:provider-events|podman-metrics|fleet-backup-step)\.timer|orm-metrics-collect\@[A-Za-z0-9_.-]+\.timer)\z};
}

sub validate_journal {
    my ($journal) = @_;
    return 0 if ref($journal) ne 'HASH'
        || ($journal->{schema} // '') ne 'orm-maintenance-journal-v1'
        || ($journal->{job_id} // '') !~ /\A[a-f0-9]{32}\z/
        || ($journal->{phase} // '') !~ /\A(?:prepared|admission_closed|timers_stop_intent|timers_stopped|drain_intent|drained|rate_window_intent|rate_window_elapsed|broker_stop_intent|broker_stopped|apply_intent|apply_running|apply_resolved|restore_intent|broker_starting|broker_restored|admission_reopen_intent|admission_reopened|timers_restore_intent|timers_restored|complete|recovery_required)\z/
        || ($journal->{installed_version} // '') !~ /\A(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?\z/
        || ($journal->{candidate_version} // '') !~ /\A(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?\z/
        || ($journal->{artifact_sha256} // '') !~ /\A[a-f0-9]{64}\z/
        || ($journal->{preview_plan_sha256} // '') !~ /\A[a-f0-9]{64}\z/
        || ($journal->{timer_enablement_sha256} // '') !~ /\A[a-f0-9]{64}\z/
        || ($journal->{broker_enabled} // '') !~ /\A(?:enabled|disabled|enabled-runtime)\z/
        || ($journal->{broker_active} // '') !~ /\A(?:active|inactive)\z/
        || ref($journal->{active_timers}) ne 'ARRAY' || @{$journal->{active_timers}} > 512
        || scalar(grep { !valid_unit($_) } @{$journal->{active_timers}})
        || ($journal->{updater_outcome} // '') !~ /\A(?:none|success|rolled_back|unknown)\z/
        || ($journal->{coordinator_pid} // '') !~ /\A[1-9][0-9]{0,9}\z/
        || ($journal->{coordinator_start_ticks} // '') !~ /\A[1-9][0-9]{0,20}\z/
        || ($journal->{lifecycle_fd} // '') !~ /\A[0-9]{1,4}\z/
        || ($journal->{admission_fd} // '') !~ /\A[0-9]{1,4}\z/;
    my %allowed = map { $_ => 1 } qw(
        schema job_id phase created_at updated_at installed_version candidate_version
        artifact_sha256 preview_plan_sha256 broker_enabled broker_active broker_pid
        broker_start_ticks broker_netns socket_dev socket_ino socket_mode active_timers
        updater_outcome coordinator_pid coordinator_start_ticks lifecycle_fd admission_fd
        timer_enablement_sha256 hook_ticket_count_before hook_ticket_count_after
    );
    return 0 if grep { !$allowed{$_} } keys %{$journal};
    return 0 if !defined($journal->{created_at}) || $journal->{created_at} !~ /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\z/
        || !defined($journal->{updated_at}) || $journal->{updated_at} !~ /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\z/;
    return 0 if (exists($journal->{hook_ticket_count_before})
            && ($journal->{hook_ticket_count_before} // '') !~ /\A(?:0|[1-9][0-9]{0,3})\z/)
        || (exists($journal->{hook_ticket_count_after})
            && ($journal->{hook_ticket_count_after} // '') !~ /\A(?:0|[1-9][0-9]{0,3})\z/);
    if ($journal->{broker_active} eq 'active') {
        return 0 if ($journal->{broker_pid} // '') !~ /\A[1-9][0-9]{0,9}\z/
            || ($journal->{broker_start_ticks} // '') !~ /\A[1-9][0-9]{0,20}\z/
            || ($journal->{broker_netns} // '') !~ /\Anet:\[[0-9]+\]\z/
            || ($journal->{socket_dev} // '') !~ /\A[0-9]+\z/
            || ($journal->{socket_ino} // '') !~ /\A[1-9][0-9]*\z/
            || ($journal->{socket_mode} // '') ne '0:666';
    }
    return 1;
}

sub read_journal {
    my $journal = safe_read_json($journal_path, 'orm-maintenance-journal-v1', $max_bytes);
    return if !defined($journal) || !validate_journal($journal);
    return $journal;
}

sub marker_payload {
    my ($journal) = @_;
    return {
        schema => 'orm-maintenance-marker-v1',
        job_id => $journal->{job_id},
        phase => $journal->{phase},
        coordinator_pid => $journal->{coordinator_pid},
        coordinator_start_ticks => $journal->{coordinator_start_ticks},
        lifecycle_fd => $journal->{lifecycle_fd},
        admission_fd => $journal->{admission_fd},
        installed_version => $journal->{installed_version},
        candidate_version => $journal->{candidate_version},
        artifact_sha256 => $journal->{artifact_sha256},
        preview_plan_sha256 => $journal->{preview_plan_sha256},
    };
}

sub write_marker {
    my ($journal) = @_;
    return write_json_atomic($marker_path, marker_payload($journal), 4096);
}

sub delete_marker {
    my ($job_id, $allow_missing) = @_;
    my $marker = safe_read_json($marker_path, 'orm-maintenance-marker-v1', 4096);
    return 1 if !defined($marker) && $allow_missing && !-e $marker_path && !-l $marker_path;
    return 0 if !defined($marker) || ($marker->{job_id} // '') ne $job_id;
    return 0 if !unlink($marker_path);
    return sync_directory($state_root);
}

sub proc_start_ticks {
    my ($pid) = @_;
    return if !defined($pid) || $pid !~ /\A[1-9][0-9]{0,9}\z/;
    open my $stat, '<', "/proc/$pid/stat" or return;
    my $line = <$stat>;
    close($stat);
    return if !defined($line) || $line !~ /\A[0-9]+ \(.*\) (.*)\z/s;
    my @fields = split /\s+/, $1;
    return if @fields < 20 || $fields[19] !~ /\A[1-9][0-9]{0,20}\z/;
    return $fields[19];
}

sub proc_parent_pid {
    my ($pid) = @_;
    return if !defined($pid) || $pid !~ /\A[1-9][0-9]{0,9}\z/;
    open my $stat, '<', "/proc/$pid/stat" or return;
    my $line = <$stat>;
    close($stat);
    return if !defined($line) || $line !~ /\A[0-9]+ \(.*\) (.*)\z/s;
    my @fields = split /\s+/, $1;
    return if @fields < 2 || $fields[1] !~ /\A[0-9]{1,10}\z/;
    return $fields[1];
}

sub has_process_ancestor {
    my ($ancestor_pid, $process_pid) = @_;
    return 0 if !defined($ancestor_pid) || $ancestor_pid !~ /\A[1-9][0-9]{0,9}\z/
        || !defined($process_pid) || $process_pid !~ /\A[1-9][0-9]{0,9}\z/;
    for (1 .. 8) {
        my $parent_pid = proc_parent_pid($process_pid);
        return 0 if !defined($parent_pid) || $parent_pid eq '0' || $parent_pid eq $process_pid;
        return 1 if $parent_pid eq $ancestor_pid;
        $process_pid = $parent_pid;
    }
    return 0;
}

sub protected_lock_identity {
    my ($path) = @_;
    my @st = lstat($path);
    return if !@st || !S_ISREG($st[2]) || S_ISLNK($st[2])
        || $st[4] != 0 || $st[5] != 0 || $st[3] != 1 || ($st[2] & 07777) != 0600 || $st[7] != 0;
    return ($st[0], $st[1]);
}

sub descriptor_matches {
    my ($path, $pid, $fd) = @_;
    return if !defined($fd) || $fd !~ /\A[0-9]{1,4}\z/;
    my ($path_dev, $path_ino) = protected_lock_identity($path);
    return if !defined($path_dev);
    my @fd = stat("/proc/$pid/fd/$fd");
    return if !@fd || !S_ISREG($fd[2]) || $fd[4] != 0 || $fd[5] != 0
        || $fd[3] != 1 || ($fd[2] & 07777) != 0600
        || $fd[0] != $path_dev || $fd[1] != $path_ino;
    return ($path_dev, $path_ino);
}

sub validate_apply_window {
    my ($job_id, $installed_version, $candidate_version, $artifact_digest, $plan_digest,
        $timer_enablement_digest) = @_;
    return 0 if (@_ != 5 && @_ != 6) || $> != 0
        || !defined($job_id) || $job_id !~ /\A[a-f0-9]{32}\z/
        || !defined($artifact_digest) || $artifact_digest !~ /\A[a-f0-9]{64}\z/
        || !defined($plan_digest) || $plan_digest !~ /\A[a-f0-9]{64}\z/
        || (defined($timer_enablement_digest)
            && $timer_enablement_digest !~ /\A[a-f0-9]{64}\z/)
        || ($ENV{ORM_MAINTENANCE_JOB_ID} // '') ne $job_id;

    my $journal = read_journal();
    my $marker = safe_read_json($marker_path, 'orm-maintenance-marker-v1', 4096);
    return 0 if !defined($journal) || !defined($marker)
        || $journal->{phase} ne 'apply_running' || $marker->{phase} ne 'apply_running'
        || $journal->{job_id} ne $job_id || $marker->{job_id} ne $job_id
        || $journal->{installed_version} ne $installed_version
        || $journal->{candidate_version} ne $candidate_version
        || $journal->{artifact_sha256} ne $artifact_digest
        || $journal->{preview_plan_sha256} ne $plan_digest
        || (defined($timer_enablement_digest)
            && $journal->{timer_enablement_sha256} ne $timer_enablement_digest)
        || $marker->{installed_version} ne $installed_version
        || $marker->{candidate_version} ne $candidate_version
        || $marker->{artifact_sha256} ne $artifact_digest
        || $marker->{preview_plan_sha256} ne $plan_digest;

    my %marker_allowed = map { $_ => 1 } qw(
        schema job_id phase coordinator_pid coordinator_start_ticks lifecycle_fd admission_fd
        installed_version candidate_version artifact_sha256 preview_plan_sha256
    );
    return 0 if scalar(grep { !$marker_allowed{$_} } keys %{$marker})
        || scalar(grep { !exists($marker->{$_}) } keys %marker_allowed)
        || ($marker->{schema} // '') ne 'orm-maintenance-marker-v1';

    my $coordinator_pid = $marker->{coordinator_pid};
    my $coordinator_start = $marker->{coordinator_start_ticks};
    my $lifecycle_fd = $marker->{lifecycle_fd};
    my $admission_fd = $marker->{admission_fd};
    return 0 if !defined($coordinator_pid) || $coordinator_pid !~ /\A[1-9][0-9]{0,9}\z/
        || !defined($coordinator_start) || $coordinator_start !~ /\A[1-9][0-9]{0,20}\z/
        || !defined(proc_start_ticks($coordinator_pid))
        || proc_start_ticks($coordinator_pid) ne $coordinator_start
        || !has_process_ancestor($coordinator_pid, $$)
        || ($ENV{ORM_MAINTENANCE_COORDINATOR_PID} // '') ne $coordinator_pid
        || ($ENV{ORM_MAINTENANCE_COORDINATOR_START_TICKS} // '') ne $coordinator_start;

    my $lifecycle_path = $ENV{ORM_LIFECYCLE_LOCK} // '/run/lock/orm-lifecycle.lock';
    my $worker_lifecycle_fd = $ENV{ORM_LIFECYCLE_LOCK_FD} // '';
    my $worker_admission_fd = $ENV{ORM_MAINTENANCE_ADMISSION_FD} // '';
    return 0 if ($ENV{ORM_LIFECYCLE_LOCK_HELD} // '') ne '1'
        || $lifecycle_fd ne $worker_lifecycle_fd || $admission_fd ne $worker_admission_fd
        || !descriptor_matches($lifecycle_path, $coordinator_pid, $lifecycle_fd)
        || !descriptor_matches("$state_root/maintenance.lock", $coordinator_pid, $admission_fd);

    # Apply runs below timeout; verify the coordinator's descriptors and live lock state.
    # A separate shared-lock probe must conflict with its exclusive admission lock.
    my ($lock_dev, $lock_ino) = protected_lock_identity("$state_root/maintenance.lock");
    return 0 if !defined($lock_dev);
    sysopen(my $probe, "$state_root/maintenance.lock", O_RDWR | O_NOFOLLOW) or return 0;
    my @probe = stat($probe);
    if (!@probe || $probe[0] != $lock_dev || $probe[1] != $lock_ino) { close($probe); return 0 }
    my $shared_acquired = flock($probe, LOCK_SH | LOCK_NB);
    my $lock_error = 0 + $!;
    close($probe);
    return 0 if $shared_acquired || ($lock_error != EWOULDBLOCK && $lock_error != EAGAIN);
    return 1;
}

sub held_exclusively_by {
    my ($path) = @_;
    sysopen(my $probe, $path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or return 0;
    my $shared = flock($probe, LOCK_SH | LOCK_NB);
    my $error = 0 + $!;
    close($probe);
    return !$shared && ($error == EWOULDBLOCK || $error == EAGAIN);
}

sub validate_retained_recovery_window {
    my ($job_id, $installed_version, $candidate_version, $artifact_digest, $plan_digest,
        $timer_digest, $owner_pid, $lifecycle_fd, $admission_fd) = @_;
    return 0 if @_ != 9 || $> != 0
        || !defined($job_id) || $job_id !~ /\A[a-f0-9]{32}\z/
        || !defined($artifact_digest) || $artifact_digest !~ /\A[a-f0-9]{64}\z/
        || !defined($plan_digest) || $plan_digest !~ /\A[a-f0-9]{64}\z/
        || !defined($timer_digest) || $timer_digest !~ /\A[a-f0-9]{64}\z/
        || !defined($owner_pid) || $owner_pid !~ /\A[1-9][0-9]{0,9}\z/
        || !defined($lifecycle_fd) || $lifecycle_fd !~ /\A[0-9]{1,4}\z/
        || !defined($admission_fd) || $admission_fd !~ /\A[0-9]{1,4}\z/
        || !defined(proc_start_ticks($owner_pid))
        || !has_process_ancestor($owner_pid, $$);
    my $journal = read_journal();
    my $marker = safe_read_json($marker_path, 'orm-maintenance-marker-v1', 4096);
    return 0 if !defined($journal) || !defined($marker)
        || $journal->{phase} ne 'recovery_required'
        || $marker->{phase} ne 'recovery_required'
        || $journal->{job_id} ne $job_id
        || $journal->{installed_version} ne $installed_version
        || $journal->{candidate_version} ne $candidate_version
        || $journal->{artifact_sha256} ne $artifact_digest
        || $journal->{preview_plan_sha256} ne $plan_digest
        || $journal->{timer_enablement_sha256} ne $timer_digest;
    my %marker_allowed = map { $_ => 1 } qw(
        schema job_id phase coordinator_pid coordinator_start_ticks lifecycle_fd admission_fd
        installed_version candidate_version artifact_sha256 preview_plan_sha256
    );
    return 0 if scalar(grep { !$marker_allowed{$_} } keys %{$marker})
        || scalar(grep { !exists($marker->{$_}) } keys %marker_allowed);
    for my $field (keys %marker_allowed) {
        next if $field eq 'schema';
        return 0 if $marker->{$field} ne $journal->{$field};
    }
    my $lifecycle_path = $ENV{ORM_LIFECYCLE_LOCK} // '/run/lock/orm-lifecycle.lock';
    return 0 if !descriptor_matches($lifecycle_path, $owner_pid, $lifecycle_fd)
        || !descriptor_matches("$state_root/maintenance.lock", $owner_pid, $admission_fd)
        || !held_exclusively_by($lifecycle_path)
        || !held_exclusively_by("$state_root/maintenance.lock");
    return 1;
}

sub recovery_claim {
    my ($pid, $start, $lifecycle_fd, $admission_fd) = @_;
    return 0 if @_ != 4 || $> != 0 || !defined($pid) || $pid !~ /\A[1-9][0-9]{0,9}\z/
        || !defined($start) || $start !~ /\A[1-9][0-9]{0,20}\z/
        || !defined($lifecycle_fd) || $lifecycle_fd !~ /\A[0-9]{1,4}\z/
        || !defined($admission_fd) || $admission_fd !~ /\A[0-9]{1,4}\z/;
    my $actual_start = proc_start_ticks($pid);
    return 0 if !defined($actual_start) || $actual_start ne $start;
    my $journal = read_journal();
    return 0 if !defined($journal) || $journal->{phase} ne 'recovery_required';
    my $lifecycle_path = $ENV{ORM_LIFECYCLE_LOCK} // '/run/lock/orm-lifecycle.lock';
    return 0 if !descriptor_matches($lifecycle_path, $pid, $lifecycle_fd)
        || !descriptor_matches("$state_root/maintenance.lock", $pid, $admission_fd)
        || !held_exclusively_by($lifecycle_path)
        || !held_exclusively_by("$state_root/maintenance.lock");
    my $marker = safe_read_json($marker_path, 'orm-maintenance-marker-v1', 4096);
    return 0 if !defined($marker) && (-e $marker_path || -l $marker_path);
    return 0 if defined($marker) && ($marker->{job_id} // '') ne $journal->{job_id};
    $journal->{coordinator_pid} = $pid;
    $journal->{coordinator_start_ticks} = $start;
    $journal->{lifecycle_fd} = $lifecycle_fd;
    $journal->{admission_fd} = $admission_fd;
    $journal->{updated_at} = timestamp();
    return 0 if !validate_journal($journal) || !write_json_atomic($journal_path, $journal, $max_bytes)
        || !write_marker($journal);
    return 1;
}

sub timestamp {
    return strftime('%Y-%m-%dT%H:%M:%SZ', gmtime());
}

validate_root();

if ($command eq 'init') {
    @ARGV == 0 or fail('init takes JSON on standard input.');
    my $initialization_lock = lock_initialization();
    my $json = do { local $/; <STDIN> };
    defined($json) && length($json) <= $max_bytes or fail('initial state is missing or oversized.');
    my $initial = eval { decode_json($json) };
    $@ && fail('initial state is not valid JSON.');
    ref($initial) eq 'HASH' or fail('initial state must be an object.');
    my $now = timestamp();
    my $journal = {
        %{$initial},
        schema => 'orm-maintenance-journal-v1',
        phase => 'prepared',
        updater_outcome => 'none',
        created_at => $now,
        updated_at => $now,
    };
    validate_journal($journal) or fail('initial state failed validation.');
    my $existing = safe_read_json($journal_path, 'orm-maintenance-journal-v1', $max_bytes);
    if (defined($existing)) {
        validate_journal($existing) or fail('an existing journal is invalid.');
        $existing->{phase} eq 'complete' or fail('an earlier maintenance journal needs recovery.');
        $existing->{job_id} ne $journal->{job_id} or fail('the maintenance job identifier was reused.');
    } elsif (-e $journal_path || -l $journal_path) {
        fail('an existing journal is unsafe or malformed.');
    } elsif (-e "$state_root/maintenance-history" || -l "$state_root/maintenance-history") {
        fail('maintenance history exists without its current journal; administrator review is required.');
    }
    if (-e $marker_path || -l $marker_path) {
        fail('a maintenance marker already exists.');
    }
    archive_completed_journal($existing, $journal->{job_id}) if defined($existing);
    write_json_atomic($journal_path, $journal, $max_bytes) or fail('could not persist the initial journal.');
    close($initialization_lock) or fail('the maintenance initialization lock could not be closed.');
    print "prepared\n";
    exit 0;
}

if ($command eq 'phase') {
    @ARGV >= 1 && @ARGV <= 2 or fail('phase requires a target phase and optional updater outcome.');
    my ($next_phase, $outcome) = @ARGV;
    $next_phase =~ /\A(?:admission_closed|timers_stop_intent|timers_stopped|drain_intent|drained|rate_window_intent|rate_window_elapsed|broker_stop_intent|broker_stopped|apply_intent|apply_running|apply_resolved|restore_intent|broker_starting|broker_restored|admission_reopen_intent|admission_reopened|timers_restore_intent|timers_restored|complete|recovery_required)\z/
        or fail('target phase is invalid.');
    my $journal = read_journal() or fail('the maintenance journal is unavailable or invalid.');
    my $allowed = $phase_next{$journal->{phase}}->{$next_phase} // 0;
    $allowed or fail('the requested phase transition is not allowed.');
    if ($next_phase eq 'apply_resolved') {
        defined($outcome) && $outcome =~ /\A(?:success|rolled_back)\z/
            or fail('updater outcome is invalid for this transition.');
        $journal->{updater_outcome} = $outcome;
    } elsif ($next_phase eq 'complete') {
        defined($outcome) && $outcome =~ /\A(?:0|[1-9][0-9]{0,3})\z/
            or fail('account-hook recovery ticket count is missing or invalid.');
        $journal->{hook_ticket_count_after} = $outcome;
    } elsif (defined($outcome)) {
        fail('an unexpected phase argument was supplied.');
    }
    $journal->{phase} = $next_phase;
    $journal->{updated_at} = timestamp();
    write_json_atomic($journal_path, $journal, $max_bytes) or fail('could not persist the phase transition.');
    if ($next_phase eq 'prepared') {
        fail('prepared is not a transition target.');
    } elsif ($next_phase eq 'admission_reopened') {
        delete_marker($journal->{job_id}) or fail('could not durably remove the maintenance marker.');
    } elsif ($next_phase eq 'complete') {
        delete_marker($journal->{job_id}, 1) or fail('could not durably remove the maintenance marker.');
    } else {
        write_marker($journal) or fail('could not durably publish the maintenance marker.');
    }
    print "$next_phase\n";
    exit 0;
}

if ($command eq 'show') {
    @ARGV == 0 or fail('show takes no arguments.');
    my $journal = read_journal() or fail('the maintenance journal is unavailable or invalid.');
    print JSON::PP->new->canonical->utf8->encode($journal), "\n";
    exit 0;
}

if ($command eq 'clear-complete-marker') {
    @ARGV == 1 && $ARGV[0] =~ /\A[a-f0-9]{32}\z/ or fail('a valid job identifier is required.');
    my $journal = read_journal() or fail('the maintenance journal is unavailable or invalid.');
    $journal->{job_id} eq $ARGV[0] && $journal->{phase} eq 'complete'
        or fail('only a completed journal may clear its marker.');
    delete_marker($ARGV[0]) or fail('could not durably remove the maintenance marker.');
    print "cleared\n";
    exit 0;
}

if ($command eq 'validate-apply') {
    (@ARGV == 5 || @ARGV == 6)
        or fail('validate-apply requires job, installed version, candidate, artifact digest, plan digest, and optional timer digest.');
    validate_apply_window(@ARGV) or fail('the signed apply is not inside its owned, locked maintenance window.');
    print "owned maintenance window verified\n";
    exit 0;
}

if ($command eq 'validate-retained-recovery') {
    @ARGV == 9 or fail('validate-retained-recovery requires the job, release and timer identities, and both live lock descriptors.');
    validate_retained_recovery_window(@ARGV)
        or fail('retained signed recovery is not inside its exact, locked maintenance recovery window.');
    print "retained recovery window verified\n";
    exit 0;
}

if ($command eq 'recovery-claim') {
    @ARGV == 4 or fail('recovery-claim requires coordinator PID, start ticks, lifecycle FD, and admission FD.');
    recovery_claim(@ARGV) or fail('the recovery process does not own the active maintenance locks.');
    print "recovery coordinator claimed\n";
    exit 0;
}

if ($command eq 'recovery-resolve') {
    @ARGV == 2 && $ARGV[0] =~ /\A[a-f0-9]{32}\z/
        && $ARGV[1] =~ /\A(?:success|rolled_back)\z/
        or fail('recovery-resolve requires a job identifier and validated outcome.');
    my ($job_id, $outcome) = @ARGV;
    my $journal = read_journal() or fail('the maintenance journal is unavailable or invalid.');
    $journal->{phase} eq 'recovery_required' && $journal->{job_id} eq $job_id
        or fail('only the matching recovery-required job may be resolved.');
    $journal->{updater_outcome} = $outcome;
    $journal->{updated_at} = timestamp();
    write_json_atomic($journal_path, $journal, $max_bytes) or fail('could not persist the verified recovery outcome.');
    write_marker($journal) or fail('could not durably publish the recovery marker.');
    print "$outcome\n";
    exit 0;
}

fail('usage: orm-maintenance-journal.pl init|phase|show|clear-complete-marker|validate-apply|validate-retained-recovery|recovery-claim|recovery-resolve');
