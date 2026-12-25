use strict;
use warnings;
use Test::More;
use JSON::PP ();
use lib 'src';
use Orm::Broker::Protocol qw(parse_request);
use Orm::Broker::Handler;
use Orm::Broker::FleetInventory;
use Orm::Broker::InstanceManager;

{
    package Local::PersistenceResolver;
    sub new { return bless { account => $_[1] }, $_[0]; }
    sub resolve_name { return $_[1] eq $_[0]->{account}->{name} ? { %{$_[0]->{account}} } : undef; }
}
{
    package Local::PersistenceManager;
    our @ISA = ('Orm::Broker::InstanceManager');
    sub new {
        my ($class, $account) = @_;
        return bless {
            account => $account, data_root => '/var/lib/orm-instances',
            runtime => { databases => "databases\n8\n", save => "save\n\n", appendonly => "appendonly\nno\n" },
            service_state => 'running', socket_posture => 'verified',
        }, $class;
    }
    sub _acquire_instance_lock {
        my $empty = '';
        open my $handle, '<', \$empty or die "could not open inert lock fixture: $!";
        return $handle;
    }
    sub _current_configure_account {
        my ($self, $account) = @_;
        $self->{identity_calls}++;
        return undef if $self->{identity_change} && $self->{identity_calls} > 1;
        return { %{$account} };
    }
    sub status { return { success => JSON::PP::true, state => $_[0]->{service_state} }; }
    sub _read_manifest {
        my ($self) = @_;
        $self->{manifest_calls}++;
        return {
            backend => 'redis', socket => '/var/lib/orm-instances/ormfixture/redis.sock',
            version => 3, provisioned_defaults => {
                databases => $self->{manifest_change} && $self->{manifest_calls} > 1 ? 9 : 8,
            },
        };
    }
    sub _config_generation {
        my ($self) = @_;
        $self->{config_calls}++;
        return $self->{config_change} && $self->{config_calls} > 1 ? 'other-config' : 'same-config';
    }
    sub _process_generation {
        my ($self) = @_;
        $self->{process_calls}++;
        return $self->{process_change} && $self->{process_calls} > 1 ? 'other-process' : 'same-process';
    }
    sub _transport_socket_posture { return $_[0]->{socket_posture}; }
    sub _run_redis_cli {
        my ($self, $backend, $socket, @arguments) = @_;
        push @{$self->{commands}}, [$backend, $socket, @arguments];
        return $self->{runtime}->{$arguments[-1]};
    }
}

my $account = { name => 'ormfixture', uid => 1001, gid => 1001, plan => 'fixture', owner => 'root' };
my $frame = "{\"operation\":\"fleet.persistence.status\",\"username\":\"ormfixture\",\"version\":1}\n";
is_deeply(parse_request($frame), {
    operation => 'fleet.persistence.status', username => 'ormfixture', version => 1,
}, 'accept only the fixed account-scoped persistence status request');
ok(!parse_request("{\"operation\":\"fleet.persistence.status\",\"username\":\"../root\",\"version\":1}\n"),
    'reject a path-like account name');

my $resolver = Local::PersistenceResolver->new($account);
my $manager = Local::PersistenceManager->new($account);
my $inventory = Orm::Broker::FleetInventory->new(resolver => $resolver, instance_manager => $manager);
my $denied = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $frame, 1001, undef, undef, $inventory,
));
is($denied->{error}, 'not_authorized', 'non-root peers cannot inspect another account');
ok(!exists($manager->{commands}), 'non-root denial does not run a backend command');

my $matched = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $frame, 0, undef, undef, $inventory,
));
ok($matched->{success} && $matched->{saved_databases} == 8
    && $matched->{live_databases} eq 'matched' && $matched->{live_scheduled_rdb} eq 'matched'
    && $matched->{live_aof} eq 'matched', 'verified live settings match the canonical saved configuration');
is_deeply([map { $_->[2] . ' ' . $_->[3] . ' ' . $_->[4] } @{$manager->{commands}}],
    ['CONFIG GET databases', 'CONFIG GET save', 'CONFIG GET appendonly'],
    'send only three fixed read-only CONFIG GET requests');
