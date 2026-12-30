package Orm::Broker::FleetBackupJobStore;
use strict;
use warnings;
use Digest::SHA qw(sha256_hex);
use Errno qw(ENOENT);
use Fcntl qw(O_RDONLY O_RDWR O_WRONLY O_CREAT O_EXCL O_NOFOLLOW O_NONBLOCK O_DIRECTORY :mode :flock);
use File::Spec;
use IO::Handle ();
use JSON::PP ();
use Scalar::Util qw(refaddr);

my $SCHEMA = 'orm-fleet-backup-job-v1';
my $REPLAY_SCHEMA = 'orm-fleet-backup-job-v2';
my $INDEX_SCHEMA = 'orm-fleet-backup-index-v1';
my $NAMES_SCHEMA = 'orm-fleet-backup-names-v1';
my $INVENTORY_SCHEMA = 'orm-fleet-backup-inventory-v1';
my $PROGRESS_SCHEMA = 'orm-fleet-backup-progress-v1';
my $OUTCOMES_SCHEMA = 'orm-fleet-backup-outcomes-v1';
my $ID = qr/[a-f0-9]{32}/;
my $REQUEST_WINDOW = 15 * 60;
my $ACCOUNT = qr/[a-zA-Z0-9_-]{1,16}/;
my $DIGEST = qr/[a-f0-9]{64}/;
my $MAX_NAMES = 10_000;
my $MAX_SEAL = 2 * 1024 * 1024;
my $MAX_RECORD = 4096;
my $MAX_INDEX = 2048;
my $MAX_HISTORY = 16;
my @COUNT_KEYS = qw(discovered eligible skipped unknown pending completed failed in_progress malformed cap_exceeded);
my %SKIPPED_REASON = map { $_ => 1 } qw(unmanaged podman missing stopped);
my %UNKNOWN_REASON = map { $_ => 1 } qw(identity_changed invalid_manifest policy_unavailable metadata_unsafe probe_unavailable inventory_unavailable);
my %RESULT_REASON = (
    skipped => { map { $_ => 1 } qw(target_changed not_running policy_changed) },
    failed => { map { $_ => 1 } qw(backup_unavailable backup_failed backup_invalid validation_unavailable) },
    unknown => { map { $_ => 1 } qw(interrupted outcome_unverified) },
);

sub new {
    my ($class, %args) = @_;
    return bless { directory => $args{directory} // '/var/cpanel/orm/fleet-backup-jobs',
        worker_tokens => {} }, $class;
}

# A newer broker must check this before submit: an older Store silently ignores
# extra create_job arguments and would otherwise enqueue without a replay key.
sub supports_idempotent_submit { return 1 }

sub _exact_keys {
    my ($value, @keys) = @_;
    return 0 if ref($value) ne 'HASH' || keys(%$value) != @keys;
    for my $key (@keys) { return 0 if !exists($value->{$key}) }
    return 1;
}

sub _uint {
    my ($value, $max) = @_;
    return 0 if !defined($value) || ref($value) || $value !~ /\A(?:0|[1-9][0-9]*)\z/;
    my $digits = "$value";
    my $ceiling = "$max";
    return length($digits) < length($ceiling)
        || (length($digits) == length($ceiling) && $digits le $ceiling);
}

sub _empty_counts { return { map { $_ => 0 } @COUNT_KEYS } }

sub _valid_counts {
    my ($counts) = @_;
    return 0 if !_exact_keys($counts, @COUNT_KEYS);
    for my $key (@COUNT_KEYS) {
        return 0 if !_uint($counts->{$key}, $MAX_NAMES) || ($key eq 'cap_exceeded' && $counts->{$key} > 1);
    }
    return 0 if $counts->{in_progress} > 1;
    return 1;
}

