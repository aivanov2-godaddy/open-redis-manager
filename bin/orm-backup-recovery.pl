#!/usr/bin/perl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../src", "$FindBin::Bin/../lib";
use JSON::PP ();
use Orm::Broker::AccountResolver;
use Orm::Broker::BackupRecovery;
use Orm::Broker::InstanceManager;

local %ENV = (PATH => '/usr/bin:/bin', HOME => '/root', LANG => 'C', LC_ALL => 'C');
my $response;
if ($^O ne 'linux' || $> != 0) {
    $response = { success => JSON::PP::false, error => 'root_required', version => 1 };
} else {
    my $resolver = Orm::Broker::AccountResolver->new();
    my $manager = Orm::Broker::InstanceManager->new(resolver => $resolver);
    my $recovery = Orm::Broker::BackupRecovery->new(manager => $manager, resolver => $resolver);
    my ($mode, $username, $action, $digest) = @ARGV;
    if (@ARGV == 2 && $mode eq '--preview') {
        $response = $recovery->preview($username);
    } elsif (@ARGV == 4 && $mode eq '--apply') {
        $response = $recovery->apply($username, $action, $digest);
    } else {
        $response = { success => JSON::PP::false, error => 'invalid_request', version => 1 };
    }
}
print JSON::PP->new->canonical->encode($response), "\n";
exit($response->{success} ? 0 : 1);
