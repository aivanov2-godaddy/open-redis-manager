#!/usr/bin/perl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use JSON::PP ();
use Orm::Broker::FleetBackupJobStore;
use Orm::Broker::FleetBackupNameWorker;

exit 2 if @ARGV;
my $worker = Orm::Broker::FleetBackupNameWorker->new(
    store => Orm::Broker::FleetBackupJobStore->new(),
);
my $result = $worker->run();
print JSON::PP->new->canonical(1)->encode($result), "\n";
exit($result->{success} ? 0 : 1);
