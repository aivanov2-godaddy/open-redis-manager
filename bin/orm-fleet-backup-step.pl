#!/usr/bin/perl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use JSON::PP ();
use Orm::Broker::AccountResolver;
use Orm::Broker::FleetBackupJobStore;
use Orm::Broker::FleetBackupNameWorker;
use Orm::Broker::FleetBackupPreflightWorker;
use Orm::Broker::FleetBackupStepWorker;
use Orm::Broker::FleetBackupTargetWorker;
use Orm::Broker::InstanceManager;
use Orm::Broker::ProviderPolicy;

exit 2 if @ARGV || $^O ne 'linux' || $> != 0;
my $store = Orm::Broker::FleetBackupJobStore->new();
my $resolver = Orm::Broker::AccountResolver->new();
my $policy = Orm::Broker::ProviderPolicy->new();
my $manager = Orm::Broker::InstanceManager->new(
    resolver => $resolver, provider_policy => $policy,
);
my $worker = Orm::Broker::FleetBackupStepWorker->new(
    store => $store,
    names => Orm::Broker::FleetBackupNameWorker->new(store => $store),
    preflight => Orm::Broker::FleetBackupPreflightWorker->new(
        store => $store, resolver => $resolver, manager => $manager,
        provider_policy => $policy,
    ),
    target => Orm::Broker::FleetBackupTargetWorker->new(
        store => $store, resolver => $resolver, manager => $manager,
    ),
);
my $result = $worker->run();
print JSON::PP->new->canonical(1)->encode($result), "\n";
exit($result->{success} ? 0 : 1);
