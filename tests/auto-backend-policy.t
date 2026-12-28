use strict;
use warnings;
use Test::More;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use lib 'src';
use Orm::Broker::AutoBackendResolver;
use Orm::Broker::BackendPolicy;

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
is_deeply(Orm::Broker::AutoBackendResolver->new(rows => [$row])->resolve(),
    { status => 'unknown', reason => 'discovery_unavailable' },
    'a matrix row without trusted live evidence cannot select a backend');
is_deeply($resolve->([$row], $evidence),
    { status => 'ready', reason => 'reviewed_host_package_pair', row_id => 'synthetic-redis-1', backend => 'redis' },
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
