use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP ();
use lib 'src';
use Orm::Broker::FleetInventory;
use Orm::Broker::Protocol qw(parse_request);

# This exercises the real in-memory page state machine on both Windows and
# Linux. The inventory and protected-directory check are synthetic so that
# filesystem ownership rules remain covered by fleet-maintenance.t on Linux.
{
    package Local::ReplayInventory;
    our @ISA = ('Orm::Broker::FleetInventory');
    our $TRUSTED = 1;
    sub _maintenance_inventory {
        my ($self) = @_;
        return ([map { sprintf('missing%02d', $_) } 1 .. ($self->{fixture_names} // 34)],
            0, ['synthetic-root']);
    }
    sub _maintenance_inventory_unchanged { return $TRUSTED }
}

my $root = tempdir(CLEANUP => 1);
my $wire_id = 'a' x 32;
my $wire = sub {
    my ($cursor) = @_;
    return '{"after_scanned":' . $cursor . ',"job_id":"' . $wire_id
        . '","operation":"fleet.maintenance.next","version":1}' . "\n";
};
is(parse_request($wire->('10000'))->{after_scanned}, 10000,
    'protocol accepts the maximum canonical cursor');
ok(!parse_request($wire->('10001')), 'protocol rejects cursor above the inventory cap');
ok(!parse_request($wire->('01')), 'protocol rejects leading-zero cursor');
ok(!parse_request('{"job_id":"' . $wire_id
    . '","operation":"fleet.maintenance.next","version":1}' . "\n"),
    'protocol rejects legacy cursorless Next');
my $clock = 1000;
my $next_id = 1;
my @audit;
my $inventory = Local::ReplayInventory->new(
    instance_root => $root, expected_owner_uid => $<,
    maintenance_clock => sub { $clock },
    maintenance_id => sub { sprintf('%032x', $next_id++) },
    audit => sub { push @audit, [@_]; 1 },
);

my $first = $inventory->maintenance_start();
ok($first->{success}, 'first synthetic page succeeds');
is($first->{scanned}, 16, 'first page has a bounded candidate count');
is_deeply($first->{entries}, [], 'unverified candidates never expose names');
is_deeply($inventory->maintenance_start(), $first,
    'lost Start reply is replayed without advancing');
is(scalar @audit, 1, 'replayed Start does not repeat the audit');
is($inventory->maintenance_next($first->{job_id})->{error}, 'invalid_request',
    'cursorless Next fails closed');
is($inventory->maintenance_next($first->{job_id}, '016')->{error}, 'invalid_request',
    'noncanonical cursor fails closed');
is($inventory->maintenance_next($first->{job_id}, 0)->{error}, 'invalid_request',
    'a first page is retried with Start, not a cursorless-equivalent Next');

my $second = $inventory->maintenance_next($first->{job_id}, 16);
is($second->{scanned}, 32, 'matching cursor advances exactly one page');
is_deeply($inventory->maintenance_next($first->{job_id}, 16), $second,
    'lost Next reply is replayed without advancing');
is($inventory->maintenance_next($first->{job_id}, 0)->{error}, 'invalid_request',
    'older cursor cannot replay a later page');
my $future = $inventory->maintenance_next($first->{job_id}, 33);
is($future->{error}, 'invalid_request', 'future cursor cannot advance');
unlike(JSON::PP->new->encode($future), qr/missing[0-9]/,
    'invalid cursor reply has no candidate names');

my $last = $inventory->maintenance_next($first->{job_id}, 32);
is($last->{scanned}, 34, 'final page processes remaining candidates');
is($last->{remaining}, 0, 'final page reports zero remaining');
is(scalar @audit, 2, 'final coverage is audited once');
is_deeply($inventory->maintenance_next($first->{job_id}, 32), $last,
    'lost final page is replayed exactly');
is(scalar @audit, 2, 'final page replay does not repeat the audit');

my $fresh = $inventory->maintenance_start();
isnt($fresh->{job_id}, $first->{job_id}, 'new Start after completion creates a new job');
my $advanced = $inventory->maintenance_next($fresh->{job_id}, $fresh->{scanned});
is($advanced->{scanned}, 32, 'second job reaches a later page');
my $restarted = $inventory->maintenance_start();
isnt($restarted->{job_id}, $fresh->{job_id},
    'Start after an advanced page starts over instead of skipping rows');
is($restarted->{scanned}, 16, 'restarted job begins at its first page');
is($inventory->maintenance_next($fresh->{job_id}, 16)->{error}, 'job_unavailable',
    'old job cannot advance after restart');

$Local::ReplayInventory::TRUSTED = 0;
is($inventory->maintenance_next($restarted->{job_id}, 0)->{error}, 'inventory_changed',
    'replay checks the protected inventory fingerprint');
$Local::ReplayInventory::TRUSTED = 1;
my $expiry = $inventory->maintenance_start();
$clock += 3601;
is($inventory->maintenance_next($expiry->{job_id}, 0)->{error}, 'job_expired',
    'replay checks expiry before returning cached rows');
$clock = 1000;
my $start_check = $inventory->maintenance_start();
$Local::ReplayInventory::TRUSTED = 0;
is($inventory->maintenance_start()->{error}, 'inventory_changed',
    'replayed Start also checks the protected inventory fingerprint');
$Local::ReplayInventory::TRUSTED = 1;

my $audit_id = 'e' x 32;
my $audit_failed = Local::ReplayInventory->new(
    instance_root => $root, expected_owner_uid => $<,
    maintenance_clock => sub { 1000 }, maintenance_id => sub { $audit_id },
    audit => sub { return $_[3] eq 'started' },
);
$audit_failed->{fixture_names} = 1;
is($audit_failed->maintenance_start()->{error}, 'audit_unavailable',
    'failed final-page audit returns no page');
is($audit_failed->maintenance_next($audit_id, 0)->{error}, 'job_unavailable',
    'failed final-page audit discards its advanced private cursor');

my $single_id = 200;
my @single_audit;
my $single = Local::ReplayInventory->new(
    instance_root => $root, expected_owner_uid => $<,
    maintenance_clock => sub { 1000 },
    maintenance_id => sub { sprintf('%032x', $single_id++) },
    audit => sub { push @single_audit, [@_]; 1 },
);
$single->{fixture_names} = 1;
my $single_first = $single->maintenance_start();
is($single_first->{remaining}, 0, 'single-page scan completes in Start');
my $single_retry = $single->maintenance_start();
isnt($single_retry->{job_id}, $single_first->{job_id},
    'lost completed single-page Start response starts a fresh job');
is($single_retry->{scanned}, 1, 'fresh single-page job starts at the beginning');
is(scalar @single_audit, 4,
    'each completed single-page job records its own start and completion audits');

done_testing();
