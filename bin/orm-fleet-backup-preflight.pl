#!/usr/bin/perl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use JSON::PP ();
use Orm::Broker::AccountResolver;
use Orm::Broker::FleetBackupJobStore;
use Orm::Broker::FleetBackupStepWorker;
use Orm::Broker::FleetBackupPreflightWorker;
use Orm::Broker::InstanceManager;
use Orm::Broker::ProviderPolicy;

exit 2 if @ARGV || $^O ne 'linux' || $> != 0;
my $resolver = Orm::Broker::AccountResolver->new();
my $policy = Orm::Broker::ProviderPolicy->new();
my $store = Orm::Broker::FleetBackupJobStore->new();
my $worker = Orm::Broker::FleetBackupPreflightWorker->new(
    store => $store,
    resolver => $resolver,
    manager => Orm::Broker::InstanceManager->new(
        resolver => $resolver, provider_policy => $policy,
    ),
    provider_policy => $policy,
);
my $step = Orm::Broker::FleetBackupStepWorker->new(store => $store, preflight => $worker);
my $result = $step->run_stage('preflight');
print JSON::PP->new->canonical(1)->encode($result), "\n";
exit($result->{success} ? 0 : 1);