sub _valid_record {
    my ($record) = @_;
    my $schema = ref($record) eq 'HASH' ? ($record->{schema} // '') : '';
    my @keys = qw(schema id state created updated names_sha256 inventory_sha256 outcomes_sha256 counts);
    return 0 if $schema ne $SCHEMA && $schema ne $REPLAY_SCHEMA;
    push @keys, qw(request_id issued_at) if $schema eq $REPLAY_SCHEMA;
    return 0 if !_exact_keys($record, @keys)
        || ($record->{id} // '') !~ /\A$ID\z/
        || ($record->{state} // '') !~ /\A(?:queued|inventory|ready|running|complete|partial|unknown)\z/
        || !_uint($record->{created}, 9_999_999_999)
        || !_uint($record->{updated}, 9_999_999_999)
        || $record->{updated} < $record->{created}
        || !_valid_counts($record->{counts});
    return 0 if $schema eq $REPLAY_SCHEMA
        && (ref($record->{request_id}) || ($record->{request_id} // '') !~ /\A$ID\z/
            || !_uint($record->{issued_at}, 9_999_999_999)
            || $record->{issued_at} > $record->{created}
            || $record->{created} - $record->{issued_at} > $REQUEST_WINDOW);
    my $state = $record->{state};
    return 0 if defined($record->{names_sha256}) && (ref($record->{names_sha256}) || $record->{names_sha256} !~ /\A$DIGEST\z/);
    return 0 if defined($record->{inventory_sha256}) && (ref($record->{inventory_sha256}) || $record->{inventory_sha256} !~ /\A$DIGEST\z/);
    return 0 if defined($record->{outcomes_sha256}) && (ref($record->{outcomes_sha256}) || $record->{outcomes_sha256} !~ /\A$DIGEST\z/);
    return 0 if $state eq 'queued' && (defined($record->{names_sha256}) || defined($record->{inventory_sha256})
        || defined($record->{outcomes_sha256}) || (grep { $record->{counts}{$_} != 0 } @COUNT_KEYS));
    return 0 if $state eq 'inventory' && (!defined($record->{names_sha256}) || defined($record->{inventory_sha256})
        || defined($record->{outcomes_sha256})
        || $record->{counts}{eligible} || $record->{counts}{skipped} || $record->{counts}{unknown}
        || $record->{counts}{pending} || $record->{counts}{completed} || $record->{counts}{failed}
        || $record->{counts}{in_progress} || $record->{counts}{cap_exceeded});
    return 0 if $state eq 'ready' && (!defined($record->{names_sha256}) || !defined($record->{inventory_sha256})
        || defined($record->{outcomes_sha256})
        || $record->{counts}{discovered} != $record->{counts}{eligible}
            + $record->{counts}{skipped} + $record->{counts}{unknown}
        || $record->{counts}{eligible} != $record->{counts}{pending}
        || $record->{counts}{completed} || $record->{counts}{failed}
        || $record->{counts}{in_progress} || $record->{counts}{cap_exceeded});
    return 0 if $state eq 'running' && (!defined($record->{names_sha256})
        || !defined($record->{inventory_sha256}) || !defined($record->{outcomes_sha256}));
    return 0 if $state =~ /\A(?:complete|partial)\z/ && (!defined($record->{names_sha256})
        || !defined($record->{inventory_sha256}) || !defined($record->{outcomes_sha256})
        || $record->{counts}{pending} || $record->{counts}{in_progress}
        || $record->{counts}{cap_exceeded});
    return 0 if $state eq 'complete' && ($record->{counts}{unknown}
        || $record->{counts}{skipped} || $record->{counts}{failed}
        || $record->{counts}{malformed}
        || $record->{counts}{completed} != $record->{counts}{eligible}
        || $record->{counts}{eligible} != $record->{counts}{discovered});
    return 0 if $state eq 'partial' && (!$record->{counts}{skipped}
        && !$record->{counts}{failed} && !$record->{counts}{malformed});
    return 0 if $state eq 'partial' && $record->{counts}{unknown};
    return 0 if $state eq 'unknown' && defined($record->{inventory_sha256})
        && (!defined($record->{outcomes_sha256}) || $record->{counts}{in_progress}
            || $record->{counts}{pending}
            || (!$record->{counts}{unknown} && !$record->{counts}{cap_exceeded}));
    return 0 if $state eq 'unknown' && !defined($record->{inventory_sha256})
        && defined($record->{outcomes_sha256});
    return 1;
}

sub _valid_names {
    my ($names) = @_;
    return 0 if ref($names) ne 'ARRAY' || @$names > $MAX_NAMES;
    my $previous;
    for my $name (@$names) {
        return 0 if !defined($name) || ref($name) || $name !~ /\A$ACCOUNT\z/
            || (defined($previous) && $name le $previous);
        $previous = $name;
    }
    return 1;
}

sub _valid_inventory_prefix {
    my ($rows, $names) = @_;
    return 0 if ref($rows) ne 'ARRAY' || !_valid_names($names) || @$rows > @$names;
    for my $i (0 .. $#$rows) {
        my $row = $rows->[$i];
        return 0 if !_exact_keys($row, qw(name classification reason uid gid dev ino backend manifest_sha256 retention effective_retention))
            || ($row->{name} // '') ne $names->[$i]
            || ($row->{classification} // '') !~ /\A(?:eligible|skipped|unknown)\z/
            || !defined($row->{reason}) || ref($row->{reason});
        if ($row->{classification} eq 'eligible') {
            return 0 if $row->{reason} ne 'none' || !_uint($row->{uid}, 4_294_967_295)
                || $row->{uid} < 1 || !_uint($row->{gid}, 4_294_967_295) || $row->{gid} < 1
                || !_uint($row->{dev}, '18446744073709551615') || $row->{dev} eq '0'
                || !_uint($row->{ino}, '18446744073709551615') || $row->{ino} eq '0'
                || ($row->{backend} // '') !~ /\A(?:redis|valkey)\z/
                || ($row->{manifest_sha256} // '') !~ /\A$DIGEST\z/
                || !_uint($row->{retention}, 3) || $row->{retention} < 2
                || !_uint($row->{effective_retention}, 3) || $row->{effective_retention} < 1;
        } else {
            return 0 if $row->{classification} eq 'skipped' && !$SKIPPED_REASON{$row->{reason}};
            return 0 if $row->{classification} eq 'unknown' && !$UNKNOWN_REASON{$row->{reason}};
            for my $key (qw(uid gid dev ino backend manifest_sha256 retention effective_retention)) {
                return 0 if defined($row->{$key});
            }
        }
    }
    return 1;
}

sub _valid_inventory {
    my ($rows, $names) = @_;
    return _valid_inventory_prefix($rows, $names) && @$rows == @$names;
}

# Each outcome is positioned by the eligible row order in the immutable
# inventory. Compact fixed arrays keep even a 10,000-target receipt bounded.
# [state, reason, planned snapshot, operation ID, verified snapshot]
sub _valid_outcomes {
    my ($outcomes, $inventory) = @_;
    return 0 if ref($outcomes) ne 'ARRAY' || ref($inventory) ne 'ARRAY';
    my $eligible = scalar(grep { $_->{classification} eq 'eligible' } @$inventory);
    return 0 if @$outcomes != $eligible;
    my $in_progress = 0;
    for my $item (@$outcomes) {
        return 0 if ref($item) ne 'ARRAY' || @$item != 5;
        my ($state, $reason, $planned, $operation, $verified) = @$item;
        return 0 if !defined($state) || ref($state)
            || $state !~ /\A(?:pending|in_progress|completed|failed|skipped|unknown)\z/
            || !defined($reason) || ref($reason);
        if ($state eq 'pending') {
            return 0 if $reason ne 'none' || defined($planned)
                || defined($operation) || defined($verified);
        } else {
            return 0 if !defined($planned) || ref($planned)
                || $planned !~ /\Asnapshot-[0-9]{10}-[a-f0-9]{8}[.]rdb\z/
                || !defined($operation) || ref($operation)
                || $operation !~ /\A$ID\z/;
            if ($state eq 'in_progress') {
                return 0 if $reason ne 'none' || defined($verified);
                ++$in_progress;
            } elsif ($state eq 'completed') {
                return 0 if $reason ne 'none' || !defined($verified)
                    || ref($verified) || $verified ne $planned;
            } else {
                return 0 if !$RESULT_REASON{$state}{$reason} || defined($verified);
            }
        }
    }
    return $in_progress <= 1;
}

sub _outcome_counts {
    my ($inventory, $outcomes) = @_;
    my $counts = _empty_counts();
    $counts->{discovered} = scalar(@$inventory);
    $counts->{$_->{classification}}++ for @$inventory;
    if (defined($outcomes)) {
        $counts->{pending} = 0;
        for my $item (@$outcomes) {
            ++$counts->{$item->[0]};
        }
    } else {
        $counts->{pending} = $counts->{eligible};
    }
    return $counts;
}

sub _encode { JSON::PP->new->canonical(1)->encode($_[0]) . "\n" }

sub _validated_path {
    my ($self, $create_final, $allow_absent_final) = @_;
    my $path = $self->{directory};
    return 0 if $> != 0 || !defined($path) || $path !~ m{\A/[A-Za-z0-9/_-]+\z}
        || $path =~ m{//|/\z} || $path =~ m{(?:\A|/)(?:[.]|[.][.])(?:/|\z)};
    my @parts = grep { length($_) } split m{/}, $path;
    my @root = lstat('/');
    return 0 if !@root || !S_ISDIR($root[2]) || $root[4] != 0 || ($root[2] & 0022);
    my $current = '';
    for my $i (0 .. $#parts) {
        my $parent = $current || '/';
        $current .= '/' . $parts[$i];
        if ($i == $#parts && $create_final && !-e $current && !-l $current) {
            return 0 if !mkdir($current, 0700);
            return 0 if !_sync_named_dir($parent);
        }
        my @st = lstat($current);
        return 1 if !@st && $i == $#parts && $allow_absent_final && $! == ENOENT;
        return 0 if !@st || !S_ISDIR($st[2]) || $st[4] != 0
            || ($st[2] & 0022) || ($i == $#parts && ($st[2] & 07777) != 0700);
    }
    return 1;
}

sub _sync_named_dir {
    my ($path) = @_;
    my @named = lstat($path);
    return 0 if !@named || !S_ISDIR($named[2]) || $named[4] != 0 || ($named[2] & 0022);
    sysopen(my $dir, $path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW) or return 0;
    my @opened = stat($dir);
    my $ok = @opened && $opened[0] == $named[0] && $opened[1] == $named[1] && $dir->sync();
    close($dir) or $ok = 0;
    return $ok ? 1 : 0;
}

sub _path { File::Spec->catfile($_[0]->{directory}, $_[1]) }

sub _valid_worker_lock_file {
    my ($self) = @_;
    my $path = $self->_path('worker.lock');
    my @named = lstat($path);
    return 0 if !@named || !S_ISREG($named[2]) || $named[4] != 0
        || $named[5] != 0 || $named[3] != 1 || ($named[2] & 07777) != 0600
        || $named[7] != 0;
    sysopen(my $file, $path, O_RDONLY | O_NOFOLLOW) or return 0;
    my @opened = stat($file);
    my $ok = @opened && $opened[0] == $named[0] && $opened[1] == $named[1]
        && $opened[4] == 0 && $opened[5] == 0 && $opened[3] == 1
        && ($opened[2] & 07777) == 0600 && $opened[7] == 0;
    close($file) or $ok = 0;
    return $ok ? 1 : 0;
}

sub _read_file {
    my ($self, $name, $max) = @_;
    my $path = $self->_path($name);
    my @named = lstat($path);
    return (undef, 'absent') if !@named && $! == ENOENT;
    return (undef, 'unsafe') if !@named || !S_ISREG($named[2]) || $named[4] != 0
        || $named[5] != 0 || $named[3] != 1 || ($named[2] & 07777) != 0600
        || $named[7] < 1 || $named[7] > $max;
    sysopen(my $file, $path, O_RDONLY | O_NOFOLLOW) or return (undef, 'unsafe');
    my @opened = stat($file);
    if (!@opened || $opened[0] != $named[0] || $opened[1] != $named[1] || $opened[7] != $named[7]) {
        close($file); return (undef, 'unsafe');
    }
    binmode($file);
    my $bytes = '';
    while (length($bytes) <= $max) {
        my $count = sysread($file, my $chunk, 8192);
        if (!defined($count)) { close($file); return (undef, 'unsafe') }
        last if !$count;
        $bytes .= $chunk;
    }
    my @last = stat($file);
    my $ok = @last && $last[0] == $named[0] && $last[1] == $named[1]
        && $last[7] == $named[7] && length($bytes) == $named[7] && length($bytes) <= $max;
    close($file) or $ok = 0;
    return $ok ? ($bytes, 'valid') : (undef, 'unsafe');
}

sub _read_json {
    my ($self, $name, $max) = @_;
    my ($bytes, $state) = $self->_read_file($name, $max);
    return (undef, $state) if $state ne 'valid';
    my $value = eval { JSON::PP->new->decode($bytes) };
    return (undef, 'unsafe') if $@ || _encode($value) ne $bytes;
    return ($value, 'valid');
}

sub _random_id {
    sysopen(my $random, '/dev/urandom', O_RDONLY | O_NOFOLLOW) or return undef;
    binmode($random);
    my $count = sysread($random, my $bytes, 16);
    close($random) or return undef;
    return defined($count) && $count == 16 ? unpack('H*', $bytes) : undef;
}

sub _write_json {
    my ($self, $name, $value, $max) = @_;
    my $bytes = _encode($value);
    return 0 if length($bytes) > $max;
    my $suffix = _random_id() // return 0;
    my $temp = '.fleet-job-' . $suffix . '.tmp';
    my $path = $self->_path($temp);
    sysopen(my $file, $path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600) or return 0;
    binmode($file);
    my $offset = 0;
    while ($offset < length($bytes)) {
        my $count = syswrite($file, $bytes, length($bytes) - $offset, $offset);
        if (!defined($count) || !$count) { close($file); return 0 }
        $offset += $count;
    }
    my @st = stat($file);
    my $ok = @st && S_ISREG($st[2]) && $st[4] == 0 && $st[5] == 0
        && $st[3] == 1 && ($st[2] & 07777) == 0600 && $file->sync();
    close($file) or $ok = 0;
    return 0 if !$ok || !rename($path, $self->_path($name));
    return _sync_named_dir($self->{directory});
}

sub _lock {
    my ($self, $create_final) = @_;
    return (undef, 'unsafe') if !$self->_validated_path($create_final);
    my $path = $self->_path('queue.lock');
    # Linux flock supports an exclusive lock on a read-only descriptor.
    # History and worker admission must work inside the broker's read-only mount.
    my $flags = O_NOFOLLOW | O_NONBLOCK | ($create_final ? O_RDWR | O_CREAT : O_RDONLY);
    my $was_absent = !-e $path && !-l $path;
    sysopen(my $lock, $path, $flags, 0600) or return (undef, 'unsafe');
    my @st = stat($lock);
    my @named = lstat($path);
    if (!@st || !@named || !S_ISREG($st[2]) || $st[4] != 0 || $st[5] != 0
        || $st[3] != 1 || ($st[2] & 07777) != 0600 || $st[7] != 0
        || $st[0] != $named[0] || $st[1] != $named[1]) {
        close($lock); return (undef, 'unsafe');
    }
    if (!flock($lock, LOCK_EX | LOCK_NB)) { close($lock); return (undef, 'busy') }
    if ($was_absent && !_sync_named_dir($self->{directory})) {
        close($lock); return (undef, 'unsafe');
    }
    return ($lock, 'valid');
}

sub _valid_index {
    my ($index) = @_;
    return 0 if !_exact_keys($index, qw(schema active history)) || ($index->{schema} // '') ne $INDEX_SCHEMA
        || ref($index->{history}) ne 'ARRAY' || @{$index->{history}} > $MAX_HISTORY;
    return 0 if defined($index->{active}) && (ref($index->{active}) || $index->{active} !~ /\A$ID\z/);
    my %ids;
    $ids{$index->{active}} = 1 if defined($index->{active});
    for my $id (@{$index->{history}}) {
        return 0 if !defined($id) || ref($id) || $id !~ /\A$ID\z/ || $ids{$id}++;
    }
    return 1;
}

sub _next_directory_entry { return scalar(readdir($_[1])); }

sub _directory_entries {
    my ($self, $maximum) = @_;
    opendir(my $dir, $self->{directory}) or return undef;
    my @entries;
    $! = 0;
    while (1) {
        my $name = $self->_next_directory_entry($dir);
        last if !defined($name);
        next if $name eq '.' || $name eq '..';
        push @entries, $name;
        if (@entries > $maximum) {
            closedir($dir);
            return undef;
        }
    }
    my $read_error = 0 + $!;
    my $closed = closedir($dir);
    return undef if $read_error || !$closed;
    return \@entries;
}

sub _audit_locked {
    my ($self, $initialize) = @_;
    my ($index, $state) = $self->_read_json('index.json', $MAX_INDEX);
    if ($state eq 'absent' && $initialize) {
        my $names = $self->_directory_entries(1);
        return (undef, 'unsafe') if !defined($names) || @$names != 1
            || $names->[0] ne 'queue.lock';
        $index = { schema => $INDEX_SCHEMA, active => undef, history => [] };
        return (undef, 'unsafe') if !$self->_write_json('index.json', $index, $MAX_INDEX);
    } elsif ($state ne 'valid' || !_valid_index($index)) {
        return (undef, 'unsafe');
    }
    my %allowed = map { $_ => 1 } qw(queue.lock index.json);
    my @worker_lock = lstat($self->_path('worker.lock'));
    return (undef, 'unsafe') if !@worker_lock && $! != ENOENT;
    if (@worker_lock) {
        return (undef, 'unsafe') if !$self->_valid_worker_lock_file();
        $allowed{'worker.lock'} = 1;
    }
    my %jobs;
    my %requests;
    my @ids = (defined($index->{active}) ? ($index->{active}) : (), @{$index->{history}});
    for my $id (@ids) {
        my ($record, $record_state) = $self->_read_json("job-$id.json", $MAX_RECORD);
        return (undef, 'unsafe') if $record_state ne 'valid' || !_valid_record($record)
            || $record->{id} ne $id;
        return (undef, 'unsafe') if $record->{schema} eq $REPLAY_SCHEMA
            && $requests{$record->{request_id}}++;
        return (undef, 'unsafe') if $id eq ($index->{active} // '')
            && $record->{state} =~ /\A(?:complete|partial|unknown)\z/;
        return (undef, 'unsafe') if $id ne ($index->{active} // '')
            && $record->{state} !~ /\A(?:complete|partial|unknown)\z/;
        $allowed{"job-$id.json"} = 1;
        my $names;
        if (defined($record->{names_sha256})) {
            my ($seal, $seal_state) = $self->_read_json("names-$id.json", $MAX_SEAL);
            return (undef, 'unsafe') if $seal_state ne 'valid'
                || !_exact_keys($seal, qw(schema id names)) || $seal->{schema} ne $NAMES_SCHEMA
                || $seal->{id} ne $id || !_valid_names($seal->{names})
                || sha256_hex(_encode($seal)) ne $record->{names_sha256}
                || @{$seal->{names}} != $record->{counts}{discovered};
            $names = $seal->{names};
            $allowed{"names-$id.json"} = 1;
        }
        my $progress;
        my ($partial, $partial_state) = $self->_read_json("progress-$id.json", $MAX_SEAL);
        return (undef, 'unsafe') if $partial_state eq 'unsafe';
        if ($partial_state eq 'valid') {
            return (undef, 'unsafe') if !_exact_keys($partial, qw(schema id rows))
                || $partial->{schema} ne $PROGRESS_SCHEMA || $partial->{id} ne $id
                || !defined($names) || !_valid_inventory_prefix($partial->{rows}, $names)
                || $record->{state} eq 'queued';
            $progress = $partial->{rows};
            $allowed{"progress-$id.json"} = 1;
        }
        my $rows;
        if (defined($record->{inventory_sha256})) {
            my ($seal, $seal_state) = $self->_read_json("inventory-$id.json", $MAX_SEAL);
            return (undef, 'unsafe') if $seal_state ne 'valid'
                || !_exact_keys($seal, qw(schema id rows)) || $seal->{schema} ne $INVENTORY_SCHEMA
                || $seal->{id} ne $id || !_valid_inventory($seal->{rows}, $names)
                || sha256_hex(_encode($seal)) ne $record->{inventory_sha256};
            $rows = $seal->{rows};
            $allowed{"inventory-$id.json"} = 1;
        }
        my $outcomes;
        if (defined($record->{outcomes_sha256})) {
            my ($seal, $seal_state) = $self->_read_json("outcomes-$id.json", $MAX_SEAL);
            return (undef, 'unsafe') if $seal_state ne 'valid'
                || !_exact_keys($seal, qw(schema id rows)) || $seal->{schema} ne $OUTCOMES_SCHEMA
                || $seal->{id} ne $id || !defined($rows)
                || !_valid_outcomes($seal->{rows}, $rows)
                || sha256_hex(_encode($seal)) ne $record->{outcomes_sha256};
            $outcomes = $seal->{rows};
            $allowed{"outcomes-$id.json"} = 1;
        }
        if (defined($rows)) {
            my $derived = _outcome_counts($rows, $outcomes);
            return (undef, 'unsafe') if grep {
                $derived->{$_} != $record->{counts}{$_}
            } qw(discovered eligible skipped unknown pending completed failed in_progress);
            return (undef, 'unsafe') if defined($outcomes)
                && $record->{state} !~ /\A(?:running|complete|partial|unknown)\z/;
            return (undef, 'unsafe') if !defined($outcomes)
                && $record->{state} ne 'ready';
        }
        return (undef, 'unsafe') if defined($progress) && defined($rows)
            && _encode($progress) ne _encode($rows);
        $jobs{$id} = { record => $record, names => $names, rows => $rows,
            progress => $progress, outcomes => $outcomes };
    }
    my $entries = $self->_directory_entries(3 + 5 * ($MAX_HISTORY + 1));
    return (undef, 'unsafe') if !defined($entries)
        || (grep { !$allowed{$_} } @$entries);
    return ({ index => $index, jobs => \%jobs }, 'valid');
}

sub _with_lock {
    my ($self, $create, $callback) = @_;
    my ($lock, $state) = $self->_lock($create);
    return (undef, $state) if $state ne 'valid';
    my @result = eval { $callback->() };
    my $failed = $@;
    close($lock) or $failed = 'lock close failed';
    return (undef, 'unsafe') if $failed;
    return @result;
}

# The worker lock spans successive short queue transactions and the future
# account operation. Queue flock is never held while a backend CLI runs.
sub with_worker_lock {
    my ($self, $callback) = @_;
    return (undef, 'invalid') if ref($callback) ne 'CODE';
    my (undef, $audit_state) = $self->_with_lock(0, sub {
        my (undef, $state) = $self->_audit_locked(0);
        return (undef, $state);
    });
    return (undef, $audit_state) if $audit_state ne 'valid';
    my $path = $self->_path('worker.lock');
    my @before = lstat($path);
    return (undef, 'unsafe') if !@before && $! != ENOENT;
    sysopen(my $handle, $path, O_RDWR | O_CREAT | O_NOFOLLOW, 0600)
        or return (undef, 'unsafe');
    if (!$self->_valid_worker_lock_file()) {
        close($handle);
        return (undef, 'unsafe');
    }
    my @opened = stat($handle);
    my @named = lstat($path);
    if (!@opened || !@named || !S_ISREG($opened[2]) || !S_ISREG($named[2])
        || $opened[0] != $named[0] || $opened[1] != $named[1]
        || $opened[4] != 0 || $opened[5] != 0 || $opened[3] != 1
        || ($opened[2] & 07777) != 0600 || $opened[7] != 0
        || !flock($handle, LOCK_EX | LOCK_NB)) {
        close($handle);
        return (undef, 'busy');
    }
    if (!@before && !_sync_named_dir($self->{directory})) {
        close($handle);
        return (undef, 'unsafe');
    }
    my $token = bless {}, 'Orm::Broker::FleetBackupJobStore::WorkerToken';
    my $address = refaddr($token);
    $self->{worker_tokens}{$address} = { token => $token, pid => $$ };
    my @result = eval { $callback->($token) };
    my $failed = $@;
    delete $self->{worker_tokens}{$address};
    close($handle) or $failed = 'worker lock close failed';
    return (undef, 'unsafe') if $failed || @result != 2;
    return @result;
}

sub _worker_token_held {
    my ($self, $token) = @_;
    return 0 if ref($token) ne 'Orm::Broker::FleetBackupJobStore::WorkerToken';
    my $entry = $self->{worker_tokens}{refaddr($token)};
    return ref($entry) eq 'HASH' && $entry->{pid} == $$
        && refaddr($entry->{token}) == refaddr($token) ? 1 : 0;
}

# Explicit first use under maintenance admission. Never repair an existing
# directory by recreating a missing lock or index. A repeated request can only
# confirm an already audited empty queue.
sub initialize_empty_queue {
    my ($self) = @_;
    return (undef, 'invalid') if @_ != 1 || $^O ne 'linux' || $> != 0;
    return (undef, 'unsafe') if !$self->_validated_path(0, 1);
    my @before = lstat($self->{directory});
    my $fresh = !@before && $! == ENOENT;
    return (undef, 'unsafe') if !@before && !$fresh;
    if ($fresh) {
        my $parent = $self->{directory};
        $parent =~ s{/[^/]+\z}{};
        return (undef, 'unsafe') if !mkdir($self->{directory}, 0700)
            || !_sync_named_dir($parent || '/');
    }
    return $self->_with_lock($fresh, sub {
        my ($store, $state) = $self->_audit_locked($fresh);
        return (undef, $state) if $state ne 'valid';
        return (undef, 'occupied') if defined($store->{index}{active}) || @{$store->{index}{history}};
        return (1, 'ready');
    });
}

sub create_job {
    my ($self, @request) = @_;
    return (undef, 'invalid') if @request && @request != 2;
    my ($request_id, $issued_at) = @request;
    return (undef, 'invalid') if @request
        && (!defined($request_id) || ref($request_id) || $request_id !~ /\A$ID\z/
            || !_uint($issued_at, 9_999_999_999));
    return $self->_with_lock(1, sub {
        my ($store, $state) = $self->_audit_locked(1);
        return (undef, $state) if $state ne 'valid';
        if (@request) {
            my @ids = (defined($store->{index}{active}) ? ($store->{index}{active}) : (),
                @{$store->{index}{history}});
            for my $id (@ids) {
                my $record = $store->{jobs}{$id}{record};
                next if $record->{schema} ne $REPLAY_SCHEMA
                    || $record->{request_id} ne $request_id;
                return (undef, 'invalid') if $record->{issued_at} != $issued_at;
                return ($record, 'valid');
            }
        }
        my $now = time();
        return (undef, 'invalid') if @request
            && ($issued_at > $now || $now - $issued_at > $REQUEST_WINDOW);
        return (undef, 'active') if defined($store->{index}{active});
        return (undef, 'capacity') if @{$store->{index}{history}} >= $MAX_HISTORY;
        for my $id (@{$store->{index}{history}}) {
            return (undef, 'unresolved') if $store->{jobs}{$id}{record}{state} eq 'unknown'
                || $store->{jobs}{$id}{record}{counts}{unknown}
                || $store->{jobs}{$id}{record}{counts}{cap_exceeded}
                || $store->{jobs}{$id}{record}{counts}{pending};
        }
        my $id = _random_id() // return (undef, 'unsafe');
        return (undef, 'unsafe') if exists($store->{jobs}{$id});
        my $record = { schema => (@request ? $REPLAY_SCHEMA : $SCHEMA),
            id => $id, state => 'queued', created => $now,
            updated => $now, names_sha256 => undef, inventory_sha256 => undef,
            outcomes_sha256 => undef,
            counts => _empty_counts() };
        if (@request) {
            $record->{request_id} = $request_id;
            $record->{issued_at} = 0 + $issued_at;
        }
        return (undef, 'unsafe') if !$self->_write_json("job-$id.json", $record, $MAX_RECORD);
        $store->{index}{active} = $id;
        return (undef, 'unsafe') if !$self->_write_json('index.json', $store->{index}, $MAX_INDEX);
        return ($record, 'valid');
    });
}

sub seal_names {
    my ($self, $id, $names, $malformed) = @_;
    return (undef, 'invalid') if !defined($id) || ref($id) || $id !~ /\A$ID\z/
        || !_valid_names($names) || !_uint($malformed // 0, $MAX_NAMES);
    return $self->_with_lock(0, sub {
        my ($store, $state) = $self->_audit_locked(0);
        return (undef, $state) if $state ne 'valid';
        return (undef, 'stale') if ($store->{index}{active} // '') ne $id
            || $store->{jobs}{$id}{record}{state} ne 'queued';
        my $seal = { schema => $NAMES_SCHEMA, id => $id, names => $names };
        my $bytes = _encode($seal);
        return (undef, 'capacity') if length($bytes) > $MAX_SEAL;
        return (undef, 'unsafe') if !$self->_write_json("names-$id.json", $seal, $MAX_SEAL);
        my $record = $store->{jobs}{$id}{record};
        $record->{state} = 'inventory';
        $record->{names_sha256} = sha256_hex($bytes);
        $record->{counts}{discovered} = scalar(@$names);
        $record->{counts}{malformed} = $malformed // 0;
        $record->{updated} = time();
        return (undef, 'unsafe') if !_valid_record($record)
            || !$self->_write_json("job-$id.json", $record, $MAX_RECORD);
        return ($record, 'valid');
    });
}

sub seal_inventory {
    my ($self, $id, $rows) = @_;
    return (undef, 'invalid') if !defined($id) || ref($id) || $id !~ /\A$ID\z/;
    return $self->_with_lock(0, sub {
        my ($store, $state) = $self->_audit_locked(0);
        return (undef, $state) if $state ne 'valid';
        return (undef, 'stale') if ($store->{index}{active} // '') ne $id
            || $store->{jobs}{$id}{record}{state} ne 'inventory';
        my $names = $store->{jobs}{$id}{names};
        return (undef, 'invalid') if !_valid_inventory($rows, $names);
        return (undef, 'stale') if defined($store->{jobs}{$id}{progress})
            && _encode($store->{jobs}{$id}{progress}) ne _encode($rows);
        my $seal = { schema => $INVENTORY_SCHEMA, id => $id, rows => $rows };
        my $bytes = _encode($seal);
        return (undef, 'capacity') if length($bytes) > $MAX_SEAL;
        return (undef, 'unsafe') if !$self->_write_json("inventory-$id.json", $seal, $MAX_SEAL);
        my $record = $store->{jobs}{$id}{record};
        my %tally = (eligible => 0, skipped => 0, unknown => 0);
        $tally{$_->{classification}}++ for @$rows;
        $record->{state} = 'ready';
        $record->{inventory_sha256} = sha256_hex($bytes);
        $record->{counts}{$_} = $tally{$_} for keys(%tally);
        $record->{counts}{pending} = $tally{eligible};
        $record->{updated} = time();
        return (undef, 'unsafe') if !_valid_record($record)
            || !$self->_write_json("job-$id.json", $record, $MAX_RECORD);
        return ($record, 'valid');
    });
}

# Persist one bounded, validated prefix under the queue lock. A lost response
# can be resolved by reading the seal; preflight never mutates an account.
sub append_preflight_rows {
    my ($self, $id, $batch) = @_;
    return (undef, 'invalid') if !defined($id) || ref($id) || $id !~ /\A$ID\z/
        || ref($batch) ne 'ARRAY' || !@$batch || @$batch > 16;
    return $self->_with_lock(0, sub {
        my ($store, $state) = $self->_audit_locked(0);
        return (undef, $state) if $state ne 'valid';
        return (undef, 'stale') if ($store->{index}{active} // '') ne $id
            || $store->{jobs}{$id}{record}{state} ne 'inventory';
        my $names = $store->{jobs}{$id}{names};
        my @rows = (@{$store->{jobs}{$id}{progress} // []}, @$batch);
        return (undef, 'invalid') if !_valid_inventory_prefix(\@rows, $names);
        my $seal = { schema => $PROGRESS_SCHEMA, id => $id, rows => \@rows };
        return (undef, 'capacity') if length(_encode($seal)) > $MAX_SEAL;
        return (undef, 'unsafe') if !$self->_write_json("progress-$id.json", $seal, $MAX_SEAL);
        return ({ cursor => scalar(@rows), total => scalar(@$names) }, 'valid');
    });
}

sub read_job {
    my ($self, $id) = @_;
    return (undef, 'invalid') if !defined($id) || ref($id) || $id !~ /\A$ID\z/;
    return $self->_with_lock(0, sub {
        my ($store, $state) = $self->_audit_locked(0);
        return (undef, $state) if $state ne 'valid';
        return (undef, 'absent') if !exists($store->{jobs}{$id});
        return ($store->{jobs}{$id}{record}, 'valid');
    });
}

sub read_active {
    my ($self) = @_;
    return $self->_with_lock(0, sub {
        my ($store, $state) = $self->_audit_locked(0);
        return (undef, $state) if $state ne 'valid';
        my $id = $store->{index}{active};
        return (undef, 'absent') if !defined($id);
        return ($store->{jobs}{$id}{record}, 'valid');
    });
}

# Discover active and retained terminal jobs without exposing request IDs,
# account seals, backup paths, or raw diagnostics. The queue audit verifies
# every referenced record and file before any partial history is returned.
sub list_recent {
    my ($self) = @_;
    return $self->_with_lock(0, sub {
        my ($store, $state) = $self->_audit_locked(0);
        return (undef, $state) if $state ne 'valid';
        my @ids = (defined($store->{index}{active}) ? ($store->{index}{active}) : (),
            reverse(@{$store->{index}{history}}));
        my $total = scalar(@ids);
        splice(@ids, $MAX_HISTORY) if @ids > $MAX_HISTORY;
        my @jobs;
        for my $id (@ids) {
            my $record = $store->{jobs}{$id}{record};
            my %counts = map { $_ => 0 + $record->{counts}{$_} } @COUNT_KEYS;
            push @jobs, { job_id => $id, state => $record->{state},
                created => 0 + $record->{created}, updated => 0 + $record->{updated},
                counts => \%counts };
        }
        return ({ jobs => \@jobs, total_jobs => $total,
            truncated => $total > $MAX_HISTORY ? 1 : 0 }, 'valid');
    });
}

# Uninstall must preserve the queue and all job records. An absent queue is
# acceptable only when its complete parent chain has been checked; a present
# queue is audited under the Store lock before any lifecycle mutation proceeds.
sub uninstall_readiness {
    my ($self) = @_;
    return (undef, 'unsafe') if !$self->_validated_path(0, 1);
    my @directory = lstat($self->{directory});
    return (1, 'absent') if !@directory && $! == ENOENT;
    return (undef, 'unsafe') if !@directory;
    my ($recent, $state) = $self->list_recent();
    return (undef, $state) if $state ne 'valid';
    for my $job (@{$recent->{jobs}}) {
        return (undef, 'active') if $job->{state} =~ /\A(?:queued|inventory|ready|running)\z/;
        return (undef, 'unsafe') if $job->{state} !~ /\A(?:complete|partial)\z/
            || $job->{counts}{unknown} || $job->{counts}{pending}
            || $job->{counts}{in_progress} || $job->{counts}{cap_exceeded};
    }
    return (1, 'ready');
}

# Only inventory work may use this transition. Once unknown, the history entry
# deliberately blocks another submission until an operator reviews coverage.
sub mark_inventory_unknown {
    my ($self, $id, $cap_exceeded) = @_;
    return (undef, 'invalid') if !defined($id) || ref($id) || $id !~ /\A$ID\z/
        || !defined($cap_exceeded) || ref($cap_exceeded)
        || $cap_exceeded !~ /\A[01]\z/;
    return $self->_with_lock(0, sub {
        my ($store, $state) = $self->_audit_locked(0);
        return (undef, $state) if $state ne 'valid';
        return (undef, 'stale') if ($store->{index}{active} // '') ne $id
            || $store->{jobs}{$id}{record}{state} !~ /\A(?:queued|inventory)\z/;
        return (undef, 'capacity') if @{$store->{index}{history}} >= $MAX_HISTORY;
        my $record = $store->{jobs}{$id}{record};
        $record->{state} = 'unknown';
        $record->{counts}{cap_exceeded} = 0 + $cap_exceeded;
        $record->{counts}{unknown} = $record->{counts}{discovered}
            if defined($record->{names_sha256});
        $record->{updated} = time();
        return (undef, 'unsafe') if !_valid_record($record)
            || !$self->_write_json("job-$id.json", $record, $MAX_RECORD);
        $store->{index}{active} = undef;
        push @{$store->{index}{history}}, $id;
        return (undef, 'unsafe') if !_valid_index($store->{index})
            || !$self->_write_json('index.json', $store->{index}, $MAX_INDEX);
        return ($record, 'valid');
    });
}

sub read_seals {
    my ($self, $id) = @_;
    return (undef, 'invalid') if !defined($id) || ref($id) || $id !~ /\A$ID\z/;
    return $self->_with_lock(0, sub {
        my ($store, $state) = $self->_audit_locked(0);
        return (undef, $state) if $state ne 'valid';
        return (undef, 'absent') if !exists($store->{jobs}{$id});
        return ({ record => $store->{jobs}{$id}{record}, names => $store->{jobs}{$id}{names},
            rows => $store->{jobs}{$id}{rows}, progress => $store->{jobs}{$id}{progress},
            outcomes => $store->{jobs}{$id}{outcomes} }, 'valid');
    });
}

sub _write_outcomes_record {
    my ($self, $record, $inventory, $outcomes, $state) = @_;
    return 0 if !_valid_outcomes($outcomes, $inventory);
    my $seal = { schema => $OUTCOMES_SCHEMA, id => $record->{id}, rows => $outcomes };
    my $bytes = _encode($seal);
    return 0 if length($bytes) > $MAX_SEAL;
    my $derived = _outcome_counts($inventory, $outcomes);
    $record->{counts}{$_} = $derived->{$_} for qw(
        discovered eligible skipped unknown pending completed failed in_progress
    );
    $record->{state} = $state;
    $record->{outcomes_sha256} = sha256_hex($bytes);
    $record->{updated} = time();
    return 0 if !_valid_record($record)
        || !$self->_write_json("outcomes-$record->{id}.json", $seal, $MAX_SEAL)
        || !$self->_write_json("job-$record->{id}.json", $record, $MAX_RECORD);
    return 1;
}

sub _eligible_position {
    my ($inventory, $name) = @_;
    my $position = 0;
    for my $row (@$inventory) {
        next if $row->{classification} ne 'eligible';
        return $position if $row->{name} eq $name;
        ++$position;
    }
    return undef;
}

# The caller must persist a claim before invoking the guarded manager. This
# method only writes private job metadata; it never runs a backup.
sub claim_target {
    my ($self, $id, $name, $planned_id, $worker) = @_;
    return (undef, 'invalid') if !$self->_worker_token_held($worker)
        || !defined($id) || ref($id) || $id !~ /\A$ID\z/
        || !defined($name) || ref($name) || $name !~ /\A$ACCOUNT\z/
        || !defined($planned_id) || ref($planned_id)
        || $planned_id !~ /\Asnapshot-([0-9]{10})-[a-f0-9]{8}[.]rdb\z/
        || $1 < time() - 300 || $1 > time() + 300;
    return $self->_with_lock(0, sub {
        my ($store, $state) = $self->_audit_locked(0);
        return (undef, $state) if $state ne 'valid';
        return (undef, 'stale') if ($store->{index}{active} // '') ne $id;
        my $job = $store->{jobs}{$id};
        return (undef, 'stale') if $job->{record}{state} !~ /\A(?:ready|running)\z/;
        my $position = _eligible_position($job->{rows}, $name);
        return (undef, 'invalid') if !defined($position);
        my @outcomes = defined($job->{outcomes}) ? @{$job->{outcomes}}
            : map { ['pending', 'none', undef, undef, undef] }
                grep { $_->{classification} eq 'eligible' } @{$job->{rows}};
        return (undef, 'stale') if $outcomes[$position][0] ne 'pending'
            || grep { $_->[0] eq 'in_progress' } @outcomes;
        my $operation = _random_id() // return (undef, 'unsafe');
        $outcomes[$position] = ['in_progress', 'none', $planned_id, $operation, undef];
        return (undef, 'capacity') if length(_encode({
            schema => $OUTCOMES_SCHEMA, id => $id, rows => \@outcomes,
        })) > $MAX_SEAL;
        return (undef, 'unsafe') if !$self->_write_outcomes_record(
            $job->{record}, $job->{rows}, \@outcomes, 'running');
        return ({ name => $name, planned_id => $planned_id,
            operation_id => $operation }, 'valid');
    });
}

sub _resolve_claim {
    my ($self, $id, $name, $operation, $result, $reason, $verified, $worker) = @_;
    return (undef, 'invalid') if !$self->_worker_token_held($worker)
        || !defined($id) || ref($id) || $id !~ /\A$ID\z/
        || !defined($name) || ref($name) || $name !~ /\A$ACCOUNT\z/
        || !defined($operation) || ref($operation) || $operation !~ /\A$ID\z/
        || !defined($result) || ref($result)
        || $result !~ /\A(?:completed|failed|skipped|unknown)\z/
        || !defined($reason) || ref($reason);
    return $self->_with_lock(0, sub {
        my ($store, $state) = $self->_audit_locked(0);
        return (undef, $state) if $state ne 'valid';
        return (undef, 'stale') if ($store->{index}{active} // '') ne $id;
        my $job = $store->{jobs}{$id};
        return (undef, 'stale') if $job->{record}{state} ne 'running';
        my $position = _eligible_position($job->{rows}, $name);
        return (undef, 'invalid') if !defined($position);
        my @outcomes = @{$job->{outcomes}};
        my $claim = $outcomes[$position];
        return (undef, 'stale') if $claim->[0] ne 'in_progress'
            || $claim->[3] ne $operation;
        $outcomes[$position] = [$result, $reason, $claim->[2],
            $operation, $verified];
        return (undef, 'invalid') if !_valid_outcomes(\@outcomes, $job->{rows});
        return (undef, 'unsafe') if !$self->_write_outcomes_record(
            $job->{record}, $job->{rows}, \@outcomes, 'running');
        return ({ name => $name, state => $result, reason => $reason }, 'valid');
    });
}

# Only a caller that independently verified the planned RDB is retained may
# mark completion. The store checks the fixed receipt shape, not RDB bytes.
sub record_target_result {
    my ($self, $id, $name, $operation, $result, $reason, $verified, $worker) = @_;
    return (undef, 'invalid') if !defined($result) || !defined($reason)
        || $result eq 'unknown' || $reason eq 'interrupted';
    return $self->_resolve_claim($id, $name, $operation, $result, $reason,
        $verified, $worker);
}

sub mark_claim_unknown {
    my ($self, $id, $name, $operation, $worker) = @_;
    return $self->_resolve_claim($id, $name, $operation, 'unknown',
        'outcome_unverified', undef, $worker);
}

# On process restart the first worker action must settle an old claim as
# unknown. It never invokes a backend CLI or retries that target.
sub mark_interrupted_unknown {
    my ($self, $id, $worker) = @_;
    return (undef, 'invalid') if !$self->_worker_token_held($worker)
        || !defined($id) || ref($id) || $id !~ /\A$ID\z/;
    return $self->_with_lock(0, sub {
        my ($store, $state) = $self->_audit_locked(0);
        return (undef, $state) if $state ne 'valid';
        return (undef, 'stale') if ($store->{index}{active} // '') ne $id;
        my $job = $store->{jobs}{$id};
        return (undef, 'stale') if $job->{record}{state} ne 'running';
        my @outcomes = @{$job->{outcomes}};
        my @claimed = grep { $outcomes[$_][0] eq 'in_progress' } 0 .. $#outcomes;
        return ({ changed => JSON::PP::false }, 'valid') if !@claimed;
        return (undef, 'unsafe') if @claimed != 1;
        my $position = $claimed[0];
        my $old = $outcomes[$position];
        $outcomes[$position] = ['unknown', 'interrupted', $old->[2], $old->[3], undef];
        return (undef, 'unsafe') if !$self->_write_outcomes_record(
            $job->{record}, $job->{rows}, \@outcomes, 'running');
        return ({ changed => JSON::PP::true }, 'valid');
    });
}

sub finish_job {
    my ($self, $id, $worker) = @_;
    return (undef, 'invalid') if !$self->_worker_token_held($worker)
        || !defined($id) || ref($id) || $id !~ /\A$ID\z/;
    return $self->_with_lock(0, sub {
        my ($store, $state) = $self->_audit_locked(0);
        return (undef, $state) if $state ne 'valid';
        return (undef, 'stale') if ($store->{index}{active} // '') ne $id
            || $store->{jobs}{$id}{record}{state} !~ /\A(?:ready|running)\z/;
        return (undef, 'capacity') if @{$store->{index}{history}} >= $MAX_HISTORY;
        my $job = $store->{jobs}{$id};
        my @outcomes = defined($job->{outcomes}) ? @{$job->{outcomes}}
            : map { ['pending', 'none', undef, undef, undef] }
                grep { $_->{classification} eq 'eligible' } @{$job->{rows}};
        return (undef, 'pending') if grep { $_->[0] =~ /\A(?:pending|in_progress)\z/ } @outcomes;
        my $derived = _outcome_counts($job->{rows}, \@outcomes);
        my $terminal = $derived->{unknown} ? 'unknown'
            : ($derived->{skipped} || $derived->{failed}
                || $job->{record}{counts}{malformed}) ? 'partial' : 'complete';
        return (undef, 'unsafe') if !$self->_write_outcomes_record(
            $job->{record}, $job->{rows}, \@outcomes, $terminal);
        $store->{index}{active} = undef;
        push @{$store->{index}{history}}, $id;
        return (undef, 'unsafe') if !_valid_index($store->{index})
            || !$self->_write_json('index.json', $store->{index}, $MAX_INDEX);
        return ($job->{record}, 'valid');
    });
}

1;
