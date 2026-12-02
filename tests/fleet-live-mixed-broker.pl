use strict;
use warnings;
use Orm::Broker::InstanceManager;
use Orm::Broker::Server;

# Only the disposable mount-namespace fixture invokes this test broker.
# Its synthetic reads exercise real summary aggregation and the real wire server.
my $now = time;
{
    no warnings 'redefine';
    *Orm::Broker::InstanceManager::_read_manifest = sub {
        my ($self, $account) = @_;
        return undef if $account->{name} ne 'ormfixture1' && $account->{name} ne 'ormfixture2';
        return { backend => 'redis', settings => { memory_mib => 64, maxclients => 100 } };
    };
    *Orm::Broker::InstanceManager::_read_metrics_snapshot = sub {
        my ($self, $account) = @_;
        return { sampled_at => $now - ($account->{name} eq 'ormfixture1' ? 120 : 60),
            memory_used_bytes => 60 * 1024 * 1024, connected_clients => 90,
            keyspace_hits => 30, keyspace_misses => 70 };
    };
    *Orm::Broker::InstanceManager::_read_security_metrics_snapshot = sub {
        my ($self, $account) = @_;
        my $end = $now - ($account->{name} eq 'ormfixture1' ? 120 : 60);
        return { available => 1, auth_available => 1, sampled_at => $end,
            window_seconds => 60, window_start_at => $end - 60,
            auth_window_seconds => 60, auth_window_start_at => $end - 60,
            total_commands_processed_delta => 60, evicted_keys_delta => 1, auth_failures_delta => 1 };
    };
    *Orm::Broker::InstanceManager::_fleet_systemctl_states = sub { return { map { $_ => 'active' } @{$_[1]} }; };
    Orm::Broker::Server->run(
        maintenance_lock_path => $ENV{ORM_FIXTURE_MAINTENANCE_LOCK},
        maintenance_marker_path => $ENV{ORM_FIXTURE_MAINTENANCE_MARKER},
    );
}
