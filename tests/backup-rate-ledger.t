use strict;
use warnings;
use Test::More;
use Errno qw(EIO);
use File::Temp qw(tempdir);
use lib 'src';
use Orm::Broker::BackupRateLedger;
use Orm::Broker::InstanceManager;
use Orm::Broker::FleetInventory;
use Orm::Broker::Server;

plan skip_all => 'durable ledger tests require Linux permissions, fsync, and fork' if $^O ne 'linux';

my $boot = '00000000-0000-0000-0000-000000000001';
my $now = 100_000;
my $root = tempdir('orm-backup-rate-XXXXXX', TMPDIR => 1, CLEANUP => 1);
chmod 0700, $root or die $!;
my $gid = (stat($root))[5];
sub ledger {
    my (%args) = @_;
    return Orm::Broker::BackupRateLedger->new(
        root => $args{root} // $root, expected_owner_uid => $<, expected_owner_gid => $gid,
        clock => sub { $now }, boot_id => sub { $boot },
        (exists $args{fault} ? (fault => $args{fault}) : ()),
    );
}
my $a = { name => 'acct01', uid => 10001, gid => 1000 };
my $b = { name => 'acct02', uid => 10002, gid => 1000 };
my $c = { name => 'acct03', uid => 10003, gid => 1000 };
my $d = { name => 'acct04', uid => 10004, gid => 1000 };
my $one = ledger();
my $first = $one->reserve([$a], 0);
is($first->{status}, 'ok', 'initial account reservation is durable');
ok(!$one->consume($first->{tokens}->{acct01}, $b), 'token cannot be used for a different account');
ok($one->consume($first->{tokens}->{acct01}, $a), 'bound token can be consumed once');
ok(!$one->consume($first->{tokens}->{acct01}, $a), 'token replay fails');
is(ledger()->reserve([$b])->{status}, 'rate_limited',
    'a distinct account cannot bypass the global submission window after restart');
open(my $before_file, '<', "$root/ledger.json") or die $!;
my $before_denials = do { local $/; <$before_file> };
close($before_file);
my $denied_writes = 0;
my $denied_ledger = ledger(fault => sub { $denied_writes++ if $_[0] eq 'file_sync' });
for (1 .. 100) {
    is($denied_ledger->reserve([$a])->{status}, 'rate_limited',
        'repeated global cooldown denial is fail closed');
}
open(my $after_file, '<', "$root/ledger.json") or die $!;
my $after_denials = do { local $/; <$after_file> };
close($after_file);
is($denied_writes, 0, 'denied submissions do not fsync the ledger');
is($after_denials, $before_denials, 'denied submissions do not rewrite state');
$now += 5_000;
my $batch = ledger()->reserve([$a, $b], 1);
ok($batch->{status} eq 'ok' && $batch->{limited}->{acct01} && $batch->{tokens}->{acct02},
    'one busy account does not discard the other batch target');
is(ledger()->reserve([$c], 1)->{status}, 'rate_limited', 'global five-second batch cooldown survives restart');
is(ledger()->reserve([$b])->{status}, 'rate_limited',
    'single operation shares the global window after a batch');
$now += 5_000;
my $second_batch = ledger()->reserve([$b, $c], 1);
ok($second_batch->{status} eq 'ok' && $second_batch->{limited}->{acct02} && $second_batch->{tokens}->{acct03},
    'second batch keeps per-target outcomes after global cooldown');
$now += 5_000;
open(my $before_account_denial, '<', "$root/ledger.json") or die $!;
my $account_denial_state = do { local $/; <$before_account_denial> };
close($before_account_denial);
is(ledger()->reserve([$c])->{status}, 'rate_limited',
    'account-only cooldown denial returns rate limited after global window');
open(my $after_account_denial, '<', "$root/ledger.json") or die $!;
my $after_account_denial_state = do { local $/; <$after_account_denial> };
close($after_account_denial);
is($after_account_denial_state, $account_denial_state,
    'account-only denial does not refresh the global cooldown');
is(ledger()->reserve([$d])->{status}, 'ok',
    'another account is not starved by an account-only denial');
$now -= 1;
is(ledger()->reserve([$a], 0)->{status}, 'unavailable', 'monotonic clock rollback fails closed');
$now += 61_000;
is(ledger()->reserve([$a], 0)->{status}, 'ok', 'account becomes eligible after the full window');
$boot = '00000000-0000-0000-0000-000000000002';
$now = 30_000;
is(ledger()->reserve([$a], 0)->{status}, 'rate_limited', 'reboot does not reset a live cooldown early');
$now = 60_000;
is(ledger()->reserve([$a], 0)->{status}, 'ok', 'new boot can admit after conservative hold');

