use strict;
use warnings;
use Test::More;
use Errno qw(EIO);
use File::Spec;
use FindBin;
use lib "$FindBin::Bin/../src";
use Orm::Broker::FleetBackupJobStore;

my $id = 'a' x 32;
my $digest = 'b' x 64;
my @names = qw(alpha bravo);
my $eligible = {
    name => 'alpha', classification => 'eligible', reason => 'none',
    uid => 1001, gid => 1001, dev => 8, ino => 42, backend => 'valkey',
    manifest_sha256 => $digest, retention => 2, effective_retention => 3,
};
my $skipped = {
    name => 'bravo', classification => 'skipped', reason => 'stopped',
    uid => undef, gid => undef, dev => undef, ino => undef, backend => undef,
    manifest_sha256 => undef, retention => undef, effective_retention => undef,
};
my $valid_names = \&Orm::Broker::FleetBackupJobStore::_valid_names;
my $valid_inventory = \&Orm::Broker::FleetBackupJobStore::_valid_inventory;
my $valid_record = \&Orm::Broker::FleetBackupJobStore::_valid_record;
ok(Orm::Broker::FleetBackupJobStore->supports_idempotent_submit,
    'broker can detect replay-safe store before a mutating submit');

ok($valid_names->(\@names), 'ordered safe account names accepted');
ok(!$valid_names->([qw(bravo alpha)]), 'unsorted names rejected');
ok(!$valid_names->([qw(alpha alpha)]), 'duplicate names rejected');
ok(!$valid_names->(['../root']), 'unsafe name rejected');
ok(!$valid_names->([('x') x 10_001]), 'name count cap enforced');
ok($valid_inventory->([$eligible, $skipped], \@names), 'bounded typed inventory accepted');
ok(!$valid_inventory->([$skipped, $eligible], \@names), 'inventory name order must match seal');
ok(!$valid_inventory->([{ %$eligible, uid => '1001x' }, $skipped], \@names), 'malformed identity rejected');
ok(!$valid_inventory->([{ %$eligible, uid => 0 }, $skipped], \@names), 'root identity rejected');
ok(!$valid_inventory->([{ %$eligible, dev => '18446744073709551616' }, $skipped], \@names), 'device above unsigned 64-bit bound rejected');
ok(!$valid_inventory->([{ %$eligible, ino => '18446744073709551616' }, $skipped], \@names), 'inode above unsigned 64-bit bound rejected');
ok($valid_inventory->([{ %$eligible, ino => '18446744073709551615' }, $skipped], \@names), 'maximum unsigned 64-bit inode accepted');
ok(!$valid_inventory->([{ %$eligible, retention => 1 }, $skipped], \@names), 'package retention below supported bound rejected');
ok(!$valid_inventory->([{ %$eligible, effective_retention => 0 }, $skipped], \@names), 'effective retention below supported bound rejected');
ok(Orm::Broker::FleetBackupJobStore::_valid_inventory_prefix([$eligible], \@names), 'typed first-row progress accepted');
ok(!Orm::Broker::FleetBackupJobStore::_valid_inventory_prefix([$skipped], \@names), 'progress must match sealed name order');
ok(!$valid_inventory->([{ %$eligible, backend => 'podman' }, $skipped], \@names), 'Podman excluded');
ok(!$valid_inventory->([{ %$eligible, password => 'secret' }, $skipped], \@names), 'unknown metadata rejected');
ok(!$valid_inventory->([$eligible, { %$skipped, uid => 1002 }], \@names), 'skipped row cannot carry identity');
ok(!$valid_inventory->([$eligible, { %$skipped, reason => 'metadata_unsafe' }], \@names), 'unsafe metadata cannot be called skipped');

my $counts = { map { $_ => 0 } qw(discovered eligible skipped unknown pending completed failed in_progress malformed cap_exceeded) };
my $queued = { schema => 'orm-fleet-backup-job-v1', id => $id, state => 'queued',
    created => 1, updated => 1, names_sha256 => undef, inventory_sha256 => undef,
    outcomes_sha256 => undef,
    counts => $counts };
