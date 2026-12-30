package Orm::Broker::InstanceManager;
use strict;
use warnings;
use Errno qw(ENOENT);
use Cwd qw(realpath);
use Digest::SHA qw(sha256_hex);
use File::Basename qw(dirname);
use Fcntl qw(O_RDONLY O_WRONLY O_RDWR O_CREAT O_EXCL O_NOFOLLOW O_DIRECTORY :mode :flock);
use IO::Handle ();
use File::Spec;
use IO::Socket::UNIX;
use JSON::PP ();
use MIME::Base64 qw(encode_base64);
use POSIX qw(WNOHANG _exit setgid setuid);
use Scalar::Util qw(refaddr);
use Socket qw(SOCK_STREAM);
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
use Orm::Broker::BackendPolicy;
use Orm::Broker::BackupTransaction;
use Orm::Broker::AutoBackendResolver;
use Orm::Broker::BackupRateLedger;
use Orm::Broker::ProviderPolicy;
use Sys::Syslog qw(:standard :macros);

my %SERVER_BINARIES = (
    redis => [qw(/usr/bin/redis-server /usr/sbin/redis-server /usr/local/bin/redis-server /usr/local/sbin/redis-server)],
    valkey => [qw(/usr/bin/valkey-server /usr/sbin/valkey-server /usr/local/bin/valkey-server /usr/local/sbin/valkey-server)],
);
my %CLIENT_BINARIES = (
    redis => [qw(/usr/bin/redis-cli /usr/sbin/redis-cli /usr/local/bin/redis-cli /usr/local/sbin/redis-cli)],
    valkey => [qw(/usr/bin/valkey-cli /usr/sbin/valkey-cli /usr/local/bin/valkey-cli /usr/local/sbin/valkey-cli)],
);
my %RDB_CHECK_BINARIES = (
    redis => [qw(/usr/bin/redis-check-rdb /usr/sbin/redis-check-rdb /usr/local/bin/redis-check-rdb /usr/local/sbin/redis-check-rdb)],
    valkey => [qw(/usr/bin/valkey-check-rdb /usr/sbin/valkey-check-rdb /usr/local/bin/valkey-check-rdb /usr/local/sbin/valkey-check-rdb)],
);
my $MAX_MEMORY_BYTES = 64 * 1024 * 1024;
my $MAX_INFO_BYTES = 32768;
my $MAX_DIAGNOSTIC_INTEGER = 9_000_000_000_000_000;
my $MAX_COMMANDSTAT_ROWS = 60;
my $MAX_METRICS_AGE_SECONDS = 30 * 24 * 60 * 60;
my $FLEET_METRICS_FRESH_SECONDS = 15 * 60;
my $MAX_SECURITY_METRICS_AGE_SECONDS = 26 * 60 * 60;
my $MAX_SECURITY_METRICS_BYTES = 2048;
my $MAX_FLEET_SUMMARY_ACCOUNTS = 10_000;
my $MAX_MAINTENANCE_PAGE_ACCOUNTS = 16;
my $MAX_FLEET_STATE_OUTPUT_BYTES = 262144;
my $MAX_METRICS_HISTORY_SAMPLES = 2160;
my $MAX_METRICS_HISTORY_BYTES = 1048576;
my $MAX_PING_LATENCY_US = 250_000;
my $MAX_BACKUPS_PER_ACCOUNT = 3;
my $MAX_BACKUP_DIRECTORY_ENTRIES = 32;
my $MAX_BACKUP_BYTES = 128 * 1024 * 1024;
my $BACKUP_TIMEOUT_SECONDS = 60;
my $BACKUP_JOURNAL_BYTES = 4096;
my @METRIC_FIELDS = qw(
    commands_per_second connected_clients keyspace_hits keyspace_misses memory_peak_bytes memory_used_bytes uptime_seconds
);
my %METRIC_INFO_FIELDS = (
    memory_used_bytes => 'used_memory',
    memory_peak_bytes => 'used_memory_peak',
    connected_clients => 'connected_clients',
    uptime_seconds => 'uptime_in_seconds',
    commands_per_second => 'instantaneous_ops_per_sec',
    keyspace_hits => 'keyspace_hits',
    keyspace_misses => 'keyspace_misses',
);
my %PRESET_MEMORY_BYTES = (
    wordpress => 48 * 1024 * 1024,
    laravel => 32 * 1024 * 1024,
    magento => 64 * 1024 * 1024,
    session => 32 * 1024 * 1024,
    generic => 64 * 1024 * 1024,
);
my %MAXMEMORY_POLICIES = map { $_ => 1 } qw(
    allkeys-lru allkeys-lfu allkeys-random volatile-lru volatile-lfu volatile-random volatile-ttl noeviction
);

sub new {
    my ($class, %args) = @_;
    return bless {
        etc_root => $args{etc_root} // '/etc/orm-instances',
        data_root => $args{data_root} // '/var/lib/orm-instances',
        policy => $args{policy} // Orm::Broker::BackendPolicy->new(),
        auto_backend_resolver => $args{auto_backend_resolver} // Orm::Broker::AutoBackendResolver->new(),
        provider_policy => $args{provider_policy} // Orm::Broker::ProviderPolicy->new(),
        resolver => $args{resolver},
        quota_lock_path => $args{quota_lock_path}
            // File::Spec->catfile($args{etc_root} // '/etc/orm-instances', '.orm-reseller-quota.lock'),
        expected_owner_uid => defined($args{expected_owner_uid}) ? $args{expected_owner_uid} : 0,
        expected_owner_gid => defined($args{expected_owner_gid}) ? $args{expected_owner_gid} : 0 + $<,
        systemctl => $args{systemctl} // '/usr/bin/systemctl',
        systemd_unit_root => $args{systemd_unit_root} // '/etc/systemd/system',
        systemctl_call => $args{systemctl_call},
        process_uid_check => $args{process_uid_check},
        removed_lstat_call => $args{removed_lstat_call},
        removed_readdir_call => $args{removed_readdir_call},
        systemctl_states_call => $args{systemctl_states_call},
        binary_paths => $args{binary_paths} // \%SERVER_BINARIES,
        binary_probe => $args{binary_probe},
        client_paths => $args{client_paths} // \%CLIENT_BINARIES,
        rdb_check_paths => $args{rdb_check_paths} // \%RDB_CHECK_BINARIES,
        rdb_check => $args{rdb_check},
        backend_version_probe => $args{backend_version_probe},
        restore_audit => $args{restore_audit},
        restore_state_timeout => defined($args{restore_state_timeout}) ? $args{restore_state_timeout} : 20,
        metrics_probe => $args{metrics_probe},
        latency_probe => $args{latency_probe},
        redis_cli_call => $args{redis_cli_call},
        redis_command_call => $args{redis_command_call},
        slowlog_reply_call => $args{slowlog_reply_call},
        config_get => $args{config_get},
        config_set => $args{config_set},
        auth_probe => $args{auth_probe},
        transport_auth_probe => $args{transport_auth_probe},
        auth_audit => $args{auth_audit},
        account_operation_audit => $args{account_operation_audit},
        backup_create => $args{backup_create},
        backup_rate_ledger => $args{backup_rate_ledger} // Orm::Broker::BackupRateLedger->new(),
        backup_admission_call => $args{backup_admission_call} // sub {
            require Orm::Broker::Server;
            return Orm::Broker::Server::_acquire_maintenance_admission(
                '/var/cpanel/orm/updates/maintenance.lock',
                '/var/cpanel/orm/updates/maintenance.json', 0, 0
            );
        },
        backup_fault => $args{backup_fault},
        fleet_backup_admissions => {},
        atomic_write_call => $args{atomic_write_call},
        atomic_commit => $args{atomic_commit},
    }, $class;
}

sub dispatch {
    my ($self, $operation, $account, $preset, $settings, $backup_id, $metrics_range) = @_;
    return _failure('not_authorized') if ref($account) ne 'HASH';
    return _failure('invalid_request') if !_valid_account($account);

    return $self->status($account) if $operation eq 'instance.status';
    return $self->auth_status($account) if $operation eq 'instance.auth.status';
    return $self->rotate_auth($account) if $operation eq 'instance.auth.rotate';
    return $self->disable_auth($account) if $operation eq 'instance.auth.disable';
    return $self->metrics($account) if $operation eq 'instance.metrics';
    return $self->metrics_history($account, $metrics_range) if $operation eq 'metrics.history';
    return $self->provider_exposure() if $operation eq 'provider.exposure';
    return $self->provider_backend_status() if $operation eq 'provider.backend.status';
    return $self->provider_branding() if $operation eq 'provider.branding';
    return $self->cache_install_policy($account) if $operation eq 'provider.cache.install.allowed';
    return $self->backups($account) if $operation eq 'backup.list';
    return $self->create_backup($account) if $operation eq 'backup.create';
    return $self->restore_backup($account, $backup_id) if $operation eq 'backup.restore';
    return $self->configure($account, $settings) if $operation eq 'instance.configure';
    return $self->provision($account, defined($preset) ? $preset : 'generic') if $operation eq 'instance.provision';
    return $self->start($account) if $operation eq 'instance.start';
    return $self->stop($account) if $operation eq 'instance.stop';
    return $self->restart($account) if $operation eq 'instance.restart';
    return _failure('invalid_request');
}

sub cache_install_policy {
    my ($self, $account) = @_;
    my $decision = eval { $self->{provider_policy}->cache_install_decision($account) };
    return _failure('provider_policy_unavailable') if ref($decision) ne 'HASH'
        || !defined($decision->{allowed}) || ref($decision->{allowed});
    return { allowed => $decision->{allowed} ? JSON::PP::true : JSON::PP::false,
        success => JSON::PP::true, version => 1 };
}

sub provider_exposure {
    my ($self) = @_;
    my $exposure = $self->{provider_policy}->exposure_mode();
    return _failure('provider_policy_unavailable') if !defined($exposure);
    return { exposure => $exposure, success => JSON::PP::true, version => 1 };
}

# Read-only setup guidance. Provisioning independently rechecks policy and
# binaries under its operation lock. Auto mode has no reviewed host row yet.
sub provider_backend_status {
    my ($self) = @_;
    my $mode = $self->{policy}->can('selected_mode')
        ? $self->{policy}->selected_mode() : $self->{policy}->selected_backend();
    return { mode => 'unconfigured', state => 'policy_required', success => JSON::PP::true, version => 1 }
        if !defined($mode) || $mode !~ /\A(?:redis|valkey|auto)\z/;
    return { mode => 'auto', state => 'auto_unavailable', success => JSON::PP::true, version => 1 }
        if $mode eq 'auto';
    my $ready = $self->_backend_pair_available($mode);
    return { mode => $mode, state => $ready ? 'binaries_available' : 'binaries_missing',
        success => JSON::PP::true, version => 1 };
}

sub provider_branding {
    my ($self) = @_;
    my $branding = $self->{provider_policy}->branding_settings();
    return _failure('provider_policy_unavailable') if ref($branding) ne 'HASH';
    return { branding => $branding, success => JSON::PP::true, version => 1 };
}

sub reseller_summary {
    my ($self) = @_;
    my $rules = $self->{provider_policy}->reseller_rules();
    my $usage = $self->reseller_usage(undef, 1);
    return _failure('provider_policy_unavailable') if ref($rules) ne 'HASH' || ref($usage) ne 'HASH';
    my %owners = map { $_ => 1 } (keys %{$rules}, keys %{$usage});
    return _failure('operation_failed') if scalar(keys %owners) > 1000;
    my @resellers;
    for my $owner (sort keys %owners) {
        return _failure('operation_failed') if $owner !~ /\A[a-zA-Z0-9_-]{1,16}\z/;
        my $rule = $rules->{$owner} // { max_instances => 0, max_memory_mib => 0 };
        my $row = $usage->{$owner} // { instances => 0, active_instances => 0, memory_mib => 0 };
        push @resellers, {
            owner => $owner,
            account_count => 0 + $row->{instances},
            active_instances => 0 + $row->{active_instances},
            memory_mib => 0 + $row->{memory_mib},
            max_instances => 0 + $rule->{max_instances},
            max_memory_mib => 0 + $rule->{max_memory_mib},
        };
    }
    return { resellers => \@resellers, success => JSON::PP::true, version => 1 };
}

