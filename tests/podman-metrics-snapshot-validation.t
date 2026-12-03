use strict;
use warnings;
use Test::More;
use lib 'src';
use Orm::Broker::PodmanMetricsCollector;
use JSON::PP ();

my $sampled_at = 1_800_000_000;
my $snapshot = {
    backend_counts => { redis => 1, valkey => 0 },
    counter_window => {
        auth_available => JSON::PP::false,
        max_auth_failures_delta => 0,
        max_evictions_delta => 0,
        max_operations_per_second => 0,
        process_count => 0,
        reason => 'identity_missing',
        sampled_at => $sampled_at,
        status => 'unknown',
        window_seconds => 0,
        window_start_at => 0,
    },
    discovered_count => 1,
    metrics => {
        connected_clients => 0,
        evicted_keys => 0,
        keyspace_hits => 0,
        keyspace_misses => 0,
        memory_used_bytes => 0,
        total_commands_processed => 0,
    },
    partial => JSON::PP::false,
    reachable_count => 1,
    sampled_at => $sampled_at,
    sampled_backend_counts => { redis => 1, valkey => 0 },
    sampled_count => 1,
    scan_complete => JSON::PP::true,
    skipped_count => 0,
    success => JSON::PP::true,
    unmeasured_count => 0,
    unverified_account_count => 0,
    version => 2,
};

ok(Orm::Broker::PodmanMetricsCollector::_valid_snapshot($snapshot),
    'accept a complete snapshot with an explicitly unknown counter window');

my $overbound_sample_count = {
    %{$snapshot},
    backend_counts => { redis => 257, valkey => 0 },
    discovered_count => 257,
    reachable_count => 257,
    sampled_backend_counts => { redis => 257, valkey => 0 },
    sampled_count => 257,
};
ok(!Orm::Broker::PodmanMetricsCollector::_valid_snapshot($overbound_sample_count),
    'reject a complete snapshot claiming more probes than one collector run can perform');
my $maximum_sample_count = {
    %{$snapshot},
    backend_counts => { redis => 256, valkey => 0 },
    discovered_count => 256,
    reachable_count => 256,
    sampled_backend_counts => { redis => 256, valkey => 0 },
    sampled_count => 256,
};
ok(Orm::Broker::PodmanMetricsCollector::_valid_snapshot($maximum_sample_count),
    'accept the collector maximum of 256 sampled containers');

my $overbound_unverified_accounts = {
    %{$snapshot},
    partial => JSON::PP::true,
    scan_complete => JSON::PP::false,
    unverified_account_count => 10_001,
    counter_window => {
        %{$snapshot->{counter_window}},
        reason => 'incomplete_scan',
    },
};
ok(!Orm::Broker::PodmanMetricsCollector::_valid_snapshot($overbound_unverified_accounts),
    'reject a partial snapshot claiming more unverified accounts than the bounded account scan');
my $maximum_unverified_accounts = {
    %{$overbound_unverified_accounts},
    unverified_account_count => 10_000,
};
ok(Orm::Broker::PodmanMetricsCollector::_valid_snapshot($maximum_unverified_accounts),
    'accept the collector maximum of 10,000 unverified accounts');

my $measured = {
    %{$snapshot},
    counter_window => {
        auth_available => JSON::PP::true,
        max_auth_failures_delta => 1,
        max_evictions_delta => 2,
        max_operations_per_second => 3,
        process_count => 1,
        reason => 'matched_process_set',
        sampled_at => $sampled_at,
        status => 'measured',
        window_seconds => 60,
        window_start_at => $sampled_at - 60,
    },
};
ok(Orm::Broker::PodmanMetricsCollector::_valid_snapshot($measured),
    'accept a continuity-matched counter window when scan coverage is complete');

my $too_many_processes = {
    %{$measured},
    counter_window => { %{$measured->{counter_window}}, process_count => 2 },
};
ok(!Orm::Broker::PodmanMetricsCollector::_valid_snapshot($too_many_processes),
    'reject a measured window claiming more processes than reached containers');
my $two_processes = {
    %{$measured},
    backend_counts => { redis => 2, valkey => 0 },
    discovered_count => 2,
    reachable_count => 2,
    sampled_backend_counts => { redis => 2, valkey => 0 },
    sampled_count => 2,
    counter_window => { %{$measured->{counter_window}}, process_count => 2 },
};
ok(Orm::Broker::PodmanMetricsCollector::_valid_snapshot($two_processes),
    'accept a measured window matching two reached containers');
my $too_few_processes = {
    %{$two_processes},
    counter_window => { %{$two_processes->{counter_window}}, process_count => 1 },
};
ok(!Orm::Broker::PodmanMetricsCollector::_valid_snapshot($too_few_processes),
    'reject a measured window omitting a reached container');
my $maximum_measured = {
    %{$maximum_sample_count},
    counter_window => { %{$measured->{counter_window}}, process_count => 256 },
};
ok(Orm::Broker::PodmanMetricsCollector::_valid_snapshot($maximum_measured),
    'accept a measured window matching the 256-process probe limit');

my $incomplete = {
    %{$snapshot},
    backend_counts => { redis => 2, valkey => 0 },
    discovered_count => 2,
    partial => JSON::PP::true,
    scan_complete => JSON::PP::false,
    skipped_count => 1,
    unverified_account_count => 1,
    counter_window => {
        %{$snapshot->{counter_window}},
        reason => 'incomplete_scan',
    },
};
ok(Orm::Broker::PodmanMetricsCollector::_valid_snapshot($incomplete),
    'accept a partial scan only when it has an unknown counter window and consistent coverage flags');

my $empty_partial = {
    %{$snapshot},
    partial => JSON::PP::true,
    scan_complete => JSON::PP::false,
    counter_window => {
        %{$snapshot->{counter_window}},
        reason => 'incomplete_scan',
    },
};
ok(Orm::Broker::PodmanMetricsCollector::_valid_snapshot($empty_partial),
    'accept an incomplete scan with no skipped counts when its counter window remains unknown');

my $mismarked_partial = {%{$snapshot}, scan_complete => JSON::PP::false};
ok(!Orm::Broker::PodmanMetricsCollector::_valid_snapshot($mismarked_partial),
    'reject a partial scan whose summary incorrectly claims complete coverage');

my $partial_with_measured_window = {
    %{$incomplete},
    counter_window => $measured->{counter_window},
};
ok(!Orm::Broker::PodmanMetricsCollector::_valid_snapshot($partial_with_measured_window),
    'reject a measured counter window when the snapshot has partial scan coverage');

my $empty_partial_with_measured_window = {
    %{$empty_partial},
    counter_window => $measured->{counter_window},
};
ok(!Orm::Broker::PodmanMetricsCollector::_valid_snapshot($empty_partial_with_measured_window),
    'reject a measured counter window when scan completeness is false even with no skipped counts');

my $complete_with_unverified_accounts = {
    %{$snapshot},
    unverified_account_count => 1,
};
ok(!Orm::Broker::PodmanMetricsCollector::_valid_snapshot($complete_with_unverified_accounts),
    'reject a complete scan summary with unverified accounts');

done_testing();