ok($valid_record->($queued), 'minimal queued record accepted');
my $replay_queued = { %$queued, schema => 'orm-fleet-backup-job-v2',
    request_id => 'c' x 32, issued_at => 1 };
ok($valid_record->($replay_queued), 'replay-safe queued record accepted');
ok(!$valid_record->({ %$replay_queued, request_id => 'not-opaque' }),
    'malformed replay request ID rejected');
ok(!$valid_record->({ %$replay_queued, issued_at => 2 }),
    'request timestamp after creation rejected');
ok(!$valid_record->({ %$replay_queued, created => 902, updated => 902 }),
    'request timestamp outside creation window rejected');
ok(!$valid_record->({ %$replay_queued, secret => 'no' }),
    'replay-safe schema still rejects extra fields');
ok(!$valid_record->({ %$queued, secret => 'no' }), 'unknown record field rejected');
ok(!$valid_record->({ %$queued, state => 'running' }), 'unsupported state rejected');
ok(!$valid_record->({ %$queued, counts => { %$counts, cap_exceeded => 2 } }), 'bad coverage flag rejected');
ok(!$valid_record->({ %$queued, updated => 0 }), 'clock reversal rejected');
my $ready_counts = { %$counts, discovered => 2, eligible => 1, skipped => 1, pending => 1 };
my $ready = { %$queued, state => 'ready', names_sha256 => $digest,
    inventory_sha256 => $digest, counts => $ready_counts };
ok($valid_record->($ready), 'reconciled ready coverage accepted');
ok(!$valid_record->({ %$ready, counts => { %$ready_counts, pending => 0 } }), 'unreconciled pending count rejected');
ok(!$valid_record->({ %$ready, counts => { %$ready_counts, discovered => 3 } }), 'unreconciled discovery rejected');

SKIP: {
    skip 'root Linux filesystem checks run in the isolated Linux fixture', 19
        if $^O ne 'linux' || $> != 0;
    require File::Temp;
    my $base = File::Temp::tempdir('orm-fleet-store-XXXXXXXX', DIR => '/root', CLEANUP => 1);
    my $store = Orm::Broker::FleetBackupJobStore->new(directory => File::Spec->catdir($base, 'jobs'));
    my ($created, $state) = $store->create_job();
    is($state, 'valid', 'root creates a durable job');
    ok(defined($created) && $created->{id} =~ /\A[a-f0-9]{32}\z/, 'job ID is random opaque hex');
    my $job_id = $created->{id};
    my (undef, $active_state) = $store->create_job();
    is($active_state, 'active', 'second active job is refused');
    my ($named, $named_state) = $store->seal_names($job_id, \@names, 0);
    is($named_state, 'valid', 'ordered names sealed');
    is($named->{counts}{discovered}, 2, 'sealed count matches names');
    my ($partial, $partial_state) = $store->append_preflight_rows($job_id, [$eligible]);
    is($partial_state, 'valid', 'first bounded preflight unit persisted');
    is($partial->{cursor}, 1, 'preflight cursor advances after synced unit');
    my ($second, $second_state) = $store->append_preflight_rows($job_id, [$skipped]);
    is($second_state, 'valid', 'second bounded unit persists after restart-sized boundary');
    my ($inventoried, $inventory_state) = $store->seal_inventory($job_id, [$eligible, $skipped]);
    is($inventory_state, 'valid', 'verified inventory sealed');
    is($inventoried->{counts}{pending}, 1, 'eligible account remains pending');
    my ($read, $read_state) = $store->read_job($job_id);
    is($read_state, 'valid', 'job and both seals revalidated on read');
    is($read->{state}, 'ready', 'job ready only after inventory seal');
    my ($sealed, $sealed_state) = $store->read_seals($job_id);
    is($sealed_state, 'valid', 'worker can read validated seals');
    is($sealed->{rows}[0]{name}, 'alpha', 'sealed row retains verified identity order');
    my $next_entry = \&Orm::Broker::FleetBackupJobStore::_next_directory_entry;
    {
        no warnings 'redefine';
        local *Orm::Broker::FleetBackupJobStore::_next_directory_entry = sub {
            my ($self, $dir) = @_;
            my $name = $next_entry->($self, $dir);
            if (defined($name) && $name ne '.' && $name ne '..') {
                $! = EIO;
                return undef;
            }
            return $name;
        };
        my (undef, $read_error_state) = $store->read_job($job_id);
        is($read_error_state, 'unsafe', 'partial directory read blocks audit');
        my $fresh = Orm::Broker::FleetBackupJobStore->new(
            directory => File::Spec->catdir($base, 'fresh-jobs'));
        my (undef, $initial_error_state) = $fresh->create_job();
        is($initial_error_state, 'unsafe', 'partial initial directory read blocks queue creation');
    }
    my $orphan = File::Spec->catfile($base, 'jobs', '.fleet-job-orphan.tmp');
    open(my $file, '>', $orphan) or die $!;
    print {$file} "orphan\n";
    close($file) or die $!;
    my (undef, $orphan_state) = $store->read_job($job_id);
    is($orphan_state, 'unsafe', 'unreferenced temp blocks use');
    unlink($orphan) or die $!;
    my $names_path = File::Spec->catfile($base, 'jobs', "names-$job_id.json");
    chmod(0644, $names_path) or die $!;
    my (undef, $mode_state) = $store->read_job($job_id);
    is($mode_state, 'unsafe', 'unsafe seal mode blocks use');
    chmod(0600, $names_path) or die $!;
    my (undef, $restored_state) = $store->read_job($job_id);
    is($restored_state, 'valid', 'valid state readable after fixture repair');
}

