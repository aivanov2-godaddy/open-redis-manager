use strict;
use warnings;
use Errno qw(EIO);
use Fcntl qw(:mode);
use File::Spec;
use File::Temp qw(tempdir);
use JSON::PP ();
use Test::More;
use lib 'src';
use Orm::Broker::InstanceManager;

plan skip_all => 'account removal cleanup filesystem checks require Linux mode semantics' if $^O ne 'linux';

my $owner_uid = 0 + $<;
my @owner = getpwuid($owner_uid);
die "current account lookup failed" if @owner < 4;
my $owner_gid = 0 + $owner[3];
my $temp = tempdir(CLEANUP => 1);

sub write_owned_file {
    my ($path, $contents, $mode, $uid, $gid) = @_;
    open(my $handle, '>', $path) or die "create $path: $!";
    binmode($handle);
    print {$handle} $contents or die "write $path: $!";
    close($handle) or die "close $path: $!";
    chmod($mode, $path) or die "chmod $path: $!";
    chown($uid, $gid, $path) or die "chown $path: $!";
}

sub fixture {
    my ($label) = @_;
    my $base = File::Spec->catdir($temp, $label);
    my $etc = File::Spec->catdir($base, 'etc');
    my $data = File::Spec->catdir($base, 'data');
    my $unit_root = File::Spec->catdir($base, 'systemd');
    my $account = 'ormgone';
    my $uid = 43210;
    my $gid = $owner_gid;
    mkdir($base, 0700) or die "mkdir $base: $!";
    mkdir($etc, 0750) or die "mkdir $etc: $!";
    mkdir($data, 0711) or die "mkdir $data: $!";
    mkdir($unit_root, 0755) or die "mkdir $unit_root: $!";
    chmod(0750, $etc) && chown($owner_uid, $owner_gid, $etc) or die "secure $etc: $!";
    chmod(0711, $data) && chown($owner_uid, $owner_gid, $data) or die "secure $data: $!";
    chmod(0755, $unit_root) && chown($owner_uid, $owner_gid, $unit_root) or die "secure $unit_root: $!";
    write_owned_file(File::Spec->catfile($unit_root, 'orm-instance@.service'), "[Install]\nWantedBy=multi-user.target\n", 0644, $owner_uid, $owner_gid);
    write_owned_file(File::Spec->catfile($unit_root, 'orm-metrics-collect@.service'), "[Service]\nType=oneshot\n", 0644, $owner_uid, $owner_gid);
    write_owned_file(File::Spec->catfile($unit_root, 'orm-metrics-collect@.timer'), "[Timer]\nOnCalendar=hourly\n", 0644, $owner_uid, $owner_gid);

    my $config_dir = File::Spec->catdir($etc, $account);
    my $data_dir = File::Spec->catdir($data, $account);
    mkdir($config_dir, 0750) or die "mkdir $config_dir: $!";
    mkdir($data_dir, 0700) or die "mkdir $data_dir: $!";
    chmod(0750, $config_dir) && chown($owner_uid, $gid, $config_dir) or die "secure $config_dir: $!";
    chmod(0700, $data_dir) && chown($owner_uid, $gid, $data_dir) or die "secure $data_dir: $!";

    my $manifest = {
        backend => 'redis',
        config => File::Spec->catfile($config_dir, 'redis.conf'),
        data => $data_dir,
        gid => $gid,
        socket => File::Spec->catfile($data_dir, 'redis.sock'),
        uid => $uid,
        version => 1,
    };
    write_owned_file(File::Spec->catfile($config_dir, 'manifest.json'),
        JSON::PP->new->canonical(1)->encode($manifest) . "\n", 0640, $owner_uid, $gid);
    write_owned_file(File::Spec->catfile($config_dir, 'redis.conf'), "port 0\n", 0640, $owner_uid, $gid);
    write_owned_file(File::Spec->catfile($data_dir, 'dump.rdb'), "fixture\n", 0600, $owner_uid, $gid);

    my $quota_lock = File::Spec->catfile($etc, '.orm-reseller-quota.lock');
    write_owned_file($quota_lock, '', 0600, $owner_uid, $owner_gid);
    my $state = {
        active => {},
        enabled => 'disabled',
        fail_stop => 0,
        name_checks => 0,
        name_used => 0,
        uid_used => 0,
        gid_used => 0,
        process => 0,
        cross_device_path => undef,
        calls => [],
    };
    my $resolver = bless { state => $state }, 'Local::RemovalResolver';
    my $manager = Orm::Broker::InstanceManager->new(
        etc_root => $etc,
        data_root => $data,
        quota_lock_path => $quota_lock,
        expected_owner_uid => $owner_uid,
        expected_owner_gid => $owner_gid,
        systemd_unit_root => $unit_root,
        resolver => $resolver,
        process_uid_check => sub { return $state->{process}; },
        removed_lstat_call => sub {
            my ($path) = @_;
            my @stat = lstat($path);
            ++$stat[0] if @stat && defined($state->{cross_device_path})
                && $path eq $state->{cross_device_path};
            return @stat;
        },
        systemctl_call => sub {
            my (@args) = @_;
            push @{$state->{calls}}, [@args];
            my ($verb, $unit) = @args;
            if ($verb eq 'is-active') {
                my $unit_state = $state->{active}{$unit} // 'inactive';
                return ($unit_state eq 'active', $unit_state);
            }
            if ($verb eq 'is-enabled') {
                return ($state->{enabled} eq 'enabled', $state->{enabled});
            }
            if ($verb eq 'show') {
                my $shown_unit = $args[-1];
                my $name = $shown_unit =~ /\Aorm-instance\@/ ? 'orm-instance@.service'
                    : $shown_unit =~ /\.timer\z/ ? 'orm-metrics-collect@.timer'
                    : 'orm-metrics-collect@.service';
                return (1, File::Spec->catfile($unit_root, $name));
            }
            if ($verb eq 'daemon-reload') {
                my $link = File::Spec->catfile($unit_root, 'multi-user.target.wants', 'orm-instance@ormgone.service');
                $state->{enabled} = 'disabled' if !-l $link;
                return (1, '');
            }
            if ($verb eq 'stop') {
                return (0, 'stop-failed') if $state->{fail_stop};
                $state->{active}{$unit} = 'inactive';
                return (1, '');
            }
            return (0, 'unexpected');
        },
    );
    return ($manager, $state, {
        account => $account,
        config_dir => $config_dir,
        data_dir => $data_dir,
        etc_root => $etc,
        data_root => $data,
        manifest => File::Spec->catfile($config_dir, 'manifest.json'),
        redis_conf => File::Spec->catfile($config_dir, 'redis.conf'),
        quota_lock => $quota_lock,
    });
}

