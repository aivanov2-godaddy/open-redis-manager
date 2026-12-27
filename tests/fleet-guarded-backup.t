use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../src";
use File::Spec;
use File::Temp qw(tempdir);
use JSON::PP ();
use POSIX qw(_exit);
use Orm::Broker::InstanceManager;

if ($^O ne 'linux' || $> != 0) {
    plan skip_all => 'requires an isolated Linux root filesystem fixture';
}

{
    package Local::Resolver;
    sub new { bless { uid => 1001, gid => 1001 }, shift }
    sub resolve_name {
        my ($self, $name) = @_;
        return undef if $name ne 'ormfixture';
        return { name => $name, uid => $self->{uid}, gid => $self->{gid},
            owner => 'root', plan => 'default' };
    }
}
{
    package Local::Policy;
    sub new { bless { backup_retention => 3, mode => 'report-only' }, shift }
    sub effective_for {
        my ($self) = @_;
        return { enabled => JSON::PP::true, backup_retention => $self->{backup_retention},
            mode => $self->{mode} };
    }
}
{
    package Local::Ledger;
    use Scalar::Util qw(refaddr);
    sub new { bless {}, shift }
    sub reserve {
        my ($self, $accounts) = @_;
        my $account = $accounts->[0];
        my $token = bless {}, 'Local::Reservation';
        $self->{issued}->{refaddr($token)} = {
            token => $token, name => $account->{name}, uid => $account->{uid}, gid => $account->{gid},
        };
        return { status => 'ok', tokens => { $account->{name} => $token }, limited => {} };
    }
    sub consume {
        my ($self, $token, $account) = @_;
        return 0 if ref($token) ne 'Local::Reservation';
        my $issued = $self->{issued}->{refaddr($token)};
        return 0 if !$issued || refaddr($issued->{token}) != refaddr($token)
            || $issued->{name} ne $account->{name}
            || $issued->{uid} != $account->{uid} || $issued->{gid} != $account->{gid};
        delete $self->{issued}->{refaddr($token)};
        return 1;
    }
}
{
    package Local::Manager;
    our @ISA = ('Orm::Broker::InstanceManager');
    sub _read_manifest { return $_[0]->{fixture_manifest} }
    sub _systemctl { return ($_[0]->{fixture_state} eq 'active' ? 1 : 0, $_[0]->{fixture_state}) }
    sub _fleet_backup_target_recheck_locked {
        my ($self, @args) = @_;
        ++$self->{fleet_recheck_count};
        $self->{resolver}->{uid} = 1002
            if $self->{drift_at_pre_cli} && $self->{fleet_recheck_count} == 2;
        if ($self->{drift_backup_mode_at_pre_cli} && $self->{fleet_recheck_count} == 2) {
            my $directory = File::Spec->catdir($self->{data_root}, '.orm-backups', 'ormfixture');
            chmod(0770, $directory) or die $!;
        }
        return $self->SUPER::_fleet_backup_target_recheck_locked(@args);
    }
    sub _run_backup_cli {
        my ($self, undef, undef, $path) = @_;
        ++$self->{backup_calls};
        open(my $file, '>', $path) or return 0;
        print {$file} 'RDB!isolated-fixture' or return 0;
        my $closed = close($file);
        if ($self->{mutate_identity_after_backup}) {
            $self->{resolver}->{uid} = 1002;
        }
        return $closed ? 1 : 0;
    }
    sub _run_rdb_check {
        my (undef, undef, $path) = @_;
        open(my $file, '<', $path) or return 0;
        local $/;
        my $bytes = <$file>;
        close($file) or return 0;
        return $bytes eq 'RDB!isolated-fixture' ? 1 : 0;
    }
}

my $base = tempdir('orm-fleet-guarded-XXXXXX', TMPDIR => 1, CLEANUP => 1);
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
my $resolver = Local::Resolver->new();
my $policy = Local::Policy->new();
my $ledger = Local::Ledger->new();
my $admission_calls = 0;
my $manager = Local::Manager->new(
    etc_root => $etc_root, data_root => $data_root, resolver => $resolver,
    provider_policy => $policy, backup_rate_ledger => $ledger,
    expected_owner_uid => 0, expected_owner_gid => 0,
    backup_admission_call => sub {
        ++$admission_calls;
        open(my $file, '<', '/dev/null') or die $!;
        return $file;
    },
);
$manager->{fixture_state} = 'active';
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
my $planned_id = sprintf('snapshot-%010d-aabbccdd.rdb', time);
my $account = $resolver->resolve_name('ormfixture');

sub submit {
    my ($expected, $id) = @_;
    return $manager->with_fleet_backup_admission(sub {
        my ($admission) = @_;
        my $reserved = $manager->reserve_fleet_backup_target($account, $admission);
        return $manager->create_fleet_backup_target(
            $expected, $id, $reserved->{tokens}->{ormfixture}, $admission,
        );
    });
}

ok(!Orm::Broker::InstanceManager::_valid_fleet_backup_row({ %$row, gid => 0 }),
    'root GID cannot be an eligible cPanel target');
ok(!Orm::Broker::InstanceManager::_valid_fleet_backup_row({ %$row, dev => '18446744073709551616' }),
    'oversized device number is rejected without numeric rounding');
is($manager->create_fleet_backup_target($row, $planned_id, undef, undef)->{error},
    'backup_storage_unavailable', 'direct call without admission and rate token fails closed');
ok(!-e File::Spec->catdir($data_root, '.orm-backups'), 'unadmitted call created no backup directory');

$resolver->{uid} = 1002;
is(submit($row, $planned_id)->{error}, 'target_changed',
    'sealed UID mismatch is rejected under instance lock');
