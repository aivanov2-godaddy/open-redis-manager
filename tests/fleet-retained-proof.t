use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../src";
use File::Spec;
use File::Temp qw(tempdir);
use JSON::PP ();
use Orm::Broker::InstanceManager;

if ($^O ne 'linux' || $> != 0) {
    plan skip_all => 'requires an isolated Linux root filesystem fixture';
}

{
    package Local::Resolver;
    sub resolve_name {
        my ($self, $name) = @_;
        return undef if $name ne 'ormfixture';
        return { name => $name, uid => $self->{uid}, gid => 1001,
            owner => 'root', plan => 'default' };
    }
}
{
    package Local::Policy;
    sub effective_for {
        return { backup_retention => 3, mode => 'report-only', enabled => JSON::PP::true };
    }
}
{
    package Local::Ledger;
    sub consume { return 1 }
}
{
    package Local::Manager;
    our @ISA = ('Orm::Broker::InstanceManager');
    sub _read_manifest { return $_[0]->{fixture_manifest} }
    sub _systemctl { return (1, 'active') }
    sub _run_backup_cli {
        my (undef, undef, undef, $path) = @_;
        open(my $file, '>', $path) or return 0;
        print {$file} 'RDB!isolated-fixture' or return 0;
        return close($file) ? 1 : 0;
    }
    sub _run_rdb_check {
        my ($self, undef, $path) = @_;
        ++$self->{checker_calls};
        return 0 if $self->{reject_rdb};
        open(my $file, '<', $path) or return 0;
        local $/;
        my $bytes = <$file>;
        close($file) or return 0;
        if ($self->{mutate_during_check}) {
            open(my $changed, '>', $path) or return 0;
            print {$changed} 'RDB?isolated-fixture' or return 0;
            close($changed) or return 0;
        }
        return $bytes eq 'RDB!isolated-fixture' ? 1 : 0;
    }
    sub _acquire_instance_lock {
        my ($self, @args) = @_;
        push @{$self->{lock_order}}, 'instance';
        return $self->SUPER::_acquire_instance_lock(@args);
    }
    sub _acquire_backup_lock {
        my ($self, @args) = @_;
        push @{$self->{lock_order}}, 'backup';
        return $self->SUPER::_acquire_backup_lock(@args);
    }
}

my $base = tempdir('orm-retained-proof-XXXXXX', TMPDIR => 1, CLEANUP => 1);
my $etc_root = File::Spec->catdir($base, 'etc');
my $data_root = File::Spec->catdir($base, 'data');
mkdir($etc_root, 0700) or die $!;
mkdir($data_root, 0700) or die $!;
my $instance = File::Spec->catdir($etc_root, 'ormfixture');
mkdir($instance, 0750) or die $!;
chown(0, 1001, $instance) or die $!;
chmod(0750, $instance) or die $!;
my $operation_lock = File::Spec->catfile($instance, '.operation.lock');
open(my $created_lock, '>', $operation_lock) or die $!;
close($created_lock) or die $!;
chmod(0600, $operation_lock) or die $!;
my $resolver = bless { uid => 1001 }, 'Local::Resolver';
my $manager = Local::Manager->new(
    etc_root => $etc_root, data_root => $data_root, resolver => $resolver,
    provider_policy => bless({}, 'Local::Policy'),
    backup_rate_ledger => bless({}, 'Local::Ledger'),
    expected_owner_uid => 0, expected_owner_gid => 0,
    backup_admission_call => sub { open(my $file, '<', '/dev/null') or die $!; return $file },
);
$manager->{fixture_manifest} = {
    version => 3, backend => 'redis', uid => 1001, gid => 1001,
    config => "$instance/redis.conf", data => "$data_root/ormfixture",
    socket => "$data_root/ormfixture/redis.sock", preset => 'generic',
    provisioned_defaults => { backup_retention => 2, databases => 1,
        metrics_history_retention_days => 7 },
    settings => { memory_mib => 8, maxmemory_policy => 'allkeys-lru', maxclients => 10, timeout => 0 },
};
my @instance_stat = lstat($instance);
my $row = {
    name => 'ormfixture', classification => 'eligible', reason => 'none',
    uid => 1001, gid => 1001, dev => "$instance_stat[0]", ino => "$instance_stat[1]",
    backend => 'redis', manifest_sha256 =>
        Orm::Broker::InstanceManager::_fleet_manifest_sha256($manager->{fixture_manifest}),
    retention => 3, effective_retention => 3,
};
my $id = sprintf('snapshot-%010d-aabbccdd.rdb', time);
is($manager->prove_fleet_backup_retained($row, $id, undef)->{error},
    'backup_storage_unavailable', 'proof needs a live admission');
ok(!-e File::Spec->catdir($data_root, '.orm-backups'), 'unadmitted proof creates no directory');