sub fail_removed_scan_after {
    my ($manager, $directory, $first_name) = @_;
    my $reads = 0;
    $manager->{removed_readdir_call} = sub {
        my ($handle, $opened_directory) = @_;
        return scalar(readdir($handle)) if $opened_directory ne $directory;
        return $first_name if $reads++ == 0;
        $! = EIO;
        return undef;
    };
}

{
    package Local::RemovalResolver;
    sub username_in_use {
        my ($self) = @_;
        my $state = $self->{state};
        ++$state->{name_checks};
        return $state->{name_used_on_second_check} && $state->{name_checks} > 1
            ? 1 : $state->{name_used};
    }
    sub uid_in_use { return $_[0]->{state}->{uid_used}; }
    sub gid_in_use { return $_[0]->{state}->{gid_used}; }
}

my ($success_manager, $success_state, $success_paths) = fixture('success');
my $timer_unit = 'orm-metrics-collect@ormgone.timer';
my $metrics_unit = 'orm-metrics-collect@ormgone.service';
my $instance_unit = 'orm-instance@ormgone.service';
$success_state->{active}{$timer_unit} = 'active';
$success_state->{active}{$metrics_unit} = 'active';
$success_state->{active}{$instance_unit} = 'active';
$success_state->{enabled} = 'enabled';
my $systemd_root = File::Spec->catdir($temp, 'success', 'systemd');
my $systemd_wants = File::Spec->catdir($systemd_root, 'multi-user.target.wants');
mkdir($systemd_wants, 0755) or die "mkdir $systemd_wants: $!";
symlink('../orm-instance@.service', File::Spec->catfile($systemd_wants, $instance_unit))
    or die "create instance enablement link: $!";