$resolver->{uid} = 1001;
my $old_digest = $manager->{fixture_manifest}->{settings}->{memory_mib};
$manager->{fixture_manifest}->{settings}->{memory_mib} = 16;
is(submit($row, $planned_id)->{error}, 'target_changed',
    'manifest/settings drift rejects backup');
$manager->{fixture_manifest}->{settings}->{memory_mib} = $old_digest;
$policy->{backup_retention} = 2;
is(submit($row, $planned_id)->{error}, 'target_changed',
    'package retention drift rejects backup');
$policy->{backup_retention} = 3;
$manager->{fixture_state} = 'inactive';
is(submit($row, $planned_id)->{error}, 'target_changed',
    'stopped service rejects backup');
$manager->{fixture_state} = 'active';
is($manager->{backup_calls} // 0, 0, 'all stale targets stopped before backup CLI');
ok(!-e File::Spec->catdir($data_root, '.orm-backups'),
    'stale preflight created no backup directory');

unlink($operation_lock) or die $!;
is(submit($row, $planned_id)->{error}, 'operation_in_progress',
    'missing instance lock fails without creating one');
ok(!-e $operation_lock, 'fleet lock acquisition does not create missing lock file');
open($created_lock, '>', $operation_lock) or die $!;
close($created_lock) or die $!;
chmod(0600, $operation_lock) or die $!;

my $moved_instance = File::Spec->catdir($etc_root, 'prior-instance');
rename($instance, $moved_instance) or die $!;
mkdir($instance, 0750) or die $!;
chown(0, 1001, $instance) or die $!;
chmod(0750, $instance) or die $!;
is(submit($row, $planned_id)->{error}, 'target_changed',
    'reused same-name directory inode fails before any lock creation');
ok(!-e $operation_lock, 'reused directory received no operation lock');
rmdir($instance) or die $!;
rename($moved_instance, $instance) or die $!;

$manager->{fleet_recheck_count} = 0;
$manager->{drift_at_pre_cli} = 1;
is(submit($row, $planned_id)->{error}, 'fleet_backup_outcome_unknown',
    'identity drift immediately before CLI is not reported as completion');
is($manager->{backup_calls} // 0, 0, 'pre-CLI drift never starts backup CLI');
my $backup_directory = File::Spec->catdir($data_root, '.orm-backups', 'ormfixture');
ok(!-e File::Spec->catfile($backup_directory, '.backup-transaction.json'),
    'prepublication drift clears the transaction fence after safe abort');
$manager->{drift_at_pre_cli} = 0;
$manager->{fleet_recheck_count} = 0;
$resolver->{uid} = 1001;

my $created = submit($row, $planned_id);
ok($created->{success}, 'verified target creates one backup');
is($created->{backup}->{id}, $planned_id, 'durable planned ID is the published snapshot ID');
is($manager->{backup_calls}, 1, 'backup CLI ran exactly once');
is($admission_calls, 8, 'each submission acquired admission only once');
my ($record, $record_state) = $manager->_backup_transaction($backup_directory, $account)->read();
is($record_state, 'valid', 'published transaction journal validates');
is($record->{backup_id}, $planned_id, 'journal contains the preselected ID');
is($record->{phase}, 'clean', 'journal reached clean phase');

is($manager->with_fleet_backup_admission(sub { die 'simulated worker interruption' })->{error},
    'fleet_backup_outcome_unknown', 'worker exception is an unknown outcome');
my $expired_admission;
$manager->with_fleet_backup_admission(sub {
    $expired_admission = $_[0];
    return { success => JSON::PP::true };
});
is($manager->create_fleet_backup_target($row, $planned_id, undef, $expired_admission)->{error},
    'backup_storage_unavailable', 'expired admission token cannot execute a target');
my $fork_status = $manager->with_fleet_backup_admission(sub {
    my ($admission) = @_;
    my $pid = fork();
    die 'fork failed' if !defined($pid);
    if ($pid == 0) {
        _exit($manager->_fleet_admission_held($admission) ? 1 : 0);
    }
    waitpid($pid, 0);
    return { exit_status => $? >> 8 };
});
is($fork_status->{exit_status}, 0, 'admission token cannot be reused in a forked process');

my $second_id = sprintf('snapshot-%010d-bbccddee.rdb', time);
$manager->{mutate_identity_after_backup} = 1;
is(submit($row, $second_id)->{error}, 'fleet_backup_outcome_unknown',
    'identity change during backup cannot be reported as completion');
is($manager->{backup_calls}, 2, 'uncertain attempt ran once without automatic retry');
$manager->{mutate_identity_after_backup} = 0;
$resolver->{uid} = 1001;

my $stale_id = sprintf('snapshot-%010d-00000001.rdb', time - 600);
is(submit($row, $stale_id)->{error}, 'invalid_request',
    'stale planned ID is rejected before another CLI call');
is($manager->{backup_calls}, 2, 'stale planned ID did not invoke backup CLI');

$manager->{fleet_recheck_count} = 0;
$manager->{drift_backup_mode_at_pre_cli} = 1;
my $third_id = sprintf('snapshot-%010d-ccddeeff.rdb', time);
is(submit($row, $third_id)->{error}, 'backup_recovery_required',
    'account-writable backup directory drift blocks CLI and keeps recovery fence');
is($manager->{backup_calls}, 2, 'backup CLI never writes through changed directory mode');
ok(-f File::Spec->catfile($backup_directory, '.backup-transaction.json'),
    'unsafe directory prevents unproven prepublication cleanup');
chmod(0750, $backup_directory) or die $!;

done_testing();
