package Orm::Broker::BackupRateLedger;
use strict;
use warnings;
use Cwd qw(realpath);
use Fcntl qw(O_RDONLY O_WRONLY O_CREAT O_EXCL O_NOFOLLOW O_DIRECTORY :mode :flock);
use File::Spec;
use IO::Handle ();
use JSON::PP ();
use Scalar::Util qw(refaddr);
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);

my $MAX_BYTES = 524_288;
my $MAX_ACCOUNTS = 10_000;
my $ACCOUNT_WINDOW_MS = 60_000;
my $GLOBAL_WINDOW_MS = 5_000;
my $LOCK = 'ledger.lock';
my $STATE = 'ledger.json';

sub new {
    my ($class, %args) = @_;
    return bless {
        root => $args{root} // '/var/lib/orm-backup-rate',
        uid => defined($args{expected_owner_uid}) ? $args{expected_owner_uid} : 0,
        gid => defined($args{expected_owner_gid}) ? $args{expected_owner_gid} : 0,
        clock => $args{clock} // sub { int(clock_gettime(CLOCK_MONOTONIC) * 1000) },
        boot_id => $args{boot_id} // sub { _linux_boot_id() },
        fault => $args{fault},
        issued => {},
    }, $class;
}

sub _fault {
    my ($self, $point) = @_;
    $self->{fault}->($point) if ref($self->{fault}) eq 'CODE';
}

sub _linux_boot_id {
    open(my $file, '<', '/proc/sys/kernel/random/boot_id') or return undef;
    my $value = <$file>;
    close($file) or return undef;
    return undef if !defined($value);
    $value =~ s/\s+\z//;
    return $value;
}