my $removed = $success_manager->remove_removed_account($success_paths->{account});
ok($removed->{success} && $removed->{outcome} eq 'removed',
    'remove a stopped account’s recognized ORM files');
ok(!-e $success_paths->{config_dir} && !-e $success_paths->{data_dir},
    'remove the account-specific configuration and data directories');
ok(-f $success_paths->{quota_lock}, 'preserve the shared quota lock');
ok((grep { $_->[0] eq 'stop' && $_->[1] eq $timer_unit } @{$success_state->{calls}})
    && (grep { $_->[0] eq 'stop' && $_->[1] eq $metrics_unit } @{$success_state->{calls}})
    && (grep { $_->[0] eq 'stop' && $_->[1] eq $instance_unit } @{$success_state->{calls}})
    && !-l File::Spec->catfile($systemd_wants, $instance_unit),
    'stop exact ORM template units and remove only the verified instance enablement link');
my $repeat = $success_manager->remove_removed_account($success_paths->{account});
ok($repeat->{success} && $repeat->{outcome} eq 'not_managed',
    'treat a repeated removal event as a successful no-op');

my ($unmanaged_manager, $unmanaged_state, $unmanaged_paths) = fixture('unmanaged');
unlink($unmanaged_paths->{manifest}) or die "remove unmanaged manifest: $!";
unlink($unmanaged_paths->{redis_conf}) or die "remove unmanaged config: $!";
my $unmanaged_dump = File::Spec->catfile($unmanaged_paths->{data_dir}, 'dump.rdb');
unlink($unmanaged_dump) or die "remove unmanaged data: $!";
rmdir($unmanaged_paths->{config_dir}) or die "remove unmanaged config dir: $!";
rmdir($unmanaged_paths->{data_dir}) or die "remove unmanaged data dir: $!";
my $unmanaged = $unmanaged_manager->remove_removed_account($unmanaged_paths->{account});
ok($unmanaged->{success} && $unmanaged->{outcome} eq 'not_managed'
    && !-e $unmanaged_paths->{config_dir} && !-e $unmanaged_paths->{data_dir},
    'leave an account with no ORM instance untouched');

my ($cross_config_manager, $cross_config_state, $cross_config_paths) = fixture('cross-device-config');
$cross_config_state->{cross_device_path} = $cross_config_paths->{redis_conf};
my $cross_config = $cross_config_manager->remove_removed_account($cross_config_paths->{account});
ok(!$cross_config->{success} && $cross_config->{error} eq 'storage_unavailable'
    && -f $cross_config_paths->{redis_conf} && -f $cross_config_paths->{manifest},
    'refuse a configuration file whose device differs from its account directory');

my ($data_eio_manager, $data_eio_state, $data_eio_paths) = fixture('data-read-error');
my $data_eio_file = File::Spec->catfile($data_eio_paths->{data_dir}, 'dump.rdb');
fail_removed_scan_after($data_eio_manager, $data_eio_paths->{data_dir}, 'dump.rdb');
my $data_eio = $data_eio_manager->remove_removed_account($data_eio_paths->{account});
ok(!$data_eio->{success} && $data_eio->{error} eq 'storage_unavailable'
    && -f $data_eio_file && -f $data_eio_paths->{manifest} && -f $data_eio_paths->{redis_conf},
    'data directory read error retains every file and the manifest');
delete $data_eio_manager->{removed_readdir_call};
my $data_retry = $data_eio_manager->remove_removed_account($data_eio_paths->{account});
ok($data_retry->{success} && $data_retry->{outcome} eq 'removed',
    'data cleanup succeeds on retry after the read error clears');

