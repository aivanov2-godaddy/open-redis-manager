#!/usr/bin/perl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use JSON::PP ();
use Orm::Broker::AccountResolver;
use Orm::Broker::FleetBackupJobStore;
use Orm::Broker::FleetBackupPreflightWorker;
use Orm::Broker::InstanceManager;
use Orm::Broker::ProviderPolicy;

exit 2 if @ARGV || $^O ne 'linux' || $> != 0;
my $resolver = Orm::Broker::AccountResolver->new();
my $policy = Orm::Broker::ProviderPolicy->new();
my $worker = Orm::Broker::FleetBackupPreflightWorker->new(
    store => Orm::Broker::FleetBackupJobStore->new(),
    resolver => $resolver,
    manager => Orm::Broker::InstanceManager->new(
        resolver => $resolver, provider_policy => $policy,
    ),
    provider_policy => $policy,
);
my $result = $worker->run();
print JSON::PP->new->canonical(1)->encode($result), "\n";
exit($result->{success} ? 0 : 1);
