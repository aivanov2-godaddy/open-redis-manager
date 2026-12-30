use strict;
use warnings;
use Test::More;
use File::Path qw(make_path);
use File::Spec;
use File::Temp qw(tempdir);
use lib 'src';
use Orm::Broker::AutoBackendResolver;
use Orm::Broker::BackendPolicy;
use Orm::Broker::InstanceManager;
use Orm::Broker::Protocol qw(parse_request);

my $now = 1_800_000_000;
my $row = {
    id => 'synthetic-redis-1', os_id => 'fixtureos', os_major => '9', arch => 'x86_64',
    backend => 'redis', server_binary => '/usr/bin/redis-server',
    client_binary => '/usr/bin/redis-cli', server_version => '7.2.1',
    client_version => '7.2.1', package_manager => 'rpm',
    package_name => 'redis', package_version => '7.2.1-1', package_state => 'installed',
};
my $evidence = {
    observed_at => $now, os_id => 'fixtureos', os_major => '9', arch => 'x86_64',
    backends => {
        redis => {
            state => 'present', server_binary => '/usr/bin/redis-server',
            client_binary => '/usr/bin/redis-cli', server_version => '7.2.1',
            client_version => '7.2.1', package_manager => 'rpm',
            package_name => 'redis', package_version => '7.2.1-1', package_state => 'installed',
        },
        valkey => { state => 'absent' },
    },
};
my $resolve = sub {
    my ($rows, $report) = @_;
    return Orm::Broker::AutoBackendResolver->new(
        rows => $rows, evidence_probe => sub { $report }, now => sub { $now },
    )->resolve();
};

is_deeply(Orm::Broker::AutoBackendResolver->new()->resolve(),
    { status => 'unsupported', reason => 'no_reviewed_host_row' },
    'production resolver fails closed with no reviewed host rows');
is_deeply(Orm::Broker::AutoBackendResolver->new(rows => [$row], evidence_probe => sub { undef })->resolve(),
    { status => 'unknown', reason => 'discovery_unavailable' },
    'a matrix row without trusted live evidence cannot select a backend');
is_deeply($resolve->([$row], $evidence),
    { status => 'ready', reason => 'reviewed_host_package_pair', row_id => 'synthetic-redis-1', backend => 'redis',
        server_binary => $row->{server_binary}, client_binary => $row->{client_binary} },
    'one exact synthetic host, package, server and CLI pair resolves');
is($resolve->([$row], { %{$evidence}, observed_at => $now - 6 })->{status}, 'unknown',
    'stale discovery is unknown');
is($resolve->([$row], { %{$evidence}, os_id => 'other' })->{status}, 'unsupported',
    'an unreviewed host cannot resolve');
is($resolve->([$row], { %{$evidence}, backends => { redis => { state => 'absent' }, valkey => { state => 'absent' } } })->{status},
    'missing', 'verified absence is distinct from unknown discovery');
is($resolve->([$row], { %{$evidence}, backends => { redis => { state => 'partial', server_binary => '/usr/bin/redis-server' }, valkey => { state => 'absent' } } })->{status},
    'incomplete', 'partial server/CLI installation is blocked');
is($resolve->([$row], { %{$evidence}, backends => { redis => { state => 'absent', server_binary => '/usr/bin/redis-server' }, valkey => { state => 'absent' } } })->{status},
    'unknown', 'contradictory absent evidence is not trusted');
is($resolve->([$row], { %{$evidence}, backends => { %{$evidence->{backends}}, valkey => { state => 'present' } } })->{status},
    'ambiguous', 'two present backends require explicit root selection');
is($resolve->([$row], { %{$evidence}, backends => { %{$evidence->{backends}}, valkey => { state => 'unknown' } } })->{status},
    'unknown', 'uncertain second backend cannot be ignored');
is($resolve->([$row], { %{$evidence}, backends => { %{$evidence->{backends}}, redis => { %{$evidence->{backends}->{redis}}, package_version => '7.2.2-1' } } })->{status},
    'unsupported', 'a package version outside the reviewed row is rejected');
is($resolve->([$row], { %{$evidence}, backends => { %{$evidence->{backends}}, redis => { %{$evidence->{backends}->{redis}}, client_binary => '/usr/local/bin/redis-cli' } } })->{status},
    'unsupported', 'a different CLI path is not a matching package pair');
is($resolve->([$row], { %{$evidence}, backends => { %{$evidence->{backends}}, redis => { %{$evidence->{backends}->{redis}}, package_state => 'unknown' } } })->{status},
    'unknown', 'unknown package availability is never inferred as installed');