my ($backup_eio_manager, $backup_eio_state, $backup_eio_paths) = fixture('backup-read-error');
my $backup_eio_root = File::Spec->catdir($backup_eio_paths->{data_root}, '.orm-backups');
my $backup_eio_dir = File::Spec->catdir($backup_eio_root, $backup_eio_paths->{account});
mkdir($backup_eio_root, 0750) or die "mkdir $backup_eio_root: $!";
mkdir($backup_eio_dir, 0750) or die "mkdir $backup_eio_dir: $!";
chmod(0750, $backup_eio_root) && chown($owner_uid, $owner_gid, $backup_eio_root)
    or die "secure $backup_eio_root: $!";
chmod(0750, $backup_eio_dir) && chown($owner_uid, $owner_gid, $backup_eio_dir)
    or die "secure $backup_eio_dir: $!";
my $backup_eio_name = 'snapshot-1796080184-deadbeef.rdb';
my $backup_eio_file = File::Spec->catfile($backup_eio_dir, $backup_eio_name);
write_owned_file($backup_eio_file, "fixture backup\n", 0640, $owner_uid, $owner_gid);
fail_removed_scan_after($backup_eio_manager, $backup_eio_dir, $backup_eio_name);
my $backup_eio = $backup_eio_manager->remove_removed_account($backup_eio_paths->{account});
ok(!$backup_eio->{success} && $backup_eio->{error} eq 'storage_unavailable'
    && -f $backup_eio_file
    && -f File::Spec->catfile($backup_eio_paths->{data_dir}, 'dump.rdb')
    && -f $backup_eio_paths->{manifest},
    'backup directory read error retains the backup, data, and manifest');
delete $backup_eio_manager->{removed_readdir_call};
my $backup_retry = $backup_eio_manager->remove_removed_account($backup_eio_paths->{account});
ok($backup_retry->{success} && $backup_retry->{outcome} eq 'removed',
    'backup cleanup succeeds on retry after the read error clears');

my ($config_eio_manager, $config_eio_state, $config_eio_paths) = fixture('config-read-error');
fail_removed_scan_after($config_eio_manager, $config_eio_paths->{config_dir}, 'manifest.json');
my $config_eio = $config_eio_manager->remove_removed_account($config_eio_paths->{account});
ok(!$config_eio->{success} && $config_eio->{error} eq 'storage_unavailable'
    && -f $config_eio_paths->{manifest} && -f $config_eio_paths->{redis_conf},
    'config directory read error retains the manifest and configuration');
delete $config_eio_manager->{removed_readdir_call};
my $config_retry = $config_eio_manager->remove_removed_account($config_eio_paths->{account});
ok($config_retry->{success} && $config_retry->{outcome} eq 'removed',
    'config cleanup succeeds on retry after the read error clears');

my ($cross_backup_manager, $cross_backup_state, $cross_backup_paths) = fixture('cross-device-backup');
my $backup_root = File::Spec->catdir($cross_backup_paths->{data_root}, '.orm-backups');
my $backup_dir = File::Spec->catdir($backup_root, $cross_backup_paths->{account});
mkdir($backup_root, 0750) or die "mkdir $backup_root: $!";
mkdir($backup_dir, 0750) or die "mkdir $backup_dir: $!";
chmod(0750, $backup_root) && chown($owner_uid, $owner_gid, $backup_root) or die "secure $backup_root: $!";
chmod(0750, $backup_dir) && chown($owner_uid, $owner_gid, $backup_dir)
    or die "secure $backup_dir: $!";
my $backup_file = File::Spec->catfile($backup_dir, 'snapshot-1796080184-deadbeef.rdb');
write_owned_file($backup_file, "fixture backup\n", 0640, $owner_uid, $owner_gid);
$cross_backup_state->{cross_device_path} = $backup_file;
my $cross_backup = $cross_backup_manager->remove_removed_account($cross_backup_paths->{account});
my @backup_private = lstat($backup_dir);
ok(!$cross_backup->{success} && $cross_backup->{error} eq 'storage_unavailable'
    && -f $backup_file && -f $cross_backup_paths->{manifest}
    && @backup_private && ($backup_private[2] & 07777) == 0700,
    'refuse a backup file whose device differs from its backup directory');

