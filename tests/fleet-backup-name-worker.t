use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../src";
use File::Spec;
use File::Temp qw(tempdir);
use Errno qw(EIO);
use Orm::Broker::FleetBackupJobStore;
use Orm::Broker::FleetBackupNameWorker;

if ($^O ne 'linux' || $> != 0) {
    plan skip_all => 'requires an isolated Linux root fixture';
}

sub fixture {
    my $base = tempdir('orm-fleet-names-XXXXXXXX', DIR => '/root', CLEANUP => 1);
    my $instances = File::Spec->catdir($base, 'instances');
    mkdir($instances, 0700) or die $!;
    my $store = Orm::Broker::FleetBackupJobStore->new(
        directory => File::Spec->catdir($base, 'jobs'),
    );
    my ($job, $created) = $store->create_job();
    is($created, 'valid', 'fresh root-only job created');
    return ($base, $instances, $store, $job->{id});
}

{
    my (undef, $instances, $store, $id) = fixture();
    for my $name (qw(alpha bravo 0)) {
        mkdir(File::Spec->catdir($instances, $name), 0700) or die $!;
    }
    open(my $malformed, '>', File::Spec->catfile($instances, '.other')) or die $!;
    close($malformed) or die $!;
    open(my $known, '>', File::Spec->catfile($instances, '.orm-reseller-quota.lock')) or die $!;
    close($known) or die $!;
    my $worker = Orm::Broker::FleetBackupNameWorker->new(
        store => $store, instance_root => $instances,
    );
    my $result = $worker->run();
    ok($result->{success}, 'root worker sealed names');
    is($result->{outcome}, 'names_sealed', 'only name seal is claimed');
    is($result->{discovered}, 3, 'zero-named entry did not end enumeration');
    is($result->{malformed}, 1, 'unexpected name counted without being sealed');
    my ($seals, $read_state) = $store->read_seals($id);
    is($read_state, 'valid', 'name seal validates after write');
    is_deeply($seals->{names}, [qw(0 alpha bravo)], 'immutable names sorted exactly');
    is($seals->{record}{state}, 'inventory', 'target backup not started');
    is($worker->run()->{outcome}, 'not_queued', 'second invocation does not reseal');
}

{
    my (undef, $instances, $store, $id) = fixture();
    for my $name (qw(alpha bravo charlie)) {
        mkdir(File::Spec->catdir($instances, $name), 0700) or die $!;
    }
    my $worker = Orm::Broker::FleetBackupNameWorker->new(
        store => $store, instance_root => $instances, entry_cap => 2,
    );
    my $result = $worker->run();
    is($result->{outcome}, 'inventory_unknown', 'enumeration cap fails closed');
    ok($result->{cap_exceeded}, 'cap failure explicitly reported');
    my (undef, $active_state) = $store->read_active();
    is($active_state, 'absent', 'cap failure releases active slot');
    my ($terminal, $read_state) = $store->read_job($id);
    is($read_state, 'valid', 'terminal cap record validates');
    is($terminal->{state}, 'unknown', 'cap failure is terminal unknown');
    is($terminal->{counts}{cap_exceeded}, 1, 'cap flag persisted');
    my (undef, $new_state) = $store->create_job();
    is($new_state, 'unresolved', 'unknown coverage blocks another job');
}

{
    my ($base, $instances, $store, $id) = fixture();
    my $link = File::Spec->catdir($base, 'linked-instances');
    symlink($instances, $link) or die $!;
    my $worker = Orm::Broker::FleetBackupNameWorker->new(
        store => $store, instance_root => $link,
    );
    my $result = $worker->run();
    is($result->{outcome}, 'inventory_unknown', 'symlinked inventory root fails closed');
    ok(!$result->{cap_exceeded}, 'unsafe root is not mislabeled as cap failure');
    my ($terminal, $state) = $store->read_job($id);
    is($state, 'valid', 'unsafe root terminal record validates');
    is($terminal->{state}, 'unknown', 'unsafe root does not leave retryable queued job');
    ok(!defined($terminal->{names_sha256}), 'unsafe root did not seal names');
    my (undef, $new_state) = $store->create_job();
    is($new_state, 'unresolved', 'unsafe inventory still blocks a new job');
}

{
    my (undef, $instances, $store, $id) = fixture();
    my $calls = 0;
    my $worker = Orm::Broker::FleetBackupNameWorker->new(
        store => $store, instance_root => $instances,
        read_entry => sub {
            return 'alpha' if !$calls++;
            $! = EIO;
            return undef;
        },
    );
    my $result = $worker->run();
    is($result->{outcome}, 'inventory_unknown', 'read error cannot seal partial names');
    my ($terminal, $state) = $store->read_job($id);
    is($state, 'valid', 'read-error terminal record validates');
    ok(!defined($terminal->{names_sha256}), 'partial name list was not sealed');
}

done_testing();
