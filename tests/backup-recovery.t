use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../src";
use File::Spec;
use File::Temp qw(tempdir);
use Errno qw(EIO);
use Fcntl qw(O_RDONLY O_WRONLY O_CREAT O_EXCL O_NOFOLLOW :flock);
use Orm::Broker::BackupTransaction;
use Orm::Broker::BackupRecovery;

if ($^O ne 'linux' || $> != 0) {
    plan skip_all => 'requires an isolated Linux root fixture';
}

my $old = 'snapshot-0000000001-aaaaaaaa.rdb';
my $keep = 'snapshot-0000000002-bbbbbbbb.rdb';
my $new = 'snapshot-0000000003-cccccccc.rdb';
my $stage = '.snapshot-1234-dddddddd.tmp';

{
    package LocalResolver;
    sub new { bless { uid => 0, gid => 0 }, shift }
    sub resolve_name {
        my ($self, $name) = @_;
        return { name => $name, uid => $self->{uid}, gid => $self->{gid} };
    }
}
{
    package LocalManager;
    use Fcntl qw(O_RDONLY O_WRONLY O_CREAT O_NOFOLLOW :flock);
    sub new { my ($class, $directory) = @_; bless {
        directory => $directory, expected_owner_uid => 0, events => [],
        manifest => { backend => 'redis', settings => { memory_mib => 8 } },
    }, $class }
    sub _read_manifest { push @{$_[0]->{events}}, 'manifest'; return $_[0]->{manifest} }
    sub _backup_directory { push @{$_[0]->{events}}, 'directory'; return ($_[0]->{directory}, 'ready') }
    sub _lock {
        my ($path, $read_only) = @_;
        my $flags = $read_only ? O_RDONLY | O_NOFOLLOW : O_WRONLY | O_CREAT | O_NOFOLLOW;
        sysopen(my $fh, $path, $flags, 0600) or return undef;
        return undef if !flock($fh, LOCK_EX | LOCK_NB);
        return $fh;
    }
    sub _acquire_instance_lock {
        push @{$_[0]->{events}}, 'instance';
        return _lock(File::Spec->catfile($_[0]->{directory}, '..', '..', 'instance.lock'), $_[2]);
    }
    sub _acquire_backup_lock {
        push @{$_[0]->{events}}, 'backup';
        return (_lock(File::Spec->catfile($_[1], 'backup.lock'), $_[2]), undef);
    }
    sub _backup_transaction {
        my ($self, $directory, $account) = @_;
        return Orm::Broker::BackupTransaction->new(
            directory => $directory, uid => 0, gid => $account->{gid},
            account_uid => $account->{uid}, account => $account->{name},
        );
    }
    sub _run_rdb_check {
        my ($self, $backend, $path) = @_;
        open(my $fh, '<', $path) or return 0;
        local $/;
        my $bytes = <$fh>;
        close($fh);
        return $backend eq 'redis' && defined($bytes) && $bytes =~ /\ARDB!/ ? 1 : 0;
    }
}

sub write_file {
    my ($path, $bytes, $mode) = @_;
    sysopen(my $fh, $path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, $mode) or die "create fixture failed: $!";
    print {$fh} $bytes or die "write fixture failed: $!";
    close($fh) or die "close fixture failed: $!";
    chmod($mode, $path) or die "chmod fixture failed: $!";
}

sub fixture {
    my (%args) = @_;
    my $base = tempdir('orm-recovery-XXXXXX', TMPDIR => 1, CLEANUP => 1);
    my $parent = File::Spec->catdir($base, '.orm-backups');
    mkdir($parent, 0711) or die "parent fixture failed: $!";
    chmod(0711, $parent) or die "parent chmod failed: $!";
    my $directory = File::Spec->catdir($parent, 'ormfixture');
    mkdir($directory, 0750) or die "account fixture failed: $!";
    chmod(0750, $directory) or die "account chmod failed: $!";
    write_file(File::Spec->catfile($base, 'admission.lock'), '', 0600);
    write_file(File::Spec->catfile($base, 'instance.lock'), '', 0600);
    write_file(File::Spec->catfile($directory, 'backup.lock'), '', 0600);
    write_file(File::Spec->catfile($directory, $old), 'RDB!old', 0640);
    write_file(File::Spec->catfile($directory, $keep), 'RDB!keep', 0640);
    if ($args{stage}) {
        write_file(File::Spec->catfile($directory, $stage), 'RDB!stage', 0640);
    }
    if ($args{planned}) {
        write_file(File::Spec->catfile($directory, $new), 'RDB!planned', 0640);
    }
    my $record = {
        schema => 'orm-backup-transaction-v1', phase => $args{phase} // 'prepared',
        account => 'ormfixture', uid => 0, gid => 0,
        backup_id => $new, stage => $stage, baseline => [$old, $keep],
        retention => 2, preserve_id => undef, retire => [$old],
        directory_dev => 0 + (lstat($directory))[0],
        directory_ino => 0 + (lstat($directory))[1],
    };
    my $resolver = LocalResolver->new();
    my $manager = LocalManager->new($directory);
    my $transaction = $manager->_backup_transaction($directory, $resolver->resolve_name('ormfixture'));
    ok($transaction->save($record), 'fixture journal durable');
    my $recovery = Orm::Broker::BackupRecovery->new(
        manager => $manager, resolver => $resolver,
        admission_acquire => sub {
            push @{$manager->{events}}, 'admission';
            sysopen(my $fh, File::Spec->catfile($base, 'admission.lock'), O_RDONLY | O_NOFOLLOW)
                or die 'admission fixture unavailable';
            return $fh;
        },
        fault => $args{fault},
    );
    return ($recovery, $resolver, $directory, $parent, $record, $manager);
}

