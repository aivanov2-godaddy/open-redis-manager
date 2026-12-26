use strict;
use warnings;
use Test::More;
use JSON::PP ();
use lib 'src';
use Orm::Broker::MaintenanceDenialAudit;
use Orm::Broker::Handler;
use Orm::Broker::Protocol qw(parse_request);

{ package Local::AuditSocket;
  sub new { bless { frames => [], fail => 0 }, shift }
  sub send_request {
      my ($self, $frame) = @_;
      push @{$self->{frames}}, $frame;
      return !$self->{fail};
  }
}
{ package Local::NoParentAudit;
  sub audit_denial { die 'parent called FleetInventory audit_denial' }
}

is(Orm::Broker::Handler->handle_frame(
    "{\"operation\":\"fleet.maintenance.start\",\"version\":1}\n",
    1001, undef, undef, bless({}, 'Local::NoParentAudit')),
    Orm::Broker::Protocol::encode_response({
        error => 'not_authorized', success => JSON::PP::false, version => 1,
    }), 'non-root handler fallback returns fixed denial without synchronous inventory audit');

my $budget = Orm::Broker::MaintenanceDenialAudit->new();
my $worker = Local::AuditSocket->new();
is($budget->queue(undef, 1001, 'D', 100, 0), 0,
    'unavailable worker cannot change a denial');
$worker->{dead} = 1;
is($budget->queue($worker, 1001, 'D', 100, 0), 0,
    'dead worker is skipped');
$worker->{dead} = 0;
is($budget->queue($worker, 1001, 'D', 100, 0), 1,
    'first denial is queued');
is_deeply($worker->{frames}, ["D:1001\n"],
    'only fixed kind and trusted UID cross private IPC');
ok(!parse_request($worker->{frames}->[0]),
    'private command is not a public protocol request');
is($budget->queue($worker, 1002, 'R', 101, 0), 0,
    'global five-second spacing coalesces floods');
is($budget->queue($worker, 1002, 'R', 105, 1), 0,
    'single in-flight slot prevents a second command');
is($budget->queue($worker, 1001, 'R', 105, 0), 0,
    'same UID has one attempt per minute across kinds');
is($budget->queue($worker, 1002, 'R', 105, 0), 1,
    'a different UID can use the next global slot');
is($worker->{frames}->[1], "R:1002\n", 'rate-limited kind stays fixed');
for my $invalid (qw(Z maintenance.scan)) {
    is($budget->queue($worker, 1003, $invalid, 110, 0), 0,
        'invalid audit kind rejected');
}
is($budget->queue($worker, '1003:evil', 'D', 110, 0), 0,
    'client-controlled UID text cannot enter private IPC');
is($budget->queue($worker, 4294967296, 'D', 110, 0), 0,
    'out-of-range kernel UID is rejected');
is($budget->queue($worker, 1003, 'D', 110, 0), 1,
    'valid UID reaches next global slot');

$budget->cooldown(110);
is($budget->queue($worker, 1004, 'D', 169, 0), 0,
    'timeout cooldown suppresses new attempts');
is($budget->queue($worker, 1004, 'D', 170, 0), 1,
    'audit may resume after cooldown');

my $failed = Orm::Broker::MaintenanceDenialAudit->new();
$worker->{fail} = 1;
is($failed->queue($worker, 2001, 'D', 200, 0), -1,
    'private write failure is reported for worker retirement');
$worker->{fail} = 0;
is($failed->queue($worker, 2001, 'D', 205, 0), 0,
    'a failed write still consumes the UID attempt budget');
is($failed->queue($worker, 2002, 'D', 205, 0), 1,
    'failed write does not disable later UIDs');

my $priority = Orm::Broker::MaintenanceDenialAudit->new();
my $priority_worker = Local::AuditSocket->new();
is($priority->queue($priority_worker, 4101, 'D', 100, 0), 1,
    'non-root audit initially uses the only IPC slot');
ok($priority->reserve_root(101), 'root rate-limit audit reserves one fixed slot');
is($priority->queue_root($priority_worker, 101, 1), 0,
    'root audit cannot overtake the in-flight command on the socket');
is($priority->queue($priority_worker, 4102, 'D', 105, 0), 0,
    'non-root flood cannot consume a reserved root global slot');
is($priority->queue_root($priority_worker, 105, 0), 1,
    'root audit dispatches after prior reply and global cooldown');
is_deeply($priority_worker->{frames}, ["D:4101\n", "R:0\n"],
    'root priority does not mix commands or UIDs');
ok(!$priority->root_pending(105), 'successful root dispatch clears the pending slot');
ok(!$priority->reserve_root(110), 'root flood cannot reserve a second UID attempt');
is($priority->queue($priority_worker, 4102, 'D', 110, 0), 1,
    'non-root audits resume when root reservation clears');
my $expired = Orm::Broker::MaintenanceDenialAudit->new();
ok($expired->reserve_root(10), 'root reservation can survive a missing worker');
ok($expired->root_pending(82),
    'root reservation survives a stalled worker and sixty-second restart cooldown');
is($expired->queue_root($priority_worker, 82, 0), 1,
    'restarted worker takes the preserved root reservation first');
ok(!$expired->root_pending(82), 'replayed root reservation is consumed once');
my $stale = Orm::Broker::MaintenanceDenialAudit->new();
ok($stale->reserve_root(10), 'another root reservation can wait without a worker');
ok(!$stale->root_pending(130), 'unserviced root reservation expires after two minutes');
is($stale->queue($priority_worker, 4201, 'D', 130, 0), 1,
    'expired root reservation does not block non-root indefinitely');

my $flood = Orm::Broker::MaintenanceDenialAudit->new();
my $accepted = 0;
for my $second (0 .. 59) {
    $accepted += $flood->queue($worker, 3000 + $second, 'D', 1000 + $second, 0) == 1;
}
is($accepted, 12, 'sixty distinct UIDs yield at most twelve audit attempts');
cmp_ok(scalar(keys %{$flood->{next_uid}}), '<=', 12,
    'UID budget map stays bounded under a distinct-UID flood');

done_testing();