my @keys = sort keys %{$matched};
is_deeply(\@keys, [sort qw(backend live_aof live_databases live_scheduled_rdb sampled_at saved_databases service_state success username version)],
    'return no path, keyspace, credential, config hash, process token, or raw command output');

$manager = Local::PersistenceManager->new($account);
$manager->{runtime}->{databases} = "databases\n12\n";
$manager->{runtime}->{save} = "save\n3600 1\n";
$manager->{runtime}->{appendonly} = "appendonly\nyes\n";
$inventory = Orm::Broker::FleetInventory->new(resolver => $resolver, instance_manager => $manager);
my $changed = $inventory->persistence_status('ormfixture');
ok($changed->{success} && $changed->{live_databases} eq 'changed'
    && $changed->{live_scheduled_rdb} eq 'changed' && $changed->{live_aof} eq 'changed',
    'classify runtime drift without publishing raw values or repairing it');

$manager->{runtime}->{save} = "save\n\x01\n";
my $malformed = $inventory->persistence_status('ormfixture');
ok($malformed->{success} && $malformed->{live_databases} eq 'unknown'
    && $malformed->{live_scheduled_rdb} eq 'unknown' && $malformed->{live_aof} eq 'unknown',
    'malformed backend replies make the whole live observation unknown');

$manager = Local::PersistenceManager->new($account);
$manager->{process_change} = 1;
$inventory = Orm::Broker::FleetInventory->new(resolver => $resolver, instance_manager => $manager);
my $restarted = $inventory->persistence_status('ormfixture');
ok($restarted->{success} && $restarted->{live_databases} eq 'unknown'
    && $restarted->{live_scheduled_rdb} eq 'unknown' && $restarted->{live_aof} eq 'unknown',
    'a changed service generation invalidates live observations');

$manager = Local::PersistenceManager->new($account);
$manager->{socket_posture} = 'unexpected';
$inventory = Orm::Broker::FleetInventory->new(resolver => $resolver, instance_manager => $manager);
my $socket_changed = $inventory->persistence_status('ormfixture');
ok($socket_changed->{success} && $socket_changed->{live_databases} eq 'unknown'
    && !exists($manager->{commands}), 'an unverified account socket is never queried');

$manager = Local::PersistenceManager->new($account);
$manager->{config_change} = 1;
$inventory = Orm::Broker::FleetInventory->new(resolver => $resolver, instance_manager => $manager);
my $config_changed = $inventory->persistence_status('ormfixture');
ok(!$config_changed->{success} && $config_changed->{error} eq 'instance_unavailable',
    'a changed canonical config generation invalidates the response');

$manager = Local::PersistenceManager->new($account);
$manager->{manifest_change} = 1;
$inventory = Orm::Broker::FleetInventory->new(resolver => $resolver, instance_manager => $manager);
my $manifest_changed = $inventory->persistence_status('ormfixture');
ok(!$manifest_changed->{success} && $manifest_changed->{error} eq 'instance_unavailable',
    'a changed root-owned manifest invalidates the response');

$manager = Local::PersistenceManager->new($account);
$manager->{service_state} = 'stopped';
$inventory = Orm::Broker::FleetInventory->new(resolver => $resolver, instance_manager => $manager);
my $stopped = $inventory->persistence_status('ormfixture');
ok($stopped->{success} && $stopped->{service_state} eq 'stopped'
    && $stopped->{live_databases} eq 'unknown' && !exists($manager->{commands}),
    'a stopped service reports no invented live settings');

$manager = Local::PersistenceManager->new($account);
$manager->{identity_change} = 1;
$inventory = Orm::Broker::FleetInventory->new(resolver => $resolver, instance_manager => $manager);
my $identity_changed = $inventory->persistence_status('ormfixture');
ok(!$identity_changed->{success} && $identity_changed->{error} eq 'account_unavailable',
    'a changed account identity invalidates the response');

done_testing();