sub _trusted_root {
    my ($self) = @_;
    my $root = $self->{root};
    return undef if !defined($root) || ref($root) || $root !~ m{\A/}
        || $root =~ m{//|(?:\A|/)\.\.?(/|\z)};
    my @named = lstat($root);
    my $real = realpath($root);
    return undef if !@named || !S_ISDIR($named[2]) || $named[4] != $self->{uid}
        || $named[5] != $self->{gid} || ($named[2] & 07777) != 0700
        || !defined($real) || $real ne $root;
    return \@named;
}

sub _lock {
    my ($self) = @_;
    return undef if !$self->_trusted_root();
    my $path = File::Spec->catfile($self->{root}, $LOCK);
    sysopen(my $lock, $path, O_WRONLY | O_CREAT | O_NOFOLLOW, 0600) or return undef;
    my @opened = stat($lock);
    my @named = lstat($path);
    if (!@opened || !@named || !S_ISREG($opened[2]) || !S_ISREG($named[2])
        || $opened[0] != $named[0] || $opened[1] != $named[1]
        || $opened[4] != $self->{uid} || $opened[5] != $self->{gid}
        || $named[4] != $self->{uid} || $named[5] != $self->{gid}
        || $opened[3] != 1 || $named[3] != 1
        || ($opened[2] & 07777) != 0600 || ($named[2] & 07777) != 0600
        || $opened[7] != 0 || !flock($lock, LOCK_EX | LOCK_NB)) {
        close($lock);
        return undef;
    }
    return $lock;
}

sub _valid_ms {
    return defined($_[0]) && !ref($_[0]) && $_[0] =~ /\A[0-9]{1,16}\z/;
}

sub _valid_state {
    my ($self, $state) = @_;
    return 0 if ref($state) ne 'HASH' || keys(%{$state}) != 5
        || ($state->{schema} // '') ne 'orm-backup-rate-v1'
        || ($state->{boot_id} // '') !~ /\A[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}\z/
        || !_valid_ms($state->{last_seen_ms})
        || (defined($state->{global_ms}) && (!_valid_ms($state->{global_ms})
            || $state->{global_ms} > $state->{last_seen_ms}))
        || ref($state->{accounts}) ne 'HASH' || keys(%{$state->{accounts}}) > $MAX_ACCOUNTS;
    for my $name (keys %{$state->{accounts}}) {
        return 0 if $name !~ /\A[a-zA-Z0-9_-]{1,16}\z/
            || !_valid_ms($state->{accounts}->{$name})
            || $state->{accounts}->{$name} > $state->{last_seen_ms};
    }
    return 1;
}

sub _next_directory_entry {
    return scalar readdir($_[1]);
}

sub _read_state {
    my ($self) = @_;
    opendir(my $dir, $self->{root}) or return (undef, 'unsafe');
    my @names;
    my $read_errno = 0;
    my $too_many = 0;
    while (1) {
        $! = 0;
        my $name = $self->_next_directory_entry($dir);
        if (!defined($name)) {
            $read_errno = 0 + $!;
            last;
        }
        push @names, $name;
        if (@names > 8) {
            $too_many = 1;
            last;
        }
    }
    my $closed = closedir($dir);
    return (undef, 'unsafe') if $read_errno || $too_many || !$closed
        || grep { $_ ne '.' && $_ ne '..' && $_ ne $LOCK && $_ ne $STATE } @names;
    my $path = File::Spec->catfile($self->{root}, $STATE);
    my @named = lstat($path);
    return (undef, 'absent') if !@named && $!{ENOENT};
    return (undef, 'unsafe') if !@named || !S_ISREG($named[2])
        || $named[4] != $self->{uid} || $named[5] != $self->{gid}
        || $named[3] != 1 || ($named[2] & 07777) != 0600
        || $named[7] < 1 || $named[7] > $MAX_BYTES;
    sysopen(my $file, $path, O_RDONLY | O_NOFOLLOW) or return (undef, 'unsafe');
    my @opened = stat($file);
    if (!@opened || $opened[0] != $named[0] || $opened[1] != $named[1]
        || $opened[7] != $named[7]) {
        close($file);
        return (undef, 'unsafe');
    }
    my $bytes = '';
    while (length($bytes) <= $MAX_BYTES) {
        my $n = sysread($file, my $chunk, 4096);
        if (!defined($n)) { close($file); return (undef, 'unsafe') }
        last if !$n;
        $bytes .= $chunk;
    }
    close($file) or return (undef, 'unsafe');
    return (undef, 'unsafe') if length($bytes) > $MAX_BYTES;
    my $state = eval { JSON::PP->new->decode($bytes) };
    return (undef, 'unsafe') if $@ || !$self->_valid_state($state);
    return ($state, 'valid');
}

sub _sync_directory {
    my ($self) = @_;
    my $named = $self->_trusted_root() or return 0;
    sysopen(my $dir, $self->{root}, O_RDONLY | O_DIRECTORY | O_NOFOLLOW) or return 0;
    my @opened = stat($dir);
    my $ok = @opened && $opened[0] == $named->[0] && $opened[1] == $named->[1]
        && $dir->sync();
    close($dir) or $ok = 0;
    $self->_fault('directory_sync') if $ok;
    return $ok ? 1 : 0;
}

sub _save_state {
    my ($self, $state) = @_;
    return 0 if !$self->_valid_state($state);
    my $bytes = JSON::PP->new->canonical->encode($state) . "\n";
    return 0 if length($bytes) > $MAX_BYTES;
    my $temp = '.ledger-' . $$ . '-' . sprintf('%08x', int(rand(4294967296))) . '.tmp';
    my $path = File::Spec->catfile($self->{root}, $temp);
    sysopen(my $file, $path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600) or return 0;
    binmode($file);
    my $offset = 0;
    while ($offset < length($bytes)) {
        my $n = syswrite($file, $bytes, length($bytes) - $offset, $offset);
        if (!defined($n) || !$n) { close($file); return 0 }
        $offset += $n;
    }
    my @st = stat($file);
    my $ok = @st && S_ISREG($st[2]) && $st[4] == $self->{uid}
        && $st[5] == $self->{gid} && $st[3] == 1 && ($st[2] & 07777) == 0600
        && $file->sync();
    close($file) or $ok = 0;
    return 0 if !$ok;
    $self->_fault('file_sync');
    return 0 if !rename($path, File::Spec->catfile($self->{root}, $STATE));
    $self->_fault('rename');
    return $self->_sync_directory();
}

sub reserve {
    my ($self, $accounts) = @_;
    return { status => 'unavailable' } if ref($accounts) ne 'ARRAY'
        || !@{$accounts} || @{$accounts} > 2;
    my %requested;
    for my $account (@{$accounts}) {
        return { status => 'unavailable' } if ref($account) ne 'HASH'
            || ($account->{name} // '') !~ /\A[a-zA-Z0-9_-]{1,16}\z/
            || ($account->{uid} // '') !~ /\A[0-9]{1,10}\z/
            || ($account->{gid} // '') !~ /\A[0-9]{1,10}\z/
            || $requested{$account->{name}}++;
    }
    my $boot_id = eval { $self->{boot_id}->() };
    my $now = eval { $self->{clock}->() };
    return { status => 'unavailable' } if !defined($boot_id) || ref($boot_id)
        || $boot_id !~ /\A[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}\z/
        || !_valid_ms($now);
    my $lock = $self->_lock() or return { status => 'unavailable' };
    my ($state, $status) = $self->_read_state();
    if ($status eq 'unsafe') { close($lock); return { status => 'unavailable' } }
    if ($status eq 'absent') {
        $state = { schema => 'orm-backup-rate-v1', boot_id => $boot_id,
            last_seen_ms => $now, global_ms => undef, accounts => {} };
    } elsif ($state->{boot_id} ne $boot_id) {
        if ($now < $ACCOUNT_WINDOW_MS) { close($lock); return { status => 'rate_limited' } }
        $state = { schema => 'orm-backup-rate-v1', boot_id => $boot_id,
            last_seen_ms => $now, global_ms => undef, accounts => {} };
    } elsif ($now < $state->{last_seen_ms}) {
        close($lock);
        return { status => 'unavailable' };
    }
    if (defined($state->{global_ms}) && $now - $state->{global_ms} < $GLOBAL_WINDOW_MS) {
        close($lock);
        return { status => 'rate_limited' };
    }
    my %limited;
    my @allowed;
    for my $account (@{$accounts}) {
        my $name = $account->{name};
        my $old = $state->{accounts}->{$name};
        if (defined($old) && $now - $old < $ACCOUNT_WINDOW_MS) {
            $limited{$name} = 1;
        } else {
            push @allowed, $account;
        }
    }
    if (!@allowed) {
        close($lock) or return { status => 'unavailable' };
        return { status => 'rate_limited' };
    }
    for my $name (keys %{$state->{accounts}}) {
        delete $state->{accounts}->{$name}
            if $now - $state->{accounts}->{$name} >= $ACCOUNT_WINDOW_MS;
    }
    $state->{accounts}->{$_->{name}} = $now for @allowed;
    $state->{global_ms} = $now;
    $state->{last_seen_ms} = $now;
    my $saved = keys(%{$state->{accounts}}) <= $MAX_ACCOUNTS
        && eval { $self->_save_state($state) };
    if (!$saved) {
        close($lock);
        return { status => 'unavailable' };
    }
    close($lock) or return { status => 'unavailable' };
    my %tokens;
    for my $account (@allowed) {
        my $token = bless {}, 'Orm::Broker::BackupRateLedger::Reservation';
        $self->{issued}->{refaddr($token)} = {
            token => $token, name => $account->{name},
            uid => 0 + $account->{uid}, gid => 0 + $account->{gid},
        };
        $tokens{$account->{name}} = $token;
    }
    return { status => 'ok', tokens => \%tokens, limited => \%limited };
}

sub consume {
    my ($self, $token, $account) = @_;
    return 0 if ref($token) ne 'Orm::Broker::BackupRateLedger::Reservation'
        || ref($account) ne 'HASH';
    my $address = refaddr($token);
    my $issued = $self->{issued}->{$address};
    return 0 if ref($issued) ne 'HASH' || refaddr($issued->{token}) != $address
        || $issued->{name} ne ($account->{name} // '')
        || $issued->{uid} != ($account->{uid} // -1)
        || $issued->{gid} != ($account->{gid} // -1);
    delete $self->{issued}->{$address};
    return 1;
}

sub release {
    my ($self, $token) = @_;
    return 0 if ref($token) ne 'Orm::Broker::BackupRateLedger::Reservation';
    my $address = refaddr($token);
    my $issued = $self->{issued}->{$address};
    return 0 if ref($issued) ne 'HASH' || refaddr($issued->{token}) != $address;
    delete $self->{issued}->{$address};
    return 1;
}

1;