sub read_bytes {
    my ($path) = @_;
    open(my $fh, '<', $path) or die "read failed: $!";
    local $/;
    my $bytes = <$fh>;
    close($fh);
    return $bytes;
}

sub archived {
    my ($parent) = @_;
    my $root = File::Spec->catdir($parent, '.backup-recovery');
    opendir(my $dh, $root) or die "archive listing failed: $!";
    my @names = grep { /\Aormfixture-[a-f0-9]{64}\z/ } readdir($dh);
    closedir($dh);
    is(scalar(@names), 1, 'one archived receipt');
    return File::Spec->catdir($root, $names[0]);
}

sub with_directory_eio {
    my ($path, $on_entry, $callback) = @_;
    my $next = \&Orm::Broker::BackupRecovery::_next_directory_entry;
    local *Orm::Broker::BackupRecovery::_next_directory_entry = sub {
        my ($self, $handle, $current_path) = @_;
        my $entry = $next->($self, $handle, $current_path);
        if ($current_path eq $path && $on_entry->($entry)) {
            $! = EIO;
            return undef;
        }
        return $entry;
    };
    $callback->();
}

{
    my ($recovery, undef, $directory, $parent) = fixture(phase => 'prepared', stage => 1);
    my $before = $recovery->preview('ormfixture');
    ok($before->{success}, 'backup directory EIO fixture has a valid preview');
    my $journal = File::Spec->catfile($directory, '.backup-transaction.json');
    my $journal_bytes = read_bytes($journal);
    my $seen = 0;
    with_directory_eio($directory, sub {
        my ($entry) = @_;
        return 0 if !defined($entry) || $entry eq '.' || $entry eq '..';
        return ++$seen % 2 == 0;
    }, sub {
        is($recovery->preview('ormfixture')->{error}, 'backup_storage_unavailable',
            'partial backup directory read makes preview fail closed');
        is($recovery->apply('ormfixture', 'abort', $before->{digest})->{error},
            'backup_storage_unavailable', 'partial backup directory read blocks apply');
    });
    is(read_bytes($journal), $journal_bytes, 'backup directory EIO retains journal bytes');
    is(read_bytes(File::Spec->catfile($directory, $stage)), 'RDB!stage',
        'backup directory EIO retains stage bytes');
    is(read_bytes(File::Spec->catfile($directory, $old)), 'RDB!old',
        'backup directory EIO retains baseline bytes');
    ok(!-e File::Spec->catdir($parent, '.backup-recovery'),
        'backup directory EIO creates no quarantine');
    is_deeply($recovery->preview('ormfixture')->{actions}, ['abort'],
        'backup preview succeeds after EIO removed');
    ok($recovery->apply('ormfixture', 'abort', $before->{digest})->{success},
        'backup apply succeeds after EIO removed');
}

