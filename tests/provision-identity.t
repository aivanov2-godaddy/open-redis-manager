use strict;
use warnings;
use Test::More;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use Fcntl qw(:flock);
use lib 'src';
use Orm::Broker::InstanceManager;
use Orm::Broker::FleetInventory;

{
    package Local::IdentityResolver;
    sub resolve_name {
        my ($self) = @_;
        ++$self->{calls};
        return defined($self->{current}) ? { %{$self->{current}} } : undef;
    }
}
{
    package Local::IdentityBackendPolicy;
    sub selected_mode { return $_[0]->{mode}; }
}
{
    package Local::IdentityProviderPolicy;
    sub provision_decision {
        my ($self) = @_;
        ++$self->{calls};
        $self->{on_decision}->() if $self->{on_decision};
        return {
            allowed => 1, provision_memory_mib => 64, provision_max_clients => 100,
            provision_databases => 16, backup_retention => 3,
            instance_defaults => { maxmemory_policy => 'allkeys-lru', metrics_history_retention_days => 30 },
        };
    }
    sub auto_provision_enabled { return 1; }
}
{
    package Local::IdentityFleetManager;
    sub auto_provision {
        return { success => 0, error => 'account_unavailable', outcome => 'failed' };
    }
}

my $temp = tempdir(CLEANUP => 1);
my $etc_root = "$temp/etc";
my $data_root = "$temp/data";
make_path($etc_root, $data_root);
my $account = { name => 'fixture', uid => 1001, gid => 1001,
    plan => 'starter', owner => 'reseller1' };
my $resolver = bless { current => { %{$account} } }, 'Local::IdentityResolver';
my $provider = bless { calls => 0 }, 'Local::IdentityProviderPolicy';
my $backend_policy = bless { mode => 'redis' }, 'Local::IdentityBackendPolicy';
my $service_calls = 0;
my $manager = Orm::Broker::InstanceManager->new(
    etc_root => $etc_root, data_root => $data_root,
    resolver => $resolver, policy => $backend_policy, provider_policy => $provider,
    binary_paths => { redis => ['/usr/bin/redis-server'] }, binary_probe => sub { 1 },
    systemctl_call => sub { ++$service_calls; return (1, ''); },
);
my $acquire = sub {
    my ($change, $mode, $expected) = @_;
    $resolver->{current} = { %{$account} };
    $backend_policy->{mode} = $mode // 'redis';
    $provider->{calls} = 0;
    $provider->{on_decision} = undef;
    my $lock_handle;
    my $result;
    {
        no warnings 'redefine';
        local *Orm::Broker::InstanceManager::_trusted_directory = sub { 1 };
        local *Orm::Broker::InstanceManager::_acquire_reseller_quota_lock = sub {
            open($lock_handle, '>>', "$temp/quota.lock") or die "open synthetic quota lock: $!";
            flock($lock_handle, LOCK_EX) or die "acquire synthetic quota lock: $!";
            $change->();
            return $lock_handle;
        };
        $result = $manager->provision($account, 'generic', $expected);
    }
    return ($result, $lock_handle);
};

for my $case (
    ['disappearance', sub { $resolver->{current} = undef }],
    ['name reuse', sub { $resolver->{current}->{name} = 'another' }],
    ['UID reuse', sub { $resolver->{current}->{uid} = 1002 }],
    ['GID change', sub { $resolver->{current}->{gid} = 1002 }],
    ['plan change', sub { $resolver->{current}->{plan} = 'restricted' }],
    ['owner change', sub { $resolver->{current}->{owner} = 'reseller2' }],
    ['Auto mode plan change', sub { $resolver->{current}->{plan} = 'restricted' }, 'auto'],
) {
    my ($label, $change, $mode) = @{$case};
    my ($result, $lock_handle) = $acquire->($change, $mode);
    is($result->{error}, 'account_unavailable', "reject $label after the quota lock");
    ok(!defined(fileno($lock_handle)), "close the quota lock after $label");
    is($provider->{calls}, 0, "skip stale policy evaluation for $label");
    ok(!-e "$etc_root/fixture" && !-e "$data_root/fixture" && !$service_calls,
        "create no files or service for $label");
}