my ($symlink_manager, $symlink_state, $symlink_paths) = fixture('symlink');
my $outside_target = File::Spec->catfile($temp, 'outside.txt');
write_owned_file($outside_target, "keep me\n", 0600, $owner_uid, $owner_gid);
my $external_link = File::Spec->catfile($symlink_paths->{data_dir}, 'external-link');
symlink($outside_target, $external_link) or die "create external symlink: $!";
my $symlink_result = $symlink_manager->remove_removed_account($symlink_paths->{account});
my @symlink_private = lstat($symlink_paths->{data_dir});
ok(!$symlink_result->{success} && $symlink_result->{error} eq 'storage_unavailable'
    && -l $external_link && -f $outside_target && -f $symlink_paths->{manifest}
    && @symlink_private && ($symlink_private[2] & 07777) == 0700,
    'refuse symlinks, preserve their targets, and keep the remaining data private');

my ($link_manager, $link_state, $link_paths) = fixture('unit-link-mismatch');
$link_state->{enabled} = 'enabled';
my $link_systemd_root = File::Spec->catdir($temp, 'unit-link-mismatch', 'systemd');
my $link_wants = File::Spec->catdir($link_systemd_root, 'multi-user.target.wants');
mkdir($link_wants, 0755) or die "mkdir $link_wants: $!";
my $unexpected_enablement = File::Spec->catfile($link_wants, $instance_unit);
symlink('../unrelated.service', $unexpected_enablement) or die "create unexpected enablement link: $!";
my $link_result = $link_manager->remove_removed_account($link_paths->{account});
my @link_private = lstat($link_paths->{config_dir});
ok(!$link_result->{success} && $link_result->{error} eq 'service_unavailable'
    && -l $unexpected_enablement && -f $link_paths->{manifest}
    && @link_private && ($link_private[2] & 07777) == 0700,
    'leave an enablement link untouched when it does not point to the ORM template');

my ($reused_manager, $reused_state, $reused_paths) = fixture('uid-reused');
$reused_state->{uid_used} = 1;
my $reused = $reused_manager->remove_removed_account($reused_paths->{account});
ok(!$reused->{success} && $reused->{error} eq 'identity_reused'
    && -f $reused_paths->{manifest} && !@{$reused_state->{calls}},
    'refuse cleanup when the recorded UID has been reused');

my ($group_manager, $group_state, $group_paths) = fixture('gid-reused');
$group_state->{gid_used} = 1;
my $group_reused = $group_manager->remove_removed_account($group_paths->{account});
ok(!$group_reused->{success} && $group_reused->{error} eq 'identity_reused'
    && -f $group_paths->{manifest} && !@{$group_state->{calls}},
    'refuse cleanup when the recorded GID has been reused');

my ($race_manager, $race_state, $race_paths) = fixture('name-race');
$race_state->{name_used_on_second_check} = 1;
my $race = $race_manager->remove_removed_account($race_paths->{account});
ok(!$race->{success} && $race->{error} eq 'account_still_present'
    && -f $race_paths->{manifest} && !@{$race_state->{calls}},
    'recheck the account name after acquiring the cleanup lock');

my ($stop_manager, $stop_state, $stop_paths) = fixture('stop-failure');
$stop_state->{active}{$timer_unit} = 'active';
$stop_state->{enabled} = 'enabled';
my $stop_systemd_root = File::Spec->catdir($temp, 'stop-failure', 'systemd');
my $stop_systemd_wants = File::Spec->catdir($stop_systemd_root, 'multi-user.target.wants');
mkdir($stop_systemd_wants, 0755) or die "mkdir $stop_systemd_wants: $!";
symlink('../orm-instance@.service', File::Spec->catfile($stop_systemd_wants, $instance_unit))
    or die "create instance enablement link: $!";
