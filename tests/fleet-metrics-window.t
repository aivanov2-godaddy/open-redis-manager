use strict;
use warnings;
use Test::More;
use lib 'src';
use Orm::Broker::InstanceManager;
use Orm::Broker::FleetInventory;

{
    package Local::WindowManager;
    our @ISA = ('Orm::Broker::InstanceManager');
    sub _read_manifest { return { backend => 'redis', settings => { memory_mib => 64, maxclients => 100 } }; }
    sub _fleet_systemctl_states { return { map { $_ => 'active' } @{$_[1]} }; }
    sub _read_security_metrics_snapshot { return $_[0]->{security}->{$_[1]->{name}}; }
    sub _read_metrics_snapshot { return $_[0]->{samples}->{$_[1]->{name}}; }
}
{
    package Local::WindowInventory;
    our @ISA = ('Orm::Broker::FleetInventory');
    sub _verified_accounts { return ($_[0]->{accounts}, undef, 0); }
}
my $now = time;
my %samples = map {
    $_->[0] => { sampled_at => $now - $_->[1], memory_used_bytes => 1, connected_clients => 1,
        keyspace_hits => 0, keyspace_misses => 0 }
} (['one',100], ['two',500], ['three',901]);
my $manager = bless { samples => \%samples }, 'Local::WindowManager';
$manager->{security} = {
    map { $_->[0] => { available => 1, auth_available => 1, sampled_at => $now - $_->[1],
        window_seconds => 60, window_start_at => $now - $_->[1] - 60,
        auth_window_seconds => 60, auth_window_start_at => $now - $_->[1] - 60,
        total_commands_processed_delta => 60, evicted_keys_delta => 1, auth_failures_delta => 1 } }
        (['one',100], ['two',500], ['three',901])
};
my @accounts = map { { name => $_, uid => 1000, gid => 1000 } } qw(one two three);
my $summary = $manager->fleet_summary(\@accounts);
is($summary->{metrics}->{fresh_accounts}, 2, 'exclude stale sample from fresh account count');
is($summary->{metrics}->{oldest_sampled_at}, $now - 500, 'select oldest fresh sample, not the stale sample');
is($summary->{metrics}->{latest_sampled_at}, $now - 100, 'select newest fresh sample');
is($summary->{metrics}->{rate_window_earliest_end_at}, $now - 901, 'select oldest rate endpoint');
is($summary->{metrics}->{auth_rate_window_earliest_end_at}, $now - 901, 'select oldest authentication endpoint');
is($summary->{backend_metrics}->{redis}->{rate_window_earliest_end_at}, $now - 901, 'select oldest backend endpoint');
my $empty = $manager->fleet_summary([]);
is($empty->{metrics}->{oldest_sampled_at}, 0, 'use zero for no fresh samples');
is($empty->{metrics}->{latest_sampled_at}, 0, 'use zero newest timestamp for no fresh samples');
is($empty->{metrics}->{rate_window_earliest_end_at}, 0, 'use zero endpoint when no rate windows exist');
my @resolved = map { { account => $_ } } @accounts;
my $inventory = bless { instance_manager => $manager, accounts => \@resolved, clock => sub { $now } }, 'Local::WindowInventory';
my $v1 = $inventory->summary(0, 0);
my $v2 = $inventory->summary(1, 0);
my $v3 = $inventory->summary(1, 1);
ok(!exists($v1->{metrics}->{oldest_sampled_at}) && !exists($v1->{metrics}->{rate_window_earliest_end_at})
    && !exists($v1->{backend_metrics}->{redis}->{rate_window_earliest_end_at}), 'v1 preserves legacy shape');
ok(exists($v2->{metrics}->{oldest_sampled_at}) && !exists($v2->{metrics}->{rate_window_earliest_end_at})
    && !exists($v2->{backend_metrics}->{redis}->{auth_rate_window_earliest_end_at}), 'v2 preserves its shape');
is($v3->{metrics}->{rate_window_earliest_end_at}, $now - 901, 'v3 includes fleet oldest endpoint');
is($v3->{backend_metrics}->{redis}->{auth_rate_window_earliest_end_at}, $now - 901, 'v3 includes backend oldest endpoint');
done_testing();