{
    package Local::IdentityAutoResolver;
    sub resolve { return { %{$_[0]} }; }
}

# The wizard observation is only guidance. Exercise provisioning
# under the quota lock without creating an account or service.
for my $backend (qw(redis valkey)) {
    my $other = $backend eq 'redis' ? 'valkey' : 'redis';
    for my $mode ($other, 'auto') {
        my ($result, $lock) = $acquire->(sub { $backend_policy->{mode} = $mode }, $backend, $backend);
        is($result->{error}, 'backend_selection_changed', "reject a stale $backend preview after switching to $mode");
        is($provider->{calls}, 0, 'skip quota evaluation for a different selection');
        ok(!defined(fileno($lock)) && !-e "$etc_root/fixture" && !-e "$data_root/fixture" && !$service_calls,
            'release the lock without provisioning the replacement');
    }
    my $server = "/usr/sbin/$backend-server";
    my $client = "/usr/bin/$backend-cli";
    local $manager->{binary_paths} = { $backend => [$server] };
    local $manager->{client_paths} = { $backend => [$client] };
    my %installed = ($server => 1, $client => 1);
    local $manager->{binary_probe} = sub { return $installed{$_[1]}; };
    {
        local $manager->{binary_probe} = sub { die "probe failed" if $_[1] eq $client; return 1; };
        my ($result, $lock) = $acquire->(sub {}, $backend);
        is($result->{error}, 'backend_unavailable', 'a failed CLI probe blocks new provisioning');
        is($provider->{calls}, 0, 'skip the quota scan when a binary cannot be verified');
    }
    {
        my ($result, $lock) = $acquire->(sub {
            $provider->{on_decision} = sub { $backend_policy->{mode} = $other };
        }, $backend, $backend);
        is($provider->{calls}, 1, 'a matching preview reaches provider policy');
        is($result->{error}, 'backend_selection_changed', "detect a switch from $backend during quota evaluation");
        ok(!defined(fileno($lock)) && !-e "$etc_root/fixture" && !-e "$data_root/fixture" && !$service_calls,
            'the final policy read prevents writes after a selection change');
    }
    $backend_policy->{mode} = $backend;
    is($manager->provider_backend_status()->{state}, 'binaries_available',
        "$backend has a complete pair when the setup page loads");
    for my $missing ($client, $server) {
        local $installed{$missing} = 1;
        my ($result, $lock) = $acquire->(sub { $installed{$missing} = 0 }, $backend);
        is($result->{error}, 'backend_unavailable', "reject a missing $missing after the quota lock");
        is($manager->provider_backend_status()->{state}, 'binaries_missing', 'updated setup agrees with the refusal');
        ok(!defined(fileno($lock)) && !-e "$etc_root/fixture" && !-e "$data_root/fixture" && !$service_calls,
            'release the quota lock without creating a partial instance');
    }
    {
        local $installed{$client} = 1;
        my ($result, $lock) = $acquire->(sub {
            $provider->{on_decision} = sub { $installed{$client} = 0 };
        }, $backend);
        is($provider->{calls}, 1, 'initial check reached the package and quota decision');
        is($result->{error}, 'backend_unavailable', 'reject a CLI lost while calculating reseller usage');
        is($manager->_available_binary($backend), $server, 'server-only lookup survives a CLI outage');
        ok(!defined(fileno($lock)) && !-e "$etc_root/fixture" && !-e "$data_root/fixture" && !$service_calls,
            'a missing CLI at the write boundary leaves no partial state');
    }
    {
        local $manager->{auto_backend_resolver} = bless {
            status => 'ready', backend => $backend,
            server_binary => $server, client_binary => $client,
        }, 'Local::IdentityAutoResolver';
        my ($result, $lock) = $acquire->(sub {
            $provider->{on_decision} = sub {
                $manager->{client_paths}->{$backend} = ["/usr/local/bin/$backend-cli"];
                $installed{"/usr/local/bin/$backend-cli"} = 1;
            };
        }, 'auto');
        is($provider->{calls}, 1, 'a synthetic reviewed pair reaches the policy decision');
        is($result->{error}, 'backend_unavailable', 'auto cannot fall back to another executable after resolution');
        ok(!defined(fileno($lock)) && !-e "$etc_root/fixture" && !-e "$data_root/fixture" && !$service_calls,
            'refuse changed automatic paths without writing or starting a service');
    }
}