$stop_state->{fail_stop} = 1;
my $stop_failed = $stop_manager->remove_removed_account($stop_paths->{account});
my @config_before = lstat($stop_paths->{config_dir});
ok(!$stop_failed->{success} && $stop_failed->{error} eq 'service_unavailable'
    && -f $stop_paths->{manifest} && @config_before && ($config_before[2] & 07777) == 0700
    && $stop_state->{enabled} eq 'disabled'
    && !-l File::Spec->catfile($stop_systemd_wants, $instance_unit),
    'disable the instance and make its files private when a unit cannot be stopped');

my ($process_manager, $process_state, $process_paths) = fixture('live-process');
$process_state->{process} = 1;
my $process_failed = $process_manager->remove_removed_account($process_paths->{account});
my @private_config = lstat($process_paths->{config_dir});
ok(!$process_failed->{success} && $process_failed->{error} eq 'service_unavailable'
    && -f $process_paths->{manifest} && @private_config && ($private_config[2] & 07777) == 0700,
    'make remaining files private before returning for a lingering UID process');

my ($unknown_manager, $unknown_state, $unknown_paths) = fixture('unknown-tree');
my ($journal_manager, $journal_state, $journal_paths) = fixture('unresolved-backup');
my $journal_root = File::Spec->catdir($journal_paths->{data_root}, '.orm-backups');
my $journal_account = File::Spec->catdir($journal_root, $journal_paths->{account});
mkdir($journal_root, 0711) or die "mkdir backup root: $!";
mkdir($journal_account, 0750) or die "mkdir backup account: $!";
chown($owner_uid, $owner_gid, $journal_root) && chmod(0711, $journal_root)
    or die "secure backup root: $!";
chown($owner_uid, $owner_gid, $journal_account) && chmod(0750, $journal_account)
    or die "secure backup account: $!";
write_owned_file(File::Spec->catfile($journal_account, '.backup-transaction.json'),
    "{\"schema\":\"interrupted\"}\n", 0600, $owner_uid, $owner_uid);
my $journal_removed = $journal_manager->remove_removed_account($journal_paths->{account});
ok(!$journal_removed->{success} && $journal_removed->{error} eq 'storage_unavailable'
    && -f File::Spec->catfile($journal_paths->{data_dir}, 'dump.rdb')
    && -f $journal_paths->{manifest},
    'unresolved backup journal blocks account removal before deleting Redis data or manifest');
my $nested = File::Spec->catdir($unknown_paths->{data_dir}, 'unexpected');
mkdir($nested, 0700) or die "mkdir $nested: $!";
chmod(0700, $nested) && chown($owner_uid, $owner_gid, $nested) or die "secure $nested: $!";
my $unknown = $unknown_manager->remove_removed_account($unknown_paths->{account});
my @root_private = lstat($unknown_paths->{data_dir});
ok(!$unknown->{success} && $unknown->{error} eq 'storage_unavailable'
    && -d $nested && -f $unknown_paths->{manifest}
    && @root_private && ($root_private[2] & 07777) == 0700,
    'leave unexpected nested content in place and lock the remaining directory to root');

my ($hardlink_manager, $hardlink_state, $hardlink_paths) = fixture('hardlink');
my $outside_hardlink = File::Spec->catfile($temp, 'outside-hardlink.rdb');
write_owned_file($outside_hardlink, "preserve linked data\n", 0600, $owner_uid, $owner_gid);
my $inside_hardlink = File::Spec->catfile($hardlink_paths->{data_dir}, 'linked.rdb');
link($outside_hardlink, $inside_hardlink) or die "create hardlink: $!";
my $hardlink_result = $hardlink_manager->remove_removed_account($hardlink_paths->{account});
my @hardlink_private = lstat($hardlink_paths->{data_dir});
ok(!$hardlink_result->{success} && $hardlink_result->{error} eq 'storage_unavailable'
    && -f $inside_hardlink && -f $outside_hardlink && -f $hardlink_paths->{manifest}
    && @hardlink_private && ($hardlink_private[2] & 07777) == 0700,
    'refuse hard-linked data files and keep them behind the private account directory');

done_testing();