my $admission_dir = tempdir('orm-backup-admission-XXXXXX', TMPDIR => 1, CLEANUP => 1);
chmod 0700, $admission_dir or die $!;
my $admission_lock = "$admission_dir/maintenance.lock";
my $admission_marker = "$admission_dir/maintenance.json";
open(my $created, '>', $admission_lock) or die $!;
close($created) or die $!;
chmod 0600, $admission_lock or die $!;
my $admission_gid = (stat($admission_dir))[5];
my $admit = sub { Orm::Broker::Server::_acquire_maintenance_admission(
    $admission_lock, $admission_marker, $<, $admission_gid) };
{
    package Local::RateManager;
    our @ISA = ('Orm::Broker::InstanceManager');
    sub _acquire_instance_lock { open(my $fh, '<', '/dev/null') or die $!; return $fh; }
    sub _create_backup_public_locked { return { success => 1, backup => {
        id => 'snapshot-1794760000-a1b2c3d4.rdb', created_at => 1794760000, size_bytes => 4096 } }; }
    sub _restore_backup_locked { return { success => 1, backup_id => $_[2],
        safety_backup_id => 'snapshot-1794760001-b2c3d4e5.rdb', state => 'running' }; }
    package Local::RateResolver;
    sub resolve_name { return $_[1] eq 'acct01' ? { name => 'acct01', uid => 10001, gid => 1000 }
        : $_[1] eq 'acct02' ? { name => 'acct02', uid => 10002, gid => 1000 } : undef; }
}
$now += 61_000;
my $manager = Local::RateManager->new(backup_rate_ledger => ledger(), backup_admission_call => $admit);
my $inventory = Orm::Broker::FleetInventory->new(resolver => bless({}, 'Local::RateResolver'),
    instance_manager => $manager, audit => sub { return 1 });
ok($manager->create_backup($a)->{success}, 'account route reserves after admission');
is($inventory->backup('acct02', 'backup.create')->{error}, 'rate_limited',
    'WHM single action for a different account shares the global cooldown');
is(Local::RateManager->new(backup_rate_ledger => ledger(), backup_admission_call => $admit)
    ->restore_backup($a, 'snapshot-1794760000-a1b2c3d4.rdb')->{error}, 'rate_limited',
    'direct manager restore cannot bypass the persisted account cooldown');
is($inventory->backup('acct01', 'backup.create')->{error}, 'rate_limited',
    'WHM single action shares account route cooldown');
$now += 5_000;
my $mixed = $inventory->backup_batch('create', [{ username => 'acct01' }, { username => 'acct02' }]);
ok($mixed->{partial} && $mixed->{succeeded_count} == 1
    && $mixed->{results}->[0]->{error} eq 'rate_limited' && $mixed->{results}->[1]->{success},
    'WHM batch preserves a second eligible target without double-reserving it');
open(my $marker, '>', $admission_marker) or die $!;
close($marker) or die $!;
$now += 61_000;
is($manager->create_backup($a)->{error}, 'backup_storage_unavailable',
    'direct manager entry refuses a blocked maintenance admission');
unlink($admission_marker) or die $!;

sub separate_root {
    my $path = tempdir('orm-rate-adversarial-XXXXXX', TMPDIR => 1, CLEANUP => 1);
    chmod 0700, $path or die $!;
    return $path;
}
for my $case (qw(symlink malformed oversized residue bad_mode)) {
    my $path = separate_root();
    my $state = "$path/ledger.json";
    if ($case eq 'symlink') { symlink('/dev/null', $state) or die $!; }
    elsif ($case eq 'residue') { open(my $f, '>', "$path/.ledger-1-deadbeef.tmp") or die $!; close($f); }
    else {
        open(my $f, '>', $state) or die $!;
        print {$f} $case eq 'oversized' ? ('x' x 524_289) : '{}';
        close($f);
        chmod($case eq 'bad_mode' ? 0644 : 0600, $state) or die $!;
    }
    is(ledger(root => $path)->reserve([$a], 0)->{status}, 'unavailable', "$case state fails closed");
}
my $fault_root = separate_root();
my $faulted = ledger(root => $fault_root, fault => sub { die 'simulated crash' if $_[0] eq 'file_sync' });
is($faulted->reserve([$a], 0)->{status}, 'unavailable', 'write interruption is an unavailable reservation');
my @orphans = glob("$fault_root/.ledger-*.tmp");
is(scalar(@orphans), 1, 'interrupted write leaves an orphan temporary state');
{
    no warnings 'redefine';
    my $reads = 0;
    local *Orm::Broker::BackupRateLedger::_next_directory_entry = sub {
        return 'ledger.lock' if !$reads++;
        $! = EIO;
        return undef;
    };
    is(ledger(root => $fault_root)->reserve([$a], 0)->{status}, 'unavailable',
        'directory EIO before the orphan is read cannot admit a reservation');
}
ok(-f $orphans[0] && !-e "$fault_root/ledger.json",
    'failed directory enumeration neither removes the orphan nor writes new state');
is(ledger(root => $fault_root)->reserve([$a], 0)->{status}, 'unavailable',
    'orphan temporary state blocks later reservations');

my $crowded_root = separate_root();
{
    no warnings 'redefine';
    my $reads = 0;
    local *Orm::Broker::BackupRateLedger::_next_directory_entry = sub {
        return $reads++ < 9 ? 'ledger.lock' : undef;
    };
    is(ledger(root => $crowded_root)->reserve([$a], 0)->{status}, 'unavailable',
        'directory enumeration stops and fails closed at the entry cap');
}
ok(!-e "$crowded_root/ledger.json", 'overfull directory cannot create new state');

my $race_root = separate_root();
$now += 61_000;
pipe(my $reader, my $writer) or die $!;
my $child = fork();
die 'fork unavailable' if !defined($child);
if (!$child) {
    close($reader);
    my $result = ledger(root => $race_root)->reserve([$a], 0);
    print {$writer} $result->{status} eq 'ok' ? '1' : '0';
    close($writer);
    exit 0;
}
close($writer);
my $parent_result = ledger(root => $race_root)->reserve([$a], 0);
my $child_result = <$reader>;
close($reader);
waitpid($child, 0);
is(($parent_result->{status} eq 'ok' ? 1 : 0) + ($child_result // 0), 1,
    'two competing processes cannot both reserve the same account');

done_testing();