my $prewrite_lock;
my $prewrite_result;
$resolver->{current} = { %{$account} };
$backend_policy->{mode} = 'redis';
$provider->{calls} = 0;
$provider->{on_decision} = sub { $resolver->{current}->{uid} = 1002 };
{
    no warnings 'redefine';
    local *Orm::Broker::InstanceManager::_trusted_directory = sub { 1 };
    local *Orm::Broker::InstanceManager::_acquire_reseller_quota_lock = sub {
        open($prewrite_lock, '>>', "$temp/quota.lock") or die "open synthetic quota lock: $!";
        flock($prewrite_lock, LOCK_EX) or die "acquire synthetic quota lock: $!";
        return $prewrite_lock;
    };
    $prewrite_result = $manager->provision($account, 'generic');
}
is($provider->{calls}, 1, 'evaluate policy against the initially verified account');
is($prewrite_result->{error}, 'account_unavailable', 'recheck identity immediately before the first mkdir');
ok(!defined(fileno($prewrite_lock)), 'close the quota lock after the pre-write recheck');
ok(!-e "$etc_root/fixture" && !-e "$data_root/fixture" && !$service_calls,
    'create no files or service after a pre-write identity change');

$resolver->{current} = { %{$account} };
is_deeply($manager->_current_configure_account($account), $account,
    'accept an unchanged complete account identity');
$provider->{on_decision} = undef;
my $config_dir_calls = 0;
my $happy_lock;
my $config_dir = Orm::Broker::InstanceManager->can('_account_config_dir');
$resolver->{calls} = 0;
$provider->{calls} = 0;
{
    no warnings 'redefine';
    local *Orm::Broker::InstanceManager::_trusted_directory = sub { 1 };
    local *Orm::Broker::InstanceManager::_acquire_reseller_quota_lock = sub {
        open($happy_lock, '>>', "$temp/quota.lock") or die "open synthetic quota lock: $!";
        flock($happy_lock, LOCK_EX) or die "acquire synthetic quota lock: $!";
        return $happy_lock;
    };
    local *Orm::Broker::InstanceManager::_account_config_dir = sub {
        ++$config_dir_calls;
        die "reached the write boundary\n" if $config_dir_calls == 3;
        return $config_dir->(@_);
    };
    is($manager->provision($account, 'generic')->{error}, 'operation_failed',
        'stop an unchanged account at the synthetic write boundary');
}
is($resolver->{calls}, 2, 'recheck unchanged identity before policy and before writes');
is($provider->{calls}, 1, 'evaluate policy once for the current identity');
ok(!defined(fileno($happy_lock)) && $config_dir_calls == 3,
    'reach the first write boundary and release the quota lock');
ok(!-e "$etc_root/fixture" && !-e "$data_root/fixture" && !$service_calls,
    'synthetic write-boundary stop leaves files and services untouched');
{
    no warnings 'redefine';
    local *Orm::Broker::InstanceManager::status = sub {
        return { success => 1, state => 'not_configured' };
    };
    local *Orm::Broker::InstanceManager::provision = sub {
        return { success => 0, error => 'account_unavailable' };
    };
    is($manager->auto_provision($account)->{error}, 'account_unavailable',
        'preserve account_unavailable through automatic provisioning');
}

my $fleet_manager = bless {}, 'Local::IdentityFleetManager';
{
    my $fleet = Orm::Broker::FleetInventory->new(
        resolver => $resolver, instance_manager => $fleet_manager,
        audit => sub { 1 },
    );
    is($fleet->auto_provision('fixture')->{error}, 'account_unavailable',
        'preserve account_unavailable in the WHM fleet response');
}

done_testing();