SKIP: {
    skip 'root Linux filesystem checks run in the isolated Linux fixture', 13
        if $^O ne 'linux' || $> != 0;
    require File::Temp;
    my $base = File::Temp::tempdir('orm-fleet-uninstall-XXXXXXXX',
        DIR => '/root', CLEANUP => 1);
    my $store = Orm::Broker::FleetBackupJobStore->new(
        directory => File::Spec->catdir($base, 'jobs'));
    my ($allowed, $state) = $store->uninstall_readiness();
    is($state, 'absent', 'audited absent queue permits uninstall');
    ok($allowed, 'absent queue passes the refusal gate');
    my ($job, $created) = $store->create_job();
    is($created, 'valid', 'fixture creates a queued job');
    (undef, $state) = $store->uninstall_readiness();
    is($state, 'active', 'queued job blocks uninstall');
    my ($unknown, $marked) = $store->mark_inventory_unknown($job->{id}, 0);
    is($marked, 'valid', 'fixture retains a terminal unknown job');
    (undef, $state) = $store->uninstall_readiness();
    is($state, 'unsafe', 'unresolved terminal outcome blocks uninstall');
    my $index_path = File::Spec->catfile($base, 'jobs', 'index.json');
    chmod(0644, $index_path) or die $!;
    (undef, $state) = $store->uninstall_readiness();
    is($state, 'unsafe', 'unverifiable queue blocks uninstall');
    my $finished = Orm::Broker::FleetBackupJobStore->new(
        directory => File::Spec->catdir($base, 'finished'));
    my ($empty, $empty_state) = $finished->create_job();
    is($empty_state, 'valid', 'empty inventory fixture creates a job');
    is(($finished->seal_names($empty->{id}, [], 0))[1], 'valid',
        'empty account list is sealed');
    is(($finished->seal_inventory($empty->{id}, []))[1], 'valid',
        'empty inventory is sealed');
    my ($done, $done_state) = $finished->with_worker_lock(sub {
        my ($worker) = @_;
        return $finished->finish_job($empty->{id}, $worker);
    });
    is($done_state, 'valid', 'empty job reaches terminal state');
    is($done->{state}, 'complete', 'terminal fixture is complete');
    ($allowed, $state) = $finished->uninstall_readiness();
    ok($allowed && $state eq 'ready', 'fully audited terminal queue permits uninstall');
}

done_testing();
