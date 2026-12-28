package Orm::Broker::BackupTransaction;
use strict;
use warnings;
use Errno qw(ENOENT);
use Fcntl qw(O_RDONLY O_WRONLY O_CREAT O_EXCL O_NOFOLLOW O_DIRECTORY :mode);
use File::Spec;
use IO::Handle ();
use JSON::PP ();

my $MAX_BYTES = 4096;
my $JOURNAL = '.backup-transaction.json';
my $ID = qr/snapshot-[0-9]{10}-[a-f0-9]{8}[.]rdb/;
my $STAGE = qr/[.]snapshot-[0-9]{1,10}-[a-f0-9]{8}[.]tmp/;

sub new {
    my ($class, %args) = @_;
    return bless \%args, $class;
}

sub _fault {
    my ($self, $point) = @_;
    $self->{fault}->($point) if ref($self->{fault}) eq 'CODE';
}

sub _path { File::Spec->catfile($_[0]->{directory}, $_[1]) }

sub retirement_plan {
    my ($self, $record) = @_;
    return undef if ref($record) ne 'HASH' || ref($record->{baseline}) ne 'ARRAY'
        || !defined($record->{backup_id}) || $record->{backup_id} !~ /\A$ID\z/
        || ($record->{retention} // '') !~ /\A[1-3]\z/;
    my @ordered = sort { $b cmp $a } ($record->{backup_id}, @{$record->{baseline}});
    my %preserve = ($record->{backup_id} => 1);
    $preserve{$record->{preserve_id}} = 1 if defined($record->{preserve_id});
    my @retire;
    for my $id (reverse @ordered) {
        last if @ordered - @retire <= $record->{retention};
        next if $preserve{$id};
        push @retire, $id;
    }
    return undef if @ordered - @retire > $record->{retention};
    return \@retire;
}

sub _directory_identity {
    my ($self) = @_;
    my @st = lstat($self->{directory});
    return if !@st || !S_ISDIR($st[2]) || $st[4] != $self->{uid}
        || !(($st[5] == $self->{gid} && ($st[2] & 07777) == 0750)
            || ($st[5] == $self->{uid} && ($st[2] & 07777) == 0700));
    return \@st;
}

sub sync_directory {
    my ($self) = @_;
    my $named = $self->_directory_identity() or return 0;
    sysopen(my $dir, $self->{directory}, O_RDONLY | O_DIRECTORY | O_NOFOLLOW) or return 0;
    my @st = stat($dir);
    my $ok = @st && $st[0] == $named->[0] && $st[1] == $named->[1]
        && $dir->sync();
    close($dir) or $ok = 0;
    $self->_fault('directory_fsync') if $ok;
    return $ok ? 1 : 0;
}

sub sync_stage {
    my ($self, $name, $gid, $mode, $max_bytes) = @_;
    return 0 if !defined($name) || $name !~ /\A(?:$STAGE|$ID)\z/;
    my $path = $self->_path($name);
    my @named = lstat($path);
    return 0 if !@named || !S_ISREG($named[2]) || $named[4] != $self->{uid}
        || $named[5] != $gid || $named[3] != 1 || ($named[2] & 07777) != $mode
        || $named[7] < 1 || $named[7] > $max_bytes;
    sysopen(my $file, $path, O_RDONLY | O_NOFOLLOW) or return 0;
    my @st = stat($file);
    my $ok = @st && $st[0] == $named[0] && $st[1] == $named[1]
        && $st[7] == $named[7] && $file->sync();
    close($file) or $ok = 0;
    $self->_fault('stage_fsync') if $ok;
    return $ok ? 1 : 0;
}

sub _valid_record {
    my ($self, $r) = @_;
    return 0 if ref($r) ne 'HASH' || keys(%$r) != 13
        || ($r->{schema} // '') ne 'orm-backup-transaction-v1'
        || ($r->{phase} // '') !~ /\A(?:prepared|staged|published|retiring|complete|clean)\z/
        || ($r->{backup_id} // '') !~ /\A$ID\z/
        || ($r->{stage} // '') !~ /\A$STAGE\z/
        || ($r->{account} // '') !~ /\A[a-zA-Z0-9_-]{1,16}\z/
        || ($r->{account} // '') ne $self->{account}
        || ($r->{uid} // '') !~ /\A[0-9]{1,10}\z/ || $r->{uid} != $self->{account_uid}
        || ($r->{gid} // '') !~ /\A[0-9]{1,10}\z/ || $r->{gid} != $self->{gid}
        || ($r->{directory_dev} // '') !~ /\A[0-9]{1,20}\z/
        || ($r->{directory_ino} // '') !~ /\A[0-9]{1,20}\z/
        || ($r->{retention} // -1) !~ /\A[1-3]\z/
        || ref($r->{baseline}) ne 'ARRAY' || @{$r->{baseline}} > 3
        || (grep { !defined($_) || ref($_) || $_ !~ /\A$ID\z/ } @{$r->{baseline}})
        || (defined($r->{preserve_id}) && (ref($r->{preserve_id}) || $r->{preserve_id} !~ /\A$ID\z/))
        || ref($r->{retire}) ne 'ARRAY' || @{$r->{retire}} > 3;
    my %baseline;
    return 0 if grep { $baseline{$_}++ } @{$r->{baseline}};
    return 0 if $baseline{$r->{backup_id}};
    return 0 if defined($r->{preserve_id}) && !$baseline{$r->{preserve_id}};
    my %retired;
    for my $id (@{$r->{retire}}) {
        return 0 if !defined($id) || ref($id) || $id !~ /\A$ID\z/
            || !$baseline{$id} || $retired{$id}++
            || (defined($r->{preserve_id}) && $id eq $r->{preserve_id});
    }
    my $planned = $self->retirement_plan($r);
    return 0 if ref($planned) ne 'ARRAY' || @{$planned} != @{$r->{retire}}
        || (grep { $planned->[$_] ne $r->{retire}->[$_] } 0 .. $#{$planned});
    my $dir = $self->_directory_identity() or return 0;
    # Compare decimal identity text exactly. Numeric comparison can round a
    # large inode and accidentally accept a different directory.
    return "$r->{directory_dev}" eq "$dir->[0]"
        && "$r->{directory_ino}" eq "$dir->[1]" ? 1 : 0;
}

sub read {
    my ($self) = @_;
    my $path = $self->_path($JOURNAL);
    my @named = lstat($path);
    return (undef, 'absent') if !@named && $! == ENOENT;
    return (undef, 'unsafe') if !@named || !S_ISREG($named[2]) || $named[4] != $self->{uid}
        || $named[5] != $self->{uid} || $named[3] != 1 || ($named[2] & 07777) != 0600
        || $named[7] < 1 || $named[7] > $MAX_BYTES;
    sysopen(my $file, $path, O_RDONLY | O_NOFOLLOW) or return (undef, 'unsafe');
    my @st = stat($file);
    if (!@st || $st[0] != $named[0] || $st[1] != $named[1] || $st[7] != $named[7]) {
        close($file);
        return (undef, 'unsafe');
    }
    my $bytes = '';
    while (length($bytes) <= $MAX_BYTES) {
        my $n = sysread($file, my $chunk, 512);
        if (!defined($n)) { close($file); return (undef, 'unsafe') }
        last if !$n;
        $bytes .= $chunk;
    }
    close($file) or return (undef, 'unsafe');
    return (undef, 'unsafe') if length($bytes) > $MAX_BYTES;
    my $record = eval { JSON::PP->new->decode($bytes) };
    return (undef, 'unsafe') if $@ || !$self->_valid_record($record);
    return ($record, 'valid');
}

sub _next_directory_entry {
    my ($self, $dir) = @_;
    return scalar(readdir($dir));
}

sub status {
    my ($self, $allowed_restore_stage) = @_;
    return 'unsafe' if !$self->_directory_identity();
    opendir(my $dir, $self->{directory}) or return 'unsafe';
    my @names;
    while (1) {
        $! = 0;
        my $name = $self->_next_directory_entry($dir);
        if (!defined($name)) {
            my $read_error = 0 + $!;
            my $closed = closedir($dir);
            return 'unsafe' if $read_error || !$closed;
            last;
        }
        push @names, $name;
        if (@names > 32) {
            closedir($dir);
            return 'unsafe';
        }
    }
    my $residue = grep {
        /\A(?:$STAGE|[.]retired-$ID|[.]backup-txn-[0-9]{1,10}-[a-f0-9]{8}[.]tmp)\z/
            || (/\A[.](?:restore|rollback)-[0-9]{1,10}-[a-f0-9]{8}[.]tmp\z/
                && (!defined($allowed_restore_stage) || $_ ne $allowed_restore_stage))
    } @names;
    my ($record, $state) = $self->read();
    return 'recovery_required' if $state eq 'unsafe' || $residue;
    return 'recovery_required' if $state eq 'valid' && $record->{phase} ne 'clean';
    return 'recovery_required' if $state eq 'valid'
        && !-e $self->_path($record->{backup_id});
    return 'ready';
}

sub save {
    my ($self, $record) = @_;
    return 0 if !$self->_valid_record($record);
    my $bytes = JSON::PP->new->canonical->encode($record) . "\n";
    return 0 if length($bytes) > $MAX_BYTES;
    my $temporary = '.backup-txn-' . $$ . '-' . sprintf('%08x', int(rand(4294967296))) . '.tmp';
    my $temp_path = $self->_path($temporary);
    sysopen(my $file, $temp_path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600) or return 0;
    binmode($file);
    my $offset = 0;
    while ($offset < length($bytes)) {
        my $n = syswrite($file, $bytes, length($bytes) - $offset, $offset);
        if (!defined($n) || !$n) { close($file); return 0 }
        $offset += $n;
    }
    my @st = stat($file);
    my $ok = @st && S_ISREG($st[2]) && $st[4] == $self->{uid}
        && $st[5] == $self->{uid} && $st[3] == 1 && ($st[2] & 07777) == 0600
        && $file->sync();
    close($file) or $ok = 0;
    return 0 if !$ok;
    $self->_fault('journal_fsync');
    return 0 if !rename($temp_path, $self->_path($JOURNAL));
    $self->_fault('journal_rename');
    return $self->sync_directory();
}

sub clear_prepublication {
    my ($self, $record) = @_;
    return 0 if !$self->_valid_record($record) || $record->{phase} !~ /\A(?:prepared|staged)\z/;
    my $destination = $self->_path($record->{backup_id});
    return 0 if -e $destination || -l $destination;
    my $stage = $self->_path($record->{stage});
    return 0 if (-e $stage || -l $stage) && !unlink($stage);
    return 0 if !$self->sync_directory();
    return 0 if !unlink($self->_path($JOURNAL));
    return $self->sync_directory();
}

1;
