use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../src";
use File::Spec;
use File::Temp qw(tempdir);
use JSON::PP ();
use Orm::Broker::FleetBackupJobStore;
use Orm::Broker::FleetBackupPreflightWorker;

if ($^O ne 'linux' || $> != 0) {
    plan skip_all => 'requires an isolated Linux root fixture';
}

{
    package LocalResolver;
    sub new { bless { changed => {} }, shift }
    sub resolve_name {
        my ($self, $name) = @_;
        return undef if $self->{changed}{$name};
        return { name => $name, uid => 1001, gid => 1001 };
    }
}
{
    package LocalManager;
    sub new { bless { stopped => {}, manifest_invalid => {} }, shift }
    sub _read_manifest {
        my ($self, $account) = @_;
        return undef if $self->{manifest_invalid}{$account->{name}};
        return {
            version => 3, backend => 'redis', uid => 1001, gid => 1001,
            config => '/synthetic/config', data => '/synthetic/data', socket => '/synthetic/socket',
            preset => 'generic', provisioned_defaults => { backup_retention => 2 },
            settings => { memory_mib => 8, maxclients => 10 },
        };
    }
    sub status {
        my ($self, $account) = @_;
        return { success => JSON::PP::true,
            state => $self->{stopped}{$account->{name}} ? 'stopped' : 'running' };
    }
}
{
    package LocalPolicy;
    sub new { bless { unavailable => 0 }, shift }
    sub effective_for {
        return undef if $_[0]->{unavailable};
        return { enabled => JSON::PP::true, backup_retention => 2, mode => 'enforce' };
    }
}

sub fixture {
    my (@names) = @_;
    my $base = tempdir('orm-fleet-preflight-XXXXXXXX', DIR => '/root', CLEANUP => 1);
    my $instances = File::Spec->catdir($base, 'instances');
    mkdir($instances, 0700) or die $!;
    for my $name (@names) {
        my $path = File::Spec->catdir($instances, $name);
        mkdir($path, 0750) or die $!;
        chown(0, 1001, $path) or die $!;
        chmod(0750, $path) or die $!;
    }
    my $store = Orm::Broker::FleetBackupJobStore->new(
        directory => File::Spec->catdir($base, 'jobs'));
    my ($job, $created) = $store->create_job();
    is($created, 'valid', 'root fixture job created');
    my (undef, $sealed) = $store->seal_names($job->{id}, \@names, 0);
    is($sealed, 'valid', 'immutable fixture names sealed');
    return ($store, $job->{id}, $instances, LocalResolver->new(),
        LocalManager->new(), LocalPolicy->new());
}

{
    my ($store, $id, $instances, $resolver, $manager, $policy) = fixture(qw(alpha bravo));
    $manager->{stopped}{bravo} = 1;
    my $worker = Orm::Broker::FleetBackupPreflightWorker->new(
        store => $store, resolver => $resolver, manager => $manager,
        provider_policy => $policy, instance_root => $instances, unit_size => 1,
    );
    my $first = $worker->run();
    is($first->{outcome}, 'preflight_progress', 'first activation handles one identity');
    is($first->{cursor}, 1, 'durable cursor advanced one name');
    my ($partial, $partial_state) = $store->read_seals($id);
    is($partial_state, 'valid', 'partial seal revalidates');
    is(scalar(@{$partial->{progress}}), 1, 'only one row committed');
    is($partial->{progress}[0]{classification}, 'eligible', 'running direct account classified eligible');
    is($partial->{progress}[0]{effective_retention}, 2, 'effective retention recorded');
    ok($partial->{progress}[0]{manifest_sha256} =~ /\A[a-f0-9]{64}\z/,
        'non-secret manifest fingerprint recorded');
    my $progress_path = File::Spec->catfile($store->{directory}, "progress-$id.json");
    chmod(0644, $progress_path) or die $!;
    my (undef, $unsafe_state) = $store->read_seals($id);
    is($unsafe_state, 'unsafe', 'unsafe progress permissions block resume');
    chmod(0600, $progress_path) or die $!;
    my $second_worker = Orm::Broker::FleetBackupPreflightWorker->new(
        store => Orm::Broker::FleetBackupJobStore->new(directory => $store->{directory}),
        resolver => $resolver, manager => $manager, provider_policy => $policy,
        instance_root => $instances, unit_size => 1,
    );
    my $second = $second_worker->run();
    is($second->{outcome}, 'inventory_sealed', 'fresh process resumes and seals full inventory');
    is($second->{eligible}, 1, 'eligible count reconciles');
    is($second->{skipped}, 1, 'stopped service skipped');
    my ($full, $full_state) = $store->read_seals($id);
    is($full_state, 'valid', 'full inventory and progress revalidate');
    is($full->{record}{state}, 'ready', 'job ready only after complete seal');
    is($full->{rows}[1]{reason}, 'stopped', 'fixed skip reason retained');
    is($second_worker->run()->{outcome}, 'not_inventory', 'ready job not preflighted again');
}

{
    my ($store, $id, $instances, $resolver, $manager, $policy) = fixture('alpha');
    $resolver->{changed}{alpha} = 1;
    my $worker = Orm::Broker::FleetBackupPreflightWorker->new(
        store => $store, resolver => $resolver, manager => $manager,
        provider_policy => $policy, instance_root => $instances,
    );
    is($worker->run()->{outcome}, 'inventory_sealed', 'identity gap still yields honest sealed coverage');
    my ($seals, $state) = $store->read_seals($id);
    is($state, 'valid', 'identity-gap inventory validates');
    is($seals->{record}{counts}{unknown}, 1, 'identity gap counted unknown');
    is($seals->{rows}[0]{reason}, 'identity_changed', 'fixed identity reason retained');
}

{
    my ($store, $id, $instances, $resolver, $manager, $policy) = fixture();
    my $worker = Orm::Broker::FleetBackupPreflightWorker->new(
        store => $store, resolver => $resolver, manager => $manager,
        provider_policy => $policy, instance_root => $instances,
    );
    is($worker->run()->{outcome}, 'inventory_sealed', 'empty sealed name list completes honestly');
    my ($seals, $state) = $store->read_seals($id);
    is($state, 'valid', 'empty inventory validates');
    is($seals->{record}{counts}{discovered}, 0, 'empty fleet claims zero discovered');
}

done_testing();
