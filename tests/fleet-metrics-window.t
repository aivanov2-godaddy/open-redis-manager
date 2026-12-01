use strict;
use warnings;
use Test::More;
use lib 'src';
use Orm::Broker::InstanceManager;

{
    package Local::WindowManager;
    our @ISA = ('Orm::Broker::InstanceManager');
    sub _read_manifest { return { backend => 'redis', settings => { memory_mib => 64, maxclients => 100 } }; }
    sub _fleet_systemctl_states { return { map { $_ => 'active' } @{$_[1]} }; }
    sub _read_security_metrics_snapshot { return undef; }
    sub _read_metrics_snapshot { return $_[0]->{samples}->{$_[1]->{name}}; }
}
my $now = time;
my %samples = map {
    $_->[0] => { sampled_at => $now - $_->[1], memory_used_bytes => 1, connected_clients => 1,
        keyspace_hits => 0, keyspace_misses => 0 }
} (['one',100], ['two',500], ['three',901]);
my $manager = bless { samples => \%samples }, 'Local::WindowManager';
my @accounts = map { { name => $_, uid => 1000, gid => 1000 } } qw(one two three);
my $summary = $manager->fleet_summary(\@accounts);
is($summary->{metrics}->{fresh_accounts}, 2, 'exclude stale sample from fresh account count');
is($summary->{metrics}->{oldest_sampled_at}, $now - 500, 'select oldest fresh sample, not the stale sample');
is($summary->{metrics}->{latest_sampled_at}, $now - 100, 'select newest fresh sample');
my $empty = $manager->fleet_summary([]);
is($empty->{metrics}->{oldest_sampled_at}, 0, 'use zero for no fresh samples');
is($empty->{metrics}->{latest_sampled_at}, 0, 'use zero newest timestamp for no fresh samples');
done_testing();