{
    my ($recovery, undef, $directory, $parent, undef, $manager) = fixture(phase => 'prepared', stage => 1);
    my $before = $recovery->preview('ormfixture');
    ok($before->{success}, 'prepared preview succeeds');
    is_deeply($manager->{events}, [qw(admission instance manifest directory backup)],
        'preview takes admission, instance, then backup lock before scanning');
    is_deeply($before->{actions}, ['abort'], 'prepared attempt can only abort');
    ok(-f File::Spec->catfile($directory, '.backup-transaction.json'), 'preview did not mutate journal');
    my $bad = $recovery->apply('ormfixture', 'abort', '0' x 64);
    is($bad->{error}, 'recovery_state_changed', 'stale digest rejected');
    is_deeply([@{$manager->{events}}[5..9]], [qw(admission instance manifest directory backup)],
        'rejected apply uses the same lock order');
    my $done = $recovery->apply('ormfixture', 'abort', $before->{digest});
    ok($done->{success}, 'prepared abort succeeded');
    ok(!-e File::Spec->catfile($directory, '.backup-transaction.json'), 'journal removed after abort');
    ok(!-e File::Spec->catfile($directory, $stage), 'stage removed after copy');
    is(read_bytes(File::Spec->catfile($directory, $old)), 'RDB!old', 'baseline preserved');
    my $archive = archived($parent);
    is(read_bytes(File::Spec->catfile($archive, 'copy-00.rdb')), 'RDB!stage', 'stage bytes preserved');
    like(read_bytes(File::Spec->catfile($archive, 'receipt.json')), qr/"action":"abort"/, 'abort receipt recorded');
}
{
    my ($recovery, undef, $directory, $parent) = fixture(phase => 'staged', planned => 1);
    my $preview = $recovery->preview('ormfixture');
    is_deeply($preview->{actions}, ['abort', 'finalize'], 'post-rename stage offers both verified choices');
    ok($recovery->apply('ormfixture', 'abort', $preview->{digest})->{success}, 'published attempt aborts');
    ok(!-e File::Spec->catfile($directory, $new), 'new snapshot removed after quarantine');
    my $archive = archived($parent);
    is(read_bytes(File::Spec->catfile($archive, 'copy-00.rdb')), 'RDB!planned', 'published bytes preserved');
}
{
    my ($recovery, undef, $directory, $parent) = fixture(phase => 'retiring', planned => 1);
    rename(File::Spec->catfile($directory, $old), File::Spec->catfile($directory, '.retired-' . $old))
        or die "retire fixture failed: $!";
    my $preview = $recovery->preview('ormfixture');
    is_deeply($preview->{actions}, ['finalize'], 'retiring attempt only finalizes');
    ok($recovery->apply('ormfixture', 'finalize', $preview->{digest})->{success}, 'retiring finalizes');
    is(read_bytes(File::Spec->catfile($directory, $new)), 'RDB!planned', 'new RDB retained');
    is(read_bytes(File::Spec->catfile($directory, $keep)), 'RDB!keep', 'selected baseline retained');
    ok(!-e File::Spec->catfile($directory, '.retired-' . $old), 'retired original removed');
    my $archive = archived($parent);
    is(read_bytes(File::Spec->catfile($archive, 'copy-00.rdb')), 'RDB!old', 'retired bytes preserved');
}
{
    my ($recovery, $resolver, $directory) = fixture(phase => 'prepared', stage => 1);
    my $digest = $recovery->preview('ormfixture')->{digest};
    $resolver->{uid} = 1001;
    ok(!$recovery->apply('ormfixture', 'abort', $digest)->{success}, 'account UID reuse fails closed');
    ok(-f File::Spec->catfile($directory, '.backup-transaction.json'), 'reuse retains journal');
}
{
    my ($recovery, undef, $directory, undef, undef, $manager) = fixture(phase => 'prepared', stage => 1);
    my $digest = $recovery->preview('ormfixture')->{digest};
    $manager->{manifest}->{settings}->{memory_mib} = 16;
    is($recovery->apply('ormfixture', 'abort', $digest)->{error}, 'recovery_state_changed',
        'same-backend settings change invalidates preview');
    ok(-f File::Spec->catfile($directory, '.backup-transaction.json'),
        'settings drift rejection retains journal');
}
{
    my ($recovery, undef, $directory, $parent) = fixture(phase => 'prepared', stage => 1);
    my $digest = $recovery->preview('ormfixture')->{digest};
    my $instance_lock = File::Spec->catfile($parent, '..', 'instance.lock');
    unlink($instance_lock) or die "instance-lock fixture failed: $!";
    ok(!$recovery->apply('ormfixture', 'abort', $digest)->{success},
        'apply rejects absent instance lock');
    ok(!-e $instance_lock, 'rejected apply did not create instance lock');
    write_file($instance_lock, '', 0600);
    my $backup_lock = File::Spec->catfile($directory, 'backup.lock');
    unlink($backup_lock) or die "backup-lock fixture failed: $!";
    ok(!$recovery->apply('ormfixture', 'abort', $digest)->{success},
        'apply rejects absent backup lock');
    ok(!-e $backup_lock, 'rejected apply did not create backup lock');
}
{
    my ($recovery, undef, $directory) = fixture(phase => 'prepared');
    symlink('backup.lock', File::Spec->catfile($directory, $stage)) or die "symlink fixture failed: $!";
    is($recovery->preview('ormfixture')->{error}, 'unsafe_file', 'symlink stage rejected');
}
{
    my ($recovery, undef, $directory) = fixture(phase => 'prepared');
    link(File::Spec->catfile($directory, $old), File::Spec->catfile($directory, 'unexpected-link'))
        or die "hard-link fixture failed: $!";
    ok(!$recovery->preview('ormfixture')->{success}, 'hard-linked baseline rejected');
}
{
    my ($recovery, undef, $directory) = fixture(phase => 'prepared');
    write_file(File::Spec->catfile($directory, '.restore-1234-aaaaaaaa.tmp'), 'RDB!orphan', 0600);
    is($recovery->preview('ormfixture')->{error}, 'unexpected_backup_file', 'orphan restore is inspect-only');
}
{
    my ($recovery, undef, $directory, $parent) = fixture(
        phase => 'prepared', stage => 1,
        fault => sub { die 'simulated crash' if $_[0] eq 'excluded_unlink' },
    );
    my $digest = $recovery->preview('ormfixture')->{digest};
    is($recovery->apply('ormfixture', 'abort', $digest)->{error}, 'recovery_unavailable', 'interrupted unlink reported');
    ok(-f File::Spec->catfile($directory, '.backup-transaction.json'), 'interrupted apply leaves fence');
    ok(-f File::Spec->catfile($parent, '.backup-recovery', 'ormfixture.active', 'receipt.json'), 'synced receipt preserved');
    is(read_bytes(File::Spec->catfile($parent, '.backup-recovery', 'ormfixture.active', 'copy-00.rdb')),
        'RDB!stage', 'excluded bytes survive interrupted unlink');
}
{
    my ($recovery, undef, $directory, $parent) = fixture(
        phase => 'prepared', stage => 1,
        fault => sub { die 'simulated crash' if $_[0] eq 'archive_sync' },
    );
    my $digest = $recovery->preview('ormfixture')->{digest};
    is($recovery->apply('ormfixture', 'abort', $digest)->{error}, 'recovery_unavailable',
        'interrupted archive sync reported');
    ok(-f File::Spec->catfile($directory, '.backup-transaction.json'),
        'archive interruption retains journal fence');
    my $archive = archived($parent);
    is(read_bytes(File::Spec->catfile($archive, 'copy-00.rdb')), 'RDB!stage',
        'archived excluded bytes remain');
    my $quarantine_root = File::Spec->catdir($parent, '.backup-recovery');
    my $journal = File::Spec->catfile($directory, '.backup-transaction.json');
    my $receipt = File::Spec->catfile($archive, 'receipt.json');
    my $journal_bytes = read_bytes($journal);
    my $receipt_bytes = read_bytes($receipt);
    with_directory_eio($quarantine_root, sub { !defined($_[0]) }, sub {
        is($recovery->preview('ormfixture')->{error}, 'recovery_quarantine_unavailable',
            'quarantine directory EOF error makes preview fail closed');
        is($recovery->apply('ormfixture', 'abort', $digest)->{error},
            'recovery_quarantine_unavailable', 'quarantine directory EOF error blocks apply');
    });
    is(read_bytes($journal), $journal_bytes, 'quarantine EIO retains journal bytes');
    is(read_bytes($receipt), $receipt_bytes, 'quarantine EIO retains receipt bytes');
    is(read_bytes(File::Spec->catfile($directory, $old)), 'RDB!old',
        'quarantine EIO retains baseline bytes');
    ok(!-e File::Spec->catdir($quarantine_root, 'ormfixture.active'),
        'quarantine EIO creates no new active transaction');
    is($recovery->preview('ormfixture')->{error}, 'recovery_quarantine_pending',
        'archived receipt is detected after EIO removed');
    is($recovery->apply('ormfixture', 'abort', $digest)->{error},
        'recovery_quarantine_pending', 'archived transaction blocks changed digest');
}
{
    my ($recovery, undef, $directory, $parent) = fixture(
        phase => 'complete', planned => 1,
        fault => sub { die 'simulated crash' if $_[0] eq 'archive_sync' },
    );
    unlink(File::Spec->catfile($directory, $old)) or die "completed retirement fixture failed: $!";
    my $digest = $recovery->preview('ormfixture')->{digest};
    is($recovery->apply('ormfixture', 'finalize', $digest)->{error},
        'recovery_unavailable', 'completion fault before journal removal');
    ok(-f File::Spec->catfile($directory, '.backup-transaction.json'),
        'completion fault retains journal');
    my $archive = archived($parent);
    like(read_bytes(File::Spec->catfile($archive, 'receipt.json')),
        qr/"action":"finalize"/, 'completion audit receipt archived');
    is($recovery->apply('ormfixture', 'finalize', $digest)->{error},
        'recovery_quarantine_pending', 'archived digest blocks duplicate confirmation');
}

done_testing();