my $created = $manager->with_fleet_backup_admission(sub {
    my ($admission) = @_;
    return $manager->create_fleet_backup_target($row, $id, bless({}, 'Local::Token'), $admission);
});
ok($created->{success}, 'real transaction creates the fixture backup');
my $directory = File::Spec->catdir($data_root, '.orm-backups', 'ormfixture');
my $path = File::Spec->catfile($directory, $id);
my $journal = File::Spec->catfile($directory, '.backup-transaction.json');
my $backup_lock = File::Spec->catfile($directory, 'backup.lock');

sub proof {
    my ($expected, $planned) = @_;
    return $manager->with_fleet_backup_admission(sub {
        return $manager->prove_fleet_backup_retained($expected // $row, $planned // $id, $_[0]);
    });
}

$manager->{lock_order} = [];
my $receipt = proof();
ok($receipt->{success} && $receipt->{retained}, 'exact retained snapshot has a completion proof');
is($receipt->{backup}->{id}, $id, 'receipt identifies only the planned ID');
is_deeply($manager->{lock_order}, ['instance', 'backup'], 'proof locks instance before backup');
ok($manager->{checker_calls} > 0, 'backend RDB checker ran');

my $held = $manager->with_fleet_backup_admission(sub { return { token => $_[0] } });
is($manager->prove_fleet_backup_retained($row, $id, $held->{token})->{error},
    'backup_storage_unavailable', 'expired admission cannot be reused');

my $aside = File::Spec->catfile($base, 'snapshot-aside');
rename($path, $aside) or die $!;
is(proof()->{error}, 'fleet_backup_outcome_unknown', 'missing exact snapshot is unknown');
rename($aside, $path) or die $!;

open(my $changed, '>', $path) or die $!;
print {$changed} 'invalid RDB data' or die $!;
close($changed) or die $!;
is(proof()->{error}, 'fleet_backup_outcome_unknown', 'changed snapshot bytes fail RDB proof');
open(my $restored, '>', $path) or die $!;
print {$restored} 'RDB!isolated-fixture' or die $!;
close($restored) or die $!;

$manager->{reject_rdb} = 1;
is(proof()->{error}, 'fleet_backup_outcome_unknown', 'backend checker rejection blocks completion');
$manager->{reject_rdb} = 0;

$manager->{mutate_during_check} = 1;
is(proof()->{error}, 'fleet_backup_outcome_unknown', 'mutation during checker blocks completion');
$manager->{mutate_during_check} = 0;
open($restored, '>', $path) or die $!;
print {$restored} 'RDB!isolated-fixture' or die $!;
close($restored) or die $!;

chmod(0660, $path) or die $!;
is(proof()->{error}, 'fleet_backup_outcome_unknown', 'unsafe snapshot mode blocks completion');
chmod(0640, $path) or die $!;
my $link = File::Spec->catfile($base, 'snapshot-link');
link($path, $link) or die $!;
is(proof()->{error}, 'fleet_backup_outcome_unknown', 'hard-linked snapshot blocks completion');
unlink($link) or die $!;

my $journal_aside = File::Spec->catfile($base, 'journal-aside');
rename($journal, $journal_aside) or die $!;
is(proof()->{error}, 'fleet_backup_outcome_unknown', 'missing transaction journal blocks completion');
rename($journal_aside, $journal) or die $!;
open(my $journal_read, '<', $journal) or die $!;
local $/;
my $journal_bytes = <$journal_read>;
close($journal_read) or die $!;
open(my $journal_write, '>', $journal) or die $!;
print {$journal_write} 'not a transaction' or die $!;
close($journal_write) or die $!;
is(proof()->{error}, 'fleet_backup_outcome_unknown', 'invalid journal blocks completion');
open($journal_write, '>', $journal) or die $!;
print {$journal_write} $journal_bytes or die $!;
close($journal_write) or die $!;

$resolver->{uid} = 1002;
is(proof()->{error}, 'target_changed', 'stale resolved account identity blocks completion');
$resolver->{uid} = 1001;
is(proof({ %$row, ino => '1' })->{error}, 'target_changed',
    'stale sealed instance inode blocks completion');
my $old_setting = $manager->{fixture_manifest}->{settings}->{memory_mib};
$manager->{fixture_manifest}->{settings}->{memory_mib} = 16;
is(proof()->{error}, 'target_changed', 'manifest drift blocks completion');
$manager->{fixture_manifest}->{settings}->{memory_mib} = $old_setting;

my $backup_lock_aside = File::Spec->catfile($base, 'backup-lock-aside');
rename($backup_lock, $backup_lock_aside) or die $!;
is(proof()->{error}, 'fleet_backup_outcome_unknown', 'missing existing backup lock blocks proof');
ok(!-e $backup_lock, 'proof does not create missing backup lock');
rename($backup_lock_aside, $backup_lock) or die $!;
rename($operation_lock, "$operation_lock.aside") or die $!;
is(proof()->{error}, 'operation_in_progress', 'missing existing instance lock blocks proof');
ok(!-e $operation_lock, 'proof does not create missing instance lock');
rename("$operation_lock.aside", $operation_lock) or die $!;

ok(proof()->{success}, 'fixture still proves after rejected mutations are removed');
done_testing();
