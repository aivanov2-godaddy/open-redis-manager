package Orm::Broker::BackupRecovery;
use strict;
use warnings;
use Digest::SHA qw(sha256_hex);
use Errno qw(ENOENT);
use Fcntl qw(O_RDONLY O_WRONLY O_CREAT O_EXCL O_NOFOLLOW O_DIRECTORY :mode);
use File::Basename qw(dirname);
use File::Spec;
use IO::Handle ();
use JSON::PP ();
use Orm::Broker::BackupTransaction;
use Orm::Broker::Server ();

my $MAX_RDB_BYTES = 128 * 1024 * 1024;
my $MAX_QUARANTINE_ENTRIES = 10_000;
my $ID = qr/snapshot-[0-9]{10}-[a-f0-9]{8}[.]rdb/;

sub new {
    my ($class, %args) = @_;
    return bless {
        manager => $args{manager},
        resolver => $args{resolver},
        admission_acquire => $args{admission_acquire},
        maintenance_lock_path => $args{maintenance_lock_path}
            // '/var/cpanel/orm/updates/maintenance.lock',
        maintenance_marker_path => $args{maintenance_marker_path}
            // '/var/cpanel/orm/updates/maintenance.json',
        fault => $args{fault},
    }, $class;
}

sub _failure {
    my ($code) = @_;
    return { success => JSON::PP::false, error => $code, version => 1 };
}

sub _fault {
    my ($self, $point) = @_;
    $self->{fault}->($point) if ref($self->{fault}) eq 'CODE';
}

sub _admission {
    my ($self) = @_;
    if (ref($self->{admission_acquire}) eq 'CODE') {
        return $self->{admission_acquire}->();
    }
    return Orm::Broker::Server::_acquire_maintenance_admission(
        $self->{maintenance_lock_path}, $self->{maintenance_marker_path}, 0, 0,
    );
}

