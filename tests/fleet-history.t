use strict;
use warnings;
use Test::More;
use JSON::PP ();
use lib 'src';
use Orm::Broker::FleetInventory;
use Orm::Broker::Handler;
use Orm::Broker::Protocol qw(parse_request encode_response);

{
    package Local::HistoryManager;
    sub new { return bless { histories => {}, calls => [] }, $_[0]; }
    sub fleet_metrics_history {
        my ($self, $account) = @_;
        push @{$self->{calls}}, $account->{name};
        return $self->{histories}->{$account->{name}};
    }
    sub metrics { die 'fleet history must not probe live metrics'; }
}
{
    package Local::HistoryInventory;
    our @ISA = ('Orm::Broker::FleetInventory');
    sub _verified_accounts {
        my ($self, $max_accounts, $max_checks) = @_;
        $self->{caps} = [$max_accounts, $max_checks];
        return ($self->{accounts}, undef, $self->{unverified}, $self->{unscanned});
    }
}

my $now = 1_800_000_300;
my $hour = int($now / 3600) * 3600;
my $first = $hour - 23 * 3600;
my $manager = Local::HistoryManager->new();
my $inventory = Local::HistoryInventory->new(instance_manager => $manager, clock => sub { $now });
$inventory->{accounts} = [map { { account => { name => $_ }, username => $_ } } qw(acct01 acct02 acct03)];
$inventory->{unverified} = 2;
$inventory->{unscanned} = 5;
$manager->{histories} = {
    acct01 => [
        { sampled_at => $first, memory_used_bytes => 10, connected_clients => 1 },
        { sampled_at => $hour + 100, memory_used_bytes => 20, connected_clients => 2 },
    ],
    acct02 => [
        { sampled_at => $hour + 200, memory_used_bytes => 30, connected_clients => 3 },
    ],
    acct03 => [
        { sampled_at => $hour + 301, memory_used_bytes => 40, connected_clients => 4 },
    ],
};

my $frame = "{\"operation\":\"fleet.history\",\"range\":\"24h\",\"version\":1}\n";
is(parse_request($frame)->{operation}, 'fleet.history', 'parse the fixed fleet history request');
ok(!parse_request("{\"operation\":\"fleet.history\",\"range\":\"30d\",\"version\":1}\n")
    && !parse_request("{\"operation\":\"fleet.history\",\"range\":\"24h\",\"username\":\"acct01\",\"version\":1}\n"),
    'reject unsupported ranges and caller-selected accounts');
my $denied = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $frame, 10001, undef, undef, $inventory));
is($denied->{error}, 'not_authorized', 'deny non-root fleet history reads');
is(scalar @{$manager->{calls}}, 0, 'denial never touches an account history');

my $response = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $frame, 0, undef, undef, $inventory));
ok($response->{success}, 'root can read the fleet history aggregate');
is_deeply($inventory->{caps}, [64, 256], 'bound identity checks and protected history reads');
is_deeply($manager->{calls}, [qw(acct01 acct02 acct03)], 'read only verified account histories');
is(scalar @{$response->{buckets}}, 24, 'return exactly 24 UTC hourly buckets');
is($response->{buckets}->[0]->{bucket_start_at}, $first, 'begin at the fixed UTC hour boundary');
is($response->{buckets}->[-1]->{bucket_start_at}, $hour, 'include the current UTC hour');
is_deeply([@{$response->{buckets}->[0]}{qw(memory_used_bytes connected_clients measured_count missing_count coverage)}],
    [10, 1, 1, 2, 'partial'], 'mark a partially measured hour without claiming a fleet total');
is_deeply([@{$response->{buckets}->[1]}{qw(memory_used_bytes connected_clients measured_count missing_count coverage)}],
    [undef, undef, 0, 3, 'unavailable'], 'represent a gap with null totals');
is_deeply([@{$response->{buckets}->[-1]}{qw(memory_used_bytes connected_clients measured_count missing_count sampled_at coverage)}],
    [50, 5, 2, 1, $hour + 200, 'partial'], 'sum validated hourly samples and retain the latest sample time');
is_deeply([@{$response}{qw(scanned_count unscanned_count unverified_count coverage partial source)}],
    [3, 5, 2, 'partial', JSON::PP::true, 'orm_managed_direct'],
    'expose scanned, unscanned, and unverified coverage');
my $wire = encode_response($response);
ok(defined($wire) && length($wire) < 262144 && $wire !~ /acct0[123]/,
    'keep the response bounded and free of account identifiers');

my @complete = map {
    { sampled_at => $hour - (167 - $_) * 3600 + 1, memory_used_bytes => 5, connected_clients => 0 }
} 0 .. 167;
$inventory->{accounts} = [{ account => { name => 'acct01' }, username => 'acct01' }];
$inventory->{unverified} = 0;
$inventory->{unscanned} = 0;
$manager->{histories} = { acct01 => \@complete };
my $week = $inventory->history('7d');
is(scalar @{$week->{buckets}}, 168, 'return exactly 168 weekly buckets');
is($week->{coverage}, 'complete', 'report full coverage only when every hour is measured');
ok(!$week->{partial} && $week->{buckets}->[0]->{memory_used_bytes} == 5
    && $week->{buckets}->[-1]->{connected_clients} == 0,
    'preserve valid zero usage and full coverage');

ok(!Orm::Broker::FleetInventory::_valid_history_series([
    { sampled_at => $now + 301, memory_used_bytes => 1, connected_clients => 1 }
], $now), 'reject a future-dated history');
ok(!Orm::Broker::FleetInventory::_valid_history_series([
    { sampled_at => $hour + 1, memory_used_bytes => 1, connected_clients => 1 },
    { sampled_at => $hour + 2, memory_used_bytes => 1, connected_clients => 1 },
], $now), 'reject duplicate hourly samples');
ok(!Orm::Broker::FleetInventory::_valid_history_series([
    map { { sampled_at => $_ * 3600, memory_used_bytes => 1, connected_clients => 1 } } 0 .. 2160
], $now), 'reject an oversized retained history');

done_testing();