my %installed = map { $_ => 1 } qw(/usr/bin/redis-server /usr/bin/redis-cli);
my $command = sub {
    my ($path, @args) = @_;
    return "Redis server v=7.2.1 sha=00000000\n" if $path eq '/usr/bin/redis-server';
    return "redis-cli 7.2.1\n" if $path eq '/usr/bin/redis-cli';
    return "redis\n7.2.1-1\n" if $path eq '/usr/bin/rpm';
    return undef;
};
my $collector = sub {
    my (%overrides) = @_;
    return Orm::Broker::AutoBackendEvidence->new(
        host => sub { return { os_id => 'fixtureos', os_major => '9', arch => 'x86_64' } },
        now => sub { $now },
        file_check => sub { return $installed{$_[0]} ? 'executable' : 'absent' },
        command => $command,
        %overrides,
    )->collect();
};
my $collected = $collector->();
my $public = Orm::Broker::AutoBackendEvidence->new(
    host => sub { return { os_id => 'fixtureos', os_major => '9', arch => 'x86_64' } },
    now => sub { $now },
    file_check => sub { return $installed{$_[0]} ? 'executable' : 'absent' },
    command => $command,
)->public_status();
is_deeply($public, {
    schema => 'orm-auto-backend-status-v1', resolution => 'unsupported',
    backends => { redis => { state => 'present', version => '7.2.1' },
        valkey => { state => 'absent', version => undef } },
}, 'public status omits paths, package identity and host identity');
is_deeply($collected->{backends}->{redis}, $evidence->{backends}->{redis},
    'collector binds fixed server and CLI versions to the RPM package');
is_deeply($collected->{backends}->{valkey}, { state => 'absent' }, 'collector reports absent backend');
is($resolve->([$row], $collected)->{status}, 'ready', 'collected evidence resolves only against a reviewed row');
is(Orm::Broker::AutoBackendResolver->new(evidence_probe => sub { $collected })->resolve()->{status},
    'unsupported', 'collected evidence cannot authorize an unreviewed host');
is($collector->(file_check => sub { 'unsafe' }), undef, 'unsafe executable evidence is rejected');
is($collector->(command => sub { return undef }), undef, 'failed command is unknown');
is($collector->(command => sub {
    return "redis-cli 7.2.2\n" if $_[0] eq '/usr/bin/redis-cli';
    return $command->(@_);
}), undef, 'mismatched server and CLI versions are rejected');
is($collector->(command => sub {
    return "other\n7.2.1-1\n" if $_[0] eq '/usr/bin/rpm' && $_[-1] eq '/usr/bin/redis-cli';
    return $command->(@_);
}), undef, 'different package owners are rejected');
is($collector->(file_check => sub {
    return 'executable' if $_[0] eq '/usr/local/bin/redis-server';
    return $installed{$_[0]} ? 'executable' : 'absent';
}), undef, 'multiple candidate binaries are ambiguous');
is_deeply($collector->(file_check => sub {
    return $_[0] eq '/usr/bin/redis-server' ? 'executable' : 'absent';
})->{backends}->{redis}, { state => 'partial', server_binary => '/usr/bin/redis-server' },
    'partial installation is reported without invoking commands');

