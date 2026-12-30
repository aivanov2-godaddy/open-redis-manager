#!/usr/bin/perl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use JSON::PP ();
use Orm::Broker::FleetBackupJobStore;
use Orm::Broker::FleetBackupStepWorker;
use Orm::Broker::FleetBackupNameWorker;

exit 2 if @ARGV;
my $store = Orm::Broker::FleetBackupJobStore->new();
my $worker = Orm::Broker::FleetBackupNameWorker->new(
    store => $store,
);
my $step = Orm::Broker::FleetBackupStepWorker->new(store => $store, names => $worker);
my $result = $step->run_stage('names');
print JSON::PP->new->canonical(1)->encode($result), "\n";
exit($result->{success} ? 0 : 1);