sub reseller_usage {
    my ($self, $owner_filter, $include_active) = @_;
    return undef if defined($owner_filter) && (ref($owner_filter)
        || $owner_filter !~ /\A[a-zA-Z0-9_-]{1,16}\z/);
    my $resolver = $self->{resolver};
    return undef if ref($resolver) ne 'HASH' && !eval { $resolver->can('resolve_name') };
    return undef if !$self->_trusted_directory($self->{etc_root});
    opendir(my $root, $self->{etc_root}) or return undef;
    my @names = readdir($root);
    my $closed = closedir($root);
    return undef if !$closed || @names > 10002;

    my %usage;
    $usage{$owner_filter} = { instances => 0, active_instances => 0, memory_mib => 0 }
        if defined($owner_filter);
    for my $name (@names) {
        next if $name eq '.' || $name eq '..';
        if ($name eq '.orm-reseller-quota.lock' || $name eq 'reseller-quota.lock') {
            next;
        }
        return undef if $name !~ /\A[a-zA-Z0-9_-]{1,16}\z/;
        my $directory = File::Spec->catdir($self->{etc_root}, $name);
        my @directory_stat = lstat($directory);
        return undef if !@directory_stat || !S_ISDIR($directory_stat[2])
            || $directory_stat[4] != $self->{expected_owner_uid}
            || ($directory_stat[2] & 0027) != 0;
        my $account = eval { $resolver->resolve_name($name) };
        return undef if ref($account) ne 'HASH' || ($account->{name} // '') ne $name
            || !defined($account->{owner}) || ref($account->{owner})
            || $account->{owner} !~ /\A[a-zA-Z0-9_-]{1,16}\z/;
        next if defined($owner_filter) && $account->{owner} ne $owner_filter;
        my $manifest = $self->_read_manifest($account);
        return undef if ref($manifest) ne 'HASH' || ref($manifest->{settings}) ne 'HASH'
            || !_is_integer($manifest->{settings}->{memory_mib});
        my $row = $usage{$account->{owner}} //= { instances => 0, active_instances => 0, memory_mib => 0 };
        ++$row->{instances};
        $row->{memory_mib} += 0 + $manifest->{settings}->{memory_mib};
        if ($include_active) {
            my ($ok, $state) = $self->_systemctl('is-active', $self->_unit_name($name));
            return undef if !defined($state) || $state !~ /\A(?:active|inactive|failed|activating|deactivating|reloading)\z/;
            ++$row->{active_instances} if $ok && $state eq 'active';
        }
        return undef if scalar(keys %usage) > 1000;
    }
    return \%usage;
}

sub status {
    my ($self, $account) = @_;
    my $manifest = $self->_read_manifest($account);
    if (!-e $self->_manifest_path($account->{name}) && !-l $self->_manifest_path($account->{name})) {
        return _state('not_configured') if !-e $self->_account_config_dir($account->{name})
            && !-l $self->_account_config_dir($account->{name})
            && !-e $self->_account_data_dir($account->{name})
            && !-l $self->_account_data_dir($account->{name});
        return _failure('instance_unavailable');
    }
    return _failure('instance_unavailable') if !$manifest;
    my ($ok, $state) = $self->_systemctl('is-active', $self->_unit_name($account->{name}));
    return _failure('instance_unavailable') if !$ok
        && $state ne 'inactive' && $state ne 'failed'
        && $state ne 'activating' && $state ne 'reloading' && $state ne 'deactivating';
    return _state('running', $manifest) if $state eq 'active';
    return _state('starting', $manifest) if $state eq 'activating' || $state eq 'reloading';
    return _state('stopping', $manifest) if $state eq 'deactivating';
    return _state('failed', $manifest) if $state eq 'failed';
    return _state('stopped', $manifest) if $state eq 'inactive';
    return _failure('instance_unavailable');
}

sub fleet_summary {
    my ($self, $accounts) = @_;
    return undef if ref($accounts) ne 'ARRAY' || @{$accounts} > $MAX_FLEET_SUMMARY_ACCOUNTS;
    my %seen;
    my @managed;
    my %backendCounts = (redis => 0, valkey => 0);
    my %backendMetrics = map { $_ => {
        rate_accounts => 0, rate_missing_accounts => 0, eviction_activity_accounts => 0,
        max_evictions_per_window => 0, max_operations_per_second => 0,
        rate_window_min_seconds => 0, rate_window_max_seconds => 0,
        rate_window_earliest_start_at => 0, rate_window_earliest_end_at => 0, rate_window_latest_end_at => 0,
        auth_rate_accounts => 0, auth_rate_missing_accounts => 0, auth_failure_accounts => 0,
        max_auth_failures_per_window => 0, auth_rate_window_min_seconds => 0,
        auth_rate_window_max_seconds => 0, auth_rate_window_earliest_start_at => 0,
        auth_rate_window_earliest_end_at => 0, auth_rate_window_latest_end_at => 0,
    } } qw(redis valkey);
    my $unconfigured = 0;
    my $unverified = 0;
    for my $account (@{$accounts}) {
        return undef if !_valid_account($account) || $seen{$account->{name}}++;
        my $manifest = $self->_read_manifest($account);
        if (ref($manifest) ne 'HASH') {
            my $manifest_path = $self->_manifest_path($account->{name});
            my $config_dir = $self->_account_config_dir($account->{name});
            my $data_dir = $self->_account_data_dir($account->{name});
            if (!-e $manifest_path && !-l $manifest_path && !-e $config_dir && !-l $config_dir
                && !-e $data_dir && !-l $data_dir) {
                ++$unconfigured;
            } else {
                ++$unverified;
            }
            next;
        }
        push @managed, { account => $account, manifest => $manifest };
        ++$backendCounts{$manifest->{backend}};
    }

    my @names = map { $_->{account}->{name} } @managed;
    my $rawStates = $self->_fleet_systemctl_states(\@names);
    my %states = (running => 0, stopped => 0, starting => 0, stopping => 0, failed => 0, unavailable => 0);
    my %metrics = (
        fresh_accounts => 0, stale_accounts => 0, missing_accounts => 0,
        memory_used_bytes => 0, connected_clients => 0,
        high_memory_accounts => 0, high_client_accounts => 0, low_hit_ratio_accounts => 0,
        alert_accounts => 0, latest_sampled_at => 0, oldest_sampled_at => 0,
        rate_accounts => 0, rate_missing_accounts => 0, eviction_activity_accounts => 0,
        max_evictions_per_window => 0, max_operations_per_second => 0,
        rate_window_min_seconds => 0, rate_window_max_seconds => 0,
        rate_window_earliest_start_at => 0, rate_window_earliest_end_at => 0, rate_window_latest_end_at => 0,
        auth_rate_accounts => 0, auth_rate_missing_accounts => 0, auth_failure_accounts => 0,
        max_auth_failures_per_window => 0, auth_rate_window_min_seconds => 0,
        auth_rate_window_max_seconds => 0, auth_rate_window_earliest_start_at => 0,
        auth_rate_window_earliest_end_at => 0, auth_rate_window_latest_end_at => 0,
    );
    my $stateUnavailable = 0;
    my $now = time;
    for my $item (@managed) {
        my $account = $item->{account};
        my $backendMetrics = $backendMetrics{$item->{manifest}->{backend}};
        my $raw = ref($rawStates) eq 'HASH' ? $rawStates->{$account->{name}} : undef;
        my $state = defined($raw) ? _normalize_fleet_state($raw) : 'unavailable';
        ++$stateUnavailable if $state eq 'unavailable';
        ++$states{$state};

        my $securitySample = $self->_read_security_metrics_snapshot($account);
        if (ref($securitySample) eq 'HASH' && $securitySample->{available} == 1
            && defined($securitySample->{window_seconds})
            && $securitySample->{sampled_at} <= $now
            && $securitySample->{sampled_at} >= $now - $MAX_SECURITY_METRICS_AGE_SECONDS) {
            my $operationsPerSecond = int($securitySample->{total_commands_processed_delta}
                / $securitySample->{window_seconds});
            for my $target (\%metrics, $backendMetrics) {
                ++$target->{rate_accounts};
                ++$target->{eviction_activity_accounts} if $securitySample->{evicted_keys_delta} > 0;
                $target->{max_evictions_per_window} = $securitySample->{evicted_keys_delta}
                    if $securitySample->{evicted_keys_delta} > $target->{max_evictions_per_window};
                $target->{max_operations_per_second} = $operationsPerSecond
                    if $operationsPerSecond > $target->{max_operations_per_second};
                $target->{rate_window_min_seconds} = $securitySample->{window_seconds}
                    if !$target->{rate_window_min_seconds}
                        || $securitySample->{window_seconds} < $target->{rate_window_min_seconds};
                $target->{rate_window_max_seconds} = $securitySample->{window_seconds}
                    if $securitySample->{window_seconds} > $target->{rate_window_max_seconds};
                $target->{rate_window_earliest_start_at} = $securitySample->{window_start_at}
                    if !$target->{rate_window_earliest_start_at}
                        || $securitySample->{window_start_at} < $target->{rate_window_earliest_start_at};
                $target->{rate_window_latest_end_at} = $securitySample->{sampled_at}
                    if $securitySample->{sampled_at} > $target->{rate_window_latest_end_at};
                $target->{rate_window_earliest_end_at} = $securitySample->{sampled_at}
                    if !$target->{rate_window_earliest_end_at} || $securitySample->{sampled_at} < $target->{rate_window_earliest_end_at};
            }
        }
        if (ref($securitySample) eq 'HASH' && $securitySample->{auth_available} == 1
            && defined($securitySample->{auth_window_seconds})
            && $securitySample->{sampled_at} <= $now
            && $securitySample->{sampled_at} >= $now - $MAX_SECURITY_METRICS_AGE_SECONDS) {
            for my $target (\%metrics, $backendMetrics) {
                ++$target->{auth_rate_accounts};
                ++$target->{auth_failure_accounts} if $securitySample->{auth_failures_delta} > 0;
                $target->{max_auth_failures_per_window} = $securitySample->{auth_failures_delta}
                    if $securitySample->{auth_failures_delta} > $target->{max_auth_failures_per_window};
                $target->{auth_rate_window_min_seconds} = $securitySample->{auth_window_seconds}
                    if !$target->{auth_rate_window_min_seconds}
                        || $securitySample->{auth_window_seconds} < $target->{auth_rate_window_min_seconds};
                $target->{auth_rate_window_max_seconds} = $securitySample->{auth_window_seconds}
                    if $securitySample->{auth_window_seconds} > $target->{auth_rate_window_max_seconds};
                $target->{auth_rate_window_earliest_start_at} = $securitySample->{auth_window_start_at}
                    if !$target->{auth_rate_window_earliest_start_at}
                        || $securitySample->{auth_window_start_at} < $target->{auth_rate_window_earliest_start_at};
                $target->{auth_rate_window_latest_end_at} = $securitySample->{sampled_at}
                    if $securitySample->{sampled_at} > $target->{auth_rate_window_latest_end_at};
                $target->{auth_rate_window_earliest_end_at} = $securitySample->{sampled_at}
                    if !$target->{auth_rate_window_earliest_end_at} || $securitySample->{sampled_at} < $target->{auth_rate_window_earliest_end_at};
            }
        }

        my $sample = $self->_read_metrics_snapshot($account);
        if (ref($sample) ne 'HASH') {
            ++$metrics{missing_accounts};
            next;
        }
        if ($sample->{sampled_at} > $now || $sample->{sampled_at} < $now - $FLEET_METRICS_FRESH_SECONDS) {
            ++$metrics{stale_accounts};
            next;
        }
        ++$metrics{fresh_accounts};
        $metrics{memory_used_bytes} += $sample->{memory_used_bytes};
        $metrics{connected_clients} += $sample->{connected_clients};
        $metrics{latest_sampled_at} = $sample->{sampled_at}
            if $sample->{sampled_at} > $metrics{latest_sampled_at};
        $metrics{oldest_sampled_at} = $sample->{sampled_at}
            if !$metrics{oldest_sampled_at} || $sample->{sampled_at} < $metrics{oldest_sampled_at};
        my $settings = $item->{manifest}->{settings};
        my $highMemory = ref($settings) eq 'HASH' && $settings->{memory_mib} > 0
            && $sample->{memory_used_bytes} >= $settings->{memory_mib} * 1024 * 1024 * 0.85;
        my $highClients = ref($settings) eq 'HASH' && $settings->{maxclients} > 0
            && $sample->{connected_clients} >= $settings->{maxclients} * 0.85;
        my $lookups = $sample->{keyspace_hits} + $sample->{keyspace_misses};
        my $lowHitRatio = $lookups >= 100 && $sample->{keyspace_hits} / $lookups < 0.5;
        ++$metrics{high_memory_accounts} if $highMemory;
        ++$metrics{high_client_accounts} if $highClients;
        ++$metrics{low_hit_ratio_accounts} if $lowHitRatio;
        ++$metrics{alert_accounts} if $highMemory || $highClients || $lowHitRatio;

    }
    $metrics{rate_missing_accounts} = scalar(@managed) - $metrics{rate_accounts};
    $metrics{auth_rate_missing_accounts} = scalar(@managed) - $metrics{auth_rate_accounts};
    for my $backend (qw(redis valkey)) {
        $backendMetrics{$backend}->{rate_missing_accounts} = $backendCounts{$backend}
            - $backendMetrics{$backend}->{rate_accounts};
        $backendMetrics{$backend}->{auth_rate_missing_accounts} = $backendCounts{$backend}
            - $backendMetrics{$backend}->{auth_rate_accounts};
    }
    my $partial = $unverified > 0 || $stateUnavailable > 0
        || $metrics{stale_accounts} > 0 || $metrics{missing_accounts} > 0
        || $metrics{rate_missing_accounts} > 0 || $metrics{auth_rate_missing_accounts} > 0;
    return {
        account_count => scalar(@{$accounts}),
        managed_count => scalar(@managed),
        backend_counts => \%backendCounts,
        backend_metrics => \%backendMetrics,
        unconfigured_count => $unconfigured,
        unverified_count => $unverified,
        state_counts => \%states,
        metrics => \%metrics,
        partial => $partial ? JSON::PP::true : JSON::PP::false,
        success => JSON::PP::true,
        version => 1,
    };
}

sub fleet_usage {
    my ($self, $account) = @_;
    return _unknown_fleet_usage() if !_valid_account($account);

    # This endpoint reads only the root-owned metrics snapshot. In particular,
    # it must never call metrics(), which would probe Redis/Valkey per row.
    my $manifest = $self->_read_manifest($account);
    return _unknown_fleet_usage() if ref($manifest) ne 'HASH'
        || ref($manifest->{settings}) ne 'HASH'
        || !_is_integer($manifest->{settings}->{memory_mib})
        || $manifest->{settings}->{memory_mib} < 1
        || !_is_integer($manifest->{settings}->{maxclients})
        || $manifest->{settings}->{maxclients} < 1;

    my $configGeneration = $self->_config_generation($account, $manifest);
    my $usage = {
        connected_clients => undef,
        client_limit => 0 + $manifest->{settings}->{maxclients},
        memory_limit_bytes => 0 + $manifest->{settings}->{memory_mib} * 1024 * 1024,
        memory_used_bytes => undef,
        sampled_at => undef,
        state => 'unknown',
    };
    my $sample = $self->_read_metrics_snapshot($account);
    return $usage if ref($sample) ne 'HASH';

    my $now = time;
    # _read_metrics_snapshot permits a small clock skew for other consumers;
    # fleet rows stay unknown for future-dated samples.
    return $usage if $sample->{sampled_at} > $now;

    $usage->{keyspace_hits} = 0 + $sample->{keyspace_hits};
    $usage->{keyspace_misses} = 0 + $sample->{keyspace_misses};
    $usage->{connected_clients} = 0 + $sample->{connected_clients};
    $usage->{memory_used_bytes} = 0 + $sample->{memory_used_bytes};
    $usage->{sampled_at} = 0 + $sample->{sampled_at};
    $usage->{state} = $sample->{sampled_at} >= $now - $FLEET_METRICS_FRESH_SECONDS
        ? 'fresh' : 'stale';
    my $processGeneration = $self->_process_generation($account);
    my $configGenerationAfter = $self->_config_generation($account, $manifest);
    $usage->{generation} = defined($configGeneration) && defined($configGenerationAfter)
        && defined($processGeneration) && defined($sample->{config_generation})
        && defined($sample->{process_generation})
        ? ($configGeneration eq $configGenerationAfter
            && $configGeneration eq $sample->{config_generation}
            && $processGeneration eq $sample->{process_generation} ? 'verified' : 'changed')
        : 'unknown';
    return $usage;
}

# A fleet page reads trusted manifests, one batched service state, and protected
# snapshots. It does not open a Redis socket or change a service, even when a
# stored sample has expired.
sub maintenance_rows {
    my ($self, $accounts) = @_;
    return undef if ref($accounts) ne 'ARRAY' || @{$accounts} > $MAX_MAINTENANCE_PAGE_ACCOUNTS;
    my (%seen, @prepared, @names);
    for my $account (@{$accounts}) {
        return undef if !_valid_account($account) || $seen{$account->{name}}++;
        my $manifest = $self->_read_maintenance_manifest($account);
        push @prepared, { account => $account, manifest => $manifest };
        push @names, $account->{name} if ref($manifest) eq 'HASH';
    }
    my $raw_states = @names ? $self->_fleet_systemctl_states(\@names) : {};
    my $now = time;
    my @rows;
    for my $item (@prepared) {
        my $name = $item->{account}->{name};
        my $manifest = $item->{manifest};
        if (ref($manifest) ne 'HASH') {
            push @rows, { username => $name, backend => 'unknown', state => 'unavailable',
                metrics_coverage => 'unknown', finding => 'manifest_unavailable' };
            next;
        }
        my $raw = ref($raw_states) eq 'HASH' ? $raw_states->{$name} : undef;
        my $state = defined($raw) ? _normalize_fleet_state($raw) : 'unavailable';
        my $coverage = 'unknown';
        if ($state eq 'running') {
            my $sample = $self->_read_metrics_snapshot($item->{account}, 1);
            if (ref($sample) eq 'HASH' && $sample->{sampled_at} <= $now) {
                $coverage = $sample->{sampled_at} >= $now - $FLEET_METRICS_FRESH_SECONDS
                    ? 'fresh' : 'stale';
            }
        }
        my $finding = $state eq 'unavailable' ? 'service_unavailable'
            : $state eq 'failed' ? 'service_failed'
            : $state eq 'stopped' ? 'service_stopped'
            : $state eq 'starting' || $state eq 'stopping' ? 'service_transitioning'
            : $coverage eq 'stale' ? 'metrics_stale'
            : $coverage eq 'unknown' ? 'metrics_unavailable' : 'service_running';
        push @rows, { username => $name, backend => $manifest->{backend}, state => $state,
            metrics_coverage => $coverage, finding => $finding };
    }
    return \@rows;
}

# Validate the root-owned manifest without opening redis.conf, which may contain
# AUTH material. Return only the backend needed by the fixed maintenance row.
sub _read_maintenance_manifest {
    my ($self, $account) = @_;
    return undef if !$self->_trusted_directory($self->{etc_root});
    my $directory = $self->_account_config_dir($account->{name});
    my @dir_stat = lstat($directory);
    return undef if !@dir_stat || !S_ISDIR($dir_stat[2])
        || $dir_stat[4] != $self->{expected_owner_uid}
        || $dir_stat[5] != $account->{gid} || ($dir_stat[2] & 0027) != 0;
    my $path = $self->_manifest_path($account->{name});
    return undef if !sysopen(my $handle, $path, O_RDONLY | O_NOFOLLOW);
    my @stat = stat($handle);
    if (!@stat || !S_ISREG($stat[2]) || $stat[4] != $self->{expected_owner_uid}
        || $stat[5] != $account->{gid} || $stat[3] != 1
        || ($stat[2] & 0037) != 0 || $stat[7] > 4096) {
        close($handle);
        return undef;
    }
    my $json = '';
    my $read = read($handle, $json, 4097);
    my $closed = close($handle);
    return undef if !defined($read) || !$closed || length($json) > 4096;
    my $manifest = eval { JSON::PP->new->decode($json) };
    return undef if !validate_instance_manifest(
        $manifest, $account->{name}, $account->{uid}, $account->{gid},
        $self->{etc_root}, $self->{data_root}
    );
    return { backend => $manifest->{backend} };
}

sub _unknown_fleet_usage {
    return {
        connected_clients => undef,
        client_limit => undef,
        memory_limit_bytes => undef,
        memory_used_bytes => undef,
        sampled_at => undef,
        state => 'unknown',
    };
}

sub _fleet_systemctl_states {
    my ($self, $names) = @_;
    return {} if ref($names) ne 'ARRAY' || @{$names} > $MAX_FLEET_SUMMARY_ACCOUNTS;
    return {} if !@{$names};
    if (ref($self->{systemctl_states_call}) eq 'CODE') {
        my $states = eval { $self->{systemctl_states_call}->([@{$names}]) };
        return undef if ref($states) ne 'HASH';
        my %expected = map { $_ => 1 } @{$names};
        for my $name (keys %{$states}) {
            return undef if !$expected{$name} || !defined($states->{$name}) || ref($states->{$name})
                || $states->{$name} !~ /\A(?:active|inactive|activating|reloading|deactivating|failed)\z/;
        }
        return $states;
    }
    return undef if $self->{systemctl} ne '/usr/bin/systemctl'
        || grep { !defined($_) || ref($_) || $_ !~ /\A[a-zA-Z0-9_-]{1,16}\z/ } @{$names};
    my @units = map { $self->_unit_name($_) } @{$names};
    my ($output, $completed) = ('', 0);
    my $opened = eval {
        local $SIG{ALRM} = sub { die "fleet state timeout\n" };
        alarm(5);
        if (open(my $pipe, '-|', $self->{systemctl}, '--no-pager', 'is-active', @units)) {
            my $valid = 1;
            while (1) {
                my $chunk = '';
                my $read = read($pipe, $chunk, 8192);
                if (!defined($read)) {
                    $valid = 0;
                    last;
                }
                last if $read == 0;
                $output .= $chunk;
                if (length($output) > $MAX_FLEET_STATE_OUTPUT_BYTES) {
                    $valid = 0;
                    last;
                }
            }
            $completed = $valid;
            close($pipe); # is-active returns non-zero when any requested unit is inactive.
        }
        alarm(0);
        1;
    };
    alarm(0);
    return undef if !$opened || !$completed;
    my @states = split(/\r?\n/, $output, -1);
    pop @states if @states && $states[-1] eq '';
    return undef if @states != @{$names};
    return undef if grep { $_ !~ /\A(?:active|inactive|activating|reloading|deactivating|failed)\z/ } @states;
    my %result;
    @result{@{$names}} = @states;
    return \%result;
}

sub _normalize_fleet_state {
    my ($raw) = @_;
    return 'running' if $raw eq 'active';
    return 'stopped' if $raw eq 'inactive';
    return 'starting' if $raw eq 'activating' || $raw eq 'reloading';
    return 'stopping' if $raw eq 'deactivating';
    return 'failed' if $raw eq 'failed';
    return 'unavailable';
}

sub auth_status {
    my ($self, $account) = @_;
    my $manifest = $self->_read_manifest($account);
    return _failure('not_configured') if !$manifest;
    my ($auth_valid, $auth_secret) = $self->_read_auth_secret($account, $manifest);
    return _failure('configuration_unavailable') if !$auth_valid;
    return {
        auth_configured => defined($auth_secret) ? JSON::PP::true : JSON::PP::false,
        success => JSON::PP::true,
        version => 1,
    };
}

# A root-only WHM inspection. Saved configuration and live observations are
# deliberately separate: a valid redis.conf does not prove a running process
# still uses those settings, and neither result proves host firewall policy.
sub transport_status {
    my ($self, $account) = @_;
    return _failure('invalid_request') if !_valid_account($account);
    $account = $self->_current_configure_account($account);
    return _failure('account_unavailable') if !defined($account);
    my $status = $self->status($account);
    return _failure('instance_unavailable') if ref($status) ne 'HASH' || !$status->{success};
    return _failure('not_configured') if defined($status->{state}) && !ref($status->{state})
        && $status->{state} eq 'not_configured';
    return _failure('instance_unavailable') if !defined($status->{state}) || ref($status->{state})
        || $status->{state} !~ /\A(?:running|stopped|starting|stopping|failed)\z/;
    my $manifest = $self->_read_manifest($account);
    return _failure('instance_unavailable') if ref($manifest) ne 'HASH';
    my ($auth_valid, $secret) = $self->_read_auth_secret($account, $manifest);
    return _failure('configuration_unavailable') if !$auth_valid;
    my $saved_auth = defined($secret) ? 'enabled' : 'disabled';
    my $config_generation = $self->_config_generation($account, $manifest);
    return _failure('configuration_unavailable') if !defined($config_generation);
    my $sampled_at = time;
    my %unknown = (socket => 'unknown', plaintext_port => 'unknown', tls_port => 'unknown', auth => 'unknown');
    my %live = %unknown;
    my $process_generation = $status->{state} eq 'running' ? $self->_process_generation($account) : undef;
    my $socket_id;
    if (defined($process_generation)) {
        my ($posture, $identity) = $self->_transport_socket_observation($account, $manifest->{socket});
        if ($posture eq 'verified') {
            $socket_id = $identity;
            %live = (%unknown, $self->_transport_runtime($account, $manifest, $socket_id));
        } elsif ($posture eq 'unexpected') {
            $live{socket} = 'unexpected';
        }
    }
    $account = $self->_current_configure_account($account);
    return _failure('account_unavailable') if !defined($account);
    my $after = $self->status($account);
    return _failure('instance_unavailable') if ref($after) ne 'HASH' || !$after->{success}
        || !defined($after->{state}) || ref($after->{state})
        || $after->{state} !~ /\A(?:running|stopped|starting|stopping|failed)\z/;
    my $current_manifest = $self->_read_manifest($account);
    return _failure('instance_unavailable') if ref($current_manifest) ne 'HASH';
    my ($current_auth_valid, $current_secret) = $self->_read_auth_secret($account, $current_manifest);
    return _failure('configuration_unavailable') if !$current_auth_valid;
    return _failure('instance_unavailable') if JSON::PP->new->canonical(1)->encode($manifest)
        ne JSON::PP->new->canonical(1)->encode($current_manifest)
        || defined($secret) != defined($current_secret)
        || (defined($secret) && $secret ne $current_secret);
    return _failure('instance_unavailable')
        if ($self->_config_generation($account, $current_manifest) // '') ne $config_generation;
    %live = %unknown if $after->{state} ne 'running' || !defined($process_generation)
        || ($self->_process_generation($account) // '') ne $process_generation
        || (defined($socket_id) && !$self->_same_transport_socket($account, $manifest->{socket}, $socket_id));
    $status = $after;
    return {
        backend => $manifest->{backend},
        config_auth => $saved_auth,
        config_socket => 'private_unix',
        config_plaintext_port => 'disabled',
        live_auth => $live{auth},
        live_socket => $live{socket},
        live_plaintext_port => $live{plaintext_port},
        live_tls_port => $live{tls_port},
        sampled_at => $sampled_at,
        service_state => $status->{state},
        success => JSON::PP::true, version => 1,
    };
}

# Root WHM inspection of configuration and bounded keyspace counts. This never
# reads key names, values, or persistence files, or infers write durability.
sub persistence_status {
    my ($self, $account) = @_;
    return _failure('invalid_request') if !_valid_account($account);
    my $lock = $self->_acquire_instance_lock($account);
    return _failure('operation_in_progress') if !defined($lock);
    my $result = $self->_persistence_status_locked($account);
    close($lock);
    return $result;
}

sub _persistence_status_locked {
    my ($self, $account) = @_;
    my $current = $self->_current_configure_account($account);
    return _failure('account_unavailable') if !defined($current);
    my $before = $self->status($current);
    return _failure('instance_unavailable') if ref($before) ne 'HASH' || !$before->{success};
    return _failure('not_configured') if ($before->{state} // '') eq 'not_configured';
    return _failure('instance_unavailable') if ($before->{state} // '') !~ /\A(?:running|stopped|failed)\z/;
    my $manifest = $self->_read_manifest($current);
    return _failure('instance_unavailable') if ref($manifest) ne 'HASH';
    my $saved_databases = _manifest_database_count($manifest);
    return _failure('instance_unavailable') if !_is_integer($saved_databases)
        || $saved_databases < 1 || $saved_databases > 16;
    my $config_generation = $self->_config_generation($current, $manifest);
    return _failure('instance_unavailable') if !defined($config_generation);

    my %live = (databases => 'unknown', scheduled_rdb => 'unknown', aof => 'unknown');
    my $highest_populated;
    my $process_generation = $before->{state} eq 'running' ? $self->_process_generation($current) : undef;
    if (defined($process_generation)
        && $self->_transport_socket_posture($current, $manifest->{socket}) eq 'verified') {
        my $runtime = $self->_persistence_runtime_config($manifest->{backend}, $manifest->{socket});
        if (defined($runtime)) {
            $live{databases} = $runtime->{databases} == $saved_databases ? 'matched' : 'changed';
            $live{scheduled_rdb} = $runtime->{scheduled_rdb} ? 'changed' : 'matched';
            $live{aof} = $runtime->{aof} ? 'changed' : 'matched';
            if ($live{databases} eq 'matched') {
                my $info = $self->_run_redis_cli($manifest->{backend}, $manifest->{socket}, 'INFO', 'keyspace');
                $highest_populated = _persistence_highest_database($info, $saved_databases);
            }
        }
    }
    my $after_account = $self->_current_configure_account($current);
    return _failure('account_unavailable') if !defined($after_account);
    my $after = $self->status($after_account);
    return _failure('instance_unavailable') if ref($after) ne 'HASH' || !$after->{success}
        || ($after->{state} // '') !~ /\A(?:running|stopped|failed)\z/;
    my $after_manifest = $self->_read_manifest($after_account);
    return _failure('instance_unavailable') if ref($after_manifest) ne 'HASH'
        || JSON::PP->new->canonical(1)->encode($manifest)
            ne JSON::PP->new->canonical(1)->encode($after_manifest);
    my $after_config_generation = $self->_config_generation($after_account, $after_manifest);
    return _failure('instance_unavailable') if !defined($after_config_generation)
        || $config_generation ne $after_config_generation;
    if ($before->{state} ne 'running' || $after->{state} ne 'running'
        || !defined($process_generation)
        || ($self->_process_generation($after_account) // '') ne $process_generation) {
        %live = (databases => 'unknown', scheduled_rdb => 'unknown', aof => 'unknown');
        $highest_populated = undef;
    }
    my $policy = eval { $self->{provider_policy}->effective_for($after_account) };
    my %policy_evidence;
    if (ref($policy) eq 'HASH' && _is_integer($policy->{max_databases})
        && $policy->{max_databases} >= 1 && $policy->{max_databases} <= 16
        && defined($policy->{mode}) && !ref($policy->{mode})
        && $policy->{mode} =~ /\A(?:report-only|warn|enforce)\z/) {
        %policy_evidence = (policy_max_databases => 0 + $policy->{max_databases}, policy_mode => $policy->{mode});
    }
    return {
        %policy_evidence,
        (defined($highest_populated) ? (highest_populated_database => $highest_populated) : ()),
        backend => $manifest->{backend},
        live_aof => $live{aof}, live_databases => $live{databases},
        live_scheduled_rdb => $live{scheduled_rdb},
        sampled_at => time, saved_databases => 0 + $saved_databases,
        service_state => $after->{state}, success => JSON::PP::true, version => 1,
    };
}

# INFO keyspace contains counts only. Reject an unrecognized or incomplete section
# instead of interpreting it as an empty database. This is a point-in-time hint.
sub _persistence_highest_database {
    my ($info, $count) = @_;
    return undef if !defined($info) || ref($info) || length($info) > 4096
        || !_is_integer($count) || $count < 1 || $count > 16
        || $info !~ /\A# Keyspace\r?\n/ || $info !~ /\n\z/;
    my @lines = split(/\r?\n/, $info, -1);
    shift @lines;
    pop @lines;
    my %seen;
    my $highest = -1;
    for my $line (@lines) {
        next if $line eq '';
        return undef if $line !~ /\Adb(0|[1-9][0-9]?):keys=([0-9]{1,16}),expires=([0-9]{1,16}),avg_ttl=[0-9]{1,16}\z/;
        my ($database, $keys, $expires) = (0 + $1, 0 + $2, 0 + $3);
        return undef if $database >= $count || $seen{$database}++ || !$keys || $expires > $keys;
        $highest = $database if $keys > 0 && $database > $highest;
    }
    return $highest;
}

# Each fixed CONFIG GET pattern works with Redis 6.2 and Valkey. The caller
# separately summarizes INFO keyspace; raw output and key/value data stay private.
sub _persistence_runtime_config {
    my ($self, $backend, $socket) = @_;
    return undef if !defined($backend) || $backend !~ /\A(?:redis|valkey)\z/
        || !defined($socket) || ref($socket)
        || $socket !~ m{\A\Q$self->{data_root}\E/[a-zA-Z0-9_-]{1,16}/redis\.sock\z};
    my %values;
    for my $parameter (qw(databases save appendonly)) {
        my $output = $self->_run_redis_cli($backend, $socket, 'CONFIG', 'GET', $parameter);
        return undef if !defined($output);
        my @lines = split(/\r?\n/, $output, -1);
        pop @lines if @lines && $lines[-1] eq '';
        return undef if @lines != 2 || $lines[0] ne $parameter;
        $values{$parameter} = $lines[1];
    }
    return undef if ($values{databases} // '') !~ /\A[1-9][0-9]{0,5}\z/
        || ($values{save} // '') !~ /\A[0-9 ]{0,255}\z/
        || ($values{save} ne '' && $values{save} !~ /\A[0-9]+(?: [0-9]+)+\z/)
        || ($values{appendonly} // '') !~ /\A(?:yes|no)\z/;
    return {
        databases => 0 + $values{databases},
        scheduled_rdb => $values{save} ne '' ? 1 : 0,
        aof => $values{appendonly} eq 'yes' ? 1 : 0,
    };
}

# Probe each option separately for Redis 6 compatibility. Check the socket
# again before each new connection, including the unauthenticated PING.
sub _transport_runtime {
    my ($self, $account, $manifest, $identity) = @_;
    my ($backend, $path) = @{$manifest}{qw(backend socket)};
    my %live = (socket => 'unknown');
    for my $parameter (qw(port tls-port)) {
        return () if !$self->_same_transport_socket($account, $path, $identity);
        my $reply = $self->_run_redis_cli($backend, $path, 'CONFIG', 'GET', $parameter);
        my $field = $parameter eq 'port' ? 'plaintext_port' : 'tls_port';
        $live{$field} = 'unknown';
        next if !defined($reply) || $reply !~ /\A\Q$parameter\E\r?\n(0|[1-9][0-9]{0,4})\r?\n\z/ || $1 > 65535;
        $live{$field} = $1 eq '0' ? 'disabled' : 'unexpected';
    }
    return () if !$self->_same_transport_socket($account, $path, $identity);
    my $socket = $self->_run_redis_cli($backend, $path, 'CONFIG', 'GET', 'unixsocket');
    if (defined($socket) && $socket =~ /\Aunixsocket\r?\n([^\r\n]{1,255})\r?\n\z/) {
        $live{socket} = $1 eq $path ? 'configured' : 'unexpected';
    }
    return () if !$self->_same_transport_socket($account, $path, $identity);
    $live{auth} = $self->_transport_unauthenticated_ping($path);
    $live{socket} = 'responding' if $live{socket} eq 'configured' && $live{auth} ne 'unknown';
    return %live;
}

sub _same_transport_socket {
    my ($self, $account, $socket, $expected) = @_;
    my (undef, $identity) = $self->_transport_socket_observation($account, $socket);
    return defined($identity) && $identity eq $expected;
}

sub _transport_socket_posture {
    my ($posture) = _transport_socket_observation(@_);
    return $posture;
}

sub _transport_socket_observation {
    my ($self, $account, $socket) = @_;
    return ('unknown', undef) if !_valid_account($account) || !defined($socket) || ref($socket)
        || $socket ne File::Spec->catfile($self->_account_data_dir($account->{name}), 'redis.sock');
    my @stat = lstat($socket);
    return ('unknown', undef) if !@stat;
    return ('unexpected', undef) if !S_ISSOCK($stat[2]) || $stat[4] != $account->{uid}
        || $stat[5] != $account->{gid} || ($stat[2] & 0777) != 0700;
    return ('verified', join(':', @stat[0, 1]));
}

sub _transport_unauthenticated_ping {
    my ($self, $socket) = @_;
    if (ref($self->{transport_auth_probe}) eq 'CODE') {
        my $mode = eval { $self->{transport_auth_probe}->($socket) };
        return defined($mode) && !ref($mode) && $mode =~ /\A(?:enabled|disabled)\z/
            ? $mode : 'unknown';
    }
    return 'unknown' if !defined($socket) || ref($socket)
        || $socket !~ m{\A\Q$self->{data_root}\E/[a-zA-Z0-9_-]{1,16}/redis\.sock\z};
    my ($client, $reply, $mode) = (undef, '', 'unknown');
    eval {
        local $SIG{ALRM} = sub { die "transport probe timeout\n" };
        local $SIG{PIPE} = 'IGNORE';
        alarm(2);
        $client = IO::Socket::UNIX->new(Type => SOCK_STREAM, Peer => $socket);
        die "transport socket unavailable\n" if !$client;
        binmode($client);
        $client->autoflush(1);
        die "transport ping write failed\n" if !print {$client} _redis_resp_command('PING');
        while (length($reply) < 128 && $reply !~ /\r\n\z/) {
            my $read = sysread($client, my $byte, 1);
            die "transport reply unavailable\n" if !defined($read) || $read != 1;
            $reply .= $byte;
        }
        $mode = 'disabled' if $reply eq "+PONG\r\n";
        $mode = 'enabled' if $reply =~ /\A-NOAUTH(?: [^\r\n]{0,96})?\r\n\z/;
        alarm(0);
    };
    alarm(0);
    close($client) if $client;
    return $mode;
}

sub rotate_auth {
    my ($self, $account, $actor_uid) = @_;
    $actor_uid = $account->{uid} if !defined($actor_uid);
    my $lock = $self->_acquire_instance_lock($account);
    my $response;
    if (!defined($lock)) {
        $response = _failure('operation_in_progress');
    } else {
        $response = $self->_rotate_auth_locked($account);
    }
    $self->_auth_audit($account, $response, 'auth.rotate', $actor_uid);
    close($lock) if defined($lock);
    return $response;
}

sub disable_auth {
    my ($self, $account) = @_;
    my $lock = $self->_acquire_instance_lock($account);
    my $response;
    if (!defined($lock)) {
        $response = _failure('operation_in_progress');
    } else {
        $response = $self->_disable_auth_locked($account);
    }
    $self->_auth_audit($account, $response, 'auth.disable');
    close($lock) if defined($lock);
    return $response;
}

sub _disable_auth_locked {
    my ($self, $account) = @_;
    my $manifest = $self->_read_manifest($account);
    return _failure('not_configured') if !$manifest;
    my ($active, $state) = $self->_systemctl('is-active', $self->_unit_name($account->{name}));
    return _failure('instance_unavailable') if !$active && $state ne 'inactive' && $state ne 'failed';
    return _failure('not_running') if !$active || $state ne 'active';

    my ($auth_valid, $previous_secret) = $self->_read_auth_secret($account, $manifest);
    return _failure('configuration_unavailable') if !$auth_valid;
    return { auth_configured => JSON::PP::false, success => JSON::PP::true, version => 1 }
        if !defined($previous_secret);
    my $old_config = _redis_config($manifest->{data}, $manifest->{socket}, $manifest->{settings}, $previous_secret, _manifest_database_count($manifest));
    my $new_config = _redis_config($manifest->{data}, $manifest->{socket}, $manifest->{settings}, undef, _manifest_database_count($manifest));
    return _failure('configuration_unavailable') if !defined($old_config) || !defined($new_config);

    my $temporary = $self->_stage_atomic_write(
        $manifest->{config}, $new_config, 0640, $self->{expected_owner_uid}, $account->{gid}
    );
    return _failure('configuration_storage_unavailable') if !defined($temporary);
    return _failure('configuration_storage_unavailable')
        if !$self->_commit_atomic_write($temporary, $manifest->{config});

    my $unit = $self->_unit_name($account->{name});
    my ($restarted) = $self->_systemctl('restart', '--no-block', $unit);
    my $new_ready = $restarted
        && $self->_wait_for_unit_state($unit, 'active', $self->{restore_state_timeout})
        && $self->_wait_for_auth_probe($manifest->{backend}, $manifest->{socket}, $self->{restore_state_timeout});
    if (!$new_ready) {
        my $config_restored = $self->_atomic_write(
            $manifest->{config}, $old_config, 0640, $self->{expected_owner_uid}, $account->{gid}
        );
        return _failure('auth_recovery_required') if !$config_restored;
        my ($rollback_started) = $self->_systemctl('restart', '--no-block', $unit);
        my $rolled_back = $rollback_started
            && $self->_wait_for_unit_state($unit, 'active', $self->{restore_state_timeout})
            && $self->_wait_for_auth_probe($manifest->{backend}, $manifest->{socket}, $self->{restore_state_timeout});
        return _failure($rolled_back ? 'auth_disable_failed' : 'auth_recovery_required');
    }

    return { auth_configured => JSON::PP::false, success => JSON::PP::true, version => 1 };
}

sub _auth_audit {
    my ($self, $account, $response, $action, $actor_uid) = @_;
    $actor_uid = $account->{uid} if !defined($actor_uid) || ref($actor_uid) || $actor_uid !~ /\A[0-9]{1,10}\z/;
    $action = $action eq 'auth.disable' ? 'auth.disable' : 'auth.rotate';
    my $outcome = ref($response) eq 'HASH' && $response->{success}
        ? 'success' : ref($response) eq 'HASH' ? ($response->{error} // 'failed') : 'failed';
    $outcome = 'failed' if $outcome !~ /\A[a-z_]{1,40}\z/;
    my $state = $outcome eq 'success' || $outcome eq 'auth_rotation_failed' || $outcome eq 'auth_disable_failed'
        ? 'running' : 'unavailable';
    if (ref($self->{auth_audit}) eq 'CODE') {
        eval { $self->{auth_audit}->($actor_uid, $account->{name}, $action, $outcome, $state) };
        return;
    }
    eval {
        openlog('orm-broker', 'pid', 'authpriv');
        syslog(LOG_NOTICE, 'account_auth actor_uid=%s account=%s action=%s result=%s state=%s',
            $actor_uid, $account->{name}, $action, $outcome, $state)
            or die "syslog write failed";
        closelog();
    };
    eval { closelog(); };
}

sub audit_account_operation {
    my ($self, $actor_uid, $account, $operation, $response) = @_;
    my %actions = map { $_ => 1 } qw(
        instance.provision instance.configure instance.start instance.stop instance.restart backup.create
    );
    return 0 if ref($account) ne 'HASH' || !_valid_account($account)
        || !defined($actor_uid) || ref($actor_uid) || $actor_uid !~ /\A[0-9]{1,10}\z/
        || $actor_uid != $account->{uid} || !defined($operation) || !$actions{$operation};

    my $result = ref($response) eq 'HASH' && $response->{success} ? 'success' : 'failure';
    my $state = ref($response) eq 'HASH' && defined($response->{state}) && !ref($response->{state})
        && $response->{state} =~ /\A(?:running|stopped|starting|stopping|failed|unavailable|not_configured)\z/
        ? $response->{state} : undef;
    if (!defined($state)) {
        my $status = eval { $self->status($account) };
        $state = ref($status) eq 'HASH' && defined($status->{state}) && !ref($status->{state})
            && $status->{state} =~ /\A(?:running|stopped|starting|stopping|failed|unavailable|not_configured)\z/
            ? $status->{state} : 'unavailable';
    }
    if (ref($self->{account_operation_audit}) eq 'CODE') {
        my $logged = eval {
            $self->{account_operation_audit}->($actor_uid, $account->{name}, $operation, $result, $state)
        };
        return $logged ? 1 : 0;
    }
    my $logged = eval {
        openlog('orm-broker', 'pid', 'authpriv');
        syslog(LOG_NOTICE, 'account_operation actor_uid=%s account=%s action=%s result=%s state=%s',
            $actor_uid, $account->{name}, $operation, $result, $state)
            or die "syslog write failed";
        closelog();
        1;
    };
    eval { closelog(); };
    return $logged ? 1 : 0;
}

sub _rotate_auth_locked {
    my ($self, $account) = @_;
    my $manifest = $self->_read_manifest($account);
    return _failure('not_configured') if !$manifest;
    my ($active, $state) = $self->_systemctl('is-active', $self->_unit_name($account->{name}));
    return _failure('instance_unavailable') if !$active && $state ne 'inactive' && $state ne 'failed';
    return _failure('not_running') if !$active || $state ne 'active';

    my ($auth_valid, $previous_secret) = $self->_read_auth_secret($account, $manifest);
    return _failure('configuration_unavailable') if !$auth_valid;
    my $secret = _generate_auth_secret();
    return _failure('auth_generation_failed') if !defined($secret);
    my $old_config = _redis_config($manifest->{data}, $manifest->{socket}, $manifest->{settings}, $previous_secret, _manifest_database_count($manifest));
    my $new_config = _redis_config($manifest->{data}, $manifest->{socket}, $manifest->{settings}, $secret, _manifest_database_count($manifest));
    return _failure('configuration_unavailable') if !defined($old_config) || !defined($new_config);

    my $temporary = $self->_stage_atomic_write(
        $manifest->{config}, $new_config, 0640, $self->{expected_owner_uid}, $account->{gid}
    );
    return _failure('configuration_storage_unavailable') if !defined($temporary);
    return _failure('configuration_storage_unavailable')
        if !$self->_commit_atomic_write($temporary, $manifest->{config});

    my $unit = $self->_unit_name($account->{name});
    my ($restarted) = $self->_systemctl('restart', '--no-block', $unit);
    my $new_ready = $restarted
        && $self->_wait_for_unit_state($unit, 'active', $self->{restore_state_timeout})
        && $self->_wait_for_auth_probe($manifest->{backend}, $manifest->{socket}, $self->{restore_state_timeout});
    if (!$new_ready) {
        my $config_restored = $self->_atomic_write(
            $manifest->{config}, $old_config, 0640, $self->{expected_owner_uid}, $account->{gid}
        );
        return _failure('auth_recovery_required') if !$config_restored;
        my ($rollback_started) = $self->_systemctl('restart', '--no-block', $unit);
        my $rolled_back = $rollback_started
            && $self->_wait_for_unit_state($unit, 'active', $self->{restore_state_timeout})
            && $self->_wait_for_auth_probe($manifest->{backend}, $manifest->{socket}, $self->{restore_state_timeout});
        return _failure($rolled_back ? 'auth_rotation_failed' : 'auth_recovery_required');
    }

    return {
        auth_configured => JSON::PP::true,
        secret => $secret,
        success => JSON::PP::true,
        version => 1,
    };
}

sub _auth_probe {
    my ($self, $backend, $socket) = @_;
    if (ref($self->{auth_probe}) eq 'CODE') {
        return eval { $self->{auth_probe}->($backend, $socket) } ? 1 : 0;
    }
    my $pong = $self->_run_redis_cli($backend, $socket, 'PING');
    return defined($pong) && $pong eq "PONG\n" ? 1 : 0;
}

sub _wait_for_auth_probe {
    my ($self, $backend, $socket, $timeout) = @_;
    return 0 if !defined($timeout) || ref($timeout) || $timeout !~ /\A[0-9]+\z/;
    my $deadline = time + $timeout;
    while (1) {
        return 1 if $self->_auth_probe($backend, $socket);
        return 0 if time >= $deadline;
        select(undef, undef, undef, 0.1);
    }
}

sub backend {
    my ($self, $account) = @_;
    return undef if !_valid_account($account);
    my $manifest = $self->_read_manifest($account);
    return undef if ref($manifest) ne 'HASH' || ($manifest->{backend} // '') !~ /\A(?:redis|valkey)\z/;
    return $manifest->{backend};
}

sub read_diagnostics {
    my ($self, $account) = @_;
    return _failure('invalid_request') if !_valid_account($account);
    my $status = $self->status($account);
    return $status if ref($status) ne 'HASH' || !$status->{success};
    return _failure('not_configured') if $status->{state} eq 'not_configured';
    return _failure('not_running') if $status->{state} ne 'running';

    my $manifest = $self->_read_manifest($account);
    return _failure('diagnostics_unavailable') if ref($manifest) ne 'HASH'
        || ($manifest->{backend} // '') !~ /\A(?:redis|valkey)\z/;

    my $backend = $manifest->{backend};
    my $socket = $manifest->{socket};
    my $version_field = $backend eq 'valkey' ? 'valkey_version' : 'redis_version';
    my $ping = $self->_run_redis_cli($backend, $socket, 'PING');
    return _failure('diagnostics_unavailable') if !defined($ping) || $ping ne "PONG\n";

    my $server = _parse_info_fields(
        $self->_run_redis_cli($backend, $socket, 'INFO', 'server'),
        { $version_field => 'version', uptime_in_seconds => 'integer' },
    );
    my $memory = _parse_info_fields(
        $self->_run_redis_cli($backend, $socket, 'INFO', 'memory'),
        { used_memory => 'integer', used_memory_peak => 'integer', maxmemory => 'integer' },
    );
    my $clients = _parse_info_fields(
        $self->_run_redis_cli($backend, $socket, 'INFO', 'clients'),
        { connected_clients => 'integer', blocked_clients => 'integer', maxclients => 'integer' },
    );
    my $stats = _parse_info_fields(
        $self->_run_redis_cli($backend, $socket, 'INFO', 'stats'),
        {
            instantaneous_ops_per_sec => 'integer', keyspace_hits => 'integer', keyspace_misses => 'integer',
            expired_keys => 'integer', evicted_keys => 'integer',
        },
    );
    my $database_size = $self->_run_redis_cli($backend, $socket, 'DBSIZE');
    return _failure('diagnostics_unavailable') if ref($server) ne 'HASH' || ref($memory) ne 'HASH'
        || ref($clients) ne 'HASH' || ref($stats) ne 'HASH'
        || !defined($database_size) || $database_size !~ /\A(?:0|[1-9][0-9]{0,15})\n\z/
        || substr($database_size, 0, -1) > $MAX_DIAGNOSTIC_INTEGER;
    my $keys = 0 + substr($database_size, 0, -1);
    my $diagnostics = {
        backend => $backend,
        blocked_clients => $clients->{blocked_clients},
        commands_per_second => $stats->{instantaneous_ops_per_sec},
        connected_clients => $clients->{connected_clients},
        database_keys => $keys,
        evicted_keys => $stats->{evicted_keys},
        expired_keys => $stats->{expired_keys},
        keyspace_hits => $stats->{keyspace_hits},
        keyspace_misses => $stats->{keyspace_misses},
        maxclients => $clients->{maxclients},
        maxmemory_bytes => $memory->{maxmemory},
        memory_peak_bytes => $memory->{used_memory_peak},
        memory_used_bytes => $memory->{used_memory},
        server_version => $server->{$version_field},
        uptime_seconds => $server->{uptime_in_seconds},
    };
    return _failure('diagnostics_unavailable')
        if $diagnostics->{memory_peak_bytes} < $diagnostics->{memory_used_bytes}
        || $diagnostics->{connected_clients} > $diagnostics->{maxclients}
        || $diagnostics->{maxclients} < 1 || $diagnostics->{maxclients} > 100000;
    return {
        diagnostics => $diagnostics,
        state => 'running',
        success => JSON::PP::true,
        version => 1,
    };
}

sub read_diagnostic_command {
    my ($self, $account, $command_class) = @_;
    return _failure('invalid_request') if !_valid_account($account)
        || !defined($command_class) || ref($command_class)
        || $command_class !~ /\A(?:ping|info_server|info_memory|info_clients|info_stats|info_commandstats|slowlog|dbsize)\z/;
    my $status = $self->status($account);
    return $status if ref($status) ne 'HASH' || !$status->{success};
    return _failure('not_configured') if $status->{state} eq 'not_configured';
    return _failure('not_running') if $status->{state} ne 'running';

    my $manifest = $self->_read_manifest($account);
    return _failure('diagnostics_unavailable') if ref($manifest) ne 'HASH'
        || ($manifest->{backend} // '') !~ /\A(?:redis|valkey)\z/;
    my $backend = $manifest->{backend};
    my $socket = $manifest->{socket};
    my $version_field = $backend eq 'valkey' ? 'valkey_version' : 'redis_version';
    my ($result, @command);
    if ($command_class eq 'ping') {
        @command = ('PING');
        my $response = $self->_run_redis_cli($backend, $socket, @command);
        return _failure('diagnostics_unavailable') if !defined($response) || $response ne "PONG\n";
        $result = { response => 'PONG' };
    } elsif ($command_class eq 'dbsize') {
        @command = ('DBSIZE');
        my $response = $self->_run_redis_cli($backend, $socket, @command);
        return _failure('diagnostics_unavailable') if !defined($response)
            || $response !~ /\A(?:0|[1-9][0-9]{0,15})\n\z/
            || substr($response, 0, -1) > $MAX_DIAGNOSTIC_INTEGER;
        $result = { database_keys => 0 + substr($response, 0, -1) };
    } elsif ($command_class eq 'info_commandstats') {
        my $commandstats = _parse_commandstats($self->_run_redis_cli($backend, $socket, 'INFO', 'commandstats'));
        return _failure('diagnostics_unavailable') if ref($commandstats) ne 'HASH';
        $result = $commandstats;
    } elsif ($command_class eq 'slowlog') {
        my $slowlog = $self->_read_slowlog($backend, $socket);
        return _failure('diagnostics_unavailable') if ref($slowlog) ne 'HASH';
        $result = $slowlog;
    } else {
        my %sections = (
            info_server => ['server', { $version_field => 'version', uptime_in_seconds => 'integer' }],
            info_memory => ['memory', { used_memory => 'integer', used_memory_peak => 'integer', maxmemory => 'integer' }],
            info_clients => ['clients', { connected_clients => 'integer', blocked_clients => 'integer', maxclients => 'integer' }],
            info_stats => ['stats', {
                instantaneous_ops_per_sec => 'integer', keyspace_hits => 'integer', keyspace_misses => 'integer',
                expired_keys => 'integer', evicted_keys => 'integer',
            }],
        );
        my $section = $sections{$command_class};
        @command = ('INFO', $section->[0]);
        my $fields = _parse_info_fields($self->_run_redis_cli($backend, $socket, @command), $section->[1]);
        return _failure('diagnostics_unavailable') if ref($fields) ne 'HASH';
        if ($command_class eq 'info_server') {
            return _failure('diagnostics_unavailable') if !defined($fields->{$version_field});
            $result = { server_version => $fields->{$version_field}, uptime_seconds => $fields->{uptime_in_seconds} };
        } elsif ($command_class eq 'info_memory') {
            $result = {
                maxmemory_bytes => $fields->{maxmemory},
                memory_peak_bytes => $fields->{used_memory_peak},
                memory_used_bytes => $fields->{used_memory},
            };
        } elsif ($command_class eq 'info_clients') {
            $result = {
                blocked_clients => $fields->{blocked_clients},
                connected_clients => $fields->{connected_clients},
                maxclients => $fields->{maxclients},
            };
        } else {
            $result = {
                commands_per_second => $fields->{instantaneous_ops_per_sec},
                evicted_keys => $fields->{evicted_keys},
                expired_keys => $fields->{expired_keys},
                keyspace_hits => $fields->{keyspace_hits},
                keyspace_misses => $fields->{keyspace_misses},
            };
        }
    }

    return {
        command_class => $command_class,
        result => $result,
        state => 'running',
        success => JSON::PP::true,
        version => 1,
    };
}

sub execute_command {
    my ($self, $account, $arguments) = @_;
    return _failure('invalid_request') if !_valid_account($account) || ref($arguments) ne 'ARRAY'
        || !@{$arguments} || @{$arguments} > 64;
    my $total_bytes = 0;
    for my $argument (@{$arguments}) {
        return _failure('invalid_request') if !defined($argument) || ref($argument) || length($argument) > 4096;
        $total_bytes += length($argument);
        return _failure('invalid_request') if $total_bytes > 8192;
    }
    return _failure('invalid_request') if $arguments->[0] !~ /\A[A-Za-z][A-Za-z0-9_.:-]{0,63}\z/;

    my $status = $self->status($account);
    return $status if ref($status) ne 'HASH' || !$status->{success};
    return _failure('not_configured') if $status->{state} eq 'not_configured';
    return _failure('not_running') if $status->{state} ne 'running';

    my $manifest = $self->_read_manifest($account);
    return _failure('command_unavailable') if ref($manifest) ne 'HASH'
        || ($manifest->{backend} // '') !~ /\A(?:redis|valkey)\z/;
    my $output = $self->_run_redis_command($manifest->{backend}, $manifest->{socket}, @{$arguments});
    return _failure('command_unavailable') if !defined($output) || ref($output) || length($output) > 65536;

    return {
        output_base64 => encode_base64($output, ''),
        state => 'running',
        success => JSON::PP::true,
        version => 1,
    };
}

sub recovery_health_check {
    my ($self, $account) = @_;
    return _failure('invalid_request') if !_valid_account($account);
    my $manifest = $self->_read_manifest($account);
    return _failure('instance_unavailable') if ref($manifest) ne 'HASH'
        || ($manifest->{backend} // '') !~ /\A(?:redis|valkey)\z/;
    my $response = _run_redis_cli($self, $manifest->{backend}, $manifest->{socket}, 'PING');
    return _failure('health_probe_failed') if !defined($response) || $response ne "PONG\n";
    return { success => JSON::PP::true, version => 1 };
}

sub provision {
    my ($self, $account, $preset) = @_;
    $preset = 'generic' if !defined($preset);
    return _failure('invalid_request') if ref($preset) || !exists($PRESET_MEMORY_BYTES{$preset});
    return _failure('storage_unavailable') if !$self->_trusted_directory($self->{etc_root})
        || !$self->_trusted_directory($self->{data_root});
    my $quota_lock = $self->_acquire_reseller_quota_lock();
    return _failure('provider_policy_unavailable') if !defined($quota_lock);
    my $response = eval { $self->_provision_locked($account, $preset) };
    my $closed = close($quota_lock);
    return _failure('provider_policy_unavailable') if !$closed;
    return ref($response) eq 'HASH' ? $response : _failure('operation_failed');
}

sub auto_provision {
    my ($self, $account) = @_;
    return _failure('invalid_request') if !_valid_account($account);
    my $enabled = eval { $self->{provider_policy}->auto_provision_enabled($account) };
    return _failure('provider_policy_unavailable') if !defined($enabled);
    if (!$enabled) {
        return {
            outcome => 'disabled',
            state => 'not_configured',
            success => JSON::PP::true,
            version => 1,
        };
    }

    my $current = eval { $self->status($account) };
    return _failure('instance_unavailable') if ref($current) ne 'HASH'
        || !$current->{success} || !defined($current->{state});
    if ($current->{state} ne 'not_configured') {
        return _failure('instance_unavailable')
            if $current->{state} !~ /\A(?:stopped|starting|running|stopping|failed)\z/;
        return {
            outcome => 'already_present',
            state => $current->{state},
            success => JSON::PP::true,
            version => 1,
        };
    }

    my $created = eval { $self->provision($account, 'generic') };
    return _failure('operation_failed') if ref($created) ne 'HASH';
    if (!$created->{success}) {
        return {
            error => defined($created->{error}) && !ref($created->{error})
                && $created->{error} =~ /\A(?:account_unavailable|provider_policy_denied|provider_policy_unavailable|backend_policy_required|backend_unavailable|backend_auto_(?:unsupported|unknown|missing|incomplete|ambiguous)|storage_unavailable|service_failed)\z/
                ? $created->{error} : 'operation_failed',
            outcome => 'failed',
            success => JSON::PP::false,
            version => 1,
        };
    }
    return {
        outcome => 'provisioned',
        state => defined($created->{state}) && $created->{state} =~ /\A(?:starting|running)\z/
            ? $created->{state} : 'unavailable',
        success => JSON::PP::true,
        version => 1,
    };
}

sub remove_removed_account {
    my ($self, $username) = @_;
    return _failure('invalid_request') if !defined($username) || ref($username)
        || $username !~ /\A[a-zA-Z0-9_-]{1,16}\z/;
    return _failure('storage_unavailable') if !$self->_trusted_directory($self->{etc_root})
        || !$self->_trusted_directory($self->{data_root});

    my $quota_lock = $self->_acquire_reseller_quota_lock();
    return _failure('provider_policy_unavailable') if !defined($quota_lock);
    my $response = eval { $self->_remove_removed_account_locked($username) };
    my $closed = close($quota_lock);
    return _failure('provider_policy_unavailable') if !$closed;
    return ref($response) eq 'HASH' ? $response : _failure('operation_failed');
}

sub _remove_removed_account_locked {
    my ($self, $username) = @_;
    my $resolver = $self->{resolver};
    return _failure('manifest_unavailable') if !defined($resolver)
        || !eval { $resolver->can('username_in_use') && $resolver->can('uid_in_use') && $resolver->can('gid_in_use') };

    my $username_in_use = eval { $resolver->username_in_use($username) };
    return _failure('manifest_unavailable') if !defined($username_in_use);
    return _failure('account_still_present') if $username_in_use;

    my $manifest = $self->_read_removed_account_manifest($username);
    my $has_config = -e $self->_account_config_dir($username) || -l $self->_account_config_dir($username);
    my $has_data = -e $self->_account_data_dir($username) || -l $self->_account_data_dir($username);
    my $backup_dir = File::Spec->catdir($self->{data_root}, '.orm-backups', $username);
    my $has_backups = -e $backup_dir || -l $backup_dir;
    my $has_artifacts = $has_config || $has_data || $has_backups;

    if ($manifest) {
        my $uid_in_use = eval { $resolver->uid_in_use($manifest->{uid}) };
        return _failure('identity_reused') if !defined($uid_in_use) || $uid_in_use;
        my $gid_in_use = eval { $resolver->gid_in_use($manifest->{gid}) };
        return _failure('identity_reused') if !defined($gid_in_use) || $gid_in_use;
    }

    my $instance_lock;
    if ($manifest) {
        $instance_lock = $self->_acquire_removed_account_lock($username, $manifest->{gid});
        return _failure('operation_in_progress') if !defined($instance_lock);
    }

    # cPanel may create a new account with the same name while cleanup is
    # waiting for the shared ORM quota lock. Recheck both identities before
    # touching any unit or path.
    $username_in_use = eval { $resolver->username_in_use($username) };
    if (!defined($username_in_use) || $username_in_use) {
        close($instance_lock) if defined($instance_lock);
        return _failure(defined($username_in_use) ? 'account_still_present' : 'manifest_unavailable');
    }
    if ($manifest) {
        my $uid_in_use = eval { $resolver->uid_in_use($manifest->{uid}) };
        if (!defined($uid_in_use) || $uid_in_use) {
            close($instance_lock) if defined($instance_lock);
            return _failure(defined($uid_in_use) ? 'identity_reused' : 'manifest_unavailable');
        }
        my $gid_in_use = eval { $resolver->gid_in_use($manifest->{gid}) };
        if (!defined($gid_in_use) || $gid_in_use) {
            close($instance_lock) if defined($instance_lock);
            return _failure(defined($gid_in_use) ? 'identity_reused' : 'manifest_unavailable');
        }
    }

    if (!$self->_stop_removed_account_units($username)) {
        my $private = 1;
        if ($has_config && !$self->_secure_removed_account_directory(
            $self->_account_config_dir($username), $manifest ? $manifest->{gid} : undef, 1,
        )) { $private = 0; }
        if ($has_data && !$self->_secure_removed_account_directory(
            $self->_account_data_dir($username), $manifest ? $manifest->{gid} : undef, 0,
            $manifest ? $manifest->{uid} : undef,
        )) { $private = 0; }
        if ($has_backups && !$self->_secure_removed_backup_directory(
            $username, $manifest ? $manifest->{gid} : undef,
        )) { $private = 0; }
        close($instance_lock) if defined($instance_lock);
        return _failure($private ? 'service_unavailable' : 'storage_unavailable');
    }

    if (!$manifest) {
        if ($has_artifacts) {
            $self->_secure_removed_account_directory($self->_account_config_dir($username), undef, 1)
                if $has_config;
            $self->_secure_removed_account_directory($self->_account_data_dir($username), undef, 0)
                if $has_data;
            $self->_secure_removed_backup_directory($username, undef) if $has_backups;
            return _failure('manifest_unavailable');
        }
        return { outcome => 'not_managed', success => JSON::PP::true, version => 1 };
    }

    # The config tree is root-controlled. Lock it away from a reused account GID
    # before removing files, so any incomplete cleanup remains private to root.
    if (!$self->_secure_removed_account_directory($self->_account_config_dir($username), $manifest->{gid}, 1)) {
        close($instance_lock);
        return _failure('storage_unavailable');
    }
    if (!$self->_secure_removed_account_directory($self->_account_data_dir($username), $manifest->{gid}, 0, $manifest->{uid})
        || !$self->_secure_removed_backup_directory($username, $manifest->{gid})) {
        close($instance_lock);
        return _failure('storage_unavailable');
    }

    my $has_process = $self->_uid_has_process($manifest->{uid});
    if (!defined($has_process) || $has_process) {
        close($instance_lock);
        return _failure('service_unavailable');
    }

    my $backups_removed = $self->_remove_removed_backup_files($username, $manifest->{uid}, $manifest->{gid});
    if (!$backups_removed) {
        close($instance_lock);
        return _failure('storage_unavailable');
    }
    my $data_removed = $self->_remove_removed_data_files($username, $manifest->{uid}, $manifest->{gid});
    if (!$data_removed) {
        close($instance_lock);
        return _failure('storage_unavailable');
    }

    my $config_removed = $self->_remove_removed_config_files($username, $manifest->{gid}, $instance_lock);

    close($instance_lock);
    return _failure('storage_unavailable') if !$config_removed;
    return { outcome => 'removed', success => JSON::PP::true, version => 1 };
}

sub _provision_locked {
    my ($self, $account, $preset) = @_;
    # The account may have disappeared or been rebound while we waited for the
    # reseller quota lock. Use only a freshly resolved account for policy checks.
    my $locked_account = $self->_current_configure_account($account);
    return _failure('account_unavailable') if !defined($locked_account);
    $account = $locked_account;

    return _failure('instance_exists') if -e $self->_manifest_path($account->{name})
        || -l $self->_manifest_path($account->{name})
        || -e $self->_account_config_dir($account->{name})
        || -l $self->_account_config_dir($account->{name})
        || -e $self->_account_data_dir($account->{name})
        || -l $self->_account_data_dir($account->{name});

    my $mode = $self->{policy}->can('selected_mode')
        ? $self->{policy}->selected_mode() : $self->{policy}->selected_backend();
    return _failure('backend_policy_required') if !defined($mode);
    my $backend = $mode;
    my $resolution;
    if ($mode eq 'auto') {
        # Re-read trusted host evidence after the quota lock, immediately before
        # the new manifest and data tree are created. No existing manifest is
        # rewritten by a policy change.
        $resolution = eval { $self->{auto_backend_resolver}->resolve() };
        my $status = ref($resolution) eq 'HASH' ? ($resolution->{status} // '') : '';
        return _failure('backend_auto_' . $status)
            if $status =~ /\A(?:unsupported|unknown|missing|incomplete|ambiguous)\z/;
        return _failure('backend_auto_unknown') if $status ne 'ready'
            || ($resolution->{backend} // '') !~ /\A(?:redis|valkey)\z/;
        $backend = $resolution->{backend};
    }
    return _failure('backend_policy_required') if $backend !~ /\A(?:redis|valkey)\z/;
    return _failure('backend_unavailable') if !$self->_backend_pair_available($backend, $resolution);
    my $settings = _preset_settings($preset);
    my $provider_decision = $self->{provider_policy}->provision_decision(
        $account,
        $settings->{memory_mib},
        sub {
            my ($owner) = @_;
            my $usage = $self->reseller_usage($owner, 0);
            return undef if ref($usage) ne 'HASH' || ref($usage->{$owner}) ne 'HASH';
            return {
                instances => $usage->{$owner}->{instances},
                memory_mib => $usage->{$owner}->{memory_mib},
            };
        },
    );
    return _failure('provider_policy_unavailable') if ref($provider_decision) ne 'HASH';
    return _failure('provider_policy_denied') if !$provider_decision->{allowed};
    $settings->{memory_mib} = $provider_decision->{provision_memory_mib};
    $settings->{maxclients} = $provider_decision->{provision_max_clients};
    $settings->{maxmemory_policy} = $provider_decision->{instance_defaults}->{maxmemory_policy};
    my $memory_bytes = $settings->{memory_mib} * 1024 * 1024;
    return _failure('invalid_request') if $memory_bytes > $MAX_MEMORY_BYTES;
    my $provisioned_defaults = {
        backup_retention => 0 + $provider_decision->{backup_retention},
        databases => 0 + $provider_decision->{provision_databases},
        metrics_history_retention_days => 0 + $provider_decision->{instance_defaults}->{metrics_history_retention_days},
    };

    # Quota evaluation can take time. Recheck both the selected programs
    # and account identity under the lock before creating either directory.
    return _failure('backend_unavailable') if !$self->_backend_pair_available($backend, $resolution);
    my $current_account = $self->_current_configure_account($account);
    return _failure('account_unavailable') if !defined($current_account);
    $account = $current_account;

    my $config_dir = $self->_account_config_dir($account->{name});
    my $data_dir = $self->_account_data_dir($account->{name});
    my $made_config_dir = mkdir($config_dir, 0750);
    return _failure('storage_unavailable') if !$made_config_dir;
    chmod(0750, $config_dir) or return $self->_rollback_provision($account, $config_dir, $data_dir, 0, 'storage_unavailable');
    chown($self->{expected_owner_uid}, $account->{gid}, $config_dir)
        or return $self->_rollback_provision($account, $config_dir, $data_dir, 0, 'storage_unavailable');

    my $made_data_dir = mkdir($data_dir, 0700);
    return $self->_rollback_provision($account, $config_dir, $data_dir, 0, 'storage_unavailable')
        if !$made_data_dir;
    chmod(0700, $data_dir) or return $self->_rollback_provision($account, $config_dir, $data_dir, 1, 'storage_unavailable');
    chown($account->{uid}, $account->{gid}, $data_dir)
        or return $self->_rollback_provision($account, $config_dir, $data_dir, 1, 'storage_unavailable');

    my $socket = File::Spec->catfile($data_dir, 'redis.sock');
    my $manifest = {
        backend => $backend,
        config => File::Spec->catfile($config_dir, 'redis.conf'),
        data => $data_dir,
        gid => 0 + $account->{gid},
        socket => $socket,
        preset => $preset,
        uid => 0 + $account->{uid},
        provisioned_defaults => $provisioned_defaults,
        version => 3,
    };
    my $manifest_json = JSON::PP->new->canonical(1)->encode($manifest) . "\n";
    my $config = _redis_config($data_dir, $socket, $settings, undef, $provisioned_defaults->{databases});
    if (!$self->_atomic_write(File::Spec->catfile($config_dir, 'redis.conf'), $config, 0640, $self->{expected_owner_uid}, $account->{gid})) {
        return $self->_rollback_provision($account, $config_dir, $data_dir, 1, 'storage_unavailable');
    }
    if (!$self->_atomic_write($self->_manifest_path($account->{name}), $manifest_json, 0640, $self->{expected_owner_uid}, $account->{gid})) {
        return $self->_rollback_provision($account, $config_dir, $data_dir, 1, 'storage_unavailable');
    }

    my $unit = $self->_unit_name($account->{name});
    my ($enabled) = $self->_systemctl('enable', $unit);
    if (!$enabled) {
        return $self->_rollback_provision($account, $config_dir, $data_dir, 1, 'service_failed');
    }
    my ($started) = $self->_systemctl('start', '--no-block', $unit);
    if (!$started) {
        $self->_systemctl('disable', $unit);
        return $self->_rollback_provision($account, $config_dir, $data_dir, 1, 'service_failed');
    }

    my $current = $self->status($account);
    if ($current->{success} && ($current->{state} eq 'running' || $current->{state} eq 'starting')) {
        $current->{policy_warnings} = $provider_decision->{violations}
            if $provider_decision->{mode} eq 'warn' && @{$provider_decision->{violations}};
        return $current;
    }
    $self->_systemctl('stop', '--no-block', $unit);
    $self->_systemctl('disable', $unit);
    return $self->_rollback_provision($account, $config_dir, $data_dir, 1, 'service_failed');
}

sub start {
    my ($self, $account) = @_;
    my $lock = $self->_acquire_instance_lock($account);
    return _failure('operation_in_progress') if !defined($lock);
    my $response = $self->_start_locked($account);
    close($lock);
    return $response;
}

sub recovery_start_if_stopped {
    my ($self, $account) = @_;
    return _failure('invalid_request') if !_valid_account($account);
    my $lock = $self->_acquire_instance_lock($account);
    return _failure('operation_in_progress') if !defined($lock);
    my $before = $self->status($account);
    my $response;
    if (ref($before) ne 'HASH' || !$before->{success}) {
        $response = _failure('instance_unavailable');
    } elsif ($before->{state} eq 'not_configured') {
        $response = _failure('not_configured');
    } elsif ($before->{state} ne 'stopped' && $before->{state} ne 'failed') {
        $response = _failure('repair_not_applicable');
    } else {
        $response = $self->_start_locked($account);
    }
    close($lock);
    return $response;
}

sub recovery_config_scan {
    my ($self, $account) = @_;
    return undef if !_valid_account($account);
    my $manifest = $self->_read_manifest($account, 1, 1);
    return undef if ref($manifest) ne 'HASH';
    my ($active, $state) = $self->_systemctl('is-active', $self->_unit_name($account->{name}));
    my $normalized_state = $active || $state eq 'active' ? 'running'
        : $state eq 'activating' ? 'starting'
        : $state eq 'deactivating' ? 'stopping'
        : $state eq 'failed' ? 'failed'
        : $state eq 'inactive' ? 'stopped' : undef;
    return undef if !defined($normalized_state);
    my $reset_kind = $manifest->{_recovery_config_reset_kind};
    return undef if !$reset_kind && $manifest->{_recovery_config_canonical};
    my $finding = defined($reset_kind) && $reset_kind eq 'missing' ? 'config_missing'
        : defined($reset_kind) && $reset_kind eq 'malformed' ? 'config_malformed' : 'config_drift';
    my $response = {
        finding => $finding,
        state => $normalized_state,
        success => JSON::PP::true,
        version => 1,
    };
    $response->{repair} = $reset_kind ? 'config_reset' : 'config_rebuild'
        if $normalized_state eq 'stopped' || $normalized_state eq 'failed';
    return $response;
}

sub recovery_ownership_scan {
    my ($self, $account) = @_;
    return undef if !_valid_account($account);
    my $tree = $self->_inspect_data_directory_ownership($account);
    return undef if ref($tree) ne 'HASH' || !$tree->{needs_repair};
    my $manifest = $self->_read_manifest($account, 1, 0, 1);
    return undef if ref($manifest) ne 'HASH';
    my (undef, $state) = $self->_systemctl('is-active', $self->_unit_name($account->{name}));
    return undef if !defined($state) || ref($state);
    my $normalized_state = $state eq 'active' ? 'running'
        : $state eq 'activating' ? 'starting'
        : $state eq 'deactivating' ? 'stopping'
        : $state eq 'failed' ? 'failed'
        : $state eq 'inactive' ? 'stopped' : undef;
    return undef if !defined($normalized_state);
    my $response = {
        finding => 'data_directory_ownership',
        state => $normalized_state,
        success => JSON::PP::true,
        version => 1,
    };
    $response->{repair} = 'ownership_fix'
        if $normalized_state eq 'stopped' || $normalized_state eq 'failed';
    return $response;
}

sub recovery_fix_ownership {
    my ($self, $account) = @_;
    return _failure('invalid_request') if !_valid_account($account);
    my $lock = $self->_acquire_instance_lock($account);
    return _failure('operation_in_progress') if !defined($lock);
    my $manifest = $self->_read_manifest($account, 1, 0, 1);
    my $response;
    my $tree = $self->_inspect_data_directory_ownership($account);
    if (ref($manifest) ne 'HASH' || ref($tree) ne 'HASH' || !$tree->{needs_repair}) {
        $response = _failure('repair_not_applicable');
    } else {
        my ($active, $state) = $self->_systemctl('is-active', $self->_unit_name($account->{name}));
        if ($active || !defined($state) || ref($state) || ($state ne 'inactive' && $state ne 'failed')) {
            $response = _failure('repair_not_applicable');
        } else {
            my $directory = $manifest->{data};
            my $verified = $self->_repair_data_directory_ownership($account, $tree)
                && ref($self->_read_manifest($account)) eq 'HASH';
            my (undef, $final_state) = $self->_systemctl('is-active', $self->_unit_name($account->{name}));
            if ($verified && defined($final_state) && !ref($final_state)
                && ($final_state eq 'inactive' || $final_state eq 'failed')) {
                $response = {
                    state => $final_state eq 'failed' ? 'failed' : 'stopped',
                    success => JSON::PP::true,
                    version => 1,
                };
            } else {
                $response = _failure('repair_not_applicable');
            }
        }
    }
    close($lock);
    return $response;
}

sub _inspect_data_directory_ownership {
    my ($self, $account) = @_;
    return undef if !_valid_account($account) || !$self->_trusted_directory($self->{data_root});
    my @root_stat = lstat($self->{data_root});
    my $directory = $self->_account_data_dir($account->{name});
    my @directory_stat = lstat($directory);
    return undef if !@root_stat || !@directory_stat || !S_ISDIR($directory_stat[2])
        || $root_stat[5] != $self->{expected_owner_gid}
        || $directory_stat[0] != $root_stat[0];
    my $root_gid = $root_stat[5];
    my @entries;
    my $needs_repair = 0;
    my $visit;
    $visit = sub {
        my ($path, $is_socket_allowed, $depth) = @_;
        $depth //= 0;
        return 0 if @entries >= 10_000 || $depth > 64;
        my @stat = lstat($path);
        return 0 if !@stat || $stat[0] != $root_stat[0]
            || ($stat[4] != $account->{uid} && $stat[4] != $self->{expected_owner_uid})
            || ($stat[5] != $account->{gid} && $stat[5] != $root_gid);
        my $type = S_ISDIR($stat[2]) ? 'directory'
            : S_ISREG($stat[2]) ? 'file'
            : S_ISSOCK($stat[2]) && $is_socket_allowed ? 'socket' : undef;
        return 0 if !defined($type) || ($type eq 'file' && $stat[3] != 1);
        my $expected_mode = $type eq 'directory' ? 0700 : 0600;
        $needs_repair = 1 if $stat[4] != $account->{uid} || $stat[5] != $account->{gid}
            || ($stat[2] & 07777) != $expected_mode;
        push @entries, { path => $path, device => $stat[0], inode => $stat[1], type => $type };
        if ($type eq 'directory') {
            opendir(my $handle, $path) or return 0;
            my @children;
            while (defined(my $child = readdir($handle))) {
                next if $child eq '.' || $child eq '..';
                if (@entries + @children >= 10_000) {
                    closedir($handle);
                    return 0;
                }
                push @children, $child;
            }
            @children = sort @children;
            my $read_ok = closedir($handle);
            return 0 if !$read_ok;
            for my $child (@children) {
                return 0 if $child eq '' || $child eq '..' || $child =~ m{/};
                my $child_path = File::Spec->catfile($path, $child);
                my $is_socket = $path eq $directory && $child eq 'redis.sock';
                return 0 if !$visit->($child_path, $is_socket, $depth + 1);
            }
        }
        return 1;
    };
    return undef if !$visit->($directory, 0, 0);
    return { entries => \@entries, needs_repair => $needs_repair ? 1 : 0, root_gid => $root_gid };
}

sub _repair_data_directory_ownership {
    my ($self, $account, $tree) = @_;
    return 0 if ref($tree) ne 'HASH' || ref($tree->{entries}) ne 'ARRAY' || !@{$tree->{entries}};
    my $directory = $self->_account_data_dir($account->{name});
    my $root = $tree->{entries}[0];
    return 0 if $root->{path} ne $directory || $root->{type} ne 'directory';
    my @current = lstat($directory);
    return 0 if !@current || $current[0] != $root->{device} || $current[1] != $root->{inode}
        || !chmod(0700, $directory)
        || !chown($self->{expected_owner_uid}, $tree->{root_gid}, $directory)
        || !chmod(0700, $directory);
    for my $entry (@{$tree->{entries}}[1 .. $#{$tree->{entries}}]) {
        my @before = lstat($entry->{path});
        return 0 if !@before || $before[0] != $entry->{device} || $before[1] != $entry->{inode}
            || ($entry->{type} eq 'directory' && !S_ISDIR($before[2]))
            || ($entry->{type} eq 'file' && (!S_ISREG($before[2]) || $before[3] != 1))
            || ($entry->{type} eq 'socket' && !S_ISSOCK($before[2]))
            || !chown($account->{uid}, $account->{gid}, $entry->{path})
            || !chmod($entry->{type} eq 'directory' ? 0700 : 0600, $entry->{path});
        my @after = lstat($entry->{path});
        return 0 if !@after || $after[0] != $entry->{device} || $after[1] != $entry->{inode}
            || $after[4] != $account->{uid} || $after[5] != $account->{gid}
            || ($after[2] & 07777) != ($entry->{type} eq 'directory' ? 0700 : 0600);
    }
    my @root_after = lstat($directory);
    return 0 if !@root_after || $root_after[0] != $root->{device} || $root_after[1] != $root->{inode}
        || !chown($account->{uid}, $account->{gid}, $directory)
        || !chmod(0700, $directory);
    my @verified = lstat($directory);
    return 0 if !@verified || $verified[0] != $root->{device} || $verified[1] != $root->{inode}
        || $verified[4] != $account->{uid} || $verified[5] != $account->{gid}
        || ($verified[2] & 07777) != 0700;
    my $final_tree = $self->_inspect_data_directory_ownership($account);
    return 0 if ref($final_tree) ne 'HASH' || $final_tree->{needs_repair}
        || @{$final_tree->{entries}} != @{$tree->{entries}};
    for my $index (0 .. $#{$tree->{entries}}) {
        my $before = $tree->{entries}[$index];
        my $after = $final_tree->{entries}[$index];
        return 0 if $before->{path} ne $after->{path} || $before->{device} != $after->{device}
            || $before->{inode} != $after->{inode} || $before->{type} ne $after->{type};
    }
    return 1;
}

sub recovery_reset_config {
    my ($self, $account) = @_;
    return _failure('invalid_request') if !_valid_account($account);
    my $lock = $self->_acquire_instance_lock($account);
    return _failure('operation_in_progress') if !defined($lock);
    my $manifest = $self->_read_manifest($account, 1, 1);
    my $response;
    if (ref($manifest) ne 'HASH' || !$manifest->{_recovery_config_reset_kind}) {
        $response = _failure('repair_not_applicable');
    } else {
        my ($active, $state) = $self->_systemctl('is-active', $self->_unit_name($account->{name}));
        if ($active || $state eq 'active' || $state eq 'activating' || $state eq 'deactivating') {
            $response = _failure('repair_not_applicable');
        } elsif ($state ne 'inactive' && $state ne 'failed') {
            $response = _failure('instance_unavailable');
        } else {
            my $secret = _generate_auth_secret();
            my $settings = {
                memory_mib => 8,
                maxmemory_policy => 'allkeys-lru',
                maxclients => 10,
                timeout => 0,
            };
            my $config = defined($secret)
                ? _redis_config($manifest->{data}, $manifest->{socket}, $settings,
                    $secret, _manifest_database_count($manifest))
                : undef;
            my $saved = defined($config) && $self->_atomic_write(
                $manifest->{config}, $config, 0640, $self->{expected_owner_uid}, $account->{gid}
            );
            my $verified = $saved ? $self->_read_manifest($account) : undef;
            my ($auth_valid, $verified_secret) = $verified
                ? $self->_read_auth_secret($account, $verified) : (0, undef);
            if ($verified && $verified->{settings}->{maxclients} == 10
                && $verified->{settings}->{memory_mib} == 8 && defined($secret)
                && $auth_valid && defined($verified_secret) && $verified_secret eq $secret) {
                my ($running, $final_state) = $self->_systemctl('is-active', $self->_unit_name($account->{name}));
                if (!$running && ($final_state eq 'inactive' || $final_state eq 'failed')) {
                    $response = {
                        auth_configured => JSON::PP::true,
                        secret => $secret,
                        state => $final_state eq 'failed' ? 'failed' : 'stopped',
                        success => JSON::PP::true,
                        version => 1,
                    };
                } else {
                    $response = _failure('instance_unavailable');
                }
            } else {
                $response = _failure(defined($secret) ? 'configuration_storage_unavailable' : 'auth_generation_failed');
            }
        }
    }
    close($lock);
    return $response;
}

sub recovery_rebuild_config {
    my ($self, $account) = @_;
    return _failure('invalid_request') if !_valid_account($account);
    my $lock = $self->_acquire_instance_lock($account);
    return _failure('operation_in_progress') if !defined($lock);
    my $manifest = $self->_read_manifest($account, 1);
    my $response;
    if (ref($manifest) ne 'HASH' || $manifest->{_recovery_config_canonical}) {
        $response = _failure('repair_not_applicable');
    } else {
        my ($active, $state) = $self->_systemctl('is-active', $self->_unit_name($account->{name}));
        if ($active || $state eq 'active' || $state eq 'activating' || $state eq 'deactivating') {
            $response = _failure('repair_not_applicable');
        } elsif ($state ne 'inactive' && $state ne 'failed') {
            $response = _failure('instance_unavailable');
        } else {
            my $secret = $manifest->{_recovery_auth_secret};
            my $config = _redis_config($manifest->{data}, $manifest->{socket}, $manifest->{settings},
                $secret, _manifest_database_count($manifest));
            my $saved = defined($config) && $self->_atomic_write(
                $manifest->{config}, $config, 0640, $self->{expected_owner_uid}, $account->{gid}
            );
            my $verified = $saved ? $self->_read_manifest($account) : undef;
            $response = ref($verified) eq 'HASH'
                ? { state => $state eq 'failed' ? 'failed' : 'stopped', success => JSON::PP::true, version => 1 }
                : _failure('configuration_storage_unavailable');
        }
    }
    close($lock);
    return $response;
}

sub _start_locked {
    my ($self, $account) = @_;
    my $manifest = $self->_read_manifest($account);
    return _failure('not_configured') if !$manifest;
    my ($ok) = $self->_systemctl('start', '--no-block', $self->_unit_name($account->{name}));
    return _failure('service_failed') if !$ok;
    my $current = $self->status($account);
    return $current if $current->{success} && ($current->{state} eq 'running' || $current->{state} eq 'starting');
    return _failure('service_failed');
}

sub stop {
    my ($self, $account) = @_;
    my $lock = $self->_acquire_instance_lock($account);
    return _failure('operation_in_progress') if !defined($lock);
    my $response = $self->_stop_locked($account);
    close($lock);
    return $response;
}

sub _stop_locked {
    my ($self, $account) = @_;
    my $manifest = $self->_read_manifest($account);
    return _failure('not_configured') if !$manifest;
    my ($ok) = $self->_systemctl('stop', '--no-block', $self->_unit_name($account->{name}));
    return _failure('service_failed') if !$ok;
    my $current = $self->status($account);
    return $current if $current->{success} && ($current->{state} eq 'stopped' || $current->{state} eq 'stopping');
    return _failure('service_failed');
}

sub restart {
    my ($self, $account) = @_;
    my $lock = $self->_acquire_instance_lock($account);
    return _failure('operation_in_progress') if !defined($lock);
    my $response = $self->_restart_locked($account);
    close($lock);
    return $response;
}

sub _restart_locked {
    my ($self, $account) = @_;
    my $manifest = $self->_read_manifest($account);
    return _failure('not_configured') if !$manifest;
    my $before = $self->status($account);
    return _failure('instance_unavailable') if !$before->{success}
        || ($before->{state} ne 'running' && $before->{state} ne 'starting');
    my ($ok) = $self->_systemctl('restart', '--no-block', $self->_unit_name($account->{name}));
    return _failure('service_failed') if !$ok;
    my $current = $self->status($account);
    return $current if $current->{success} && $current->{state} =~ /\A(?:running|starting|stopping)\z/;
    return _failure('service_failed');
}

sub migration_preflight {
    my ($self, $account) = @_;
    my $manifest = eval { $self->_read_manifest($account) };
    return { readiness => 'blocked', reason => 'not_configured' } if ref($manifest) ne 'HASH';
    return { readiness => 'blocked', reason => 'source_backend_unsupported' }
        if ($manifest->{backend} // '') ne 'redis';

    return { readiness => 'blocked', reason => 'target_unavailable' }
        if !defined($self->_available_binary('valkey'));

    my ($active, $state) = $self->_systemctl('is-active', $self->_unit_name($account->{name}));
    return { readiness => 'blocked', reason => 'service_not_running' }
        if !$active || !defined($state) || $state ne 'active';

    my $source_info = $self->_run_redis_cli('redis', $manifest->{socket}, 'INFO', 'server');
    return { readiness => 'unknown', reason => 'source_state_unavailable' } if !defined($source_info);
    my ($source_version) = $source_info =~ /^redis_version:([0-9]+\.[0-9]+\.[0-9]+)\r?$/m;
    return { readiness => 'unknown', reason => 'source_state_unavailable' } if !defined($source_version);
    return { readiness => 'blocked', reason => 'source_version_unsupported', source_version => $source_version }
        if !_version_in_range($source_version, '6.2.0', '7.2.999');

    my $target_version = $self->_backend_server_version('valkey');
    return { readiness => 'unknown', reason => 'target_version_unavailable', source_version => $source_version }
        if !defined($target_version);
    return {
        readiness => 'blocked', reason => 'target_version_unsupported',
        source_version => $source_version, target_version => $target_version,
    } if !_version_at_least($target_version, '7.2.0');

    my $keyspace = $self->_migration_keyspace('redis', $manifest->{socket});
    return {
        readiness => 'unknown', reason => 'keyspace_unavailable',
        source_version => $source_version, target_version => $target_version,
    } if ref($keyspace) ne 'HASH';

    return {
        readiness => 'ready', reason => 'checks_passed',
        source_version => $source_version, target_version => $target_version,
    };
}

sub migrate_to_valkey {
    my ($self, $account) = @_;
    my $lock = $self->_acquire_instance_lock($account);
    return _failure('operation_in_progress') if !defined($lock);
    my $transaction = {
        backup_lock => undef,
        backup_id => undef,
        backup_directory => undef,
        complete => 0,
        manifest => undef,
        manifest_changed => 0,
        pause_attempted => 0,
        paused => 0,
        service_stopped => 0,
        temporary_paths => [],
    };
    my $response;
    my $completed = eval {
        $response = $self->_migrate_to_valkey_locked($account, $transaction);
        1;
    };
    if (!$completed) {
        my $recovered = eval { $self->_recover_migration_transaction($account, $transaction) } ? 1 : 0;
        $response = _failure($recovered ? 'migration_failed' : 'migration_recovery_required');
        $response->{safety_backup_id} = $transaction->{backup_id}
            if defined($transaction->{backup_id})
            && $transaction->{backup_id} =~ /\Asnapshot-[0-9]{10}-[a-f0-9]{8}[.]rdb\z/;
    } elsif (ref($response) eq 'HASH' && !$response->{success}
        && ($transaction->{paused} || $transaction->{pause_attempted})) {
        my $recovered = eval { $self->_recover_migration_transaction($account, $transaction) } ? 1 : 0;
        if (!$recovered) {
            $response = _failure('migration_recovery_required');
            $response->{safety_backup_id} = $transaction->{backup_id}
                if defined($transaction->{backup_id})
                && $transaction->{backup_id} =~ /\Asnapshot-[0-9]{10}-[a-f0-9]{8}[.]rdb\z/;
        } elsif (($response->{error} // '') eq 'migration_recovery_required'
            || ($response->{error} // '') eq 'migration_rollback_failed') {
            $response = _failure('migration_failed');
            $response->{safety_backup_id} = $transaction->{backup_id}
                if defined($transaction->{backup_id})
                && $transaction->{backup_id} =~ /\Asnapshot-[0-9]{10}-[a-f0-9]{8}[.]rdb\z/;
        }
    }
    for my $path (@{$transaction->{temporary_paths}}) {
        unlink($path) if defined($path) && (-e $path || -l $path);
    }
    if (defined($transaction->{backup_lock})) {
        close($transaction->{backup_lock});
        $transaction->{backup_lock} = undef;
    }
    close($lock);
    return ref($response) eq 'HASH' ? $response : _failure('migration_failed');
}

sub _migrate_to_valkey_locked {
    my ($self, $account, $transaction) = @_;
    my $manifest = $self->_read_manifest($account);
    return _failure('not_configured') if !$manifest;
    $transaction->{manifest} = $manifest;
    return _failure('migration_unsupported') if $manifest->{backend} ne 'redis';
    return _failure('backend_unavailable') if !defined($self->_available_binary('valkey'));

    my ($active, $state) = $self->_systemctl('is-active', $self->_unit_name($account->{name}));
    return _failure('not_running') if !$active || $state ne 'active';

    my $source_info = $self->_run_redis_cli('redis', $manifest->{socket}, 'INFO', 'server');
    my ($source_version) = defined($source_info)
        ? $source_info =~ /^redis_version:([0-9]+\.[0-9]+\.[0-9]+)\r?$/m : ();
    my $target_version = $self->_backend_server_version('valkey');
    return _failure('migration_unsupported') if !defined($source_version)
        || !_version_in_range($source_version, '6.2.0', '7.2.999')
        || !defined($target_version) || !_version_at_least($target_version, '7.2.0');

    my $keyspace = $self->_migration_keyspace('redis', $manifest->{socket});
    return _failure('migration_state_unavailable') if ref($keyspace) ne 'HASH';
    $transaction->{expected_keyspace} = $keyspace;
    my ($backup_directory, $backup_state) = $self->_backup_directory($account, 1);
    return _failure('backup_storage_unavailable') if !$backup_directory || $backup_state ne 'ready';
    my ($backup_lock, $lock_error) = $self->_acquire_backup_lock($backup_directory);
    return _failure($lock_error) if !defined($backup_lock);
    $transaction->{backup_lock} = $backup_lock;
    $transaction->{backup_directory} = $backup_directory;

    my @temporary_paths;
    $transaction->{temporary_paths} = \@temporary_paths;
    my $finish = sub {
        my ($response) = @_;
        unlink($_) for grep { defined($_) && (-e $_ || -l $_) } @temporary_paths;
        @temporary_paths = ();
        if (defined($transaction->{backup_lock})) {
            close($transaction->{backup_lock});
            $transaction->{backup_lock} = undef;
        }
        return $response;
    };
    my $unpause = sub {
        return 1 if !$transaction->{paused} && !$transaction->{pause_attempted};
        my $ok = $self->_redis_cli_command('redis', $manifest->{socket}, 'CLIENT', 'UNPAUSE');
        if ($ok) {
            $transaction->{paused} = 0;
            $transaction->{pause_attempted} = 0;
        }
        return $ok;
    };
    my $rollback = sub {
        my $recovered = $self->_rollback_migration(
            $account, $manifest, $backup_directory, $transaction->{backup_id}, $keyspace
        );
        if ($recovered) {
            $transaction->{paused} = 0;
            $transaction->{pause_attempted} = 0;
            $transaction->{service_stopped} = 0;
            $transaction->{manifest_changed} = 0;
        }
        return _migration_failure($recovered, $transaction->{backup_id});
    };

    my $unit = $self->_unit_name($account->{name});
    $transaction->{pause_attempted} = 1;
    my $paused = $self->_redis_cli_command('redis', $manifest->{socket}, 'CLIENT', 'PAUSE', '180000', 'WRITE');
    if (!$paused) {
        my $unpaused = $unpause->();
        return $finish->(_failure($unpaused ? 'migration_pause_failed' : 'migration_recovery_required'));
    }
    $transaction->{paused} = 1;
    my $pause_started = clock_gettime(CLOCK_MONOTONIC);

    my $snapshot = $self->_create_backup_locked($account, $manifest, $backup_directory, undef);
    if (ref($snapshot) ne 'HASH' || !$snapshot->{success} || ref($snapshot->{backup}) ne 'HASH') {
        my $unpaused = $unpause->();
        my $backup_uncertain = ref($snapshot) eq 'HASH'
            && ($snapshot->{error} // '') eq 'backup_recovery_required';
        return $finish->(_failure(!$unpaused ? 'migration_recovery_required'
            : $backup_uncertain ? 'backup_recovery_required' : 'migration_snapshot_failed'));
    }
    my $backup_id = $snapshot->{backup}->{id};
    $transaction->{backup_id} = $backup_id;

    my $paused_keyspace = $self->_migration_keyspace('redis', $manifest->{socket});
    if (ref($paused_keyspace) ne 'HASH' || !_same_keyspace($keyspace, $paused_keyspace)) {
        my $unpaused = $unpause->();
        my $error = $unpaused ? 'migration_state_unavailable' : 'migration_recovery_required';
        return $finish->(_failure($error));
    }

    my $stage = $self->_new_backup_stage_path($backup_directory, 'restore');
    if (!defined($stage)) {
        my $unpaused = $unpause->();
        return $finish->(_failure($unpaused ? 'backup_storage_unavailable' : 'migration_recovery_required'));
    }
    push @temporary_paths, $stage;
    my $copied = $self->_stage_backup_copy($backup_directory, $backup_id, $stage, $account);
    my $target_check = $copied ? $self->_run_rdb_check('valkey', $stage, $account) : 0;
    if (!$copied || !defined($target_check) || !$target_check) {
        my $unpaused = $unpause->();
        my $error = !$unpaused ? 'migration_recovery_required'
            : !$copied ? 'backup_storage_unavailable'
            : !defined($target_check) ? 'migration_validation_unavailable' : 'migration_validation_failed';
        return $finish->(_failure($error));
    }

    my $pause_age = clock_gettime(CLOCK_MONOTONIC) - $pause_started;
    if ($pause_age >= 150) {
        my $unpaused = $unpause->();
        return $finish->(_failure($unpaused ? 'migration_timeout' : 'migration_recovery_required'));
    }

    my ($stopped) = $self->_systemctl('stop', '--no-block', $unit);
    if (!$stopped || !$self->_wait_for_unit_state($unit, 'inactive', $self->{restore_state_timeout})) {
        my $recovered = $self->_ensure_unit_running($unit);
        my $unpaused = $recovered && $unpause->();
        my $error = !$recovered || !$unpaused ? 'migration_recovery_required' : 'migration_failed';
        return $finish->(_failure($error));
    }
    $transaction->{service_stopped} = 1;

    my $dump_path = File::Spec->catfile($manifest->{data}, 'dump.rdb');
    if (!$self->_restore_target_safe($dump_path, $account, 1)) {
        return $finish->($rollback->());
    }
    my $installed = $self->_install_restore_stage($stage, $dump_path, $account, 1);
    if ($installed != 1) {
        return $finish->($rollback->());
    }

    my %target_manifest = %{$manifest};
    delete $target_manifest{settings};
    $target_manifest{backend} = 'valkey';
    $target_manifest{version} = $manifest->{version} >= 3 ? 3 : 2;
    my %original_manifest = %{$manifest};
    delete $original_manifest{settings};
    delete $original_manifest{preset} if $original_manifest{version} == 1;
    my $original_manifest_json = JSON::PP->new->canonical(1)->encode(\%original_manifest) . "\n";
    my $target_manifest_json = JSON::PP->new->canonical(1)->encode(\%target_manifest) . "\n";
    my $manifest_path = $self->_manifest_path($account->{name});
    if (!$self->_atomic_write($manifest_path, $target_manifest_json, 0640,
        $self->{expected_owner_uid}, $account->{gid})) {
        return $finish->($rollback->());
    }
    $transaction->{manifest_changed} = 1;

    my ($started) = $self->_systemctl('start', '--no-block', $unit);
    my $target_started = $started && $self->_wait_for_unit_state($unit, 'active', $self->{restore_state_timeout});
    my $target_ping = $target_started && $self->_redis_cli_command('valkey', $manifest->{socket}, 'PING');
    my $target_keyspace = $target_ping ? $self->_migration_keyspace('valkey', $manifest->{socket}) : undef;
    if (!$target_started || !$target_ping || ref($target_keyspace) ne 'HASH'
        || !_same_keyspace($keyspace, $target_keyspace)) {
        return $finish->($rollback->());
    }

    $transaction->{complete} = 1;
    $transaction->{paused} = 0;
    $transaction->{pause_attempted} = 0;
    $transaction->{service_stopped} = 0;
    $transaction->{manifest_changed} = 0;
    return $finish->({
        backup_id => $backup_id,
        source_backend => 'redis',
        state => 'running',
        success => JSON::PP::true,
        target_backend => 'valkey',
        version => 1,
    });
}

sub _recover_migration_transaction {
    my ($self, $account, $transaction) = @_;
    for my $path (@{$transaction->{temporary_paths} // []}) {
        unlink($path) if defined($path) && (-e $path || -l $path);
    }
    $transaction->{temporary_paths} = [];

    my $manifest = ref($transaction->{manifest}) eq 'HASH' ? $transaction->{manifest} : undef;
    if ($transaction->{complete}) {
        return 1;
    }
    my $current_manifest = $self->_read_manifest($account);
    my $backend = ref($current_manifest) eq 'HASH' ? $current_manifest->{backend} : undef;
    my $unit = $self->_unit_name($account->{name});
    my ($state_ok, $state) = $self->_systemctl('is-active', $unit);
    return 0 if !defined($state) || (!$state_ok && $state ne 'inactive' && $state ne 'failed');

    my $needs_rollback = $transaction->{service_stopped} || $transaction->{manifest_changed}
        || ($backend // '') eq 'valkey' || $state eq 'inactive' || $state eq 'failed';
    if ($needs_rollback) {
        return 0 if !$manifest || !defined($transaction->{backup_id})
            || !defined($transaction->{backup_directory});
        my $recovered = $self->_rollback_migration(
            $account, $manifest, $transaction->{backup_directory}, $transaction->{backup_id},
            $transaction->{expected_keyspace}
        );
        if ($recovered) {
            $transaction->{paused} = 0;
            $transaction->{pause_attempted} = 0;
            $transaction->{service_stopped} = 0;
            $transaction->{manifest_changed} = 0;
            return 1;
        }
        return 0;
    }

    return 1 if !$transaction->{paused} && !$transaction->{pause_attempted};
    return 0 if ($backend // '') ne 'redis' || $state ne 'active' || !$manifest;
    my $unpaused = $self->_redis_cli_command('redis', $manifest->{socket}, 'CLIENT', 'UNPAUSE');
    if ($unpaused) {
        $transaction->{paused} = 0;
        $transaction->{pause_attempted} = 0;
    }
    return $unpaused ? 1 : 0;
}

sub _rollback_migration {
    my ($self, $account, $manifest, $backup_directory, $backup_id, $expected_keyspace) = @_;
    my $unit = $self->_unit_name($account->{name});
    my ($state_ok, $state) = $self->_systemctl('is-active', $unit);
    if ($state_ok && $state eq 'active') {
        my ($stopped) = $self->_systemctl('stop', '--no-block', $unit);
        return 0 if !$stopped || !$self->_wait_for_unit_state($unit, 'inactive', $self->{restore_state_timeout});
    } elsif (!defined($state) || ($state ne 'inactive' && $state ne 'failed')) {
        return 0;
    }

    my $stage = $self->_new_backup_stage_path($backup_directory, 'rollback');
    return 0 if !defined($stage);
    my $staged = $self->_stage_backup_copy($backup_directory, $backup_id, $stage, $account);
    my $valid = $staged ? $self->_run_rdb_check('redis', $stage, $account) : 0;
    if (!$staged || !defined($valid) || !$valid) {
        unlink($stage) if -e $stage || -l $stage;
        return 0;
    }
    my $dump_path = File::Spec->catfile($manifest->{data}, 'dump.rdb');
    if (!$self->_restore_target_safe($dump_path, $account, 1)
        || $self->_install_restore_stage($stage, $dump_path, $account, 1) != 1) {
        unlink($stage) if -e $stage || -l $stage;
        return 0;
    }
    my %original_manifest = %{$manifest};
    delete $original_manifest{settings};
    delete $original_manifest{preset} if $original_manifest{version} == 1;
    my $manifest_json = JSON::PP->new->canonical(1)->encode(\%original_manifest) . "\n";
    return 0 if !$self->_atomic_write($self->_manifest_path($account->{name}), $manifest_json,
        0640, $self->{expected_owner_uid}, $account->{gid});
    my ($started) = $self->_systemctl('start', '--no-block', $unit);
    return 0 if !$started || !$self->_wait_for_unit_state($unit, 'active', $self->{restore_state_timeout});
    return 0 if !$self->_redis_cli_command('redis', $manifest->{socket}, 'PING');
    my $restored_keyspace = $self->_migration_keyspace('redis', $manifest->{socket});
    return ref($restored_keyspace) eq 'HASH' && _same_keyspace($expected_keyspace, $restored_keyspace) ? 1 : 0;
}

sub _migration_keyspace {
    my ($self, $backend, $socket) = @_;
    my $info = $self->_run_redis_cli($backend, $socket, 'INFO', 'keyspace');
    return undef if !defined($info) || length($info) > 1024;
    my %keyspace;
    for my $line (split(/\r?\n/, $info)) {
        next if $line eq '' || $line =~ /^#/;
        return undef if $line !~ /\Adb([0-9]+):keys=([0-9]+),expires=([0-9]+),avg_ttl=[0-9]+\z/;
        my ($database, $keys, $expires) = (0 + $1, 0 + $2, 0 + $3);
        return undef if $database > 15 || $keys > 9_000_000_000_000_000 || $expires > $keys
            || exists($keyspace{$database});
        $keyspace{$database} = { expires => $expires, keys => $keys };
    }
    return \%keyspace;
}

sub _same_keyspace {
    my ($left, $right) = @_;
    return 0 if ref($left) ne 'HASH' || ref($right) ne 'HASH'
        || join(',', sort { $a <=> $b } keys %{$left}) ne join(',', sort { $a <=> $b } keys %{$right});
    for my $database (keys %{$left}) {
        return 0 if ref($left->{$database}) ne 'HASH' || ref($right->{$database}) ne 'HASH'
            || $left->{$database}->{keys} != $right->{$database}->{keys}
            || $left->{$database}->{expires} != $right->{$database}->{expires};
    }
    return 1;
}

sub _backend_server_version {
    my ($self, $backend) = @_;
    my $path = $self->_available_binary($backend);
    return undef if !defined($path);
    my $output;
    if (ref($self->{backend_version_probe}) eq 'CODE') {
        $output = eval { $self->{backend_version_probe}->($backend, $path) };
    } else {
        my $completed = eval {
            local $SIG{ALRM} = sub { die "Backend version timeout\n" };
            local %ENV = (PATH => '/usr/bin:/bin', HOME => '/', LANG => 'C', LC_ALL => 'C');
            alarm(3);
            if (open(my $pipe, '-|', $path, '--version')) {
                $output = '';
                my $read = read($pipe, $output, 513);
                $output = undef if !defined($read) || $read > 512 || !close($pipe);
            }
            alarm(0);
            1;
        };
        alarm(0);
        return undef if !$completed;
    }
    return undef if !defined($output) || ref($output) || length($output) > 512;
    my ($version) = $output =~ /\bv=([0-9]+\.[0-9]+\.[0-9]+)\b/;
    return $version;
}

sub _version_at_least {
    my ($version, $minimum) = @_;
    return 0 if !defined($version) || !defined($minimum);
    my @version = split(/[.]/, $version);
    my @minimum = split(/[.]/, $minimum);
    return 0 if @version != 3 || @minimum != 3 || grep { !/\A[0-9]+\z/ } (@version, @minimum);
    for my $index (0 .. 2) {
        return 1 if $version[$index] > $minimum[$index];
        return 0 if $version[$index] < $minimum[$index];
    }
    return 1;
}

sub _version_in_range {
    my ($version, $minimum, $maximum) = @_;
    return _version_at_least($version, $minimum) && !_version_at_least($version, _next_version($maximum));
}

sub _next_version {
    my ($version) = @_;
    my @parts = split(/[.]/, $version);
    return $version if @parts != 3;
    return join('.', $parts[0], $parts[1], $parts[2] + 1);
}

sub _migration_failure {
    my ($recovered, $backup_id) = @_;
    my $response = _failure($recovered ? 'migration_failed' : 'migration_rollback_failed');
    $response->{safety_backup_id} = $backup_id if defined($backup_id)
        && $backup_id =~ /\Asnapshot-[0-9]{10}-[a-f0-9]{8}[.]rdb\z/;
    return $response;
}

sub _redis_cli_command {
    my ($self, $backend, $socket, @arguments) = @_;
    return 0 if !defined($backend) || $backend !~ /\A(?:redis|valkey)\z/;
    my $output = $self->_run_redis_cli($backend, $socket, @arguments);
    return defined($output) && $output eq "OK\n" if @arguments && $arguments[0] eq 'CLIENT';
    return defined($output) && $output eq "PONG\n" if @arguments && $arguments[0] eq 'PING';
    return 0;
}

sub configure {
    my ($self, $account, $settings, $expected_revision) = @_;
    my $lock = $self->_acquire_instance_lock($account);
    return _failure('operation_in_progress') if !defined($lock);
    my $current_account = $self->_current_configure_account($account);
    my $response = defined($current_account)
        ? $self->_configure_locked($current_account, $settings, $expected_revision)
        : _failure('account_unavailable');
    close($lock);
    return $response;
}

sub configure_with_revision {
    my ($self, $account, $settings, $expected_revision) = @_;
    return _failure('invalid_request') if !defined($expected_revision)
        || ref($expected_revision) || $expected_revision !~ /\A[a-f0-9]{64}\z/;
    return $self->configure($account, $settings, $expected_revision);
}

sub settings_preview {
    my ($self, $account) = @_;
    my $lock = $self->_acquire_instance_lock($account);
    return _failure('operation_in_progress') if !defined($lock);
    my $current_account = $self->_current_configure_account($account);
    my $response;
    if (!defined($current_account)) {
        $response = _failure('account_unavailable');
    } else {
        my $manifest = $self->_read_manifest($current_account);
        if (!defined($manifest)) {
            $response = _failure('instance_unavailable');
        } else {
            my ($active, $state) = $self->_systemctl('is-active', $self->_unit_name($account->{name}));
            my $snapshot = ($active || $state eq 'inactive' || $state eq 'failed')
                ? $self->_settings_snapshot($current_account, $manifest, $state) : undef;
            $response = defined($snapshot) ? $snapshot : _failure('instance_unavailable');
        }
    }
    close($lock);
    return $response;
}

sub _settings_snapshot {
    my ($self, $account, $manifest, $state) = @_;
    return undef if ref($account) ne 'HASH' || ref($manifest) ne 'HASH'
        || !_valid_settings($manifest->{settings})
        || !defined($state) || $state !~ /\A(?:active|inactive|failed)\z/;
    my $live_settings;
    if ($state eq 'active') {
        $live_settings = $self->_redis_config_get($manifest->{backend}, $manifest->{socket});
        return undef if !_same_settings($live_settings, $manifest->{settings});
    }
    my $effective = $self->{provider_policy}->effective_for($account);
    return undef if ref($effective) ne 'HASH'
        || !_is_integer($effective->{max_memory_mib})
        || $effective->{max_memory_mib} < 8 || $effective->{max_memory_mib} > 64
        || !_is_integer($effective->{max_clients})
        || $effective->{max_clients} < 10 || $effective->{max_clients} > 100
        || !defined($effective->{mode}) || $effective->{mode} !~ /\A(?:report-only|warn|enforce)\z/
        || !defined($effective->{package_name}) || $effective->{package_name} !~ /\A[a-zA-Z0-9_.-]{1,64}\z/
        || !defined($effective->{package_source}) || $effective->{package_source} !~ /\A(?:package|default)\z/
        || !JSON::PP::is_bool($effective->{enabled});
    my $revision_source = {
        account => { map { $_ => $account->{$_} } qw(name uid gid plan owner) },
        manifest => $manifest,
        live_settings => $live_settings,
        state => $state,
        limits => {
            enabled => $effective->{enabled} ? 1 : 0,
            package_name => $effective->{package_name},
            package_source => $effective->{package_source},
            max_memory_mib => 0 + $effective->{max_memory_mib},
            max_clients => 0 + $effective->{max_clients},
            mode => $effective->{mode},
        },
    };
    my $revision = sha256_hex(JSON::PP->new->canonical(1)->encode($revision_source));
    return {
        success => JSON::PP::true, version => 1,
        backend => $manifest->{backend}, preset => $manifest->{preset},
        state => $state eq 'active' ? 'running' : $state eq 'inactive' ? 'stopped' : 'failed',
        config => { %{$manifest->{settings}} },
        limits => {
            enabled => $effective->{enabled} ? JSON::PP::true : JSON::PP::false,
            max_memory_mib => 0 + $effective->{max_memory_mib},
            max_clients => 0 + $effective->{max_clients}, mode => $effective->{mode},
        },
        revision => $revision,
    };
}

sub _current_configure_account {
    my ($self, $account) = @_;
    return undef if ref($account) ne 'HASH' || !_valid_account($account)
        || !defined($account->{plan}) || ref($account->{plan})
        || $account->{plan} !~ /\A[a-zA-Z0-9_.-]{1,64}\z/
        || !defined($account->{owner}) || ref($account->{owner})
        || $account->{owner} !~ /\A[a-zA-Z0-9_-]{1,16}\z/;
    my $resolver = $self->{resolver};
    return undef if !defined($resolver) || !eval { $resolver->can('resolve_name') };
    my $current = eval { $resolver->resolve_name($account->{name}) };
    return undef if ref($current) ne 'HASH' || !_valid_account($current)
        || !defined($current->{plan}) || ref($current->{plan})
        || !defined($current->{owner}) || ref($current->{owner});
    for my $field (qw(name uid gid plan owner)) {
        return undef if $current->{$field} ne $account->{$field};
    }
    return $current;
}

sub _configure_locked {
    my ($self, $account, $settings, $expected_revision) = @_;
    return _failure('invalid_request') if !_valid_settings($settings);
    my $manifest = $self->_read_manifest($account);
    return _failure('not_configured') if !$manifest;
    my ($active, $state) = $self->_systemctl('is-active', $self->_unit_name($account->{name}));
    return _failure('instance_unavailable') if !$active && $state ne 'inactive' && $state ne 'failed';
    return _failure('instance_unavailable') if $state eq 'activating' || $state eq 'reloading' || $state eq 'deactivating';

    if (defined($expected_revision)) {
        return _failure('invalid_request') if ref($expected_revision)
            || $expected_revision !~ /\A[a-f0-9]{64}\z/;
        my $snapshot = $self->_settings_snapshot($account, $manifest, $state);
        return _failure('provider_policy_unavailable') if !defined($snapshot);
        return _failure('stale_request') if $snapshot->{revision} ne $expected_revision;
        return _failure('provider_policy_denied') if $settings->{memory_mib} > $snapshot->{limits}->{max_memory_mib}
            || $settings->{maxclients} > $snapshot->{limits}->{max_clients};
    }

    my $runtime_previous;
    if ($state eq 'active') {
        $runtime_previous = $self->_redis_config_get($manifest->{backend}, $manifest->{socket});
        return _failure('configuration_unavailable') if !_valid_settings($runtime_previous);
        return _failure('stale_request') if defined($expected_revision)
            && !_same_settings($runtime_previous, $manifest->{settings});
    }
    my $existing_max_clients = $state eq 'active'
        ? $runtime_previous->{maxclients}
        : $manifest->{settings}->{maxclients};
    my $provider_decision = $self->{provider_policy}->memory_decision(
        $account, $settings->{memory_mib}, $settings->{maxclients}, $existing_max_clients
    );
    return _failure('provider_policy_unavailable') if ref($provider_decision) ne 'HASH';
    return _failure('provider_policy_denied') if !$provider_decision->{allowed};

    my ($auth_valid, $auth_secret) = $self->_read_auth_secret($account, $manifest);
    return _failure('configuration_unavailable') if !$auth_valid;
    my $config = _redis_config($manifest->{data}, $manifest->{socket}, $settings, $auth_secret, _manifest_database_count($manifest));
    my $temporary = $self->_stage_atomic_write(
        $manifest->{config}, $config, 0640, $self->{expected_owner_uid}, $account->{gid}
    );
    return _failure('configuration_storage_unavailable') if !defined($temporary);

    if ($state eq 'active') {
        my @applied;
        for my $setting (qw(maxmemory_policy maxclients timeout memory_mib)) {
            my ($parameter, $value) = _redis_parameter($setting, $settings->{$setting});
            push(@applied, $setting);
            if (!$self->_redis_config_set($manifest->{backend}, $manifest->{socket}, $parameter, $value)) {
                my $rollback_ok = $self->_rollback_live_settings($manifest, $runtime_previous, \@applied);
                unlink($temporary);
                return _failure($rollback_ok ? 'configuration_failed' : 'configuration_uncertain');
            }
        }
        my $runtime_applied = $self->_redis_config_get($manifest->{backend}, $manifest->{socket});
        if (!_same_settings($runtime_applied, $settings)) {
            my $rollback_ok = $self->_rollback_live_settings(
                $manifest, $runtime_previous, [qw(maxmemory_policy maxclients timeout memory_mib)]
            );
            unlink($temporary);
            return _failure($rollback_ok ? 'configuration_failed' : 'configuration_uncertain');
        }
    }

    if (!$self->_commit_atomic_write($temporary, $manifest->{config})) {
        my $rollback_ok = $state ne 'active'
            || $self->_rollback_live_settings($manifest, $runtime_previous, [qw(maxmemory_policy maxclients timeout memory_mib)]);
        unlink($temporary);
        return _failure($rollback_ok ? 'configuration_storage_unavailable' : 'configuration_uncertain');
    }

    $manifest->{settings} = { %{$settings} };
    my $result_state = $state eq 'active' ? 'running' : $state eq 'failed' ? 'failed' : 'stopped';
    my $result = _state($result_state, $manifest);
    $result->{policy_warnings} = $provider_decision->{violations}
        if $provider_decision->{mode} eq 'warn' && @{$provider_decision->{violations}};
    return $result;
}

sub _rollback_live_settings {
    my ($self, $manifest, $settings, $applied) = @_;
    my $ok = 1;
    for my $setting (reverse @{$applied}) {
        my ($parameter, $value) = _redis_parameter($setting, $settings->{$setting});
        $ok = 0 if !$self->_redis_config_set($manifest->{backend}, $manifest->{socket}, $parameter, $value);
    }
    my $restored = $self->_redis_config_get($manifest->{backend}, $manifest->{socket});
    return $ok && _same_settings($restored, $settings);
}

sub _same_settings {
    my ($actual, $expected) = @_;
    return 0 if !_valid_settings($actual) || !_valid_settings($expected);
    return $actual->{memory_mib} == $expected->{memory_mib}
        && $actual->{maxclients} == $expected->{maxclients}
        && $actual->{timeout} == $expected->{timeout}
        && $actual->{maxmemory_policy} eq $expected->{maxmemory_policy};
}

sub _redis_config_get {
    my ($self, $backend, $socket) = @_;
    return undef if !defined($backend) || $backend !~ /\A(?:redis|valkey)\z/;
    if (ref($self->{config_get}) eq 'CODE') {
        return undef if !defined($socket) || ref($socket) || $socket =~ /[\r\n\0]/;
        my $settings = eval { $self->{config_get}->($backend, $socket) };
        return undef if !_valid_settings($settings);
        return { %{$settings} };
    }
    return undef if !defined($socket) || $socket !~ m{\A/var/lib/orm-instances/[a-zA-Z0-9_-]{1,16}/redis\.sock\z};
    my %values;
    for my $parameter (qw(maxmemory maxmemory-policy maxclients timeout)) {
        # One pattern works on Redis and Valkey versions before multi-pattern CONFIG GET (7.0).
        my $output = _run_redis_cli($self, $backend, $socket, 'CONFIG', 'GET', $parameter);
        return undef if !defined($output);
        my @lines = split(/\r?\n/, $output, -1);
        pop @lines if @lines && $lines[-1] eq '';
        return undef if @lines != 2 || $lines[0] ne $parameter;
        $values{$parameter} = $lines[1];
    }
    return undef if join(',', sort keys %values) ne 'maxclients,maxmemory,maxmemory-policy,timeout';
    return undef if $values{maxmemory} !~ /\A[0-9]+\z/ || $values{maxmemory} % (1024 * 1024) != 0;
    return undef if $values{maxclients} !~ /\A[0-9]+\z/ || $values{timeout} !~ /\A[0-9]+\z/;
    my $settings = {
        memory_mib => int($values{maxmemory} / (1024 * 1024)),
        maxmemory_policy => $values{'maxmemory-policy'},
        maxclients => 0 + $values{maxclients},
        timeout => 0 + $values{timeout},
    };
    return _valid_settings($settings) ? $settings : undef;
}

sub _redis_config_set {
    my ($self, $backend, $socket, $parameter, $value) = @_;
    return 0 if !defined($backend) || $backend !~ /\A(?:redis|valkey)\z/;
    return 0 if !defined($socket) || ref($socket) || $socket =~ /[\r\n\0]/;
    return 0 if !defined($parameter) || !defined($value) || ref($parameter) || ref($value);
    return 0 if $parameter !~ /\A(?:maxmemory|maxmemory-policy|maxclients|timeout)\z/;
    return 0 if $value =~ /[\r\n\0]/;
    return 0 if $parameter eq 'maxmemory' && ($value !~ /\A[0-9]+\z/ || $value < 8 * 1024 * 1024 || $value > $MAX_MEMORY_BYTES);
    return 0 if $parameter eq 'maxmemory-policy' && !exists($MAXMEMORY_POLICIES{$value});
    return 0 if $parameter eq 'maxclients' && ($value !~ /\A[0-9]+\z/ || $value < 10 || $value > 100);
    return 0 if $parameter eq 'timeout' && ($value !~ /\A[0-9]+\z/ || $value > 300);
    if (ref($self->{config_set}) eq 'CODE') {
        my $ok = eval { $self->{config_set}->($backend, $socket, $parameter, $value) };
        return $ok ? 1 : 0;
    }
    return 0 if $socket !~ m{\A/var/lib/orm-instances/[a-zA-Z0-9_-]{1,16}/redis\.sock\z};
    my $output = _run_redis_cli($self, $backend, $socket, 'CONFIG', 'SET', $parameter, $value);
    return defined($output) && $output eq "OK\n" ? 1 : 0;
}

sub _run_redis_command {
    my ($self, $backend, $socket, @arguments) = @_;
    return undef if !defined($backend) || $backend !~ /\A(?:redis|valkey)\z/
        || !defined($socket) || ref($socket)
        || $socket !~ m{\A\Q$self->{data_root}\E/[a-zA-Z0-9_-]{1,16}/redis\.sock\z}
        || !@arguments || @arguments > 64;
    if (ref($self->{redis_command_call}) eq 'CODE') {
        my $output = eval { $self->{redis_command_call}->($backend, $socket, @arguments) };
        return undef if !defined($output) || ref($output) || length($output) > 65536;
        return $output;
    }

    my ($auth_valid, $auth_secret) = $self->_auth_secret_for_socket($socket);
    return undef if !$auth_valid;
    my $client = IO::Socket::UNIX->new(Type => SOCK_STREAM, Peer => $socket);
    return undef if !$client;
    binmode($client);

    my ($output, $completed) = (undef, 0);
    eval {
        local $SIG{ALRM} = sub { die "command_timeout\n" };
        alarm(5);
        if (defined($auth_secret)) {
            my $auth_request = _redis_resp_command('AUTH', $auth_secret);
            die "command_auth_write_failed\n" if !print {$client} $auth_request;
            die "command_auth_failed\n" if !Orm::Broker::SlowLogReader->expect_simple_ok($client);
        }
        my $request = _redis_resp_command(@arguments);
        die "command_write_failed\n" if !print {$client} $request;
        $output = Orm::Broker::SlowLogReader->read_command_output($client);
        die "command_response_invalid\n" if !defined($output);
        $completed = 1;
        alarm(0);
    };
    alarm(0);
    close($client);
    return undef if !$completed;
    return $output;
}

sub _run_redis_cli {
    my ($self, $backend, $socket, @arguments) = @_;
    my $output_limit = @arguments && $arguments[0] eq 'INFO' ? $MAX_INFO_BYTES : 1024;
    if (ref($self->{redis_cli_call}) eq 'CODE') {
        my $output = eval { $self->{redis_cli_call}->($backend, $socket, @arguments) };
        return undef if !$output || ref($output) || length($output) > $output_limit;
        return $output;
    }
    my ($auth_valid, $auth_secret) = $self->_auth_secret_for_socket($socket);
    return undef if !$auth_valid;
    my $client_name = $backend eq 'valkey' ? 'valkey' : 'redis';
    my $path;
    for my $candidate (@{$self->{client_paths}->{$client_name} // []}) {
        next if !defined($candidate) || $candidate !~ m{\A/usr/(?:local/)?(?:s?bin)/(?:redis|valkey)-cli\z};
        my @stat = lstat($candidate);
        next if !@stat || !S_ISREG($stat[2]) || $stat[4] != 0 || ($stat[2] & 0022) != 0 || !-x $candidate;
        $path = $candidate;
        last;
    }
    return undef if !defined($path);

    my ($output, $opened) = ('', 0);
    my $completed = eval {
        local $SIG{ALRM} = sub { die "Redis client timeout\n" };
        local %ENV = (PATH => '/usr/bin:/bin', HOME => '/', LANG => 'C', LC_ALL => 'C');
        $ENV{REDISCLI_AUTH} = $auth_secret if defined($auth_secret);
        alarm(3);
        if (open(my $pipe, '-|', $path, '-s', $socket, '--raw', @arguments)) {
            $opened = 1;
            my $read = read($pipe, $output, $output_limit + 1);
            $output = '' if !defined($read) || $read == 0 || $read > $output_limit;
            my $closed = close($pipe);
            $opened = 0;
            die "Redis client command failed\n" if !$closed;
        } else {
            die "Redis client unavailable\n";
        }
        alarm(0);
        1;
    };
    alarm(0);
    return undef if !$completed || $opened || $output eq '' || length($output) > $output_limit;
    return $output;
}

sub _read_slowlog {
    my ($self, $backend, $socket) = @_;
    return undef if !defined($backend) || $backend !~ /\A(?:redis|valkey)\z/
        || !defined($socket) || ref($socket)
        || $socket !~ m{\A\Q$self->{data_root}\E/[a-zA-Z0-9_-]{1,16}/redis\.sock\z};

    if (ref($self->{slowlog_reply_call}) eq 'CODE') {
        my $reply = eval { $self->{slowlog_reply_call}->($backend, $socket) };
        return undef if !defined($reply) || ref($reply) || length($reply) > 65536;
        open(my $handle, '<', \$reply) or return undef;
        binmode($handle);
        return Orm::Broker::SlowLogReader->parse_handle($handle);
    }

    my ($auth_valid, $auth_secret) = $self->_auth_secret_for_socket($socket);
    return undef if !$auth_valid;
    my $client = IO::Socket::UNIX->new(Type => SOCK_STREAM, Peer => $socket);
    return undef if !$client;
    binmode($client);

    my $result;
    my $completed = eval {
        local $SIG{ALRM} = sub { die "slow log read timeout\n" };
        alarm(3);
        if (defined($auth_secret)) {
            my $auth_request = _redis_resp_command('AUTH', $auth_secret);
            die "slow log auth write failed\n" if !print {$client} $auth_request;
            die "slow log auth failed\n" if !Orm::Broker::SlowLogReader->expect_simple_ok($client);
        }
        my $request = _redis_resp_command('SLOWLOG', 'GET', '11');
        die "slow log request failed\n" if !print {$client} $request;
        $result = Orm::Broker::SlowLogReader->parse_handle($client);
        alarm(0);
        1;
    };
    alarm(0);
    close($client);
    return undef if !$completed;
    return $result;
}

sub _redis_resp_command {
    my (@arguments) = @_;
    my $request = '*' . scalar(@arguments) . "\r\n";
    for my $argument (@arguments) {
        $request .= '$' . length($argument) . "\r\n" . $argument . "\r\n";
    }
    return $request;
}

sub _auth_secret_for_socket {
    my ($self, $socket, $expected_gid) = @_;
    return (0, undef) if !defined($socket) || ref($socket);
    my ($account_name) = $socket =~ m{\A\Q$self->{data_root}\E/([a-zA-Z0-9_-]{1,16})/redis\.sock\z};
    return (0, undef) if !defined($account_name);
    my $directory = $self->_account_config_dir($account_name);
    my @directory_stat = lstat($directory);
    return (0, undef) if !@directory_stat || !S_ISDIR($directory_stat[2])
        || $directory_stat[4] != $self->{expected_owner_uid}
        || (defined($expected_gid) && $directory_stat[5] != $expected_gid)
        || ($directory_stat[2] & 0027) != 0;
    my $path = File::Spec->catfile($directory, 'redis.conf');
    return (0, undef) if !sysopen(my $handle, $path, O_RDONLY | O_NOFOLLOW);
    my @stat = stat($handle);
    if (!@stat || !S_ISREG($stat[2]) || $stat[4] != $self->{expected_owner_uid}
        || $stat[5] != $directory_stat[5] || $stat[3] != 1 || ($stat[2] & 0037) != 0
        || $stat[7] > 16384) {
        close($handle);
        return (0, undef);
    }
    my $content = '';
    my $read = read($handle, $content, 16385);
    my $closed = close($handle);
    return (0, undef) if !defined($read) || !$closed || length($content) > 16384;
    my @secrets = $content =~ /^requirepass ([A-Za-z0-9_-]{43})$/mg;
    my $directives = scalar(() = $content =~ /^requirepass(?:[ \t].*)?$/mg);
    return (0, undef) if $directives > 1 || $directives != @secrets;
    return (1, @secrets ? $secrets[0] : undef);
}

sub _read_auth_secret {
    my ($self, $account, $manifest) = @_;
    return (0, undef) if ref($account) ne 'HASH' || ref($manifest) ne 'HASH'
        || ($manifest->{config} // '') ne File::Spec->catfile($self->_account_config_dir($account->{name}), 'redis.conf');
    return $self->_auth_secret_for_socket($manifest->{socket}, $account->{gid});
}

sub _parse_info_fields {
    my ($output, $requested) = @_;
    return undef if !defined($output) || ref($output) || length($output) > $MAX_INFO_BYTES
        || ref($requested) ne 'HASH';
    my %values;
    my @lines = split(/\r?\n/, $output);
    return undef if @lines > 128;
    for my $line (@lines) {
        next if $line eq '' || $line =~ /\A#/;
        next if $line !~ /\A([A-Za-z0-9_]+):([^\r\n]*)\z/;
        my ($key, $value) = ($1, $2);
        next if !exists($requested->{$key});
        return undef if exists($values{$key});
        if ($requested->{$key} eq 'integer') {
            return undef if $value !~ /\A(?:0|[1-9][0-9]{0,15})\z/ || $value > $MAX_DIAGNOSTIC_INTEGER;
            $values{$key} = 0 + $value;
        } elsif ($requested->{$key} eq 'version') {
            return undef if length($value) > 48
                || $value !~ /\A[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}(?:[-+][A-Za-z0-9.-]{1,24})?\z/;
            $values{$key} = $value;
        } else {
            return undef;
        }
    }
    return undef if grep { !exists($values{$_}) } keys %{$requested};
    return \%values;
}

sub _parse_commandstats {
    my ($output) = @_;
    return undef if !defined($output) || ref($output) || length($output) > $MAX_INFO_BYTES;
    my @lines = split(/\r?\n/, $output);
    return undef if @lines > 512;
    my (@commands, %seen);
    for my $line (@lines) {
        next if $line eq '' || $line =~ /\A#/;
        return undef if $line !~ /\Acmdstat_([A-Za-z0-9_.|]{1,64}):([A-Za-z0-9_=.,-]{1,512})\z/;
        my ($command, $payload) = ($1, $2);
        return undef if $seen{$command}++;
        my (%fields, %seen_fields);
        for my $field (split(/,/, $payload, 9)) {
            return undef if $field !~ /\A([a-z_]+)=([0-9]+(?:\.[0-9]{1,6})?)\z/;
            my ($name, $value) = ($1, $2);
            return undef if $seen_fields{$name}++;
            next if $name eq 'usec_per_call';
            next if $name !~ /\A(?:calls|usec|rejected_calls|failed_calls|slowlog_count|slowlog_time_ms_sum|slowlog_time_ms_max)\z/;
            return undef if $value !~ /\A(?:0|[1-9][0-9]{0,15})\z/ || $value > $MAX_DIAGNOSTIC_INTEGER;
            $fields{$name} = 0 + $value;
        }
        return undef if !exists($fields{calls}) || !exists($fields{usec});
        push @commands, { command => $command, calls => $fields{calls}, usec => $fields{usec} };
        return undef if @commands > 256;
    }
    @commands = sort { $b->{calls} <=> $a->{calls} || $a->{command} cmp $b->{command} } @commands;
    my $truncated = @commands > $MAX_COMMANDSTAT_ROWS ? 1 : 0;
    splice(@commands, $MAX_COMMANDSTAT_ROWS) if $truncated;
    return { commands => \@commands, truncated => $truncated };
}

sub metrics {
    my ($self, $account) = @_;
    my $manifest = $self->_read_manifest($account);
    return _failure('not_configured') if !$manifest;
    my ($active, $state) = $self->_systemctl('is-active', $self->_unit_name($account->{name}));
    if (!$active || $state ne 'active') {
        my $stale = $self->_stale_metrics($account);
        return $stale if $stale;
        return _failure(!$active && ($state eq 'inactive' || $state eq 'failed') ? 'not_running' : 'instance_unavailable');
    }
    $self->_ensure_metrics_timer($account);
    my $configGeneration = $self->_config_generation($account, $manifest);
    my $processGeneration = $self->_process_generation($account);

    my $info;
    if (ref($self->{metrics_probe}) eq 'CODE') {
        $info = eval { $self->{metrics_probe}->($manifest->{backend}, $manifest->{socket}) };
    } else {
        $info = $self->_redis_info($manifest->{backend}, $manifest->{socket});
    }
    return $self->_stale_metrics($account) // _failure('metrics_unavailable')
        if !defined($info) || ref($info) || length($info) == 0 || length($info) > $MAX_INFO_BYTES;

    my %metrics;
    for my $name (@METRIC_FIELDS) {
        my $field = $METRIC_INFO_FIELDS{$name};
        my ($value) = $info =~ /^\Q$field\E:([0-9]+)\r?$/m;
        return $self->_stale_metrics($account) // _failure('metrics_unavailable')
            if !defined($value) || length($value) > 15;
        $metrics{$name} = 0 + $value;
    }
    my $sample = { %metrics, sampled_at => time };
    my $ping_latency_us = $self->_ping_latency_us($account, $manifest);
    $sample->{ping_latency_us} = $ping_latency_us if defined($ping_latency_us);
    my $configGenerationAfter = $self->_config_generation($account, $manifest);
    my $processGenerationAfter = $self->_process_generation($account);
    # Missing metadata leaves generation unverified. A known change means
    # INFO and PING may describe different instances, so discard both.
    return $self->_stale_metrics($account) // _failure('metrics_unavailable')
        if (defined($configGeneration) && defined($configGenerationAfter)
            && $configGeneration ne $configGenerationAfter)
        || (defined($processGeneration) && defined($processGenerationAfter)
            && $processGeneration ne $processGenerationAfter);
    my $generation = defined($configGeneration) && defined($configGenerationAfter)
        && defined($processGeneration) && defined($processGenerationAfter)
        ? { config_generation => $configGeneration, process_generation => $processGeneration }
        : undef;
    my $retained = $self->_write_metrics_snapshot($account, $sample, $generation);
    $self->_write_metrics_history($account, $sample);
    my %securityCounters = (sampled_at => $sample->{sampled_at}, uptime_seconds => $sample->{uptime_seconds});
    for my $field (qw(evicted_keys total_commands_processed acl_access_denied_auth)) {
        my ($value) = $info =~ /^\Q$field\E:([0-9]+)\r?$/m;
        $securityCounters{$field} = 0 + $value if defined($value) && length($value) <= 15;
    }
    $self->_write_security_metrics_snapshot($account, \%securityCounters);
    return {
        %{$sample}, retained => $retained ? JSON::PP::true : JSON::PP::false,
        stale => JSON::PP::false, success => JSON::PP::true, version => 1,
    };
}

sub metrics_history {
    my ($self, $account, $range) = @_;
    return _failure('invalid_request') if !defined($range) || ref($range) || $range !~ /\A(?:24h|7d)\z/;
    return _failure('not_configured') if ref($account) ne 'HASH' || !_valid_account($account)
        || !$self->_read_manifest($account);
    my $history = $self->_read_metrics_history_file($account);
    return _failure('metrics_history_unavailable') if ref($history) ne 'ARRAY';

    my $range_seconds = $range eq '24h' ? 24 * 60 * 60 : 7 * 24 * 60 * 60;
    my $cutoff = time - $range_seconds;
    my @samples = grep { $_->{sampled_at} >= $cutoff } @{$history};
    my $maximum = $range eq '24h' ? 24 : 168;
    @samples = @samples[@samples - $maximum .. $#samples] if @samples > $maximum;
    my @series = map {
        my $sample = $_;
        my %point = map { $_ => 0 + $sample->{$_} }
            qw(sampled_at memory_used_bytes connected_clients keyspace_hits keyspace_misses);
        $point{ping_latency_us} = 0 + $sample->{ping_latency_us} if exists($sample->{ping_latency_us});
        \%point;
    } @samples;
    my ($timer_active, $timer_state) = $self->_systemctl('is-active', $self->_metrics_timer_unit($account->{name}));
    return {
        history => \@series,
        range => $range,
        scheduled => $timer_active && $timer_state eq 'active' ? JSON::PP::true : JSON::PP::false,
        success => JSON::PP::true,
        version => 1,
    };
}

# The atomic history writer replaces the whole file, so readers do not need a
# lock. In particular, a GET must never create metrics-history.lock.
sub fleet_metrics_history {
    my ($self, $account) = @_;
    return undef if ref($account) ne 'HASH' || !_valid_account($account)
        || !$self->_read_manifest($account);
    return $self->_read_metrics_history_file($account);
}

sub backups {
    my ($self, $account) = @_;
    return _failure('not_configured') if !$self->_read_manifest($account);
    my ($directory, $directory_state) = $self->_backup_directory($account, 0);
    return _failure('backup_storage_unavailable') if $directory_state eq 'unsafe';
    return _failure('backup_recovery_required') if $directory_state eq 'ready'
        && $self->_backup_transaction($directory, $account)->status() ne 'ready';
    my $entries = $directory_state eq 'absent' ? [] : $self->_read_backup_entries($directory, $account);
    return _failure('backup_storage_unavailable') if ref($entries) ne 'ARRAY' || @{$entries} > $MAX_BACKUPS_PER_ACCOUNT;
    return { backups => $entries, success => JSON::PP::true, version => 1 };
}

sub create_backup {
    my ($self, $account, $reservation) = @_;
    return _failure('invalid_request') if !_valid_account($account);
    my $admission = eval { $self->{backup_admission_call}->() };
    return _failure('backup_storage_unavailable') if !$admission;
    my $rate_error = $self->_reserve_backup_operation($account, $reservation);
    if ($rate_error) { close($admission); return _failure($rate_error) }
    my $lock = $self->_acquire_instance_lock($account);
    if (!defined($lock)) { close($admission); return _failure('operation_in_progress') }
    my $response = $self->_create_backup_public_locked($account);
    close($lock);
    close($admission);
    return $response;
}

# The manager is the admission boundary even for a future worker that calls it
# directly. A batch token can only be consumed by this manager's ledger once.
sub _reserve_backup_operation {
    my ($self, $account, $reservation) = @_;
    if (defined($reservation)) {
        return $self->{backup_rate_ledger}->consume($reservation, $account)
            ? undef : 'backup_storage_unavailable';
    }
    my $result = $self->{backup_rate_ledger}->reserve([$account]);
    return 'backup_storage_unavailable' if ref($result) ne 'HASH' || $result->{status} eq 'unavailable';
    return 'rate_limited' if $result->{status} ne 'ok' || !$result->{tokens}->{$account->{name}};
    return $self->{backup_rate_ledger}->consume($result->{tokens}->{$account->{name}}, $account)
        ? undef : 'backup_storage_unavailable';
}

sub reserve_backup_batch {
    my ($self, $accounts) = @_;
    return { status => 'unavailable' } if ref($accounts) ne 'ARRAY'
        || !@{$accounts} || @{$accounts} > 2 || grep { !_valid_account($_) } @{$accounts};
    my $admission = eval { $self->{backup_admission_call}->() };
    return { status => 'unavailable' } if !$admission;
    my $result = $self->{backup_rate_ledger}->reserve($accounts);
    close($admission) or return { status => 'unavailable' };
    return $result;
}

sub release_backup_reservation {
    my ($self, $reservation) = @_;
    return $self->{backup_rate_ledger}->release($reservation);
}

# The worker keeps one validated shared maintenance admission across rate
# reservation, its durable job claim, and the account operation. This scope
# deliberately does not reacquire admission behind a waiting updater.
sub with_fleet_backup_admission {
    my ($self, $callback) = @_;
    return _failure('invalid_request') if $> != 0 || ref($callback) ne 'CODE';
    my $handle = eval { $self->{backup_admission_call}->() };
    return _failure('backup_storage_unavailable') if !$handle || !defined(fileno($handle));
    my $token = bless {}, 'Orm::Broker::InstanceManager::FleetAdmission';
    my $address = refaddr($token);
    $self->{fleet_backup_admissions}->{$address} = { token => $token, pid => $$ };
    my $response = eval { $callback->($token) };
    my $raised = $@;
    delete $self->{fleet_backup_admissions}->{$address};
    my $closed = close($handle);
    return _failure('fleet_backup_outcome_unknown') if $raised || !$closed
        || ref($response) ne 'HASH';
    return $response;
}

sub _fleet_admission_held {
    my ($self, $token) = @_;
    return 0 if ref($token) ne 'Orm::Broker::InstanceManager::FleetAdmission';
    my $address = refaddr($token);
    my $issued = $self->{fleet_backup_admissions}->{$address};
    return ref($issued) eq 'HASH' && $issued->{pid} == $$
        && refaddr($issued->{token}) == $address ? 1 : 0;
}

sub reserve_fleet_backup_target {
    my ($self, $account, $admission) = @_;
    return { status => 'unavailable' } if !$self->_fleet_admission_held($admission)
        || !_valid_account($account) || $account->{gid} == 0;
    return $self->{backup_rate_ledger}->reserve([$account]);
}

sub _valid_fleet_backup_row {
    my ($row) = @_;
    return 0 if ref($row) ne 'HASH'
        || join(',', sort keys %{$row}) ne join(',', sort qw(
            backend classification dev effective_retention gid ino manifest_sha256
            name reason retention uid
        ));
    return 0 if ($row->{classification} // '') ne 'eligible'
        || ($row->{reason} // '') ne 'none'
        || ($row->{name} // '') !~ /\A[a-zA-Z0-9_-]{1,16}\z/
        || !_is_integer($row->{uid}) || $row->{uid} < 1 || $row->{uid} > 4_294_967_295
        || !_is_integer($row->{gid}) || $row->{gid} < 1 || $row->{gid} > 4_294_967_295
        || ($row->{backend} // '') !~ /\A(?:redis|valkey)\z/
        || ($row->{manifest_sha256} // '') !~ /\A[a-f0-9]{64}\z/
        || !_is_integer($row->{retention}) || $row->{retention} < 2 || $row->{retention} > 3
        || !_is_integer($row->{effective_retention})
        || $row->{effective_retention} < 1 || $row->{effective_retention} > 3;
    for my $field (qw(dev ino)) {
        my $value = $row->{$field};
        return 0 if !defined($value) || ref($value)
            || $value !~ /\A[1-9][0-9]{0,19}\z/
            || (length($value) == 20 && $value gt '18446744073709551615');
    }
    return 1;
}

sub _fleet_manifest_sha256 {
    my ($manifest) = @_;
    return undef if ref($manifest) ne 'HASH';
    my %identity = map { $_ => $manifest->{$_} }
        grep { exists($manifest->{$_}) }
        qw(version backend uid gid config data socket preset provisioned_defaults settings);
    return sha256_hex(JSON::PP->new->canonical(1)->encode(\%identity));
}

sub _fleet_instance_matches {
    my ($self, $row) = @_;
    my @instance = lstat($self->_account_config_dir($row->{name}));
    return @instance && S_ISDIR($instance[2])
        && $instance[4] == $self->{expected_owner_uid} && $instance[5] == $row->{gid}
        && ($instance[2] & 0027) == 0
        && "$instance[0]" eq "$row->{dev}" && "$instance[1]" eq "$row->{ino}" ? 1 : 0;
}

sub _valid_fleet_planned_id {
    my ($planned_id) = @_;
    return 0 if !defined($planned_id) || ref($planned_id)
        || $planned_id !~ /\Asnapshot-([0-9]{10})-[a-f0-9]{8}[.]rdb\z/;
    my $seconds = 0 + $1;
    my $now = time;
    return $seconds >= $now - 300 && $seconds <= $now + 300 ? 1 : 0;
}

# Called only while the matching instance operation lock is held. The cPanel
# resolver and every preflight property are read again; external account
# changes are not assumed to honor ORM's lock.
sub _fleet_backup_target_recheck_locked {
    my ($self, $row) = @_;
    return (undef, undef, 'target_changed') if !$self->{resolver}
        || !eval { $self->{resolver}->can('resolve_name') };
    my $account = eval { $self->{resolver}->resolve_name($row->{name}) };
    return (undef, undef, 'target_changed') if !_valid_account($account)
        || $account->{name} ne $row->{name}
        || $account->{uid} != $row->{uid} || $account->{gid} != $row->{gid};
    return (undef, undef, 'target_changed') if !$self->_fleet_instance_matches($row);
    my $manifest = eval { $self->_read_manifest($account) };
    return (undef, undef, 'target_changed') if ref($manifest) ne 'HASH'
        || ($manifest->{backend} // '') ne $row->{backend}
        || (_fleet_manifest_sha256($manifest) // '') ne $row->{manifest_sha256};
    my $policy = eval { $self->{provider_policy}->effective_for($account) };
    return (undef, undef, 'target_changed') if ref($policy) ne 'HASH'
        || ($policy->{backup_retention} // '') ne $row->{retention}
        || ($policy->{mode} // '') !~ /\A(?:report-only|warn|enforce)\z/;
    my $retention = $manifest->{version} >= 3
        ? $manifest->{provisioned_defaults}->{backup_retention} : $policy->{backup_retention};
    my $effective = $policy->{mode} eq 'enforce' ? $retention : $MAX_BACKUPS_PER_ACCOUNT;
    return (undef, undef, 'target_changed') if !_is_integer($effective)
        || $effective != $row->{effective_retention};
    my ($active, $state) = eval { $self->_systemctl('is-active', $self->_unit_name($row->{name})) };
    return (undef, undef, 'target_changed') if !$active || $state ne 'active';
    return ($account, $manifest, undef);
}

# This entry point is not in the broker protocol. The future worker must first
# persist a per-target in_progress claim with the planned ID while holding the
# admission scope. A consumed rate token is deliberately not refunded.
sub create_fleet_backup_target {
    my ($self, $row, $planned_id, $reservation, $admission) = @_;
    return _failure('invalid_request') if !_valid_fleet_backup_row($row)
        || !_valid_fleet_planned_id($planned_id);
    return _failure('backup_storage_unavailable') if !$self->_fleet_admission_held($admission)
        || !defined($reservation);
    my $expected = { name => $row->{name}, uid => $row->{uid}, gid => $row->{gid} };
    return _failure('backup_storage_unavailable')
        if !$self->{backup_rate_ledger}->consume($reservation, $expected);
    return _failure('target_changed') if !$self->_fleet_instance_matches($row);
    my $instance_lock = $self->_acquire_instance_lock($expected, 1);
    return _failure('operation_in_progress') if !defined($instance_lock);
    my ($account, $manifest, $error) = $self->_fleet_backup_target_recheck_locked($row);
    if ($error) { close($instance_lock); return _failure($error) }
    my ($directory, $directory_state) = $self->_backup_directory($account, 1);
    if (!$directory || $directory_state ne 'ready') {
        close($instance_lock);
        return _failure('backup_storage_unavailable');
    }
    my ($backup_lock, $lock_error) = $self->_acquire_backup_lock($directory);
    if (!defined($backup_lock)) { close($instance_lock); return _failure($lock_error) }
    my @backup_directory = lstat($directory);
    my $pre_cli_check = sub {
        my (undef, undef, $changed) = $self->_fleet_backup_target_recheck_locked($row);
        return 0 if $changed;
        my ($verified_directory, $verified_state) = $self->_backup_directory($account, 0);
        return 0 if !$verified_directory || $verified_state ne 'ready'
            || $verified_directory ne $directory;
        my @current_directory = lstat($directory);
        return 0 if !@backup_directory || !@current_directory
            || "$backup_directory[0]" ne "$current_directory[0]"
            || "$backup_directory[1]" ne "$current_directory[1]";
        return 1;
    };
    my $response = eval {
        $self->_create_backup_locked($account, $manifest, $directory, undef, undef,
            $planned_id, $pre_cli_check)
    };
    my $raised = $@;
    my (undef, undef, $changed) = $self->_fleet_backup_target_recheck_locked($row);
    my $closed_backup = close($backup_lock);
    my $closed_instance = close($instance_lock);
    return _failure('fleet_backup_outcome_unknown') if $raised || $changed
        || !$closed_backup || !$closed_instance || ref($response) ne 'HASH'
        || ($response->{success} && (ref($response->{backup}) ne 'HASH'
            || ($response->{backup}->{id} // '') ne $planned_id));
    return $response;
}

# A worker may mark its durable claim complete only after this internal,
# read-only receipt succeeds. The planned ID can be older than the submission
# window: a delayed worker must never create a second backup to find out.
sub prove_fleet_backup_retained {
    my ($self, $row, $planned_id, $admission) = @_;
    return _failure('invalid_request') if !_valid_fleet_backup_row($row)
        || !defined($planned_id) || ref($planned_id)
        || $planned_id !~ /\Asnapshot-[0-9]{10}-[a-f0-9]{8}[.]rdb\z/;
    return _failure('backup_storage_unavailable') if $self->{expected_owner_uid} != 0
        || !$self->_fleet_admission_held($admission);
    return _failure('target_changed') if !$self->_fleet_instance_matches($row);
    my $expected = { name => $row->{name}, uid => $row->{uid}, gid => $row->{gid} };
    my $instance_lock = $self->_acquire_instance_lock($expected, 1);
    return _failure('operation_in_progress') if !defined($instance_lock);
    my $receipt = eval { $self->_prove_fleet_backup_retained_locked($row, $planned_id) };
    my $raised = $@;
    my $closed = close($instance_lock);
    return _failure('fleet_backup_outcome_unknown') if $raised || !$closed
        || ref($receipt) ne 'HASH';
    return $receipt;
}

sub _prove_fleet_backup_retained_locked {
    my ($self, $row, $planned_id) = @_;
    my ($account, $manifest, $changed) = $self->_fleet_backup_target_recheck_locked($row);
    return _failure('target_changed') if $changed;
    my ($directory, $state) = $self->_backup_directory($account, 0);
    return _failure('fleet_backup_outcome_unknown') if !$directory || $state ne 'ready';
    my @directory_before = lstat($directory);
    my ($backup_lock) = $self->_acquire_backup_lock($directory, 1);
    return _failure('fleet_backup_outcome_unknown') if !defined($backup_lock);
    my $proved = eval {
        $self->_fleet_retained_snapshot_locked($row, $planned_id, $account,
            $manifest, $directory, \@directory_before)
    };
    my $raised = $@;
    my $closed = close($backup_lock);
    return _failure('fleet_backup_outcome_unknown') if $raised || !$closed || !$proved;
    return { success => JSON::PP::true, retained => JSON::PP::true,
        backup => { id => $planned_id }, version => 1 };
}

# Scalar readdir with an errno check is intentional. This scan independently
# checks the exact planned snapshot; the shared backup readers also fail closed
# on partial directory reads. No lock or directory is created here.
sub _fleet_retained_names_locked {
    my ($self, $directory, $account, $planned_id) = @_;
    opendir(my $handle, $directory) or return 0;
    my @names;
    $! = 0;
    while (defined(my $name = readdir($handle))) {
        push @names, $name if $name ne '.' && $name ne '..';
        if (@names > 5) { closedir($handle); return 0 }
        $! = 0;
    }
    my $read_ok = $! == 0;
    my $closed = closedir($handle);
    return 0 if !$read_ok || !$closed;
    my $snapshots = 0;
    my $found = 0;
    for my $name (@names) {
        next if $name eq 'backup.lock' || $name eq '.backup-transaction.json';
        return 0 if $name !~ /\Asnapshot-([0-9]{10})-[a-f0-9]{8}[.]rdb\z/
            || $1 > time + 300;
        ++$snapshots;
        $found = 1 if $name eq $planned_id;
        my @st = lstat(File::Spec->catfile($directory, $name));
        return 0 if !@st || !S_ISREG($st[2])
            || $st[4] != $self->{expected_owner_uid} || $st[5] != $account->{gid}
            || $st[3] != 1 || ($st[2] & 07777) != 0640
            || $st[7] < 1 || $st[7] > $MAX_BACKUP_BYTES;
    }
    return $found && $snapshots <= $MAX_BACKUPS_PER_ACCOUNT ? 1 : 0;
}

sub _fleet_retained_snapshot_locked {
    my ($self, $row, $planned_id, $account, $manifest, $directory, $directory_before) = @_;
    my $directory_unchanged = sub {
        my ($current, $state) = $self->_backup_directory($account, 0);
        return 0 if !$current || $state ne 'ready' || $current ne $directory;
        my @st = lstat($directory);
        return @st && $st[0] == $directory_before->[0]
            && $st[1] == $directory_before->[1] ? 1 : 0;
    };
    return 0 if !$directory_unchanged->();
    my $transaction = $self->_backup_transaction($directory, $account);
    my (undef, $journal_state) = $transaction->read();
    return 0 if $journal_state ne 'valid'
        || $transaction->status() ne 'ready'
        || !$self->_fleet_retained_names_locked($directory, $account, $planned_id);
    my $path = File::Spec->catfile($directory, $planned_id);
    my @named = lstat($path);
    return 0 if !@named || !S_ISREG($named[2])
        || $named[4] != $self->{expected_owner_uid} || $named[5] != $account->{gid}
        || $named[3] != 1 || ($named[2] & 07777) != 0640
        || $named[7] < 1 || $named[7] > $MAX_BACKUP_BYTES;
    sysopen(my $file, $path, O_RDONLY | O_NOFOLLOW) or return 0;
    my @opened = stat($file);
    my $valid = @opened && _fleet_same_snapshot(\@named, \@opened);
    my $first_digest;
    if ($valid) {
        $first_digest = _fleet_snapshot_digest($file, $named[7]);
        $valid = 0 if !defined($first_digest);
    }
    $valid = 0 if !$valid || !$self->_run_rdb_check($manifest->{backend}, $path, $account);
    my $last_digest;
    if ($valid) {
        $valid = seek($file, 0, 0) ? 1 : 0;
        $last_digest = _fleet_snapshot_digest($file, $named[7]) if $valid;
        $valid = 0 if !defined($last_digest) || $first_digest ne $last_digest;
    }
    my @after_open = stat($file);
    my @after_named = lstat($path);
    $valid = 0 if !@after_open || !@after_named
        || !_fleet_same_snapshot(\@named, \@after_open)
        || !_fleet_same_snapshot(\@named, \@after_named);
    close($file) or $valid = 0;
    return 0 if !$valid || !$directory_unchanged->()
        || !$self->_fleet_retained_names_locked($directory, $account, $planned_id)
        || $transaction->status() ne 'ready';
    my (undef, $journal_after) = $transaction->read();
    return 0 if $journal_after ne 'valid';
    my (undef, undef, $changed) = $self->_fleet_backup_target_recheck_locked($row);
    return $changed ? 0 : 1;
}

sub _fleet_same_snapshot {
    my ($left, $right) = @_;
    return 0 if ref($left) ne 'ARRAY' || ref($right) ne 'ARRAY'
        || @{$left} < 11 || @{$right} < 11;
    for my $field (0, 1, 2, 3, 4, 5, 7, 9, 10) {
        return 0 if $left->[$field] != $right->[$field];
    }
    return 1;
}

sub _fleet_snapshot_digest {
    my ($file, $expected_bytes) = @_;
    return undef if !$file || !$expected_bytes || $expected_bytes > $MAX_BACKUP_BYTES;
    my $digest = Digest::SHA->new(256);
    my $total = 0;
    while (1) {
        my $read = sysread($file, my $buffer, 65536);
        return undef if !defined($read);
        last if $read == 0;
        $total += $read;
        return undef if $total > $expected_bytes;
        $digest->add($buffer);
    }
    return $total == $expected_bytes ? $digest->hexdigest : undef;
}

sub _create_backup_public_locked {
    my ($self, $account) = @_;
    my $manifest = $self->_read_manifest($account);
    return _failure('not_configured') if !$manifest;
    my ($active, $state) = $self->_systemctl('is-active', $self->_unit_name($account->{name}));
    return _failure('not_running') if !$active || $state ne 'active';

    my ($directory, $directory_state) = $self->_backup_directory($account, 1);
    return _failure('backup_storage_unavailable') if !$directory || $directory_state ne 'ready';
    my ($lock, $lock_error) = $self->_acquire_backup_lock($directory);
    return _failure($lock_error) if !defined($lock);
    my $response = eval { $self->_create_backup_locked($account, $manifest, $directory, undef) };
    close($lock);
    return $response if ref($response) eq 'HASH';
    return _failure($self->_backup_transaction($directory, $account)->status() eq 'ready'
        ? 'backup_storage_unavailable' : 'backup_recovery_required');
}

sub _acquire_backup_lock {
    my ($self, $directory, $read_only) = @_;
    my $lock_path = File::Spec->catfile($directory, 'backup.lock');
    my $lock;
    my $flags = $read_only ? O_RDONLY | O_NOFOLLOW : O_WRONLY | O_CREAT | O_NOFOLLOW;
    return (undef, 'backup_storage_unavailable') if !sysopen($lock, $lock_path, $flags, 0600);
    my @lock_stat = stat($lock);
    my @path_stat = lstat($lock_path);
    if (!@lock_stat || !@path_stat || !S_ISREG($lock_stat[2])
        || $lock_stat[0] != $path_stat[0] || $lock_stat[1] != $path_stat[1]
        || $lock_stat[4] != $self->{expected_owner_uid}
        || $lock_stat[5] != $self->{expected_owner_uid} || $lock_stat[3] != 1 || ($lock_stat[2] & 0777) != 0600) {
        close($lock);
        return (undef, 'backup_storage_unavailable');
    }
    if (!flock($lock, LOCK_EX | LOCK_NB)) {
        close($lock);
        return (undef, 'backup_in_progress');
    }
    return ($lock, undef);
}

sub _backup_transaction {
    my ($self, $directory, $account) = @_;
    return Orm::Broker::BackupTransaction->new(
        directory => $directory, uid => $self->{expected_owner_uid}, gid => $account->{gid},
        account_uid => $account->{uid}, account => $account->{name}, fault => $self->{backup_fault},
    );
}

sub _create_backup_locked {
    my ($self, $account, $manifest, $directory, $preserve_id, $allowed_restore_stage,
        $planned_id, $pre_cli_check) = @_;
    return _failure('invalid_request') if defined($pre_cli_check) && ref($pre_cli_check) ne 'CODE';
    my $transaction = $self->_backup_transaction($directory, $account);
    return _failure('backup_recovery_required')
        if $transaction->status($allowed_restore_stage) ne 'ready';
    my $existing = $self->_read_backup_entries($directory, $account);
    return _failure('backup_storage_unavailable') if ref($existing) ne 'ARRAY'
        || @{$existing} > $MAX_BACKUPS_PER_ACCOUNT;
    return _failure('backup_storage_unavailable') if defined($planned_id)
        && grep { $_->{id} ge $planned_id } @{$existing};
    my $effective_policy = $self->{provider_policy}->effective_for($account);
    return _failure('provider_policy_unavailable') if ref($effective_policy) ne 'HASH';
    my $retention = $manifest->{version} >= 3
        ? $manifest->{provisioned_defaults}->{backup_retention} : $effective_policy->{backup_retention};
    my $retention_limit = $effective_policy->{mode} eq 'enforce'
        ? $retention : $MAX_BACKUPS_PER_ACCOUNT;
    return _failure('provider_policy_unavailable') if $retention_limit !~ /\A[1-3]\z/;
    # A restore must retain both the selected RDB and its fresh safety copy.
    # Reject an impossible one-snapshot policy before writing a transaction.
    return _failure('backup_retention_failed')
        if defined($preserve_id) && $retention_limit < 2;
    my $created_at = time;
    return _failure('invalid_request') if defined($planned_id)
        && !_valid_fleet_planned_id($planned_id);
    my $backup_id;
    my $temporary;
    for (1 .. 3) {
        $backup_id = defined($planned_id) ? $planned_id
            : sprintf('snapshot-%010d-%08x.rdb', $created_at, int(rand(4294967296)));
        $temporary = File::Spec->catfile($directory, '.snapshot-' . $$ . '-' . sprintf('%08x', int(rand(4294967296))) . '.tmp');
        last if !-e $temporary && !-l $temporary && !-e File::Spec->catfile($directory, $backup_id)
            && !-l File::Spec->catfile($directory, $backup_id);
        undef $temporary;
    }
    return _failure('backup_storage_unavailable') if !defined($temporary);
    my $record = {
        schema => 'orm-backup-transaction-v1', phase => 'prepared', backup_id => $backup_id,
        stage => (File::Spec->splitpath($temporary))[2], account => $account->{name},
        uid => 0 + $account->{uid}, gid => 0 + $account->{gid},
        directory_dev => 0 + (lstat($directory))[0], directory_ino => 0 + (lstat($directory))[1],
        retention => 0 + $retention_limit, baseline => [map { $_->{id} } @{$existing}],
        preserve_id => $preserve_id,
    };
    my $planned_retire = $transaction->retirement_plan($record);
    return _failure('backup_retention_failed') if ref($planned_retire) ne 'ARRAY';
    $record->{retire} = $planned_retire;
    return _failure('backup_storage_unavailable') if !$transaction->save($record);
    my $abort = sub {
        my ($error) = @_;
        return _failure($transaction->clear_prepublication($record) ? $error : 'backup_recovery_required');
    };
    my $stage;
    return $abort->('backup_storage_unavailable')
        if !sysopen($stage, $temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    my $stage_ok = chown($self->{expected_owner_uid}, $self->{expected_owner_uid}, $temporary)
        && chmod(0600, $temporary) && close($stage);
    if (!$stage_ok) {
        return $abort->('backup_storage_unavailable');
    }

    return $abort->('target_changed') if defined($pre_cli_check)
        && !eval { $pre_cli_check->() };

    my $created = $self->_run_backup_cli($manifest->{backend}, $manifest->{socket}, $temporary);
    my @stage_stat = lstat($temporary);
    my $valid_stage = $created && @stage_stat && S_ISREG($stage_stat[2])
        && $stage_stat[4] == $self->{expected_owner_uid} && $stage_stat[5] == $self->{expected_owner_uid}
        && $stage_stat[3] == 1 && ($stage_stat[2] & 0777) == 0600
        && $stage_stat[7] > 0 && $stage_stat[7] <= $MAX_BACKUP_BYTES;
    if (!$valid_stage) {
        return $abort->($created ? 'backup_invalid' : 'backup_failed');
    }

    my $destination = File::Spec->catfile($directory, $backup_id);
    if (!chown($self->{expected_owner_uid}, $account->{gid}, $temporary)
        || !chmod(0640, $temporary)) {
        return $abort->('backup_storage_unavailable');
    }
    my $rdb_valid = $self->_run_rdb_check($manifest->{backend}, $temporary, $account);
    if (!$rdb_valid) {
        return $abort->(defined($rdb_valid) ? 'backup_invalid' : 'backup_validation_unavailable');
    }
    return _failure('backup_recovery_required')
        if !$transaction->sync_stage($record->{stage}, $account->{gid}, 0640, $MAX_BACKUP_BYTES)
        || !$transaction->sync_directory();
    $record->{phase} = 'staged';
    return _failure('backup_recovery_required') if !$transaction->save($record);
    return _failure('backup_recovery_required') if -e $destination || -l $destination;
    if (!rename($temporary, $destination)) {
        return _failure('backup_recovery_required');
    }
    $transaction->_fault('publish_rename');
    return _failure('backup_recovery_required') if !$transaction->sync_directory();
    $record->{phase} = 'published';
    return _failure('backup_recovery_required') if !$transaction->save($record);
    my $all_entries = $self->_read_backup_entries($directory, $account);
    return _failure('backup_recovery_required') if ref($all_entries) ne 'ARRAY';
    my @expected_ids = sort { $b cmp $a } ($backup_id, map { $_->{id} } @{$existing});
    return _failure('backup_recovery_required')
        if join(',', map { $_->{id} } @{$all_entries}) ne join(',', @expected_ids);
    my @retire = @{$record->{retire}};
    $record->{phase} = 'retiring';
    return _failure('backup_recovery_required') if !$transaction->save($record);
    for my $old_id (@retire) {
        my $old_path = File::Spec->catfile($directory, $old_id);
        my $retired_path = File::Spec->catfile($directory, '.retired-' . $old_id);
        return _failure('backup_recovery_required') if -e $retired_path || -l $retired_path
            || !rename($old_path, $retired_path);
        $transaction->_fault('retire_rename');
        return _failure('backup_recovery_required') if !$transaction->sync_directory();
    }
    my $retained_entries = $self->_read_backup_entries($directory, $account);
    return _failure('backup_recovery_required') if ref($retained_entries) ne 'ARRAY';
    return _failure('backup_recovery_required') if @{$retained_entries} > $retention_limit;
    my ($created_entry) = grep { $_->{id} eq $backup_id } @{$retained_entries};
    return _failure('backup_recovery_required') if ref($created_entry) ne 'HASH';
    $transaction->_fault('receipt_write');
    $record->{phase} = 'complete';
    return _failure('backup_recovery_required') if !$transaction->save($record);
    for my $old_id (@retire) {
        return _failure('backup_recovery_required')
            if !unlink(File::Spec->catfile($directory, '.retired-' . $old_id));
    }
    return _failure('backup_recovery_required') if !$transaction->sync_directory();
    $transaction->_fault('retirement_fsync');
    $record->{phase} = 'clean';
    return _failure('backup_recovery_required') if !$transaction->save($record);
    return { backup => $created_entry, success => JSON::PP::true, version => 1 };
}

sub restore_backup {
    my ($self, $account, $backup_id, $reservation) = @_;
    return _failure('invalid_request') if !_valid_account($account);
    my $admission = eval { $self->{backup_admission_call}->() };
    return _failure('backup_storage_unavailable') if !$admission;
    my $rate_error = $self->_reserve_backup_operation($account, $reservation);
    if ($rate_error) { close($admission); return _failure($rate_error) }
    my $lock = $self->_acquire_instance_lock($account);
    if (!defined($lock)) { close($admission); return _failure('operation_in_progress') }
    my $response = $self->_restore_backup_locked($account, $backup_id);
    close($lock);
    close($admission);
    return $response;
}

sub _restore_backup_locked {
    my ($self, $account, $backup_id) = @_;
    my $manifest = $self->_read_manifest($account);
    return _failure('not_configured') if !$manifest;
    return _failure('invalid_request') if !defined($backup_id) || ref($backup_id)
        || $backup_id !~ /\Asnapshot-[0-9]{10}-[a-f0-9]{8}[.]rdb\z/;

    my $unit = $self->_unit_name($account->{name});
    my ($active, $state) = $self->_systemctl('is-active', $unit);
    return $self->_restore_audit_response($account, $backup_id, undef, 'not_running', $state)
        if !$active || $state ne 'active';

    my ($directory, $directory_state) = $self->_backup_directory($account, 0);
    return $self->_restore_audit_response($account, $backup_id, undef, 'backup_storage_unavailable', 'running')
        if !$directory || $directory_state ne 'ready';
    my ($lock, $lock_error) = $self->_acquire_backup_lock($directory);
    return $self->_restore_audit_response($account, $backup_id, undef, $lock_error, 'running')
        if !defined($lock);

    if ($self->_backup_transaction($directory, $account)->status() ne 'ready') {
        close($lock);
        return $self->_restore_audit_response($account, $backup_id, undef,
            'backup_recovery_required', 'running', _failure('backup_recovery_required'));
    }

    my @temporary_paths;
    my $safety_id;
    my $finish = sub {
        my ($response, $outcome, $final_state) = @_;
        for my $path (@temporary_paths) {
            unlink($path) if -e $path || -l $path;
        }
        close($lock);
        return $self->_restore_audit_response($account, $backup_id, $safety_id, $outcome, $final_state, $response);
    };

    my $entries = $self->_read_backup_entries($directory, $account);
    return $finish->(_failure('backup_storage_unavailable'), 'backup_storage_unavailable', 'running')
        if ref($entries) ne 'ARRAY';
    return $finish->(_failure('backup_not_found'), 'backup_not_found', 'running')
        if !(grep { $_->{id} eq $backup_id } @{$entries});

    my $restore_stage = $self->_new_backup_stage_path($directory, 'restore');
    return $finish->(_failure('backup_storage_unavailable'), 'backup_storage_unavailable', 'running')
        if !defined($restore_stage);
    push @temporary_paths, $restore_stage;
    my $staged = $self->_stage_backup_copy($directory, $backup_id, $restore_stage, $account);
    return $finish->(_failure($staged ? 'backup_invalid' : 'backup_storage_unavailable'),
        $staged ? 'backup_invalid' : 'backup_storage_unavailable', 'running') if !$staged;

    my $valid_rdb = $self->_run_rdb_check($manifest->{backend}, $restore_stage, $account);
    return $finish->(_failure(defined($valid_rdb) ? 'backup_invalid' : 'restore_validation_unavailable'),
        defined($valid_rdb) ? 'backup_invalid' : 'restore_validation_unavailable', 'running') if !$valid_rdb;

    my $target = File::Spec->catfile($manifest->{data}, 'dump.rdb');
    return $finish->(_failure('backup_storage_unavailable'), 'backup_storage_unavailable', 'running')
        if !$self->_restore_target_safe($target, $account);

    my $safety = $self->_create_backup_locked($account, $manifest, $directory, $backup_id,
        (File::Spec->splitpath($restore_stage))[2]);
    if (ref($safety) ne 'HASH' || !$safety->{success} || ref($safety->{backup}) ne 'HASH') {
        my $error = ref($safety) eq 'HASH' && defined($safety->{error}) ? $safety->{error} : 'backup_failed';
        return $finish->(_failure($error), $error, 'running');
    }
    $safety_id = $safety->{backup}->{id};

    my $rollback_stage = $self->_new_backup_stage_path($directory, 'rollback');
    return $finish->(_failure('backup_storage_unavailable'), 'backup_storage_unavailable', 'running')
        if !defined($rollback_stage);
    push @temporary_paths, $rollback_stage;
    my $safety_staged = $self->_stage_backup_copy($directory, $safety_id, $rollback_stage, $account);
    return $finish->(_failure($safety_staged ? 'backup_invalid' : 'backup_storage_unavailable'),
        $safety_staged ? 'backup_invalid' : 'backup_storage_unavailable', 'running') if !$safety_staged;
    my $safety_valid = $self->_run_rdb_check($manifest->{backend}, $rollback_stage, $account);
    return $finish->(_failure(defined($safety_valid) ? 'backup_invalid' : 'restore_validation_unavailable'),
        defined($safety_valid) ? 'backup_invalid' : 'restore_validation_unavailable', 'running') if !$safety_valid;

    my ($stopped) = $self->_systemctl('stop', '--no-block', $unit);
    if (!$stopped || !$self->_wait_for_unit_state($unit, 'inactive', $self->{restore_state_timeout})) {
        my $recovered = $self->_ensure_unit_running($unit);
        return $finish->(_failure('restore_failed'), 'restore_failed', $recovered ? 'running' : 'unavailable');
    }
    if (!$self->_restore_target_safe($target, $account)) {
        my ($start_ok) = $self->_systemctl('start', '--no-block', $unit);
        my $recovered = $start_ok && $self->_wait_for_unit_state($unit, 'active', $self->{restore_state_timeout});
        return $finish->(_failure('restore_failed'), 'restore_failed', $recovered ? 'running' : 'unavailable');
    }

    my $installed = $self->_install_restore_stage($restore_stage, $target, $account);
    if (!$installed) {
        my $recovered = $installed < 0
            ? $self->_rollback_restore($unit, $rollback_stage, $target, $account)
            : $self->_ensure_unit_running($unit);
        my $error = $recovered ? 'restore_failed' : 'restore_rollback_failed';
        return $finish->(_failure($error), $error, $recovered ? 'running' : 'unavailable');
    }

    my ($start_ok) = $self->_systemctl('start', '--no-block', $unit);
    if ($start_ok && $self->_wait_for_unit_state($unit, 'active', $self->{restore_state_timeout})) {
        my $response = {
            backup_id => $backup_id,
            safety_backup_id => $safety_id,
            state => 'running',
            success => JSON::PP::true,
            version => 1,
        };
        return $finish->($response, 'success', 'running');
    }

    if ($self->_rollback_restore($unit, $rollback_stage, $target, $account)) {
        return $finish->(_failure('restore_failed'), 'restore_failed', 'running');
    }
    return $finish->(_failure('restore_rollback_failed'), 'restore_rollback_failed', 'unavailable');
}

sub _restore_audit_response {
    my ($self, $account, $backup_id, $safety_id, $outcome, $state, $response) = @_;
    $state = 'unavailable' if !defined($state) || $state !~ /\A(?:running|inactive|failed|unavailable)\z/;
    if (ref($self->{restore_audit}) eq 'CODE') {
        eval { $self->{restore_audit}->($account->{uid}, $account->{name}, $backup_id, $safety_id, $outcome, $state) };
    } else {
        my $safe_backup = defined($backup_id) && $backup_id =~ /\Asnapshot-[0-9]{10}-[a-f0-9]{8}[.]rdb\z/
            ? $backup_id : 'invalid';
        my $safe_safety = defined($safety_id) && $safety_id =~ /\Asnapshot-[0-9]{10}-[a-f0-9]{8}[.]rdb\z/
            ? $safety_id : 'none';
        eval {
            openlog('orm-broker', 'pid', 'authpriv');
            syslog(LOG_NOTICE, 'backup_restore actor_uid=%s account=%s backup=%s safety=%s result=%s state=%s',
                $account->{uid}, $account->{name}, $safe_backup, $safe_safety, $outcome, $state)
                or die "syslog write failed";
            closelog();
        };
        eval { closelog(); };
    }
    if (ref($response) ne 'HASH') {
        $response = { error => 'restore_failed', success => JSON::PP::false, version => 1 };
    }
    $response->{safety_backup_id} = $safety_id if defined($safety_id)
        && $safety_id =~ /\Asnapshot-[0-9]{10}-[a-f0-9]{8}[.]rdb\z/;
    return $response;
}

sub _new_backup_stage_path {
    my ($self, $directory, $purpose) = @_;
    return undef if !defined($purpose) || $purpose !~ /\A(?:restore|rollback)\z/;
    for (1 .. 5) {
        my $path = File::Spec->catfile($directory, '.' . $purpose . '-' . $$ . '-' . sprintf('%08x', int(rand(4294967296))) . '.tmp');
        return $path if !-e $path && !-l $path;
    }
    return undef;
}

sub _stage_backup_copy {
    my ($self, $directory, $backup_id, $destination, $account) = @_;
    return 0 if !defined($backup_id) || $backup_id !~ /\Asnapshot-[0-9]{10}-[a-f0-9]{8}[.]rdb\z/
        || !defined($destination);
    my $source = File::Spec->catfile($directory, $backup_id);
    my @source_path_stat = lstat($source);
    return 0 if !@source_path_stat || !S_ISREG($source_path_stat[2])
        || $source_path_stat[4] != $self->{expected_owner_uid} || $source_path_stat[5] != $account->{gid}
        || $source_path_stat[3] != 1 || ($source_path_stat[2] & 0777) != 0640
        || $source_path_stat[7] < 1 || $source_path_stat[7] > $MAX_BACKUP_BYTES;
    my $input;
    return 0 if !sysopen($input, $source, O_RDONLY | O_NOFOLLOW);
    my @source_stat = stat($input);
    if (!@source_stat || $source_stat[0] != $source_path_stat[0] || $source_stat[1] != $source_path_stat[1]
        || $source_stat[4] != $self->{expected_owner_uid} || $source_stat[5] != $account->{gid}
        || $source_stat[3] != 1 || ($source_stat[2] & 0777) != 0640 || $source_stat[7] != $source_path_stat[7]) {
        close($input);
        return 0;
    }
    my $output;
    if (!sysopen($output, $destination, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600)) {
        close($input);
        return 0;
    }
    binmode($input);
    binmode($output);
    my $copied = 0;
    my $ok = 1;
    while (1) {
        my $buffer = '';
        my $read = read($input, $buffer, 65536);
        if (!defined($read)) { $ok = 0; last; }
        last if $read == 0;
        $copied += $read;
        if ($copied > $MAX_BACKUP_BYTES || !print {$output} $buffer) { $ok = 0; last; }
    }
    $ok = 0 if $copied != $source_stat[7];
    $ok = 0 if !close($input);
    $ok = 0 if !close($output);
    if ($ok) {
        $ok = chown($self->{expected_owner_uid}, $account->{gid}, $destination)
            && chmod(0640, $destination);
    }
    if (!$ok) {
        unlink($destination) if -e $destination || -l $destination;
        return 0;
    }
    my @destination_stat = lstat($destination);
    return 0 if !@destination_stat || !S_ISREG($destination_stat[2])
        || $destination_stat[4] != $self->{expected_owner_uid} || $destination_stat[5] != $account->{gid}
        || $destination_stat[3] != 1 || ($destination_stat[2] & 0777) != 0640
        || $destination_stat[7] != $source_stat[7];
    return 1;
}

sub _run_rdb_check {
    my ($self, $backend, $path, $account) = @_;
    if (ref($self->{rdb_check}) eq 'CODE') {
        my $valid = eval { $self->{rdb_check}->($backend, $path, $account) };
        return $@ ? 0 : ($valid ? 1 : 0);
    }
    return undef if !defined($backend) || !exists($self->{rdb_check_paths}->{$backend});
    my $checker;
    for my $candidate (@{$self->{rdb_check_paths}->{$backend}}) {
        $checker = _trusted_rdb_checker($candidate);
        last if defined($checker);
    }
    return undef if !defined($checker);
    my $pid = fork();
    return 0 if !defined($pid);
    if ($pid == 0) {
        local %ENV = (PATH => '/usr/bin:/bin', HOME => '/', LANG => 'C', LC_ALL => 'C');
        open(STDOUT, '>', '/dev/null') or _exit(127);
        open(STDERR, '>', '/dev/null') or _exit(127);
        $! = 0;
        $) = "$account->{gid} $account->{gid}";
        _exit(127) if $! != 0;
        setgid($account->{gid}) == 0 or _exit(127);
        setuid($account->{uid}) == 0 or _exit(127);
        exec {$checker} $checker, $path;
        _exit(127);
    }
    my $deadline = time + 30;
    while (1) {
        my $waited = waitpid($pid, WNOHANG);
        return $? == 0 ? 1 : 0 if $waited == $pid;
        return 0 if $waited == -1;
        if (time >= $deadline) {
            kill('TERM', $pid);
            my $grace = time + 1;
            while (time < $grace && waitpid($pid, WNOHANG) == 0) {
                select(undef, undef, undef, 0.05);
            }
            kill('KILL', $pid) if waitpid($pid, WNOHANG) == 0;
            waitpid($pid, 0);
            return 0;
        }
        select(undef, undef, undef, 0.05);
    }
}

sub _trusted_rdb_checker {
    my ($candidate) = @_;
    return undef if !defined($candidate)
        || $candidate !~ m{\A/usr/(?:local/)?(?:s?bin)/(?:redis|valkey)-check-rdb\z};
    my @entry = lstat($candidate);
    return undef if !@entry || $entry[4] != 0;
    my $entry_type = $entry[2] & S_IFMT;
    return undef if $entry_type != S_IFREG && $entry_type != S_IFLNK;
    my $resolved = $entry_type == S_IFLNK ? realpath($candidate) : $candidate;
    return undef if !defined($resolved);
    my @target;
    if ($entry_type == S_IFLNK) {
        @target = stat($candidate);
    } else {
        @target = @entry;
    }
    return undef if !@target;
    my $directories_safe = _trusted_system_directories($candidate)
        && _trusted_system_directories($resolved);
    return undef if !_rdb_checker_candidate_is_trusted(
        $candidate, $entry[2], $entry[4], $target[2], $target[4], $resolved,
        $directories_safe, -x $candidate ? 1 : 0,
    );
    return $candidate;
}

sub _trusted_system_directories {
    my ($path) = @_;
    return 0 if !defined($path) || $path !~ m{\A/};
    my $directory = dirname($path);
    while (1) {
        my @stat = lstat($directory);
        return 0 if !@stat || !S_ISDIR($stat[2]) || $stat[4] != 0 || ($stat[2] & 0022) != 0;
        last if $directory eq '/';
        my $parent = dirname($directory);
        return 0 if $parent eq $directory;
        $directory = $parent;
    }
    return 1;
}

sub _rdb_checker_candidate_is_trusted {
    my ($candidate, $entry_mode, $entry_uid, $target_mode, $target_uid, $resolved,
        $directories_safe, $executable) = @_;
    return 0 if !defined($candidate) || !defined($entry_mode) || !defined($entry_uid)
        || !defined($target_mode) || !defined($target_uid) || !defined($resolved)
        || !$directories_safe || !$executable || $entry_uid != 0 || $target_uid != 0
        || !S_ISREG($target_mode) || ($target_mode & 0022) != 0;
    my ($backend) = $candidate =~ m{\A/usr/(?:local/)?(?:s?bin)/(redis|valkey)-check-rdb\z};
    return 0 if !defined($backend);
    my $entry_type = $entry_mode & S_IFMT;
    if ($entry_type == S_IFREG) {
        return $resolved eq $candidate ? 1 : 0;
    }
    return 0 if $entry_type != S_IFLNK;
    return $resolved =~ m{\A/usr/(?:local/)?(?:s?bin)/\Q$backend\E-server\z} ? 1 : 0;
}

sub _restore_target_safe {
    my ($self, $path, $account, $allow_broker_owned) = @_;
    my @path_stat = lstat($path);
    return 1 if !@path_stat && !-e $path && !-l $path;
    my $account_owned = @path_stat && $path_stat[4] == $account->{uid}
        && $path_stat[5] == $account->{gid} && ($path_stat[2] & 0777) == 0600;
    my $broker_owned = $allow_broker_owned && @path_stat && $path_stat[4] == $self->{expected_owner_uid}
        && $path_stat[5] == $account->{gid} && ($path_stat[2] & 0777) == 0640;
    return 0 if !@path_stat || !S_ISREG($path_stat[2]) || (!$account_owned && !$broker_owned)
        || $path_stat[3] != 1 || $path_stat[7] > $MAX_BACKUP_BYTES;
    my $file;
    return 0 if !sysopen($file, $path, O_RDONLY | O_NOFOLLOW);
    my @opened = stat($file);
    close($file) or return 0;
    my $opened_account_owned = @opened && $opened[4] == $account->{uid}
        && $opened[5] == $account->{gid} && ($opened[2] & 0777) == 0600;
    my $opened_broker_owned = $allow_broker_owned && @opened && $opened[4] == $self->{expected_owner_uid}
        && $opened[5] == $account->{gid} && ($opened[2] & 0777) == 0640;
    return @opened && $opened[0] == $path_stat[0] && $opened[1] == $path_stat[1]
        && ($opened_account_owned || $opened_broker_owned) && $opened[3] == 1 && $opened[7] == $path_stat[7];
}

sub _install_restore_stage {
    my ($self, $stage, $target, $account, $allow_broker_owned) = @_;
    return 0 if !$self->_restore_target_safe($target, $account, $allow_broker_owned) || !rename($stage, $target);
    return chown($account->{uid}, $account->{gid}, $target) && chmod(0600, $target) ? 1 : -1;
}

sub _ensure_unit_running {
    my ($self, $unit) = @_;
    my (undef, $state) = $self->_systemctl('is-active', $unit);
    return 1 if defined($state) && $state eq 'active';
    my ($started) = $self->_systemctl('start', '--no-block', $unit);
    return $started && $self->_wait_for_unit_state($unit, 'active', $self->{restore_state_timeout}) ? 1 : 0;
}

sub _rollback_restore {
    my ($self, $unit, $rollback_stage, $target, $account) = @_;
    my ($stopped) = $self->_systemctl('stop', '--no-block', $unit);
    return 0 if !$stopped || !$self->_wait_for_unit_state($unit, 'inactive', $self->{restore_state_timeout});
    my $installed = $self->_install_restore_stage($rollback_stage, $target, $account, 1);
    return 0 if $installed != 1;
    my ($started) = $self->_systemctl('start', '--no-block', $unit);
    return $started && $self->_wait_for_unit_state($unit, 'active', $self->{restore_state_timeout}) ? 1 : 0;
}

sub _wait_for_unit_state {
    my ($self, $unit, $expected, $timeout) = @_;
    my $deadline = time + $timeout;
    while (1) {
        my (undef, $state) = $self->_systemctl('is-active', $unit);
        return 1 if defined($state) && $state eq $expected;
        return 0 if time >= $deadline;
        select(undef, undef, undef, 0.1);
    }
}

sub _backup_directory {
    my ($self, $account, $create) = @_;
    return (undef, 'unsafe') if !_valid_account($account) || !$self->_trusted_directory($self->{data_root});
    my $root = File::Spec->catdir($self->{data_root}, '.orm-backups');
    my @root_stat = lstat($root);
    if (!@root_stat) {
        return (undef, 'absent') if !$create;
        return (undef, 'unsafe') if !mkdir($root, 0711)
            || !chown($self->{expected_owner_uid}, $self->{expected_owner_uid}, $root)
            || !chmod(0711, $root);
        @root_stat = lstat($root);
    }
    return (undef, 'unsafe') if !@root_stat || !S_ISDIR($root_stat[2])
        || $root_stat[4] != $self->{expected_owner_uid} || $root_stat[5] != $self->{expected_owner_uid}
        || ($root_stat[2] & 0777) != 0711;

    my $directory = File::Spec->catdir($root, $account->{name});
    my @directory_stat = lstat($directory);
    if (!@directory_stat) {
        return (undef, 'absent') if !$create;
        return (undef, 'unsafe') if !mkdir($directory, 0750)
            || !chown($self->{expected_owner_uid}, $account->{gid}, $directory)
            || !chmod(0750, $directory);
        @directory_stat = lstat($directory);
    }
    return (undef, 'unsafe') if !@directory_stat || !S_ISDIR($directory_stat[2])
        || $directory_stat[4] != $self->{expected_owner_uid} || $directory_stat[5] != $account->{gid}
        || ($directory_stat[2] & 0777) != 0750;
    # Persist both parent entries before any snapshot can be reported durable.
    return (undef, 'unsafe') if $create
        && (!$self->_sync_backup_parent($self->{data_root}) || !$self->_sync_backup_parent($root));
    return ($directory, 'ready');
}

sub _sync_backup_parent {
    my ($self, $path) = @_;
    my @named = lstat($path);
    return 0 if !@named || !S_ISDIR($named[2]) || $named[4] != $self->{expected_owner_uid}
        || ($named[2] & 0022) != 0;
    sysopen(my $dir, $path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW) or return 0;
    my @st = stat($dir);
    my $ok = @st && $st[0] == $named[0] && $st[1] == $named[1] && $dir->sync();
    close($dir) or $ok = 0;
    return $ok ? 1 : 0;
}

sub _next_backup_directory_entry {
    my ($self, $handle) = @_;
    return scalar(readdir($handle));
}

sub _read_backup_entries {
    my ($self, $directory, $account) = @_;
    return undef if !opendir(my $handle, $directory);
    my @names;
    while (1) {
        $! = 0;
        my $name = $self->_next_backup_directory_entry($handle);
        if (!defined($name)) {
            my $read_error = 0 + $!;
            my $closed = closedir($handle);
            return undef if $read_error || !$closed;
            last;
        }
        push @names, $name;
        if (@names > $MAX_BACKUP_DIRECTORY_ENTRIES) {
            closedir($handle);
            return undef;
        }
    }
    my @entries;
    for my $name (@names) {
        next if $name !~ /\Asnapshot-([0-9]{10})-([a-f0-9]{8})[.]rdb\z/;
        my $created_at = 0 + $1;
        my $path = File::Spec->catfile($directory, $name);
        my @path_stat = lstat($path);
        return undef if !@path_stat || !S_ISREG($path_stat[2])
            || $path_stat[4] != $self->{expected_owner_uid} || $path_stat[5] != $account->{gid}
            || $path_stat[3] != 1 || ($path_stat[2] & 0777) != 0640
            || $path_stat[7] == 0 || $path_stat[7] > $MAX_BACKUP_BYTES || $created_at > time + 300;
        return undef if !sysopen(my $file, $path, O_RDONLY | O_NOFOLLOW);
        my @file_stat = stat($file);
        close($file) or return undef;
        return undef if !@file_stat || $file_stat[0] != $path_stat[0] || $file_stat[1] != $path_stat[1]
            || $file_stat[4] != $self->{expected_owner_uid} || $file_stat[5] != $account->{gid}
            || $file_stat[3] != 1 || ($file_stat[2] & 0777) != 0640
            || $file_stat[7] != $path_stat[7] || $file_stat[7] > $MAX_BACKUP_BYTES;
        push @entries, { created_at => $created_at, id => $name, size_bytes => 0 + $file_stat[7] };
    }
    @entries = sort { $b->{created_at} <=> $a->{created_at} || $b->{id} cmp $a->{id} } @entries;
    return \@entries;
}

sub _run_backup_cli {
    my ($self, $backend, $socket, $destination) = @_;
    return 0 if !defined($backend) || $backend !~ /\A(?:redis|valkey)\z/;
    return 0 if !defined($socket) || ref($socket);
    my ($account_name) = $socket =~ m{\A\Q$self->{data_root}\E/([a-zA-Z0-9_-]{1,16})/redis\.sock\z};
    return 0 if !defined($account_name) || !defined($destination) || ref($destination);
    my ($auth_valid, $auth_secret) = $self->_auth_secret_for_socket($socket);
    return 0 if !$auth_valid;
    my $backup_directory = File::Spec->catdir($self->{data_root}, '.orm-backups', $account_name);
    return 0 if $destination !~ m{\A\Q$backup_directory\E/[.]snapshot-[0-9]+-[a-f0-9]{8}[.]tmp\z};
    if (ref($self->{backup_create}) eq 'CODE') {
        return eval { $self->{backup_create}->($backend, $socket, $destination) } ? 1 : 0;
    }
    my $client_name = $backend eq 'valkey' ? 'valkey' : 'redis';
    my $path;
    for my $candidate (@{$self->{client_paths}->{$client_name} // []}) {
        next if !defined($candidate) || $candidate !~ m{\A/usr/(?:local/)?(?:s?bin)/(?:redis|valkey)-cli\z};
        my @stat = lstat($candidate);
        next if !@stat || !S_ISREG($stat[2]) || $stat[4] != $self->{expected_owner_uid}
            || ($stat[2] & 0022) != 0 || !-x $candidate;
        $path = $candidate;
        last;
    }
    return 0 if !defined($path);

    my $pid = fork();
    return 0 if !defined($pid);
    if ($pid == 0) {
        local %ENV = (PATH => '/usr/bin:/bin', HOME => '/', LANG => 'C', LC_ALL => 'C');
        $ENV{REDISCLI_AUTH} = $auth_secret if defined($auth_secret);
        umask(0077);
        open(STDOUT, '>', '/dev/null') or _exit(127);
        open(STDERR, '>', '/dev/null') or _exit(127);
        exec {$path} $path, '-s', $socket, '--rdb', $destination;
        _exit(127);
    }
    my $deadline = time + $BACKUP_TIMEOUT_SECONDS;
    while (1) {
        my $waited = waitpid($pid, WNOHANG);
        return $? == 0 ? 1 : 0 if $waited == $pid;
        return 0 if $waited == -1;
        my @snapshot_stat = lstat($destination);
        if ((@snapshot_stat && $snapshot_stat[7] > $MAX_BACKUP_BYTES) || time >= $deadline) {
            kill('TERM', $pid);
            my $grace_deadline = time + 1;
            while (time < $grace_deadline && waitpid($pid, WNOHANG) == 0) {
                select(undef, undef, undef, 0.05);
            }
            kill('KILL', $pid) if waitpid($pid, WNOHANG) == 0;
            waitpid($pid, 0);
            return 0;
        }
        select(undef, undef, undef, 0.05);
    }
}

sub _stale_metrics {
    my ($self, $account) = @_;
    my $sample = $self->_read_metrics_snapshot($account);
    return undef if !$sample;
    my %public = map { $_ => $sample->{$_} } (@METRIC_FIELDS, 'sampled_at');
    $public{ping_latency_us} = $sample->{ping_latency_us} if exists($sample->{ping_latency_us});
    return {
        %public, retained => JSON::PP::true,
        stale => JSON::PP::true, success => JSON::PP::true, version => 1,
    };
}

sub _write_metrics_snapshot {
    my ($self, $account, $sample, $generation) = @_;
    return 0 if ref($sample) ne 'HASH';
    return 0 if !_valid_metrics({ map { $_ => $sample->{$_} } @METRIC_FIELDS });
    return 0 if exists($sample->{ping_latency_us}) && !_valid_ping_latency_us($sample->{ping_latency_us});
    return 0 if !defined($sample->{sampled_at}) || ref($sample->{sampled_at})
        || $sample->{sampled_at} !~ /\A[0-9]{1,10}\z/;
    my $path = File::Spec->catfile($self->_account_config_dir($account->{name}), 'metrics.json');
    my %stored = map { $_ => 0 + $sample->{$_} } (@METRIC_FIELDS, 'sampled_at');
    $stored{ping_latency_us} = 0 + $sample->{ping_latency_us} if exists($sample->{ping_latency_us});
    if (ref($generation) eq 'HASH'
        && defined($generation->{config_generation})
        && !ref($generation->{config_generation})
        && $generation->{config_generation} =~ /\A[0-9a-f]{64}\z/
        && defined($generation->{process_generation})
        && !ref($generation->{process_generation})
        && $generation->{process_generation} =~ /\A[0-9a-f]{32}\z/) {
        $stored{config_generation} = $generation->{config_generation};
        $stored{process_generation} = $generation->{process_generation};
    }
    my $snapshot = JSON::PP->new->canonical(1)->encode(\%stored) . "\n";
    return $self->_atomic_write($path, $snapshot, 0600, $self->{expected_owner_uid}, $self->{expected_owner_uid});
}

sub _write_security_metrics_snapshot {
    my ($self, $account, $raw) = @_;
    return 0 if ref($raw) ne 'HASH' || !_is_integer($raw->{sampled_at})
        || $raw->{sampled_at} > 9_999_999_999 || !_is_integer($raw->{uptime_seconds})
        || $raw->{uptime_seconds} > 9_999_999_999;
    my $lock = $self->_metrics_history_lock($account);
    return 0 if !defined($lock);
    my $previous = $self->_read_security_metrics_snapshot($account);
    my $sampledAt = 0 + $raw->{sampled_at};
    if (ref($previous) eq 'HASH' && $sampledAt <= $previous->{sampled_at}) {
        close($lock);
        return 0;
    }

    my $available = _is_integer($raw->{evicted_keys}) && length($raw->{evicted_keys}) <= 15
        && _is_integer($raw->{total_commands_processed}) && length($raw->{total_commands_processed}) <= 15;
    my $authAvailable = _is_integer($raw->{acl_access_denied_auth})
        && length($raw->{acl_access_denied_auth}) <= 15;
    my $snapshot = {
        available => $available ? 1 : 0,
        acl_access_denied_auth => $authAvailable ? 0 + $raw->{acl_access_denied_auth} : undef,
        auth_available => $authAvailable ? 1 : 0,
        auth_failures_delta => undef,
        auth_window_seconds => undef,
        auth_window_start_at => undef,
        evicted_keys => $available ? 0 + $raw->{evicted_keys} : undef,
        evicted_keys_delta => undef,
        sampled_at => $sampledAt,
        total_commands_processed => $available ? 0 + $raw->{total_commands_processed} : undef,
        total_commands_processed_delta => undef,
        uptime_seconds => 0 + $raw->{uptime_seconds},
        version => 2,
        window_seconds => undef,
        window_start_at => undef,
    };
    if ($available && ref($previous) eq 'HASH' && $previous->{available} == 1) {
        my $window = $sampledAt - $previous->{sampled_at};
        my $uptimeDelta = $snapshot->{uptime_seconds} - $previous->{uptime_seconds};
        my $tolerance = int($window / 10);
        $tolerance = 300 if $tolerance < 300;
        if ($window >= 1 && $window <= $MAX_SECURITY_METRICS_AGE_SECONDS
            && $uptimeDelta > 0 && abs($uptimeDelta - $window) <= $tolerance
            && $snapshot->{evicted_keys} >= $previous->{evicted_keys}
            && $snapshot->{total_commands_processed} >= $previous->{total_commands_processed}) {
            $snapshot->{evicted_keys_delta} = $snapshot->{evicted_keys} - $previous->{evicted_keys};
            $snapshot->{total_commands_processed_delta} = $snapshot->{total_commands_processed}
                - $previous->{total_commands_processed};
            $snapshot->{window_seconds} = $window;
            $snapshot->{window_start_at} = $previous->{sampled_at};
        }
    }
    if ($authAvailable && ref($previous) eq 'HASH' && $previous->{auth_available} == 1) {
        my $window = $sampledAt - $previous->{sampled_at};
        my $uptimeDelta = $snapshot->{uptime_seconds} - $previous->{uptime_seconds};
        my $tolerance = int($window / 10);
        $tolerance = 300 if $tolerance < 300;
        if ($window >= 1 && $window <= $MAX_SECURITY_METRICS_AGE_SECONDS
            && $uptimeDelta > 0 && abs($uptimeDelta - $window) <= $tolerance
            && $snapshot->{acl_access_denied_auth} >= $previous->{acl_access_denied_auth}) {
            $snapshot->{auth_failures_delta} = $snapshot->{acl_access_denied_auth}
                - $previous->{acl_access_denied_auth};
            $snapshot->{auth_window_seconds} = $window;
            $snapshot->{auth_window_start_at} = $previous->{sampled_at};
        }
    }

    my $path = File::Spec->catfile($self->_account_config_dir($account->{name}), 'security-metrics.json');
    my $encoded = JSON::PP->new->canonical(1)->encode($snapshot) . "\n";
    my $saved = length($encoded) <= $MAX_SECURITY_METRICS_BYTES
        && $self->_atomic_write($path, $encoded, 0600, $self->{expected_owner_uid}, $self->{expected_owner_uid});
    close($lock);
    return $saved ? 1 : 0;
}

sub _read_security_metrics_snapshot {
    my ($self, $account) = @_;
    return undef if !_valid_account($account);
    my $directory = $self->_account_config_dir($account->{name});
    my @directoryStat = lstat($directory);
    return undef if !@directoryStat || !S_ISDIR($directoryStat[2])
        || $directoryStat[4] != $self->{expected_owner_uid}
        || $directoryStat[5] != $account->{gid} || ($directoryStat[2] & 0027) != 0;
    my $path = File::Spec->catfile($directory, 'security-metrics.json');
    my @pathStat = lstat($path);
    return undef if !@pathStat || !S_ISREG($pathStat[2])
        || $pathStat[4] != $self->{expected_owner_uid} || $pathStat[5] != $self->{expected_owner_uid}
        || $pathStat[3] != 1 || ($pathStat[2] & 0777) != 0600 || $pathStat[7] > $MAX_SECURITY_METRICS_BYTES;
    my $handle;
    return undef if !sysopen($handle, $path, O_RDONLY | O_NOFOLLOW);
    my @opened = stat($handle);
    if (!@opened || $opened[0] != $pathStat[0] || $opened[1] != $pathStat[1]
        || !S_ISREG($opened[2]) || $opened[4] != $self->{expected_owner_uid}
        || $opened[5] != $self->{expected_owner_uid} || $opened[3] != 1
        || ($opened[2] & 0777) != 0600 || $opened[7] > $MAX_SECURITY_METRICS_BYTES) {
        close($handle);
        return undef;
    }
    my $json = '';
    my $read = read($handle, $json, $MAX_SECURITY_METRICS_BYTES + 1);
    my $closed = close($handle);
    return undef if !defined($read) || !$closed || length($json) > $MAX_SECURITY_METRICS_BYTES || $json !~ /\n\z/;
    my $snapshot = eval { JSON::PP->new->decode(substr($json, 0, -1)) };
    return undef if ref($snapshot) ne 'HASH'
        || join(',', sort keys %{$snapshot}) ne join(',', qw(
            acl_access_denied_auth auth_available auth_failures_delta auth_window_seconds auth_window_start_at
            available evicted_keys evicted_keys_delta sampled_at total_commands_processed
            total_commands_processed_delta uptime_seconds version window_seconds window_start_at
        ))
        || !_is_integer($snapshot->{available}) || $snapshot->{available} > 1
        || !_is_integer($snapshot->{auth_available}) || $snapshot->{auth_available} > 1
        || !_is_integer($snapshot->{version}) || $snapshot->{version} != 2
        || !_is_integer($snapshot->{sampled_at}) || $snapshot->{sampled_at} > 9_999_999_999
        || $snapshot->{sampled_at} > time + 300;
    return undef if !_is_integer($snapshot->{uptime_seconds}) || length($snapshot->{uptime_seconds}) > 15;
    if ($snapshot->{available} == 0) {
        return undef if grep { defined($snapshot->{$_}) } qw(
            evicted_keys evicted_keys_delta total_commands_processed total_commands_processed_delta
            window_seconds window_start_at
        );
    } else {
        for my $field (qw(evicted_keys total_commands_processed)) {
            return undef if !_is_integer($snapshot->{$field}) || length($snapshot->{$field}) > 15;
        }
    }
    my @rateFields = qw(evicted_keys_delta total_commands_processed_delta window_seconds window_start_at);
    my $rateFieldCount = scalar grep { defined($snapshot->{$_}) } @rateFields;
    return undef if $rateFieldCount != 0 && $rateFieldCount != @rateFields;
    if ($rateFieldCount) {
        for my $field (@rateFields) {
            return undef if !_is_integer($snapshot->{$field}) || length($snapshot->{$field}) > 15;
        }
        return undef if $snapshot->{window_seconds} < 1
            || $snapshot->{window_seconds} > $MAX_SECURITY_METRICS_AGE_SECONDS
            || $snapshot->{window_start_at} > $snapshot->{sampled_at}
            || $snapshot->{sampled_at} - $snapshot->{window_start_at} != $snapshot->{window_seconds}
            || $snapshot->{evicted_keys_delta} > $snapshot->{evicted_keys}
            || $snapshot->{total_commands_processed_delta} > $snapshot->{total_commands_processed};
    }
    if ($snapshot->{auth_available} == 0) {
        return undef if grep { defined($snapshot->{$_}) } qw(
            acl_access_denied_auth auth_failures_delta auth_window_seconds auth_window_start_at
        );
    } else {
        return undef if !_is_integer($snapshot->{acl_access_denied_auth})
            || length($snapshot->{acl_access_denied_auth}) > 15;
        my @authRateFields = qw(auth_failures_delta auth_window_seconds auth_window_start_at);
        my $authRateFieldCount = scalar grep { defined($snapshot->{$_}) } @authRateFields;
        return undef if $authRateFieldCount != 0 && $authRateFieldCount != @authRateFields;
        if ($authRateFieldCount) {
            for my $field (@authRateFields) {
                return undef if !_is_integer($snapshot->{$field}) || length($snapshot->{$field}) > 15;
            }
            return undef if $snapshot->{auth_window_seconds} < 1
                || $snapshot->{auth_window_seconds} > $MAX_SECURITY_METRICS_AGE_SECONDS
                || $snapshot->{auth_window_start_at} > $snapshot->{sampled_at}
                || $snapshot->{sampled_at} - $snapshot->{auth_window_start_at} != $snapshot->{auth_window_seconds}
                || $snapshot->{auth_failures_delta} > $snapshot->{acl_access_denied_auth};
        }
    }
    return $snapshot;
}

sub _metrics_timer_unit {
    my ($self, $account_name) = @_;
    return 'orm-metrics-collect@' . $account_name . '.timer';
}

sub _ensure_metrics_timer {
    my ($self, $account) = @_;
    return 0 if !_valid_account($account);
    my $unit = $self->_metrics_timer_unit($account->{name});
    my ($active, $state) = $self->_systemctl('is-active', $unit);
    return 1 if $active && $state eq 'active';
    my ($started) = $self->_systemctl('start', $unit);
    ($active, $state) = $self->_systemctl('is-active', $unit) if $started;
    return $started && $active && $state eq 'active' ? 1 : 0;
}

sub _metrics_history_lock {
    my ($self, $account) = @_;
    return undef if !_valid_account($account);
    my $directory = $self->_account_config_dir($account->{name});
    my @directory_stat = lstat($directory);
    return undef if !@directory_stat || !S_ISDIR($directory_stat[2])
        || $directory_stat[4] != $self->{expected_owner_uid}
        || $directory_stat[5] != $account->{gid} || ($directory_stat[2] & 0027) != 0;
    my $path = File::Spec->catfile($directory, 'metrics-history.lock');
    my $lock;
    return undef if !sysopen($lock, $path, O_RDWR | O_CREAT | O_NOFOLLOW, 0600);
    my @path_stat = lstat($path);
    my @file_stat = stat($lock);
    if (!@path_stat || !@file_stat || !S_ISREG($file_stat[2])
        || $file_stat[0] != $path_stat[0] || $file_stat[1] != $path_stat[1]
        || $file_stat[4] != $self->{expected_owner_uid} || $file_stat[5] != $self->{expected_owner_uid}
        || $file_stat[3] != 1 || ($file_stat[2] & 0777) != 0600
        || !flock($lock, LOCK_EX | LOCK_NB)) {
        close($lock);
        return undef;
    }
    return $lock;
}

sub _write_metrics_history {
    my ($self, $account, $sample) = @_;
    return 0 if ref($sample) ne 'HASH'
        || !_valid_metrics({ map { $_ => $sample->{$_} } @METRIC_FIELDS })
        || (exists($sample->{ping_latency_us}) && !_valid_ping_latency_us($sample->{ping_latency_us}))
        || !defined($sample->{sampled_at}) || ref($sample->{sampled_at})
        || $sample->{sampled_at} !~ /\A[0-9]{1,10}\z/;
    my $lock = $self->_metrics_history_lock($account);
    return 0 if !defined($lock);
    my $history = $self->_read_metrics_history_file($account);
    if (ref($history) ne 'ARRAY') {
        close($lock);
        return 0;
    }
    my $manifest = $self->_read_manifest($account);
    if (!$manifest) {
        close($lock);
        return 0;
    }
    my $retention_days = $manifest->{version} >= 3
        ? $manifest->{provisioned_defaults}->{metrics_history_retention_days} : 30;
    my $retention_seconds = $retention_days * 24 * 60 * 60;
    my $cutoff = time - $retention_seconds;
    @{$history} = grep { $_->{sampled_at} >= $cutoff } @{$history};
    my %stored = map { $_ => 0 + $sample->{$_} } (@METRIC_FIELDS, 'sampled_at');
    $stored{ping_latency_us} = 0 + $sample->{ping_latency_us} if exists($sample->{ping_latency_us});
    my $bucket = int($stored{sampled_at} / 3600);
    if (@{$history}) {
        my $last_bucket = int($history->[-1]->{sampled_at} / 3600);
        if ($bucket < $last_bucket) {
            # Keep the pruned history even when an out-of-order sample cannot be appended.
        } elsif ($bucket == $last_bucket) {
            $history->[-1] = \%stored;
        } else {
            push @{$history}, \%stored;
        }
    } else {
        push @{$history}, \%stored;
    }
    shift @{$history} while @{$history} > $MAX_METRICS_HISTORY_SAMPLES;
    my $encoded = JSON::PP->new->canonical(1)->encode($history) . "\n";
    my $path = File::Spec->catfile($self->_account_config_dir($account->{name}), 'metrics-history.json');
    my $saved = length($encoded) <= $MAX_METRICS_HISTORY_BYTES
        && $self->_atomic_write($path, $encoded, 0600, $self->{expected_owner_uid}, $self->{expected_owner_uid});
    close($lock);
    return $saved ? 1 : 0;
}

sub _read_metrics_history_file {
    my ($self, $account) = @_;
    my $path = File::Spec->catfile($self->_account_config_dir($account->{name}), 'metrics-history.json');
    my @path_stat = lstat($path);
    if (!@path_stat) {
        return [] if $! == ENOENT;
        return undef;
    }
    return undef if !S_ISREG($path_stat[2])
        || $path_stat[4] != $self->{expected_owner_uid} || $path_stat[5] != $self->{expected_owner_uid}
        || $path_stat[3] != 1 || ($path_stat[2] & 0777) != 0600
        || $path_stat[7] > $MAX_METRICS_HISTORY_BYTES;
    my $handle;
    return undef if !sysopen($handle, $path, O_RDONLY | O_NOFOLLOW);
    my @opened = stat($handle);
    if (!@opened || $opened[0] != $path_stat[0] || $opened[1] != $path_stat[1]
        || !S_ISREG($opened[2]) || $opened[4] != $self->{expected_owner_uid}
        || $opened[5] != $self->{expected_owner_uid} || $opened[3] != 1
        || ($opened[2] & 0777) != 0600 || $opened[7] > $MAX_METRICS_HISTORY_BYTES) {
        close($handle);
        return undef;
    }
    my $json = '';
    my $read = read($handle, $json, $MAX_METRICS_HISTORY_BYTES + 1);
    my $closed = close($handle);
    return undef if !defined($read) || !$closed || length($json) > $MAX_METRICS_HISTORY_BYTES || $json !~ /\n\z/;
    my $history = eval { JSON::PP->new->decode(substr($json, 0, -1)) };
    return undef if ref($history) ne 'ARRAY' || @{$history} > $MAX_METRICS_HISTORY_SAMPLES;
    my $previous_bucket = -1;
    for my $sample (@{$history}) {
        my @expected = (@METRIC_FIELDS, 'sampled_at');
        push @expected, 'ping_latency_us' if ref($sample) eq 'HASH' && exists($sample->{ping_latency_us});
        return undef if ref($sample) ne 'HASH'
            || join(',', sort keys %{$sample}) ne join(',', sort @expected)
            || !_valid_metrics({ map { $_ => $sample->{$_} } @METRIC_FIELDS })
            || (exists($sample->{ping_latency_us}) && !_valid_ping_latency_us($sample->{ping_latency_us}))
            || !defined($sample->{sampled_at}) || ref($sample->{sampled_at})
            || $sample->{sampled_at} !~ /\A[0-9]{1,10}\z/ || $sample->{sampled_at} > time + 300;
        my $bucket = int($sample->{sampled_at} / 3600);
        return undef if $bucket <= $previous_bucket;
        $previous_bucket = $bucket;
    }
    return $history;
}

sub _read_metrics_snapshot {
    my ($self, $account, $preserve_expired) = @_;
    my $directory = $self->_account_config_dir($account->{name});
    my @directory_stat = lstat($directory);
    return undef if !@directory_stat || !S_ISDIR($directory_stat[2])
        || $directory_stat[4] != $self->{expected_owner_uid}
        || $directory_stat[5] != $account->{gid} || ($directory_stat[2] & 0027) != 0;
    my $path = File::Spec->catfile($directory, 'metrics.json');
    return undef if !sysopen(my $handle, $path, O_RDONLY | O_NOFOLLOW);
    my @stat = stat($handle);
    if (!@stat || !S_ISREG($stat[2]) || $stat[4] != $self->{expected_owner_uid}
        || $stat[5] != $self->{expected_owner_uid} || $stat[3] != 1
        || ($stat[2] & 0777) != 0600 || $stat[7] > 2048) {
        close($handle);
        return undef;
    }
    my $json = '';
    my $read = read($handle, $json, 2049);
    my $closed = close($handle);
    return undef if !defined($read) || !$closed || length($json) > 2048 || $json !~ /\n\z/;
    my $snapshot = eval { JSON::PP->new->decode(substr($json, 0, -1)) };
    return undef if ref($snapshot) ne 'HASH';
    my @expected = (@METRIC_FIELDS, 'sampled_at');
    push @expected, 'ping_latency_us' if exists($snapshot->{ping_latency_us});
    if (exists($snapshot->{config_generation}) || exists($snapshot->{process_generation})) {
        return undef if !defined($snapshot->{config_generation})
            || ref($snapshot->{config_generation})
            || $snapshot->{config_generation} !~ /\A[0-9a-f]{64}\z/
            || !defined($snapshot->{process_generation})
            || ref($snapshot->{process_generation})
            || $snapshot->{process_generation} !~ /\A[0-9a-f]{32}\z/;
        push @expected, qw(config_generation process_generation);
    }
    return undef if join(',', sort keys %{$snapshot}) ne join(',', sort @expected);
    return undef if !_valid_metrics({ map { $_ => $snapshot->{$_} } @METRIC_FIELDS });
    return undef if exists($snapshot->{ping_latency_us}) && !_valid_ping_latency_us($snapshot->{ping_latency_us});
    return undef if !defined($snapshot->{sampled_at}) || ref($snapshot->{sampled_at})
        || $snapshot->{sampled_at} !~ /\A[0-9]{1,10}\z/ || $snapshot->{sampled_at} > time + 300;
    if ($snapshot->{sampled_at} < time - $MAX_METRICS_AGE_SECONDS) {
        # This exact root-owned file is expired and no longer useful.
        unlink($path) if !$preserve_expired;
        return undef;
    }
    my %result = map { $_ => 0 + $snapshot->{$_} } @METRIC_FIELDS;
    $result{sampled_at} = 0 + $snapshot->{sampled_at};
    $result{ping_latency_us} = 0 + $snapshot->{ping_latency_us} if exists($snapshot->{ping_latency_us});
    $result{config_generation} = $snapshot->{config_generation} if exists($snapshot->{config_generation});
    $result{process_generation} = $snapshot->{process_generation} if exists($snapshot->{process_generation});
    return \%result;
}

# Measures only the local broker-to-instance socket path, including any AUTH.
# It is not application or network latency. A failed or slow probe is absent,
# leaving the existing INFO metrics available without inventing a zero value.
sub _ping_latency_us {
    my ($self, $account, $manifest) = @_;
    return undef if ref($account) ne 'HASH' || !_valid_account($account) || ref($manifest) ne 'HASH';
    my ($backend, $socket) = @{$manifest}{qw(backend socket)};
    return undef if !defined($backend) || $backend !~ /\A(?:redis|valkey)\z/
        || !defined($socket) || ref($socket)
        || $socket !~ m{\A\Q$self->{data_root}\E/\Q$account->{name}\E/redis\.sock\z};
    if (ref($self->{latency_probe}) eq 'CODE') {
        my $measured = eval { $self->{latency_probe}->($backend, $socket) };
        return _valid_ping_latency_us($measured) ? 0 + $measured : undef;
    }
    my ($auth_valid, $auth_secret) = $self->_auth_secret_for_socket($socket, $account->{gid});
    return undef if !$auth_valid;
    my ($client, $reply);
    my $started = clock_gettime(CLOCK_MONOTONIC);
    my $completed;
    {
        local $SIG{ALRM} = sub { die "latency probe timeout\n" };
        local $SIG{PIPE} = 'IGNORE';
        $completed = eval {
            Time::HiRes::ualarm($MAX_PING_LATENCY_US);
            $client = IO::Socket::UNIX->new(Type => SOCK_STREAM, Peer => $socket);
            die "latency socket unavailable\n" if !$client;
            binmode($client);
            $client->autoflush(1);
            if (defined($auth_secret)) {
                die "latency authentication write failed\n" if !print {$client} _redis_resp_command('AUTH', $auth_secret);
                die "latency authentication failed\n" if !Orm::Broker::SlowLogReader->expect_simple_ok($client);
            }
            die "latency command write failed\n" if !print {$client} _redis_resp_command('PING');
            $reply = Orm::Broker::SlowLogReader->read_command_output($client);
            die "latency response invalid\n" if !defined($reply) || $reply ne "PONG\n";
            1;
        };
        my $cancelled = eval { Time::HiRes::ualarm(0); 1 };
        $completed = 0 if !$cancelled;
    }
    my $elapsed = clock_gettime(CLOCK_MONOTONIC) - $started;
    close($client) if $client;
    return undef if !$completed || $elapsed < 0 || $elapsed > $MAX_PING_LATENCY_US / 1_000_000;
    my $measured = int($elapsed * 1_000_000 + 0.5);
    $measured = 1 if $measured < 1;
    return _valid_ping_latency_us($measured) ? $measured : undef;
}

sub _redis_info {
    my ($self, $backend, $socket) = @_;
    return undef if !defined($backend) || $backend !~ /\A(?:redis|valkey)\z/;
    return undef if !defined($socket) || $socket !~ m{\A/var/lib/orm-instances/[a-zA-Z0-9_-]{1,16}/redis\.sock\z};
    my ($auth_valid, $auth_secret) = $self->_auth_secret_for_socket($socket);
    return undef if !$auth_valid;
    my $client_name = $backend eq 'valkey' ? 'valkey' : 'redis';
    my $path;
    for my $candidate (@{$self->{client_paths}->{$client_name} // []}) {
        next if !defined($candidate) || $candidate !~ m{\A/usr/(?:local/)?(?:s?bin)/(?:redis|valkey)-cli\z};
        my @stat = lstat($candidate);
        next if !@stat || !S_ISREG($stat[2]) || $stat[4] != 0 || ($stat[2] & 0022) != 0 || !-x $candidate;
        $path = $candidate;
        last;
    }
    return undef if !defined($path);

    my ($output, $opened) = ('', 0);
    my $completed = eval {
        local $SIG{ALRM} = sub { die "metrics timeout\n" };
        local %ENV = (PATH => '/usr/bin:/bin', HOME => '/', LANG => 'C', LC_ALL => 'C');
        $ENV{REDISCLI_AUTH} = $auth_secret if defined($auth_secret);
        alarm(3);
        if (open(my $pipe, '-|', $path, '-s', $socket, '--raw', 'INFO')) {
            $opened = 1;
            my $read = read($pipe, $output, $MAX_INFO_BYTES + 1);
            $output = '' if !defined($read) || $read == 0 || $read > $MAX_INFO_BYTES;
            my $closed = close($pipe);
            $opened = 0;
            die "metrics failed\n" if !$closed || $output eq '';
        } else {
            die "metrics unavailable\n";
        }
        alarm(0);
        1;
    };
    alarm(0);
    return undef if !$completed || $opened || $output eq '' || length($output) > $MAX_INFO_BYTES;
    return $output;
}

sub validate_instance_manifest {
    my ($manifest, $username, $uid, $gid, $etc_root, $data_root) = @_;
    return 0 if ref($manifest) ne 'HASH'
        || !defined($username) || $username !~ /\A[a-zA-Z0-9_-]{1,16}\z/
        || !_is_integer($uid) || !_is_integer($gid);

    $etc_root //= '/etc/orm-instances';
    $data_root //= '/var/lib/orm-instances';
    my $config_dir = File::Spec->catdir($etc_root, $username);
    my $data_dir = File::Spec->catdir($data_root, $username);
    my $version = $manifest->{version};
    return 0 if !_is_integer($version);

    my @keys = sort keys %{$manifest};
    if ($version == 1) {
        return 0 if join(',', @keys) ne 'backend,config,data,gid,socket,uid,version';
    } elsif ($version == 2) {
        return 0 if join(',', @keys) ne 'backend,config,data,gid,preset,socket,uid,version'
            || !defined($manifest->{preset}) || ref($manifest->{preset})
            || !exists($PRESET_MEMORY_BYTES{$manifest->{preset}});
    } elsif ($version == 3) {
        return 0 if join(',', @keys) ne 'backend,config,data,gid,preset,provisioned_defaults,socket,uid,version'
            || !defined($manifest->{preset}) || ref($manifest->{preset})
            || !exists($PRESET_MEMORY_BYTES{$manifest->{preset}})
            || !_valid_provisioned_defaults($manifest->{provisioned_defaults});
    } else {
        return 0;
    }

    return 0 if !_is_integer($manifest->{uid}) || $manifest->{uid} != $uid
        || !_is_integer($manifest->{gid}) || $manifest->{gid} != $gid
        || !defined($manifest->{backend}) || ref($manifest->{backend})
        || $manifest->{backend} !~ /\A(?:redis|valkey)\z/
        || !defined($manifest->{config}) || ref($manifest->{config})
        || $manifest->{config} ne File::Spec->catfile($config_dir, 'redis.conf')
        || !defined($manifest->{data}) || ref($manifest->{data}) || $manifest->{data} ne $data_dir
        || !defined($manifest->{socket}) || ref($manifest->{socket})
        || $manifest->{socket} ne File::Spec->catfile($data_dir, 'redis.sock');

    return 1;
}

sub _read_manifest {
    my ($self, $account, $allow_config_drift, $allow_config_recovery, $allow_data_directory_ownership_recovery) = @_;
    return undef if !$self->_trusted_directory($self->{etc_root});
    my $directory = $self->_account_config_dir($account->{name});
    my @dir_stat = lstat($directory);
    return undef if !@dir_stat || !S_ISDIR($dir_stat[2])
        || $dir_stat[4] != $self->{expected_owner_uid}
        || $dir_stat[5] != $account->{gid} || ($dir_stat[2] & 0027) != 0;

    my $path = $self->_manifest_path($account->{name});
    return undef if !sysopen(my $handle, $path, O_RDONLY | O_NOFOLLOW);
    my @stat = stat($handle);
    if (!@stat || !S_ISREG($stat[2]) || $stat[4] != $self->{expected_owner_uid}
        || $stat[5] != $account->{gid} || $stat[3] != 1
        || ($stat[2] & 0037) != 0 || $stat[7] > 4096) {
        close($handle);
        return undef;
    }
    my $json = '';
    my $read = read($handle, $json, 4097);
    my $closed = close($handle);
    return undef if !defined($read) || !$closed || length($json) > 4096;
    my $manifest = eval { JSON::PP->new->decode($json) };
    return undef if !validate_instance_manifest(
        $manifest, $account->{name}, $account->{uid}, $account->{gid}, $self->{etc_root}, $self->{data_root}
    );
    if ($manifest->{version} == 1) {
        $manifest->{preset} = 'generic';
    }
    return undef if !defined($self->_available_binary($manifest->{backend}));
    my ($settings, $auth_secret, $canonical) = $self->_valid_config(
        $account, $manifest, $allow_config_drift, $allow_data_directory_ownership_recovery
    );
    if (!$settings) {
        return undef if !$allow_config_recovery;
        my $reset_kind = $self->_recovery_config_kind($account, $manifest);
        return undef if !defined($reset_kind);
        $manifest->{_recovery_config_reset_kind} = $reset_kind;
        $manifest->{settings} = {
            memory_mib => 8, maxmemory_policy => 'allkeys-lru', maxclients => 10, timeout => 0,
        };
    } else {
        $manifest->{settings} = $settings;
        if ($allow_config_drift) {
            $manifest->{_recovery_config_canonical} = $canonical ? 1 : 0;
            $manifest->{_recovery_auth_secret} = $auth_secret;
        }
    }
    return $manifest;
}

sub _recovery_config_kind {
    my ($self, $account, $manifest) = @_;
    my @data_stat = lstat($manifest->{data});
    return undef if !@data_stat || !S_ISDIR($data_stat[2])
        || $data_stat[4] != $account->{uid} || $data_stat[5] != $account->{gid}
        || ($data_stat[2] & 0077) != 0;
    my @config_stat = lstat($manifest->{config});
    return 'missing' if !@config_stat && $! == ENOENT;
    return undef if !@config_stat || !S_ISREG($config_stat[2])
        || $config_stat[4] != $self->{expected_owner_uid} || $config_stat[5] != $account->{gid}
        || $config_stat[3] != 1 || ($config_stat[2] & 0037) != 0 || $config_stat[7] > 16384;
    return 'malformed';
}

sub _valid_config {
    my ($self, $account, $manifest, $allow_config_drift, $allow_data_directory_ownership_recovery) = @_;
    my $path = $manifest->{config};
    return undef if !sysopen(my $handle, $path, O_RDONLY | O_NOFOLLOW);
    my @stat = stat($handle);
    if (!@stat || !S_ISREG($stat[2]) || $stat[4] != $self->{expected_owner_uid}
        || $stat[5] != $account->{gid} || $stat[3] != 1 || ($stat[2] & 0037) != 0
        || $stat[7] > 16384) {
        close($handle);
        return undef;
    }
    my $content = '';
    my $read = read($handle, $content, 16385);
    close($handle) or return undef;
    return undef if !defined($read) || $read > 16384;
    my @data_stat = lstat($manifest->{data});
    return undef if !@data_stat || !S_ISDIR($data_stat[2]);
    if ($allow_data_directory_ownership_recovery) {
        my @root_stat = lstat($self->{data_root});
        return undef if !@root_stat;
        return undef if ($data_stat[4] != $account->{uid} && $data_stat[4] != $self->{expected_owner_uid})
            || ($data_stat[5] != $account->{gid} && $data_stat[5] != $root_stat[5]);
    } else {
        return undef if $data_stat[4] != $account->{uid} || $data_stat[5] != $account->{gid}
            || ($data_stat[2] & 0077) != 0;
    }
    my ($memory_bytes) = $content =~ /^maxmemory ([0-9]+)$/m;
    my $memory_count = scalar(() = $content =~ /^maxmemory [0-9]+$/mg);
    my ($memory_policy) = $content =~ /^maxmemory-policy ([a-z-]+)$/m;
    my $policy_count = scalar(() = $content =~ /^maxmemory-policy [a-z-]+$/mg);
    my ($database_count) = $content =~ /^databases ([0-9]+)$/m;
    my $database_directive_count = scalar(() = $content =~ /^databases [0-9]+$/mg);
    my ($maxclients) = $content =~ /^maxclients ([0-9]+)$/m;
    my $clients_count = scalar(() = $content =~ /^maxclients [0-9]+$/mg);
    my ($timeout) = $content =~ /^timeout ([0-9]+)$/m;
    my $timeout_count = scalar(() = $content =~ /^timeout [0-9]+$/mg);
    my @auth_secrets = $content =~ /^requirepass ([A-Za-z0-9_-]{43})$/mg;
    my $auth_directive_count = scalar(() = $content =~ /^requirepass(?:[ \t].*)?$/mg);
    return undef if $auth_directive_count > 1 || $auth_directive_count != @auth_secrets;
    return undef if !defined($memory_bytes) || ($memory_count // 0) != 1
        || !defined($memory_policy) || ($policy_count // 0) != 1
        || !defined($database_count) || ($database_directive_count // 0) != 1
        || !defined($maxclients) || ($clients_count // 0) != 1
        || !defined($timeout) || ($timeout_count // 0) != 1;
    return undef if $memory_bytes % (1024 * 1024) != 0;
    my $settings = {
        memory_mib => int($memory_bytes / (1024 * 1024)),
        maxmemory_policy => $memory_policy,
        maxclients => 0 + $maxclients,
        timeout => 0 + $timeout,
    };
    return undef if !_valid_settings($settings);
    return undef if $database_count < 1 || $database_count > 16
        || $database_count != _manifest_database_count($manifest);
    my $auth_secret = @auth_secrets ? $auth_secrets[0] : undef;
    my $canonical = $content eq _redis_config($manifest->{data}, $manifest->{socket}, $settings, $auth_secret, 0 + $database_count);
    return undef if !$canonical && !$allow_config_drift;
    return wantarray ? ($settings, $auth_secret, $canonical) : $settings;
}

# Keep the server-only lookup for existing manifests. A temporary CLI
# outage must not make an already provisioned service disappear.
sub _available_binary {
    my ($self, $backend, $role) = @_;
    $role //= 'server';
    return undef if !defined($backend) || ref($backend) || $backend !~ /\A(?:redis|valkey)\z/
        || $role !~ /\A(?:server|cli)\z/;
    my $paths = $role eq 'server' ? $self->{binary_paths} : $self->{client_paths};
    for my $path (@{$paths->{$backend} // []}) {
        next if !defined($path) || ref($path)
            || $path !~ m{\A/usr/(?:local/)?s?bin/\Q$backend-$role\E\z};
        my $available = ref($self->{binary_probe}) eq 'CODE'
            ? eval { $self->{binary_probe}->($backend, $path) }
            : Orm::Broker::AutoBackendEvidence->trusted_executable($path);
        return $path if $available;
    }
    return undef;
}

sub _backend_pair_available {
    my ($self, $backend, $resolution) = @_;
    my $server = $self->_available_binary($backend);
    my $client = $self->_available_binary($backend, 'cli');
    return 0 if !defined($server) || !defined($client);
    return 1 if !defined($resolution);
    # An automatic choice authorizes only the exact paths whose package
    # evidence matched the reviewed row, never a fallback in another prefix.
    return ($resolution->{server_binary} // '') eq $server
        && ($resolution->{client_binary} // '') eq $client;
}

sub _systemctl {
    my ($self, @args) = @_;
    return $self->_systemctl_with_timeout(5, @args);
}

# The service invocation changes on every systemd restart. Query one bounded,
# read-only property response; a missing/unsupported property withholds WHM scoring.
sub _process_generation {
    my ($self, $account) = @_;
    return undef if !_valid_account($account);
    my ($ok, $output) = $self->_systemctl_with_timeout(2,
        'show', '-p', 'ActiveState', '-p', 'InvocationID', $self->_unit_name($account->{name}));
    return undef if !$ok || !defined($output) || ref($output);
    my @lines = split(/\r?\n/, $output);
    return undef if @lines != 2;
    my %properties;
    for my $line (@lines) {
        return undef if $line !~ /\A(ActiveState|InvocationID)=([^\r\n]*)\z/
            || exists($properties{$1});
        $properties{$1} = $2;
    }
    return undef if ($properties{ActiveState} // '') ne 'active'
        || ($properties{InvocationID} // '') !~ /\A[0-9a-f]{32}\z/
        || $properties{InvocationID} eq '0' x 32;
    return $properties{InvocationID};
}

# Bind a snapshot to the exact validated config file generation without sending
# its bytes, AUTH secret, hash, inode, or path to the WHM response.
sub _config_generation {
    my ($self, $account, $manifest) = @_;
    return undef if !_valid_account($account) || ref($manifest) ne 'HASH';
    my $path = File::Spec->catfile($self->_account_config_dir($account->{name}), 'redis.conf');
    return undef if ($manifest->{config} // '') ne $path;
    return undef if !sysopen(my $handle, $path, O_RDONLY | O_NOFOLLOW);
    my @before = stat($handle);
    if (!@before || !S_ISREG($before[2]) || $before[4] != $self->{expected_owner_uid}
        || $before[5] != $account->{gid} || $before[3] != 1
        || ($before[2] & 0037) != 0 || $before[7] > 16384) {
        close($handle);
        return undef;
    }
    my $content = '';
    my $read = read($handle, $content, 16385);
    my @after = stat($handle);
    my $closed = close($handle);
    my @path_stat = lstat($path);
    return undef if !defined($read) || !$closed || $read != $before[7]
        || !@after || !@path_stat;
    for my $field (0, 1, 2, 3, 4, 5, 7, 9, 10) {
        return undef if $before[$field] != $after[$field]
            || $before[$field] != $path_stat[$field];
    }
    return sha256_hex(join("\0", @before[0, 1, 7, 9, 10], $content));
}

sub _systemctl_with_timeout {
    my ($self, $timeout, @args) = @_;
    return (0, 'unavailable') if !defined($timeout) || ref($timeout) || $timeout !~ /\A[1-9][0-9]?\z/;
    return $self->{systemctl_call}->(@args) if ref($self->{systemctl_call}) eq 'CODE';
    return (0, 'unavailable') if $self->{systemctl} ne '/usr/bin/systemctl';
    return (0, 'unavailable') if grep { !defined($_) || ref($_) || $_ =~ /[\r\n\0]/ } @args;
    my ($output, $ok) = ('', 0);
    my $opened = eval {
        local $SIG{ALRM} = sub { die "command timeout\n" };
        alarm(0 + $timeout);
        if (open(my $pipe, '-|', $self->{systemctl}, '--no-pager', @args)) {
            my $read = read($pipe, $output, 129);
            $output = '' if !defined($read) || $read > 128;
            $ok = close($pipe) ? 1 : 0;
        }
        alarm(0);
        1;
    };
    alarm(0);
    return (0, 'unavailable') if !$opened;
    $output =~ s/[\r\n]+\z//;
    return ($ok, $output);
}

sub _stop_removed_account_units {
    my ($self, $username) = @_;
    my $instance_unit = $self->_unit_name($username);
    my (undef, $enabled) = $self->_systemctl('is-enabled', $instance_unit);
    return 0 if !defined($enabled)
        || $enabled !~ /\A(?:enabled|disabled|static|indirect|masked|not-found)\z/;
    if ($enabled eq 'enabled') {
        return 0 if !$self->_verified_removed_unit_fragment($instance_unit, $username, 'instance');
        my $wants_dir = File::Spec->catdir($self->{systemd_unit_root}, 'multi-user.target.wants');
        my @root_stat = lstat($self->{systemd_unit_root});
        my @wants_stat = lstat($wants_dir);
        return 0 if !@root_stat || !S_ISDIR($root_stat[2])
            || $root_stat[4] != $self->{expected_owner_uid} || ($root_stat[2] & 0022) != 0
            || !@wants_stat || !S_ISDIR($wants_stat[2]) || $wants_stat[0] != $root_stat[0]
            || $wants_stat[4] != $self->{expected_owner_uid} || ($wants_stat[2] & 0022) != 0;
        my $link = File::Spec->catfile($wants_dir, $instance_unit);
        my @link_stat = lstat($link);
        my $target = readlink($link);
        my $expected = File::Spec->catfile($self->{systemd_unit_root}, 'orm-instance@.service');
        return 0 if !@link_stat || !S_ISLNK($link_stat[2])
            || $link_stat[4] != $self->{expected_owner_uid}
            || !defined($target) || ($target ne $expected && $target ne '../orm-instance@.service');
        return 0 if !unlink($link);
        my ($reloaded) = $self->_systemctl('daemon-reload');
        return 0 if !$reloaded;
        my (undef, $after) = $self->_systemctl('is-enabled', $instance_unit);
        return 0 if !defined($after) || $after !~ /\A(?:disabled|static|indirect|masked|not-found)\z/;
    }

    my @units = ($self->_metrics_timer_unit($username), 'orm-metrics-collect@' . $username . '.service',
        $instance_unit);
    for my $unit (@units) {
        my (undef, $state) = $self->_systemctl('is-active', $unit);
        return 0 if !defined($state) || $state !~ /\A(?:active|activating|deactivating|reloading|inactive|failed|unknown)\z/;
        if ($state ne 'inactive' && $state ne 'unknown') {
            my $kind = $unit eq $instance_unit ? 'instance'
                : $unit eq $self->_metrics_timer_unit($username) ? 'timer' : 'metrics';
            return 0 if !$self->_verified_removed_unit_fragment($unit, $username, $kind);
            my ($stopped) = $self->_systemctl_with_timeout(20, 'stop', $unit);
            return 0 if !$stopped;
        }
        my (undef, $after) = $self->_systemctl('is-active', $unit);
        return 0 if !defined($after) || $after !~ /\A(?:inactive|failed|unknown)\z/;
    }

    return 1;
}

sub _verified_removed_unit_fragment {
    my ($self, $unit, $username, $kind) = @_;
    return 0 if !defined($self->{systemd_unit_root}) || ref($self->{systemd_unit_root})
        || $self->{systemd_unit_root} !~ m{\A/};
    my %templates = (
        instance => 'orm-instance@.service',
        metrics => 'orm-metrics-collect@.service',
        timer => 'orm-metrics-collect@.timer',
    );
    my $template = $templates{$kind};
    return 0 if !defined($template);
    my @root_stat = lstat($self->{systemd_unit_root});
    my $expected = File::Spec->catfile($self->{systemd_unit_root}, $template);
    my @stat = lstat($expected);
    return 0 if !@root_stat || !S_ISDIR($root_stat[2]) || $root_stat[4] != $self->{expected_owner_uid}
        || ($root_stat[2] & 0022) != 0 || !@stat || $stat[0] != $root_stat[0]
        || !S_ISREG($stat[2]) || $stat[4] != $self->{expected_owner_uid}
        || $stat[3] != 1 || ($stat[2] & 07777) != 0644 || $stat[7] < 1 || $stat[7] > 32768;
    my ($shown, $fragment) = $self->_systemctl('show', '-p', 'FragmentPath', '--value', $unit);
    return $shown && defined($fragment) && !ref($fragment) && $fragment eq $expected ? 1 : 0;
}

sub _acquire_removed_account_lock {
    my ($self, $username, $gid) = @_;
    my $directory = $self->_account_config_dir($username);
    my @directory_stat = lstat($directory);
    return undef if !@directory_stat || !S_ISDIR($directory_stat[2])
        || $directory_stat[4] != $self->{expected_owner_uid}
        || ($directory_stat[5] != $gid && $directory_stat[5] != $self->{expected_owner_gid})
        || ($directory_stat[2] & 0027) != 0;
    my $path = File::Spec->catfile($directory, '.operation.lock');
    my $handle;
    return undef if !sysopen($handle, $path, O_RDWR | O_CREAT | O_NOFOLLOW, 0600);
    my @file_stat = stat($handle);
    my @path_stat = lstat($path);
    if (!@file_stat || !@path_stat || !S_ISREG($file_stat[2])
        || $file_stat[0] != $path_stat[0] || $file_stat[1] != $path_stat[1]
        || $file_stat[4] != $self->{expected_owner_uid} || $file_stat[5] != $self->{expected_owner_uid}
        || $file_stat[3] != 1 || ($file_stat[2] & 0777) != 0600
        || !flock($handle, LOCK_EX | LOCK_NB)) {
        close($handle);
        return undef;
    }
    return $handle;
}

sub _read_removed_account_manifest {
    my ($self, $username) = @_;
    return undef if !$self->_trusted_directory($self->{etc_root});
    my $directory = $self->_account_config_dir($username);
    my @directory_stat = lstat($directory);
    return undef if !@directory_stat || !S_ISDIR($directory_stat[2])
        || $directory_stat[4] != $self->{expected_owner_uid} || ($directory_stat[2] & 0027) != 0;
    my $path = $self->_manifest_path($username);
    my $handle;
    return undef if !sysopen($handle, $path, O_RDONLY | O_NOFOLLOW);
    my @file_stat = stat($handle);
    if (!@file_stat || !S_ISREG($file_stat[2]) || $file_stat[4] != $self->{expected_owner_uid}
        || $file_stat[3] != 1 || ($file_stat[2] & 0037) != 0 || $file_stat[7] > 4096) {
        close($handle);
        return undef;
    }
    my $gid = 0 + $file_stat[5];
    return undef if $directory_stat[5] != $gid && $directory_stat[5] != $self->{expected_owner_gid};
    my $json = '';
    my $read = read($handle, $json, 4097);
    my $closed = close($handle);
    return undef if !defined($read) || !$closed || length($json) > 4096 || $json !~ /\n\z/;
    my $manifest = eval { JSON::PP->new->decode(substr($json, 0, -1)) };
    return undef if ref($manifest) ne 'HASH' || !_is_integer($manifest->{uid}) || $manifest->{uid} == 0
        || !_is_integer($manifest->{gid}) || $manifest->{gid} != $gid
        || !validate_instance_manifest($manifest, $username, $manifest->{uid}, $manifest->{gid},
            $self->{etc_root}, $self->{data_root});
    return $manifest;
}

sub _uid_has_process {
    my ($self, $uid) = @_;
    return undef if !_is_integer($uid) || $uid == 0;
    return eval { $self->{process_uid_check}->($uid) } if ref($self->{process_uid_check}) eq 'CODE';
    opendir(my $proc, '/proc') or return undef;
    my $checked = 0;
    while (defined(my $pid = readdir($proc))) {
        next if $pid !~ /\A[1-9][0-9]{0,9}\z/;
        return undef if ++$checked > 100_000;
        my $path = "/proc/$pid/status";
        my $handle;
        if (!sysopen($handle, $path, O_RDONLY | O_NOFOLLOW)) {
            next if $! == ENOENT;
            closedir($proc);
            return undef;
        }
        my $status = '';
        my $read = read($handle, $status, 8193);
        my $closed = close($handle);
        if (!defined($read) || $read == 0) {
            next;
        }
        if (!$closed || $read > 8192) {
            closedir($proc);
            return undef;
        }
        my ($real, $effective, $saved, $filesystem) = $status =~ /^Uid:\s+([0-9]+)\s+([0-9]+)\s+([0-9]+)\s+([0-9]+)\s*$/m;
        if (!defined($filesystem)) {
            closedir($proc);
            return undef;
        }
        if (grep { $_ == $uid } ($real, $effective, $saved, $filesystem)) {
            closedir($proc);
            return 1;
        }
    }
    return closedir($proc) ? 0 : undef;
}

sub _secure_removed_account_directory {
    my ($self, $path, $gid, $is_config, $account_uid) = @_;
    my @before = $self->_removed_lstat($path);
    return 1 if !@before && $! == ENOENT;
    return 0 if !@before || !S_ISDIR($before[2]);
    my $root = $is_config ? $self->{etc_root} : $self->{data_root};
    my @root_stat = $self->_removed_lstat($root);
    return 0 if !@root_stat || $before[0] != $root_stat[0]
        || ($before[4] != $self->{expected_owner_uid} && $is_config);
    return 0 if !$is_config && (!defined($account_uid)
        ? $before[4] != $self->{expected_owner_uid}
        : ($before[4] != $account_uid && $before[4] != $self->{expected_owner_uid}));
    return 0 if defined($gid) && $before[5] != $gid && $before[5] != $self->{expected_owner_gid};
    return 0 if !chown($self->{expected_owner_uid}, $self->{expected_owner_gid}, $path)
        || !chmod(0700, $path);
    my @after = $self->_removed_lstat($path);
    return @after && S_ISDIR($after[2]) && $after[0] == $before[0] && $after[1] == $before[1]
        && $after[4] == $self->{expected_owner_uid} && $after[5] == $self->{expected_owner_gid}
        && ($after[2] & 07777) == 0700 ? 1 : 0;
}

sub _secure_removed_backup_directory {
    my ($self, $username, $gid) = @_;
    my $root = File::Spec->catdir($self->{data_root}, '.orm-backups');
    my @root_stat = $self->_removed_lstat($root);
    return 1 if !@root_stat && $! == ENOENT;
    return 0 if !@root_stat || !S_ISDIR($root_stat[2])
        || $root_stat[4] != $self->{expected_owner_uid} || $root_stat[5] != $self->{expected_owner_uid}
        || ($root_stat[2] & 0022) != 0;
    my $directory = File::Spec->catdir($root, $username);
    my @before = $self->_removed_lstat($directory);
    return 1 if !@before && $! == ENOENT;
    return 0 if !@before || !S_ISDIR($before[2]) || $before[0] != $root_stat[0]
        || $before[4] != $self->{expected_owner_uid}
        || (defined($gid) && $before[5] != $gid && $before[5] != $self->{expected_owner_gid});
    return 0 if !chown($self->{expected_owner_uid}, $self->{expected_owner_gid}, $directory)
        || !chmod(0700, $directory);
    return 1;
}

sub _remove_removed_data_files {
    my ($self, $username, $uid, $gid) = @_;
    my $directory = $self->_account_data_dir($username);
    return 1 if !-e $directory && !-l $directory;
    return 0 if !$self->_secure_removed_account_directory($directory, $gid, 0, $uid);
    my @root_stat = $self->_removed_lstat($directory);
    return 0 if !@root_stat;
    my $names = $self->_scan_removed_directory($directory, 10_000);
    return 0 if !defined($names);
    my $pending = 0;
    my $bytes = 0;
    for my $name (@{$names}) {
        if ($name eq '' || $name eq '..' || $name =~ m{/}) { $pending = 1; next; }
        my $path = File::Spec->catfile($directory, $name);
        my @stat = $self->_removed_lstat($path);
        my $known_socket = @stat && $name eq 'redis.sock' && S_ISSOCK($stat[2]);
        if (!@stat || $stat[0] != $root_stat[0]
            || ($stat[4] != $uid && $stat[4] != $self->{expected_owner_uid})
            || ($stat[5] != $gid && $stat[5] != $self->{expected_owner_gid})
            || $stat[3] != 1 || S_ISDIR($stat[2]) || S_ISLNK($stat[2])
            || (S_ISCHR($stat[2]) || S_ISBLK($stat[2]) || S_ISFIFO($stat[2]))
            || (!S_ISREG($stat[2]) && !$known_socket)) {
            $pending = 1;
            next;
        }
        $bytes += $stat[7];
        if ($bytes > 1_073_741_824) {
            $pending = 1;
            next;
        }
        next if unlink($path);
        $pending = 1;
    }
    return 0 if $pending;
    return rmdir($directory) ? 1 : 0;
}

sub _remove_removed_backup_files {
    my ($self, $username, $uid, $gid) = @_;
    my $root = File::Spec->catdir($self->{data_root}, '.orm-backups');
    my @root_stat = $self->_removed_lstat($root);
    return 1 if !@root_stat && $! == ENOENT;
    return 0 if !@root_stat || !S_ISDIR($root_stat[2])
        || $root_stat[4] != $self->{expected_owner_uid} || $root_stat[5] != $self->{expected_owner_uid};
    my $directory = File::Spec->catdir($root, $username);
    my @directory_stat = $self->_removed_lstat($directory);
    return 1 if !@directory_stat && $! == ENOENT;
    return 0 if !@directory_stat || !S_ISDIR($directory_stat[2]) || $directory_stat[0] != $root_stat[0]
        || $directory_stat[4] != $self->{expected_owner_uid}
        || ($directory_stat[5] != $gid && $directory_stat[5] != $self->{expected_owner_gid});
    return 0 if !$self->_secure_removed_backup_directory($username, $gid);
    return 0 if $self->_backup_transaction($directory, { name => $username, uid => $uid, gid => $gid })->status() ne 'ready';
    my $names = $self->_scan_removed_directory($directory, 16);
    return 0 if !defined($names);
    my @validated_paths;
    for my $name (@{$names}) {
        my $path = File::Spec->catfile($directory, $name);
        my @stat = $self->_removed_lstat($path);
        my ($expected_gid, $mode, $max_size);
        if ($name =~ /\Asnapshot-[0-9]{10}-[a-f0-9]{8}[.]rdb\z/) {
            ($expected_gid, $mode, $max_size) = ($gid, 0640, $MAX_BACKUP_BYTES);
        } elsif ($name eq 'backup.lock') {
            ($expected_gid, $mode, $max_size) = ($self->{expected_owner_gid}, 0600, 0);
        } elsif ($name eq '.backup-transaction.json') {
            ($expected_gid, $mode, $max_size) = ($self->{expected_owner_uid}, 0600, $BACKUP_JOURNAL_BYTES);
        } elsif ($name =~ /\A[.](?:restore|rollback)-[0-9]{1,10}-[0-9a-f]{8}[.]tmp\z/) {
            ($expected_gid, $mode, $max_size) = ($self->{expected_owner_gid}, 0600, $MAX_BACKUP_BYTES);
        } else {
            return 0;
        }
        if (!@stat || $stat[0] != $directory_stat[0] || !S_ISREG($stat[2]) || $stat[4] != $self->{expected_owner_uid}
            || $stat[5] != $expected_gid || $stat[3] != 1 || ($stat[2] & 0777) != $mode
            || ($max_size && ($stat[7] < 1 || $stat[7] > $max_size))
            || (!$max_size && $stat[7] != 0)) {
            return 0;
        }
        push @validated_paths, $path;
    }
    for my $path (@validated_paths) {
        return 0 if !unlink($path);
    }
    return rmdir($directory) ? 1 : 0;
}

sub _remove_removed_config_files {
    my ($self, $username, $gid, $instance_lock) = @_;
    my $directory = $self->_account_config_dir($username);
    my @directory_stat = $self->_removed_lstat($directory);
    my @root_stat = $self->_removed_lstat($self->{etc_root});
    return 0 if !@directory_stat || !S_ISDIR($directory_stat[2])
        || !@root_stat || $directory_stat[0] != $root_stat[0]
        || $directory_stat[4] != $self->{expected_owner_uid}
        || $directory_stat[5] != $self->{expected_owner_gid}
        || ($directory_stat[2] & 07777) != 0700;
    my $names = $self->_scan_removed_directory($directory, 128);
    return 0 if !defined($names);
    my %known = (
        'manifest.json' => [$gid, 0640, 4096],
        'redis.conf' => [$gid, 0640, 16384],
        'metrics.json' => [$self->{expected_owner_gid}, 0600, 2048],
        'security-metrics.json' => [$self->{expected_owner_gid}, 0600, $MAX_SECURITY_METRICS_BYTES],
        'metrics-history.json' => [$self->{expected_owner_gid}, 0600, $MAX_METRICS_HISTORY_BYTES],
        'metrics-history.lock' => [$self->{expected_owner_gid}, 0600, 0],
        '.operation.lock' => [$self->{expected_owner_gid}, 0600, 0],
    );
    my @removals;
    for my $name (@{$names}) {
        my $expected = $known{$name};
        if (!defined($expected) && $name =~ /\A[.]tmp-[0-9]{1,10}-[0-9]{1,10}\z/) {
            $expected = [$self->{expected_owner_gid}, undef, 1_048_576];
        }
        return 0 if !defined($expected) || $name eq '' || $name eq '..' || $name =~ m{/};
        my $path = File::Spec->catfile($directory, $name);
        my @stat = $self->_removed_lstat($path);
        return 0 if !@stat || $stat[0] != $directory_stat[0]
            || !S_ISREG($stat[2]) || $stat[4] != $self->{expected_owner_uid}
            || ($stat[5] != $expected->[0] && $stat[5] != $gid) || $stat[3] != 1
            || ($expected->[1] && ($stat[2] & 0777) != $expected->[1])
            || ($stat[2] & 0022) != 0 || ($expected->[2] && $stat[7] > $expected->[2]);
        if ($name eq '.operation.lock') {
            my @locked = stat($instance_lock);
            return 0 if !@locked || $locked[0] != $stat[0] || $locked[1] != $stat[1];
        }
        push @removals, $path;
    }
    @removals = sort {
        my ($a_name, $b_name) = ($a, $b);
        $a_name =~ s{.*/}{};
        $b_name =~ s{.*/}{};
        my %priority = ('.operation.lock' => 1, 'manifest.json' => 2);
        ($priority{$a_name} // 0) <=> ($priority{$b_name} // 0) || $a_name cmp $b_name;
    } @removals;
    for my $path (@removals) {
        return 0 if !unlink($path);
    }
    return rmdir($directory) ? 1 : 0;
}

sub _next_removed_directory_entry {
    my ($self, $handle, $directory) = @_;
    return $self->{removed_readdir_call}->($handle, $directory)
        if ref($self->{removed_readdir_call}) eq 'CODE';
    return scalar(readdir($handle));
}

sub _scan_removed_directory {
    my ($self, $directory, $limit) = @_;
    opendir(my $handle, $directory) or return undef;
    my @names;
    my $seen = 0;
    while (1) {
        $! = 0;
        my $name = $self->_next_removed_directory_entry($handle, $directory);
        if (!defined($name)) {
            my $read_error = 0 + $!;
            my $closed = closedir($handle);
            return undef if $read_error || !$closed;
            last;
        }
        if (++$seen > $limit + 2) {
            closedir($handle);
            return undef;
        }
        push @names, $name if $name ne '.' && $name ne '..';
    }
    return undef if @names > $limit;
    return \@names;
}

sub _removed_lstat {
    my ($self, $path) = @_;
    return $self->{removed_lstat_call}->($path)
        if ref($self->{removed_lstat_call}) eq 'CODE';
    return lstat($path);
}

sub _atomic_write {
    my ($self, $path, $content, $mode, $uid, $gid) = @_;
    my $temporary = $self->_stage_atomic_write($path, $content, $mode, $uid, $gid);
    return 0 if !defined($temporary);
    return $self->_commit_atomic_write($temporary, $path);
}

sub _stage_atomic_write {
    my ($self, $path, $content, $mode, $uid, $gid) = @_;
    my $temporary = $path . '.tmp-' . $$ . '-' . int(rand(1_000_000));
    return undef if !sysopen(my $handle, $temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    my $ok = ref($self->{atomic_write_call}) eq 'CODE'
        ? eval { $self->{atomic_write_call}->($handle, $content, $path) }
        : print {$handle} $content;
    $ok = 0 if !$ok || !close($handle);
    if ($ok) {
        $ok = chmod($mode, $temporary) && chown($uid, $gid, $temporary);
    }
    if (!$ok) {
        unlink($temporary) if -e $temporary || -l $temporary;
        return undef;
    }
    return $temporary;
}

sub _commit_atomic_write {
    my ($self, $temporary, $path) = @_;
    my $ok = ref($self->{atomic_commit}) eq 'CODE'
        ? eval { $self->{atomic_commit}->($temporary, $path) }
        : rename($temporary, $path);
    return 1 if $ok;
    unlink($temporary) if -e $temporary || -l $temporary;
    return 0;
}

sub _rollback_provision {
    my ($self, $account, $config_dir, $data_dir, $remove_data, $error) = @_;
    unlink($self->_manifest_path($account->{name}));
    unlink(File::Spec->catfile($config_dir, 'redis.conf'));
    rmdir($config_dir);
    if ($remove_data) {
        my @entries = _read_dir($data_dir);
        rmdir($data_dir) if @entries == 0;
    }
    return _failure($error);
}

sub _read_dir {
    my ($path) = @_;
    opendir(my $dir, $path) or return ('.', '..');
    my @entries = grep { $_ ne '.' && $_ ne '..' } readdir($dir);
    closedir($dir);
    return @entries;
}

sub _trusted_directory {
    my ($self, $path) = @_;
    my @stat = lstat($path);
    return 0 if !@stat || !S_ISDIR($stat[2]) || $stat[4] != $self->{expected_owner_uid}
        || ($stat[2] & 0022) != 0;
    return 1;
}

sub _acquire_reseller_quota_lock {
    my ($self) = @_;
    my $path = $self->{quota_lock_path};
    return undef if !defined($path) || ref($path) || $path !~ m{\A/}
        || $path !~ m{\A(/.*)/[^/]+\z};
    my $directory = $1;
    return undef if !$self->_trusted_directory($directory);
    my $handle;
    return undef if !sysopen($handle, $path, O_RDWR | O_CREAT | O_NOFOLLOW, 0600);
    my @file_stat = stat($handle);
    my @path_stat = lstat($path);
    if (!@file_stat || !@path_stat || !S_ISREG($file_stat[2])
        || $file_stat[0] != $path_stat[0] || $file_stat[1] != $path_stat[1]
        || $file_stat[4] != $self->{expected_owner_uid} || $file_stat[3] != 1
        || ($file_stat[2] & 0777) != 0600 || ($path_stat[2] & 0777) != 0600
        || !flock($handle, LOCK_EX)) {
        close($handle);
        return undef;
    }
    return $handle;
}

sub _acquire_instance_lock {
    my ($self, $account, $read_only) = @_;
    return undef if !_valid_account($account);
    my $directory = $self->_account_config_dir($account->{name});
    my @directory_stat = lstat($directory);
    return undef if !@directory_stat || !S_ISDIR($directory_stat[2])
        || $directory_stat[4] != $self->{expected_owner_uid}
        || $directory_stat[5] != $account->{gid} || ($directory_stat[2] & 0027) != 0;
    my $path = File::Spec->catfile($directory, '.operation.lock');
    my $handle;
    my $flags = $read_only ? O_RDONLY | O_NOFOLLOW : O_RDWR | O_CREAT | O_NOFOLLOW;
    return undef if !sysopen($handle, $path, $flags, 0600);
    my @file_stat = stat($handle);
    my @path_stat = lstat($path);
    if (!@file_stat || !@path_stat || !S_ISREG($file_stat[2])
        || $file_stat[0] != $path_stat[0] || $file_stat[1] != $path_stat[1]
        || $file_stat[4] != $self->{expected_owner_uid} || $file_stat[5] != $self->{expected_owner_uid}
        || $file_stat[3] != 1 || ($file_stat[2] & 0777) != 0600
        || !flock($handle, LOCK_EX | LOCK_NB)) {
        close($handle);
        return undef;
    }
    return $handle;
}

sub _unit_name { return 'orm-instance@' . $_[1] . '.service'; }
sub _manifest_path { return File::Spec->catfile($_[0]->{etc_root}, $_[1], 'manifest.json'); }
sub _account_config_dir { return File::Spec->catdir($_[0]->{etc_root}, $_[1]); }
sub _account_data_dir { return File::Spec->catdir($_[0]->{data_root}, $_[1]); }

sub _preset_settings {
    my ($preset) = @_;
    return {
        memory_mib => int($PRESET_MEMORY_BYTES{$preset} / (1024 * 1024)),
        maxmemory_policy => 'allkeys-lru',
        maxclients => 100,
        timeout => 0,
    };
}

sub _valid_settings {
    my ($settings) = @_;
    return 0 if ref($settings) ne 'HASH';
    return 0 if join(',', sort keys %{$settings}) ne 'maxclients,maxmemory_policy,memory_mib,timeout';
    return 0 if !defined($settings->{memory_mib}) || ref($settings->{memory_mib})
        || $settings->{memory_mib} !~ /\A[0-9]+\z/ || $settings->{memory_mib} < 8 || $settings->{memory_mib} > 64;
    return 0 if !defined($settings->{maxclients}) || ref($settings->{maxclients})
        || $settings->{maxclients} !~ /\A[0-9]+\z/ || $settings->{maxclients} < 10 || $settings->{maxclients} > 100;
    return 0 if !defined($settings->{timeout}) || ref($settings->{timeout})
        || $settings->{timeout} !~ /\A[0-9]+\z/ || $settings->{timeout} > 300;
    return 0 if !defined($settings->{maxmemory_policy}) || ref($settings->{maxmemory_policy})
        || !exists($MAXMEMORY_POLICIES{$settings->{maxmemory_policy}});
    return 1;
}

sub _is_integer {
    my ($value) = @_;
    return defined($value) && !ref($value) && $value =~ /\A(?:0|[1-9][0-9]*)\z/;
}

sub _valid_metrics {
    my ($metrics) = @_;
    return 0 if ref($metrics) ne 'HASH';
    return 0 if join(',', sort keys %{$metrics}) ne join(',', sort @METRIC_FIELDS);
    for my $name (@METRIC_FIELDS) {
        my $value = $metrics->{$name};
        return 0 if !defined($value) || ref($value) || $value !~ /\A[0-9]+\z/ || length($value) > 15;
    }
    return 1;
}

sub _valid_ping_latency_us {
    my ($value) = @_;
    return defined($value) && !ref($value) && $value =~ /\A[1-9][0-9]{0,5}\z/
        && $value <= $MAX_PING_LATENCY_US;
}

sub _redis_parameter {
    my ($setting, $value) = @_;
    return ('maxmemory', $value * 1024 * 1024) if $setting eq 'memory_mib';
    return ('maxmemory-policy', $value) if $setting eq 'maxmemory_policy';
    return ('maxclients', $value) if $setting eq 'maxclients';
    return ('timeout', $value) if $setting eq 'timeout';
    return;
}

sub _redis_config {
    my ($data, $socket, $settings, $auth_secret, $database_count) = @_;
    $database_count = 16 if !defined($database_count);
    return undef if !_valid_settings($settings);
    return undef if ref($database_count) || $database_count !~ /\A[0-9]+\z/ || $database_count < 1 || $database_count > 16;
    return undef if defined($auth_secret) && !_valid_auth_secret($auth_secret);
    my $memory_bytes = $settings->{memory_mib} * 1024 * 1024;
    return join("\n",
        'daemonize no',
        'supervised no',
        'port 0',
        'protected-mode yes',
        'unixsocket ' . $socket,
        'unixsocketperm 700',
        'pidfile ' . File::Spec->catfile($data, 'redis.pid'),
        'dir ' . $data,
        'dbfilename dump.rdb',
        'save ""',
        'appendonly no',
        'maxmemory ' . $memory_bytes,
        'maxmemory-policy ' . $settings->{maxmemory_policy},
        'databases ' . $database_count,
        'timeout ' . $settings->{timeout},
        'maxclients ' . $settings->{maxclients},
        (defined($auth_secret) ? 'requirepass ' . $auth_secret : ()),
        'logfile ""',
        ''
    );
}

sub _manifest_database_count {
    my ($manifest) = @_;
    return $manifest->{version} >= 3 ? $manifest->{provisioned_defaults}->{databases} : 16;
}

sub _valid_provisioned_defaults {
    my ($defaults) = @_;
    return 0 if ref($defaults) ne 'HASH'
        || join(',', sort keys %{$defaults}) ne 'backup_retention,databases,metrics_history_retention_days'
        || !_is_integer($defaults->{backup_retention}) || $defaults->{backup_retention} < 2 || $defaults->{backup_retention} > 3
        || !_is_integer($defaults->{databases}) || $defaults->{databases} < 1 || $defaults->{databases} > 16
        || !_is_integer($defaults->{metrics_history_retention_days})
        || $defaults->{metrics_history_retention_days} < 7 || $defaults->{metrics_history_retention_days} > 90;
    return 1;
}

sub _valid_auth_secret {
    my ($secret) = @_;
    return defined($secret) && !ref($secret) && $secret =~ /\A[A-Za-z0-9_-]{43}\z/ ? 1 : 0;
}

sub _generate_auth_secret {
    my $source;
    return undef if !sysopen($source, '/dev/urandom', O_RDONLY);
    my $bytes = '';
    my $read = read($source, $bytes, 32);
    my $closed = close($source);
    return undef if !defined($read) || $read != 32 || !$closed;
    my $secret = encode_base64($bytes, '');
    $secret =~ tr{+/}{-_};
    $secret =~ s/=+\z//;
    return _valid_auth_secret($secret) ? $secret : undef;
}

sub _valid_account {
    my ($account) = @_;
    return 0 if ref($account) ne 'HASH';
    return 0 if !defined($account->{name}) || $account->{name} !~ /\A[a-zA-Z0-9_-]{1,16}\z/;
    return 0 if !defined($account->{uid}) || $account->{uid} !~ /\A[0-9]+\z/ || $account->{uid} == 0;
    return 0 if !defined($account->{gid}) || $account->{gid} !~ /\A[0-9]+\z/;
    return 1;
}

sub _state {
    my ($state, $manifest) = @_;
    return { success => JSON::PP::true, state => $state, version => 1,
        (ref($manifest) eq 'HASH' ? (
            preset => $manifest->{preset},
            config => $manifest->{settings},
        ) : ()) };
}
sub _failure { return { error => $_[0], success => JSON::PP::false, version => 1 }; }

# Keep the RESP parser in this existing package target so signed updates do not need a new destination.
package Orm::Broker::SlowLogReader;
use strict;
use warnings;

my $MAX_REPLY_BYTES = 65536;
my $MAX_FETCHED_ENTRIES = 11;
my $MAX_RETURNED_ENTRIES = 10;
my $MAX_ARGUMENTS = 128;
my $MAX_BULK_BYTES = 65536;
my $MAX_INTEGER = 9_000_000_000_000_000;

sub parse_handle {
    my ($class, $handle) = @_;
    return undef if !defined($handle);
    my $state = { handle => $handle, bytes => 0 };
    my $count = _read_array_length($state, $MAX_FETCHED_ENTRIES);
    return undef if !defined($count);

    my @entries;
    for (1 .. $count) {
        my $fields = _read_array_length($state, 7);
        return undef if !defined($fields) || ($fields != 6 && $fields != 7);
        my $id = _read_integer($state);
        my $timestamp = _read_integer($state);
        my $duration = _read_integer($state);
        return undef if !defined($id) || !defined($timestamp) || !defined($duration)
            || $timestamp > 253402300799;

        my $argument_count = _read_array_length($state, $MAX_ARGUMENTS);
        return undef if !defined($argument_count) || $argument_count < 1;
        my $command = _read_bulk_string($state, $argument_count == 0 ? 0 : 1);
        return undef if !defined($command);
        for (2 .. $argument_count) {
            return undef if !defined(_read_bulk_string($state, 0));
        }

        # Client address and name are intentionally consumed and discarded.
        return undef if !defined(_read_bulk_string($state, 0));
        return undef if !defined(_read_bulk_string($state, 0));
        if ($fields == 7) {
            my $total_arguments = _read_integer($state);
            return undef if !defined($total_arguments) || $total_arguments < $argument_count;
        }

        my $safe_command = $command =~ /\A[A-Za-z][A-Za-z0-9_.|]{0,63}\z/
            ? lc($command) : 'other';
        push @entries, {
            command => $safe_command,
            duration_usec => $duration,
            timestamp => $timestamp,
        };
    }

    my $truncated = @entries > $MAX_RETURNED_ENTRIES ? 1 : 0;
    splice(@entries, $MAX_RETURNED_ENTRIES) if $truncated;
    return { entries => \@entries, truncated => $truncated };
}

sub expect_simple_ok {
    my ($class, $handle) = @_;
    return 0 if !defined($handle);
    my $state = { handle => $handle, bytes => 0 };
    my $marker = _read_bytes($state, 1);
    my $line = _read_line($state);
    return defined($marker) && $marker eq '+' && defined($line) && $line eq 'OK';
}

sub read_command_output {
    my ($class, $handle) = @_;
    return undef if !defined($handle);
    my $state = { handle => $handle, bytes => 0, elements => 0 };
    return _read_command_reply($state, 0);
}

sub _read_command_reply {
    my ($state, $depth) = @_;
    return undef if $depth > 16;
    my $marker = _read_bytes($state, 1);
    return undef if !defined($marker);

    if ($marker eq '+' || $marker eq '-' || $marker eq ':' || $marker eq ','
        || $marker eq '#' || $marker eq '(') {
        my $line = _read_command_line($state);
        return undef if !defined($line);
        return $line . "\n" if $marker eq '+' || $marker eq ':' || $marker eq ','
            || $marker eq '#' || $marker eq '(';
        return '(error) ' . $line . "\n";
    }
    if ($marker eq '_' ) {
        my $line = _read_command_line($state);
        return defined($line) && $line eq '' ? "(nil)\n" : undef;
    }
    if ($marker eq '$' || $marker eq '!' || $marker eq '=') {
        my $line = _read_command_line($state);
        return undef if !defined($line);
        if ($line eq '-1' && $marker eq '$') {
            return "(nil)\n";
        }
        return undef if $line !~ /\A(?:0|[1-9][0-9]{0,5})\z/ || $line > $MAX_REPLY_BYTES;
        my $payload = _read_bytes($state, 0 + $line);
        my $terminator = _read_bytes($state, 2);
        return undef if !defined($payload) || !defined($terminator) || $terminator ne "\r\n";
        my $prefix = $marker eq '!' ? '(error) ' : '';
        my $output = $prefix . $payload;
        $output .= "\n" if $output !~ /\n\z/;
        return $output;
    }
    if ($marker eq '*' || $marker eq '~' || $marker eq '>' || $marker eq '%') {
        my $line = _read_command_line($state);
        return undef if !defined($line) || $line !~ /\A(?:-1|0|[1-9][0-9]{0,4})\z/;
        return "(nil)\n" if $line eq '-1';
        my $count = 0 + $line;
        my $width = $marker eq '%' ? 2 : 1;
        $state->{elements} += $count * $width;
        return undef if $state->{elements} > 4096;
        return $marker eq '%' ? "(empty map)\n" : "(empty array)\n" if $count == 0;
        my $output = '';
        for (1 .. $count) {
            my $key = _read_command_reply($state, $depth + 1);
            return undef if !defined($key);
            if ($marker eq '%') {
                my $value = _read_command_reply($state, $depth + 1);
                return undef if !defined($value);
                $key =~ s/\n\z//;
                $value =~ s/\n\z//;
                $output .= $key . ' => ' . $value . "\n";
            } else {
                $output .= $key;
            }
            return undef if length($output) > $MAX_REPLY_BYTES;
        }
        return $output;
    }
    return undef;
}

sub _read_command_line {
    my ($state) = @_;
    my $line = '';
    while (length($line) < 65536) {
        my $byte = _read_bytes($state, 1);
        return undef if !defined($byte);
        if ($byte eq "\r") {
            my $lf = _read_bytes($state, 1);
            return defined($lf) && $lf eq "\n" ? $line : undef;
        }
        return undef if $byte eq "\n";
        $line .= $byte;
    }
    return undef;
}

sub _read_array_length {
    my ($state, $maximum) = @_;
    my $marker = _read_bytes($state, 1);
    my $line = _read_line($state);
    return undef if !defined($marker) || $marker ne '*' || !defined($line)
        || $line !~ /\A(?:0|[1-9][0-9]{0,5})\z/;
    my $length = 0 + $line;
    return undef if $length > $maximum;
    return $length;
}

sub _read_integer {
    my ($state) = @_;
    my $marker = _read_bytes($state, 1);
    my $line = _read_line($state);
    return undef if !defined($marker) || $marker ne ':' || !defined($line)
        || $line !~ /\A(?:0|[1-9][0-9]{0,15})\z/ || $line > $MAX_INTEGER;
    return 0 + $line;
}

sub _read_bulk_string {
    my ($state, $capture) = @_;
    my $marker = _read_bytes($state, 1);
    my $line = _read_line($state);
    return undef if !defined($marker) || $marker ne '$' || !defined($line);
    return '' if $line eq '-1' && !$capture;
    return undef if $line !~ /\A(?:0|[1-9][0-9]{0,5})\z/;
    my $length = 0 + $line;
    return undef if $length > $MAX_BULK_BYTES;
    my $value = _read_bytes($state, $length, $capture && $length <= 64);
    return undef if !defined($value);
    my $terminator = _read_bytes($state, 2);
    return undef if !defined($terminator) || $terminator ne "\r\n";
    return $value;
}

sub _read_line {
    my ($state) = @_;
    my $line = '';
    while (length($line) <= 32) {
        my $byte = _read_bytes($state, 1);
        return undef if !defined($byte);
        if ($byte eq "\r") {
            my $lf = _read_bytes($state, 1);
            return defined($lf) && $lf eq "\n" ? $line : undef;
        }
        return undef if $byte eq "\n" || ord($byte) < 0x20 || ord($byte) > 0x7e;
        $line .= $byte;
    }
    return undef;
}

sub _read_bytes {
    my ($state, $length, $capture) = @_;
    return '' if $length == 0;
    return undef if $state->{bytes} + $length > $MAX_REPLY_BYTES;
    my $keep = !defined($capture) || $capture;
    my $value = '';
    my $remaining = $length;
    while ($remaining > 0) {
        my $chunk = '';
        my $wanted = $remaining > 4096 ? 4096 : $remaining;
        my $read = read($state->{handle}, $chunk, $wanted);
        return undef if !defined($read) || $read == 0;
        $state->{bytes} += $read;
        $remaining -= $read;
        $value .= $chunk if $keep;
    }
    return $keep ? $value : '';
}

1;