sub FixtureBackendPolicy::selected_mode { return $_[0]->{mode} }
my $policy_fixture = bless { mode => 'redis' }, 'FixtureBackendPolicy';
my $manager = Orm::Broker::InstanceManager->new(
    policy => $policy_fixture,
    binary_probe => sub { return $_[1] eq '/usr/bin/redis-server' || $_[1] eq '/usr/bin/redis-cli' },
);
is_deeply($manager->provider_backend_status(),
    { mode => 'redis', state => 'binaries_available', success => JSON::PP::true, version => 1 },
    'explicit backend requires both fixed binaries');
{
    local $manager->{binary_paths} = { redis => ['/usr/sbin/redis-server'] };
    local $manager->{client_paths} = { redis => ['/usr/bin/redis-cli'] };
    local $manager->{binary_probe} = sub { 1 };
    is($manager->provider_backend_status()->{state}, 'binaries_available',
        'explicit selection allows separate reviewed server and CLI directories');
    for my $bad (qw(/usr/bin/valkey-cli /usr/bin/redis-server /usr/bin/redis-cli-extra /opt/bin/redis-cli)) {
        local $manager->{client_paths} = { redis => [$bad] };
        is($manager->provider_backend_status()->{state}, 'binaries_missing',
            'another engine, role or unapproved path cannot fill the CLI slot');
    }
    local $manager->{binary_paths} = { redis => ['/usr/bin/valkey-server'] };
    is($manager->provider_backend_status()->{state}, 'binaries_missing',
        'another engine cannot fill the server slot');
}
{
    no warnings 'redefine';
    my @checked;
    local *Orm::Broker::AutoBackendEvidence::trusted_executable = sub {
        my ($class, $path) = @_;
        push @checked, $path;
        return $path =~ m{\A/usr/local/sbin/};
    };
    my $production = Orm::Broker::InstanceManager->new();
    for my $backend (qw(redis valkey)) {
        for my $role (qw(server cli)) {
            @checked = ();
            my $program = "$backend-$role";
            my $selected = Orm::Broker::AutoBackendEvidence->runtime_executable($backend, $role);
            is($selected, "/usr/local/sbin/$program", "skip untrusted earlier candidates for $program");
            is_deeply(\@checked, [map { "$_/$program" } qw(/usr/bin /usr/sbin /usr/local/bin /usr/local/sbin)],
                "use only the approved $program inventory, in order");
            is($production->_available_binary($backend, $role), $selected,
                "the production setup check selects the same trusted $program");
        }
    }
    @checked = ();
    for my $bad (['valkey', 'redis-cli'], ['redis', 'check-rdb'], ['other', 'server'],
        ['redis', "cli\n"], [undef, 'cli'], ['redis', []]) {
        is(Orm::Broker::AutoBackendEvidence->runtime_executable(@{$bad}), undef,
            'reject unrecognized engine or role before searching the filesystem');
    }
    is(scalar @checked, 0, 'invalid engine and role combinations never reach the metadata check');
}
{
    # Never run a real cache program. Even a successful synthetic readiness
    # probe must not select a path for a real CLI, fork or version command.
    no warnings 'redefine';
    local $manager->{binary_probe} = sub { 1 };
    local $manager->{binary_paths} = { redis => ['/usr/local/sbin/redis-server'] };
    local $manager->{client_paths} = { redis => ['/usr/local/sbin/redis-cli'] };
    local *Orm::Broker::InstanceManager::_auth_secret_for_socket = sub { return (1, undef) };
    my @attempts;
    local *Orm::Broker::AutoBackendEvidence::trusted_executable = sub {
        push @attempts, $_[1];
        return 0;
    };
    my $socket = '/var/lib/orm-instances/fixture/redis.sock';
    my $target = File::Spec->catdir($manager->{data_root}, '.orm-backups', 'fixture')
        . '/.snapshot-1234567890-aaaaaaaa.tmp';
    ok($manager->_backend_pair_available('redis'), 'fixture observes a synthetic pair for provisioning');
    is($manager->_backend_server_version('redis'), undef, 'untrusted server cannot run a version query');
    is($manager->_run_redis_cli('redis', $socket, 'PING'), undef, 'untrusted CLI cannot run a control command');
    is($manager->_redis_info('valkey', $socket), undef, 'untrusted Valkey CLI cannot collect metrics');
    is($manager->_run_backup_cli('redis', $socket, $target), 0, 'untrusted CLI cannot start a backup transfer');
    is_deeply(\@attempts, [map {
        my $program = $_;
        map { "$_/$program" } qw(/usr/bin /usr/sbin /usr/local/bin /usr/local/sbin)
    } qw(redis-server redis-cli valkey-cli redis-cli)],
        'version, control, metrics and snapshot execution independently recheck the full trusted inventory');
    local $manager->{rdb_check_paths} = { redis => ['/usr/bin/valkey-check-rdb', '/tmp/redis-check-rdb'] };
    local *Orm::Broker::InstanceManager::_trusted_rdb_checker = sub { die 'unexpected checker candidate' };
    is($manager->_run_rdb_check('redis', $target, {}), undef,
        'an injected or wrong-engine checker cannot become an RDB validation command');
}
$policy_fixture->{mode} = 'valkey';
is($manager->provider_backend_status()->{state}, 'binaries_missing', 'missing selected binaries are reported');
$policy_fixture->{mode} = 'auto';
is($manager->provider_backend_status()->{state}, 'auto_unavailable', 'auto policy stays unavailable');
$policy_fixture->{mode} = undef;
is($manager->provider_backend_status()->{state}, 'policy_required', 'missing policy is explicit');
is_deeply(parse_request("{\"operation\":\"provider.backend.status\",\"version\":1}\n"),
    { operation => 'provider.backend.status', version => 1 }, 'accept fixed status request');
is(parse_request("{\"operation\":\"provider.backend.status\",\"username\":\"other\",\"version\":1}\n"),
    undef, 'reject account overrides');

SKIP: {
    skip 'root-owned policy file mode checks require Linux', 6 if $^O ne 'linux';
    my $tmp = tempdir(CLEANUP => 1);
    my $etc = "$tmp/etc";
    make_path($etc);
    chmod(0755, $etc) or die "chmod policy fixture directory: $!";
    my $path = "$etc/backend-policy.json";
    my $write = sub {
        my ($json) = @_;
        open(my $file, '>', $path) or die "write policy fixture: $!";
        print {$file} $json;
        close($file) or die "close policy fixture: $!";
        chmod(0600, $path) or die "chmod policy fixture: $!";
    };
    my $policy = Orm::Broker::BackendPolicy->new(path => $path, expected_owner_uid => $<);
    $write->('{"backend":"redis","version":1}');
    is($policy->selected_mode(), 'redis', 'read legacy v1 explicit policy');
    $write->('{"mode":"valkey","version":2}');
    is($policy->selected_backend(), 'valkey', 'read v2 explicit mode through legacy accessor');
    $write->('{"mode":"auto","version":2}');
    is($policy->selected_mode(), 'auto', 'read v2 auto mode');
    is($policy->selected_backend(), undef, 'legacy accessor never treats auto as a concrete backend');
    $write->('{"mode":"auto","version":1}');
    is($policy->selected_mode(), undef, 'reject mismatched schema version');
    $write->('{"mode":"auto","version":2,"extra":true}');
    is($policy->selected_mode(), undef, 'reject extra policy fields');
}

done_testing();