sub _with_context {
    my ($self, $username, $read_only, $callback) = @_;
    return _failure('invalid_request') if !defined($username) || ref($username)
        || $username !~ /\A[a-zA-Z0-9_-]{1,16}\z/;
    return _failure('recovery_unavailable') if ref($callback) ne 'CODE';
    my $admission = $self->_admission();
    return _failure('maintenance_in_progress') if !defined($admission);
    my $account = $self->{resolver}->resolve_name($username);
    if (ref($account) ne 'HASH') {
        close($admission);
        return _failure('account_identity_changed');
    }
    my $instance_lock = $self->{manager}->_acquire_instance_lock($account, $read_only);
    if (!defined($instance_lock)) {
        close($admission);
        return _failure('operation_in_progress');
    }
    my $manifest = $self->{manager}->_read_manifest($account);
    if (ref($manifest) ne 'HASH' || ($manifest->{backend} // '') !~ /\A(?:redis|valkey)\z/) {
        close($instance_lock);
        close($admission);
        return _failure('account_state_unavailable');
    }
    my ($directory, $state) = $self->{manager}->_backup_directory($account, 0);
    if (!defined($directory) || $state ne 'ready') {
        close($instance_lock);
        close($admission);
        return _failure('backup_storage_unavailable');
    }
    my ($backup_lock) = $self->{manager}->_acquire_backup_lock($directory, $read_only);
    if (!defined($backup_lock)) {
        close($instance_lock);
        close($admission);
        return _failure('backup_in_progress');
    }
    my $result = eval { $callback->($account, $manifest, $directory) };
    my $raised = $@;
    my $closed_backup = close($backup_lock);
    my $closed_instance = close($instance_lock);
    my $closed_admission = close($admission);
    my $closed = $closed_backup && $closed_instance && $closed_admission;
    return _failure('recovery_unavailable') if $raised || !$closed || ref($result) ne 'HASH';
    return $result;
}

sub _evidence {
    my ($path, $owner, $gid, $mode, $max, $allow_empty, $directory_dev) = @_;
    my @named = lstat($path);
    return undef if !@named || !S_ISREG($named[2]) || $named[4] != $owner
        || $named[5] != $gid || $named[3] != 1 || ($named[2] & 07777) != $mode
        || $named[7] > $max || (!$allow_empty && $named[7] < 1)
        || "$named[0]" ne "$directory_dev";
    sysopen(my $fh, $path, O_RDONLY | O_NOFOLLOW) or return undef;
    my @opened = stat($fh);
    if (!@opened || "$opened[0]" ne "$named[0]" || "$opened[1]" ne "$named[1]"
        || $opened[4] != $owner || $opened[5] != $gid || $opened[3] != 1
        || ($opened[2] & 07777) != $mode || $opened[7] != $named[7]) {
        close($fh);
        return undef;
    }
    my $sha = Digest::SHA->new(256);
    my $total = 0;
    while (1) {
        my $n = sysread($fh, my $chunk, 65536);
        if (!defined($n)) { close($fh); return undef }
        last if !$n;
        $total += $n;
        if ($total > $max) { close($fh); return undef }
        $sha->add($chunk);
    }
    my @after = stat($fh);
    my $closed = close($fh);
    return undef if !$closed || !@after || $total != $named[7]
        || "$after[0]" ne "$named[0]" || "$after[1]" ne "$named[1]"
        || $after[7] != $named[7] || $after[9] != $named[9];
    return {
        dev => "$named[0]", ino => "$named[1]", uid => 0 + $named[4],
        gid => 0 + $named[5], mode => 0 + ($named[2] & 07777),
        size => 0 + $named[7], mtime => 0 + $named[9], sha256 => $sha->hexdigest,
    };
}

sub _next_directory_entry {
    my ($self, $handle) = @_;
    return scalar(readdir($handle));
}

sub _read_directory_entries {
    my ($self, $path, $limit) = @_;
    opendir(my $handle, $path) or return undef;
    my @entries;
    my $read_errno = 0;
    my $over_limit = 0;
    while (1) {
        $! = 0;
        my $entry = $self->_next_directory_entry($handle, $path);
        if (!defined($entry)) {
            $read_errno = 0 + $!;
            last;
        }
        next if $entry eq '.' || $entry eq '..';
        if (@entries >= $limit) {
            $over_limit = 1;
            last;
        }
        push @entries, $entry;
    }
    my $closed = closedir($handle);
    return undef if $read_errno || $over_limit || !$closed;
    return \@entries;
}

sub _scan {
    my ($self, $account, $manifest, $directory) = @_;
    my $transaction = $self->{manager}->_backup_transaction($directory, $account);
    my ($record, $state) = $transaction->read();
    return (undef, 'journal_unavailable') if $state ne 'valid';
    my @dir = lstat($directory);
    return (undef, 'backup_storage_unavailable') if !@dir
        || "$dir[0]" ne "$record->{directory_dev}"
        || "$dir[1]" ne "$record->{directory_ino}";
    my $backup_entries = $self->_read_directory_entries($directory, 32);
    return (undef, 'backup_storage_unavailable') if !defined($backup_entries);
    my @names = sort @$backup_entries;
    my %known = map { $_ => 1 } (@{$record->{baseline}}, $record->{backup_id});
    my %retire = map { $_ => 1 } @{$record->{retire}};
    my %evidence;
    for my $name (@names) {
        my ($gid, $mode, $max, $allow_empty);
        if ($name eq 'backup.lock') {
            ($gid, $mode, $max, $allow_empty) = (0, 0600, 0, 1);
        } elsif ($name eq '.backup-transaction.json') {
            ($gid, $mode, $max, $allow_empty) = (0, 0600, 4096, 0);
        } elsif ($name =~ /\A$ID\z/ && $known{$name}) {
            ($gid, $mode, $max, $allow_empty) = ($account->{gid}, 0640, $MAX_RDB_BYTES, 0);
        } elsif ($name =~ /\A[.]retired-($ID)\z/ && $retire{$1}) {
            ($gid, $mode, $max, $allow_empty) = ($account->{gid}, 0640, $MAX_RDB_BYTES, 0);
        } elsif ($name eq $record->{stage}) {
            my @st = lstat(File::Spec->catfile($directory, $name));
            return (undef, 'unsafe_file') if !@st;
            if ($st[5] == 0 && ($st[2] & 07777) == 0600) {
                ($gid, $mode) = (0, 0600);
            } elsif ($st[5] == $account->{gid} && ($st[2] & 07777) == 0640) {
                ($gid, $mode) = ($account->{gid}, 0640);
            } else {
                return (undef, 'unsafe_file');
            }
            ($max, $allow_empty) = ($MAX_RDB_BYTES, 1);
        } else {
            return (undef, 'unexpected_backup_file');
        }
        my $path = File::Spec->catfile($directory, $name);
        $evidence{$name} = _evidence(
            $path, $self->{manager}->{expected_owner_uid}, $gid, $mode, $max,
            $allow_empty, $dir[0],
        );
        return (undef, 'unsafe_file') if !defined($evidence{$name});
    }
    return (undef, 'journal_unavailable') if !exists($evidence{'.backup-transaction.json'})
        || !exists($evidence{'backup.lock'});
    my %kept = map { $_ => 1 } grep { !$retire{$_} } @{$record->{baseline}};
    my $stage_present = exists($evidence{$record->{stage}});
    my $planned_present = exists($evidence{$record->{backup_id}});
    return (undef, 'ambiguous_publication') if $stage_present && $planned_present;
    my $phase = $record->{phase};
    return (undef, 'ambiguous_phase')
        if ($phase eq 'prepared' && $planned_present)
        || ($phase eq 'staged' && !$stage_present && !$planned_present)
        || ($phase =~ /\A(?:published|retiring|complete|clean)\z/
            && (!$planned_present || $stage_present));
    my $baseline_original = 1;
    my $kept_original = 1;
    for my $id (@{$record->{baseline}}) {
        my $original = exists($evidence{$id});
        my $retired = exists($evidence{'.retired-' . $id});
        return (undef, 'ambiguous_baseline') if $original && $retired;
        $baseline_original = 0 if !$original;
        $kept_original = 0 if $kept{$id} && !$original;
        return (undef, 'ambiguous_baseline') if $kept{$id} && $retired;
        if ($retire{$id} && !$original && !$retired) {
            return (undef, 'missing_baseline') if $record->{phase} ne 'complete';
        }
    }
    if ($phase =~ /\A(?:prepared|staged|published)\z/) {
        return (undef, 'ambiguous_phase') if !$baseline_original;
    } elsif ($phase eq 'complete' || $phase eq 'clean') {
        # The writer records complete only after every retirement rename.
        return (undef, 'ambiguous_phase')
            if grep { exists($evidence{$_}) } @{$record->{retire}};
    }
    my @actions;
    if ($phase =~ /\A(?:prepared|staged|published)\z/
        && $baseline_original) {
        # A published ID can be quarantined only while every baseline byte remains.
        push @actions, 'abort';
    }
    if ($planned_present && !$stage_present && $kept_original
        && $phase =~ /\A(?:staged|published|retiring|complete)\z/) {
        push @actions, 'finalize';
    }
    my %checked;
    for my $action (@actions) {
        my @required = $action eq 'abort'
            ? @{$record->{baseline}}
            : ($record->{backup_id}, keys %kept);
        for my $id (@required) {
            if (!exists($evidence{$id})
                || !$self->{manager}->_run_rdb_check($manifest->{backend},
                    File::Spec->catfile($directory, $id), $account)) {
                $checked{$action} = 0;
                last;
            }
        }
        $checked{$action} = 1 if !exists($checked{$action});
    }
    @actions = grep { $checked{$_} } @actions;
    my $identity = {
        account => $account->{name}, uid => 0 + $account->{uid}, gid => 0 + $account->{gid},
        backend => $manifest->{backend}, directory_dev => "$dir[0]", directory_ino => "$dir[1]",
        manifest => { map { $_ => $manifest->{$_} }
            grep { exists($manifest->{$_}) }
            qw(version backend uid gid config data socket preset provisioned_defaults settings) },
        record => $record, files => \%evidence,
    };
    my $digest = sha256_hex(JSON::PP->new->canonical->encode($identity));
    my $quarantine_root = File::Spec->catdir(dirname($directory), '.backup-recovery');
    my @quarantine_stat = lstat($quarantine_root);
    if (@quarantine_stat) {
        return (undef, 'recovery_quarantine_unavailable')
            if !S_ISDIR($quarantine_stat[2]) || $quarantine_stat[4] != 0
            || $quarantine_stat[5] != 0 || ($quarantine_stat[2] & 07777) != 0700
            || "$quarantine_stat[0]" ne "$dir[0]";
        my $active = File::Spec->catdir($quarantine_root, $account->{name} . '.active');
        return (undef, 'recovery_quarantine_pending') if -e $active || -l $active;
        my $quarantine_entries = $self->_read_directory_entries(
            $quarantine_root, $MAX_QUARANTINE_ENTRIES,
        );
        return (undef, 'recovery_quarantine_unavailable')
            if !defined($quarantine_entries);
        my @archives = sort grep {
            /\A\Q$account->{name}\E-[a-f0-9]{64}\z/
        } @$quarantine_entries;
        return (undef, 'recovery_quarantine_unavailable') if @archives > 128;
        for my $archive (@archives) {
            my $path = File::Spec->catdir($quarantine_root, $archive);
            my @archive_stat = lstat($path);
            return (undef, 'recovery_quarantine_unavailable')
                if !@archive_stat || !S_ISDIR($archive_stat[2])
                || $archive_stat[4] != 0 || $archive_stat[5] != 0
                || ($archive_stat[2] & 07777) != 0700
                || "$archive_stat[0]" ne "$dir[0]";
            my $receipt_path = File::Spec->catfile($path, 'receipt.json');
            my $receipt_evidence = _evidence(
                $receipt_path, 0, 0, 0600, 8192, 0, $dir[0],
            );
            return (undef, 'recovery_quarantine_unavailable')
                if !defined($receipt_evidence);
            sysopen(my $receipt_file, $receipt_path, O_RDONLY | O_NOFOLLOW)
                or return (undef, 'recovery_quarantine_unavailable');
            my @receipt_stat = stat($receipt_file);
            if (!@receipt_stat || "$receipt_stat[0]" ne "$receipt_evidence->{dev}"
                || "$receipt_stat[1]" ne "$receipt_evidence->{ino}") {
                close($receipt_file);
                return (undef, 'recovery_quarantine_unavailable');
            }
            my $bytes = '';
            while (length($bytes) <= 8192) {
                my $n = sysread($receipt_file, my $chunk, 512);
                if (!defined($n)) {
                    close($receipt_file);
                    return (undef, 'recovery_quarantine_unavailable');
                }
                last if !$n;
                $bytes .= $chunk;
            }
            close($receipt_file) or return (undef, 'recovery_quarantine_unavailable');
            return (undef, 'recovery_quarantine_unavailable')
                if length($bytes) > 8192 || sha256_hex($bytes) ne $receipt_evidence->{sha256};
            my $receipt = eval { JSON::PP->new->decode($bytes) };
            return (undef, 'recovery_quarantine_unavailable')
                if $@ || ref($receipt) ne 'HASH'
                || ($receipt->{schema} // '') ne 'orm-backup-recovery-receipt-v1'
                || ($receipt->{account} // '') ne $account->{name}
                || ($receipt->{preview_digest} // '') ne (substr($archive, -64));
            return (undef, 'recovery_quarantine_pending')
                if ($receipt->{planned_id} // '') eq $record->{backup_id};
        }
    } elsif ($! != ENOENT) {
        return (undef, 'recovery_quarantine_unavailable');
    }
    return ({
        account => $account, directory => $directory, transaction => $transaction,
        record => $record, files => \%evidence, actions => \@actions, digest => $digest,
    }, undef);
}

sub _sync_private_dir {
    my ($path, $mode, $gid) = @_;
    my @named = lstat($path);
    return 0 if !@named || !S_ISDIR($named[2]) || $named[4] != 0
        || $named[5] != $gid || ($named[2] & 07777) != $mode;
    sysopen(my $fh, $path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW) or return 0;
    my @opened = stat($fh);
    my $ok = @opened && "$opened[0]" eq "$named[0]" && "$opened[1]" eq "$named[1]"
        && $fh->sync();
    close($fh) or $ok = 0;
    return $ok ? 1 : 0;
}

sub _prepare_quarantine {
    my ($self, $scan) = @_;
    my $parent = dirname($scan->{directory});
    my $root = File::Spec->catdir($parent, '.backup-recovery');
    my @root_stat = lstat($root);
    if (!@root_stat && $! == ENOENT) {
        return undef if !mkdir($root, 0700)
            || !chown(0, 0, $root) || !chmod(0700, $root)
            || !_sync_private_dir($parent, 0711, 0);
    } elsif (!@root_stat) {
        return undef;
    }
    return undef if !_sync_private_dir($root, 0700, 0);
    # A previous archive of this exact inventory is an interrupted or already
    # completed confirmation. Never start a second mutation for that digest.
    my $archive = File::Spec->catdir($root,
        $scan->{account}->{name} . '-' . $scan->{digest});
    return undef if -e $archive || -l $archive;
    my $active = File::Spec->catdir($root, $scan->{account}->{name} . '.active');
    return undef if -e $active || -l $active || !mkdir($active, 0700)
        || !chown(0, 0, $active) || !chmod(0700, $active)
        || !_sync_private_dir($root, 0700, 0);
    return { root => $root, active => $active, archive => $archive };
}

sub _same_evidence {
    my ($path, $expected, $directory_dev) = @_;
    my $now = _evidence(
        $path, $expected->{uid}, $expected->{gid}, $expected->{mode},
        $expected->{size}, $expected->{size} == 0 ? 1 : 0, $directory_dev,
    );
    return 0 if !defined($now);
    return JSON::PP->new->canonical->encode($now)
        eq JSON::PP->new->canonical->encode($expected);
}

sub _copy_preserved {
    my ($self, $scan, $quarantine, $name, $index) = @_;
    my $source = File::Spec->catfile($scan->{directory}, $name);
    my $expected = $scan->{files}->{$name};
    return 0 if !defined($expected)
        || !_same_evidence($source, $expected, $scan->{record}->{directory_dev});
    sysopen(my $from, $source, O_RDONLY | O_NOFOLLOW) or return 0;
    my @opened = stat($from);
    if (!@opened || "$opened[0]" ne "$expected->{dev}" || "$opened[1]" ne "$expected->{ino}") {
        close($from);
        return 0;
    }
    my $destination = File::Spec->catfile($quarantine->{active}, sprintf('copy-%02d.rdb', $index));
    my $to;
    if (!sysopen($to, $destination, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600)) {
        close($from);
        return 0;
    }
    my $sha = Digest::SHA->new(256);
    my $total = 0;
    while (1) {
        my $n = sysread($from, my $chunk, 65536);
        if (!defined($n)) { close($from); close($to); return 0 }
        last if !$n;
        $total += $n;
        if ($total > $expected->{size}) { close($from); close($to); return 0 }
        $sha->add($chunk);
        my $offset = 0;
        while ($offset < $n) {
            my $written = syswrite($to, $chunk, $n - $offset, $offset);
            if (!defined($written) || !$written) { close($from); close($to); return 0 }
            $offset += $written;
        }
    }
    my @source_after = stat($from);
    my $closed_from = close($from);
    my $ok = $closed_from && @source_after && "$source_after[0]" eq "$expected->{dev}"
        && "$source_after[1]" eq "$expected->{ino}" && $source_after[7] == $expected->{size}
        && $total == $expected->{size} && $sha->hexdigest eq $expected->{sha256}
        && chmod(0600, $destination) && chown(0, 0, $destination)
        && $to->sync();
    close($to) or $ok = 0;
    return $ok ? 1 : 0;
}

sub _write_receipt {
    my ($self, $scan, $quarantine, $action, $excluded) = @_;
    my $receipt = {
        schema => 'orm-backup-recovery-receipt-v1',
        account => $scan->{account}->{name},
        uid => 0 + $scan->{account}->{uid}, gid => 0 + $scan->{account}->{gid},
        action => $action, preview_digest => $scan->{digest},
        planned_id => $scan->{record}->{backup_id},
        excluded => [map {
            { name => $excluded->[$_], copy => sprintf('copy-%02d.rdb', $_),
                size => $scan->{files}->{$excluded->[$_]}->{size},
                sha256 => $scan->{files}->{$excluded->[$_]}->{sha256} }
        } 0 .. $#{$excluded}],
        recorded_at => time,
    };
    my $bytes = JSON::PP->new->canonical->encode($receipt) . "\n";
    return 0 if length($bytes) > 8192;
    my $path = File::Spec->catfile($quarantine->{active}, 'receipt.json');
    sysopen(my $fh, $path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600) or return 0;
    binmode($fh);
    my $offset = 0;
    while ($offset < length($bytes)) {
        my $written = syswrite($fh, $bytes, length($bytes) - $offset, $offset);
        if (!defined($written) || !$written) { close($fh); return 0 }
        $offset += $written;
    }
    my $ok = chmod(0600, $path) && chown(0, 0, $path) && $fh->sync();
    close($fh) or $ok = 0;
    $self->_fault('receipt_fsync') if $ok;
    return $ok && _sync_private_dir($quarantine->{active}, 0700, 0) ? 1 : 0;
}

sub _identity_still {
    my ($self, $scan) = @_;
    my $current = $self->{resolver}->resolve_name($scan->{account}->{name});
    return ref($current) eq 'HASH' && $current->{uid} == $scan->{account}->{uid}
        && $current->{gid} == $scan->{account}->{gid} ? 1 : 0;
}

sub _directory_still {
    my ($scan) = @_;
    my @now = lstat($scan->{directory});
    return @now && S_ISDIR($now[2])
        && "$now[0]" eq "$scan->{record}->{directory_dev}"
        && "$now[1]" eq "$scan->{record}->{directory_ino}"
        && $now[4] == 0 && $now[5] == $scan->{account}->{gid}
        && ($now[2] & 07777) == 0750 ? 1 : 0;
}

sub _apply_locked {
    my ($self, $scan, $action) = @_;
    return _failure('account_identity_changed') if !$self->_identity_still($scan);
    return _failure('recovery_state_changed') if !_directory_still($scan);
    my %retire = map { $_ => 1 } @{$scan->{record}->{retire}};
    my @excluded;
    my @kept;
    if ($action eq 'abort') {
        @excluded = grep { exists($scan->{files}->{$_}) }
            ($scan->{record}->{stage}, $scan->{record}->{backup_id});
        @kept = @{$scan->{record}->{baseline}};
    } else {
        @excluded = map {
            exists($scan->{files}->{$_}) ? $_
                : exists($scan->{files}->{'.retired-' . $_}) ? '.retired-' . $_ : ()
        } @{$scan->{record}->{retire}};
        @kept = ($scan->{record}->{backup_id},
            grep { !$retire{$_} } @{$scan->{record}->{baseline}});
    }
    my $quarantine = $self->_prepare_quarantine($scan);
    return _failure('recovery_quarantine_unavailable') if !defined($quarantine);
    for my $i (0 .. $#excluded) {
        return _failure('recovery_quarantine_unavailable')
            if !$self->_copy_preserved($scan, $quarantine, $excluded[$i], $i);
        $self->_fault('quarantine_copy');
    }
    return _failure('recovery_quarantine_unavailable')
        if !_sync_private_dir($quarantine->{active}, 0700, 0)
        || !$self->_write_receipt($scan, $quarantine, $action, \@excluded);
    return _failure('account_identity_changed') if !$self->_identity_still($scan);
    return _failure('recovery_state_changed') if !_directory_still($scan);
    for my $name (@excluded) {
        my $path = File::Spec->catfile($scan->{directory}, $name);
        return _failure('recovery_state_changed')
            if !_same_evidence($path, $scan->{files}->{$name}, $scan->{record}->{directory_dev});
        return _failure('recovery_unavailable') if !unlink($path);
        $self->_fault('excluded_unlink');
    }
    return _failure('recovery_unavailable') if !$scan->{transaction}->sync_directory();
    for my $name (@kept) {
        my $path = File::Spec->catfile($scan->{directory}, $name);
        return _failure('recovery_state_changed')
            if !_same_evidence($path, $scan->{files}->{$name}, $scan->{record}->{directory_dev});
    }
    return _failure('account_identity_changed') if !$self->_identity_still($scan);
    return _failure('recovery_state_changed') if !_directory_still($scan);
    my $journal = File::Spec->catfile($scan->{directory}, '.backup-transaction.json');
    return _failure('recovery_state_changed')
        if !_same_evidence($journal, $scan->{files}->{'.backup-transaction.json'},
            $scan->{record}->{directory_dev});
    return _failure('recovery_unavailable')
        if !rename($quarantine->{active}, $quarantine->{archive})
        || !_sync_private_dir($quarantine->{root}, 0700, 0);
    $self->_fault('archive_sync');
    return _failure('recovery_unavailable') if !unlink($journal);
    $self->_fault('journal_unlink');
    return _failure('recovery_unavailable') if !$scan->{transaction}->sync_directory();
    return {
        success => JSON::PP::true, version => 1, action => $action,
        account => $scan->{account}->{name}, receipt => 'archived',
    };
}

sub apply {
    my ($self, $username, $action, $digest) = @_;
    return _failure('invalid_request') if !defined($action) || ref($action)
        || $action !~ /\A(?:abort|finalize)\z/
        || !defined($digest) || ref($digest) || $digest !~ /\A[a-f0-9]{64}\z/;
    return $self->_with_context($username, 1, sub {
        my ($account, $manifest, $directory) = @_;
        my ($scan, $error) = $self->_scan($account, $manifest, $directory);
        return _failure($error) if !defined($scan);
        return _failure('recovery_state_changed') if $scan->{digest} ne $digest;
        return _failure('recovery_action_unavailable')
            if !grep { $_ eq $action } @{$scan->{actions}};
        return $self->_apply_locked($scan, $action);
    });
}

sub preview {
    my ($self, $username) = @_;
    return $self->_with_context($username, 1, sub {
        my ($account, $manifest, $directory) = @_;
        my ($scan, $error) = $self->_scan($account, $manifest, $directory);
        return _failure($error) if !defined($scan);
        return {
            success => JSON::PP::true, version => 1, account => $username,
            phase => $scan->{record}->{phase}, digest => $scan->{digest},
            actions => $scan->{actions}, baseline_count => scalar(@{$scan->{record}->{baseline}}),
            retirement_count => scalar(@{$scan->{record}->{retire}}),
        };
    });
}

1;
