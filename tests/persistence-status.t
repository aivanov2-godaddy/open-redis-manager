use strict;
use warnings;
use Test::More;
use JSON::PP ();
use IO::Select;
use File::Temp qw(tempfile);
use Socket qw(AF_UNIX SOCK_STREAM);
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
use lib 'src';
use Orm::Broker::Protocol qw(parse_request encode_response);
use Orm::Broker::Handler;
use Orm::Broker::FleetInventory;
use Orm::Broker::InstanceManager;
use Orm::Broker::Server;

{
    package Local::PersistenceResolver;
    sub new { return bless { account => $_[1] }, $_[0]; }
    sub resolve_name { return $_[1] eq $_[0]->{account}->{name} ? { %{$_[0]->{account}} } : undef; }
}
{
    package Local::PersistenceManager;
    our @ISA = ('Orm::Broker::InstanceManager');
    sub new {
        my ($class, $account) = @_;
        return bless {
            account => $account, data_root => '/var/lib/orm-instances',
            runtime => { databases => "databases\n8\n", save => "save\n\n", appendonly => "appendonly\nno\n",
                keyspace => "# Keyspace\r\ndb0:keys=3,expires=1,avg_ttl=0\r\ndb6:keys=1,expires=0,avg_ttl=0\r\n" },
            service_state => 'running', socket_posture => 'verified',
        }, $class;
    }
    sub _acquire_instance_lock {
        my $empty = '';
        open my $handle, '<', \$empty or die "could not open inert lock fixture: $!";
        return $handle;
    }
    sub _current_configure_account {
        my ($self, $account) = @_;
        $self->_pause_if_requested('identity');
        $self->{identity_calls}++;
        return undef if $self->{identity_change} && $self->{identity_calls} > 1;
        return { %{$account} };
    }
    sub status {
        $_[0]->_pause_if_requested('status');
        return { success => JSON::PP::true, state => $_[0]->{service_state} };
    }
    sub _read_manifest {
        my ($self) = @_;
        $self->{manifest_calls}++;
        return {
            backend => 'redis', socket => '/var/lib/orm-instances/ormfixture/redis.sock',
            version => 3, provisioned_defaults => {
                databases => $self->{manifest_change} && $self->{manifest_calls} > 1 ? 9 : 8,
            },
        };
    }
    sub _config_generation {
        my ($self) = @_;
        $self->{config_calls}++;
        return $self->{config_change} && $self->{config_calls} > 1 ? 'other-config' : 'same-config';
    }
    sub _process_generation {
        my ($self) = @_;
        $self->{process_calls}++;
        return $self->{process_change} && $self->{process_calls} > 1 ? 'other-process' : 'same-process';
    }
    sub _transport_socket_posture { return $_[0]->{socket_posture}; }
    sub _run_redis_cli {
        my ($self, $backend, $socket, @arguments) = @_;
        $self->_pause_if_requested('cli');
        push @{$self->{commands}}, [$backend, $socket, @arguments];
        return $self->{runtime}->{$arguments[-1]};
    }
    sub _pause_if_requested {
        my ($self, $stage) = @_;
        return if ($self->{block_stage} // '') ne $stage;
        if (defined($self->{marker_path})) {
            open(my $marker, '>', $self->{marker_path}) or die "marker fixture unavailable: $!";
            print {$marker} $stage;
            close($marker);
        }
        Time::HiRes::sleep(5);
    }
}

my $account = { name => 'ormfixture', uid => 1001, gid => 1001, plan => 'fixture', owner => 'root' };
my $frame = "{\"operation\":\"fleet.persistence.status\",\"username\":\"ormfixture\",\"version\":1}\n";
is_deeply(parse_request($frame), {
    operation => 'fleet.persistence.status', username => 'ormfixture', version => 1,
}, 'accept only the fixed account-scoped persistence status request');
ok(!parse_request("{\"operation\":\"fleet.persistence.status\",\"username\":\"../root\",\"version\":1}\n"),
    'reject a path-like account name');

my $resolver = Local::PersistenceResolver->new($account);
my $manager = Local::PersistenceManager->new($account);
my $inventory = Orm::Broker::FleetInventory->new(resolver => $resolver, instance_manager => $manager);
my $denied = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $frame, 1001, undef, undef, $inventory,
));
is($denied->{error}, 'not_authorized', 'non-root peers cannot inspect another account');
ok(!exists($manager->{commands}), 'non-root denial does not run a backend command');

my $matched = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $frame, 0, undef, undef, $inventory,
));
ok($matched->{success} && $matched->{saved_databases} == 8
    && $matched->{live_databases} eq 'matched' && $matched->{live_scheduled_rdb} eq 'matched'
    && $matched->{live_aof} eq 'matched', 'verified live settings match the canonical saved configuration');
is_deeply([map { join(' ', @{$_}[2 .. $#{$_}]) } @{$manager->{commands}}],
    ['CONFIG GET databases', 'CONFIG GET save', 'CONFIG GET appendonly', 'INFO keyspace'],
    'send only fixed read-only configuration and keyspace summary requests');
is($matched->{highest_populated_database}, 6, 'return only the highest populated index');
my @keys = sort keys %{$matched};
is_deeply(\@keys, [sort qw(backend highest_populated_database live_aof live_databases live_scheduled_rdb sampled_at saved_databases service_state success username version)],
    'return no path, keys, credential, config hash, process token, or raw command output');
for my $case (
    ["# Keyspace\r\n", -1, 'empty section'],
    ["# Keyspace\ndb0:keys=0,expires=0,avg_ttl=0\n", undef, 'zero key record'],
    ["# Keyspace\ndb3:keys=2,expires=3,avg_ttl=0\n", undef, 'invalid expiry count'],
    ["# Keyspace\ndb8:keys=1,expires=0,avg_ttl=0\n", undef, 'out of range index'],
    ["# Keyspace\ndb1:keys=1,expires=0,avg_ttl=0\ndb1:keys=2,expires=0,avg_ttl=0\n", undef, 'duplicate index'],
    ["# Keyspace\ndb1:keys=1,expires=0,avg_ttl=0", undef, 'truncated record'],
    ["unexpected\n", undef, 'unrecognized section'],
) {
    my $actual = Orm::Broker::InstanceManager::_persistence_highest_database($case->[0], 8);
    is($actual, $case->[1], $case->[2]);
}

$manager = Local::PersistenceManager->new($account);
$manager->{runtime}->{databases} = "databases\n12\n";
$manager->{runtime}->{save} = "save\n3600 1\n";
$manager->{runtime}->{appendonly} = "appendonly\nyes\n";
$inventory = Orm::Broker::FleetInventory->new(resolver => $resolver, instance_manager => $manager);
my $changed = $inventory->persistence_status('ormfixture');
ok($changed->{success} && $changed->{live_databases} eq 'changed'
    && $changed->{live_scheduled_rdb} eq 'changed' && $changed->{live_aof} eq 'changed',
    'classify runtime drift without publishing raw values or repairing it');

$manager->{runtime}->{save} = "save\n\x01\n";
my $malformed = $inventory->persistence_status('ormfixture');
ok($malformed->{success} && $malformed->{live_databases} eq 'unknown'
    && $malformed->{live_scheduled_rdb} eq 'unknown' && $malformed->{live_aof} eq 'unknown',
    'malformed backend replies make the whole live observation unknown');

$manager = Local::PersistenceManager->new($account);
$manager->{process_change} = 1;
$inventory = Orm::Broker::FleetInventory->new(resolver => $resolver, instance_manager => $manager);
my $restarted = $inventory->persistence_status('ormfixture');
ok($restarted->{success} && $restarted->{live_databases} eq 'unknown'
    && $restarted->{live_scheduled_rdb} eq 'unknown' && $restarted->{live_aof} eq 'unknown',
    'a changed service generation invalidates live observations');
ok(!exists($restarted->{highest_populated_database}), 'discard the sampled index after a service generation change');

$manager = Local::PersistenceManager->new($account);
$manager->{runtime}->{keyspace} = "# Keyspace\ndb2:keys=broken\n";
$inventory = Orm::Broker::FleetInventory->new(resolver => $resolver, instance_manager => $manager);
my $unknown_occupancy = $inventory->persistence_status('ormfixture');
ok($unknown_occupancy->{success} && $unknown_occupancy->{live_databases} eq 'matched'
    && !exists($unknown_occupancy->{highest_populated_database}),
    'malformed keyspace information leaves occupancy unknown without discarding valid settings');

$manager = Local::PersistenceManager->new($account);
$manager->{socket_posture} = 'unexpected';
$inventory = Orm::Broker::FleetInventory->new(resolver => $resolver, instance_manager => $manager);
my $socket_changed = $inventory->persistence_status('ormfixture');
ok($socket_changed->{success} && $socket_changed->{live_databases} eq 'unknown'
    && !exists($manager->{commands}), 'an unverified account socket is never queried');

$manager = Local::PersistenceManager->new($account);
$manager->{config_change} = 1;
$inventory = Orm::Broker::FleetInventory->new(resolver => $resolver, instance_manager => $manager);
my $config_changed = $inventory->persistence_status('ormfixture');
ok(!$config_changed->{success} && $config_changed->{error} eq 'instance_unavailable',
    'a changed canonical config generation invalidates the response');

$manager = Local::PersistenceManager->new($account);
$manager->{manifest_change} = 1;
$inventory = Orm::Broker::FleetInventory->new(resolver => $resolver, instance_manager => $manager);
my $manifest_changed = $inventory->persistence_status('ormfixture');
ok(!$manifest_changed->{success} && $manifest_changed->{error} eq 'instance_unavailable',
    'a changed root-owned manifest invalidates the response');

$manager = Local::PersistenceManager->new($account);
$manager->{service_state} = 'stopped';
$inventory = Orm::Broker::FleetInventory->new(resolver => $resolver, instance_manager => $manager);
my $stopped = $inventory->persistence_status('ormfixture');
ok($stopped->{success} && $stopped->{service_state} eq 'stopped'
    && $stopped->{live_databases} eq 'unknown' && !exists($manager->{commands}),
    'a stopped service reports no invented live settings');

$manager = Local::PersistenceManager->new($account);
$manager->{identity_change} = 1;
$inventory = Orm::Broker::FleetInventory->new(resolver => $resolver, instance_manager => $manager);
my $identity_changed = $inventory->persistence_status('ormfixture');
ok(!$identity_changed->{success} && $identity_changed->{error} eq 'account_unavailable',
    'a changed account identity invalidates the response');

{
    package Local::PersistencePolicy;
    sub effective_for { return $_[0]->{limits}; }
}
$manager = Local::PersistenceManager->new($account);
$manager->{provider_policy} = bless { limits => { max_databases => 4, mode => 'enforce' } }, 'Local::PersistencePolicy';
$inventory = Orm::Broker::FleetInventory->new(resolver => $resolver, instance_manager => $manager);
my $limited = $inventory->persistence_status('ormfixture');
is($limited->{policy_max_databases}, 4, 'return the effective package ceiling');
is($limited->{policy_mode}, 'enforce', 'return the effective policy mode');
ok(defined(Orm::Broker::Server::_validate_persistence_reply(encode_response($limited), 'ormfixture')),
    'forward bounded policy evidence');
$manager->{provider_policy}->{limits} = { max_databases => 17, mode => 'enforce' };
my $unknown_policy = $inventory->persistence_status('ormfixture');
ok(!exists($unknown_policy->{policy_max_databases}) && !exists($unknown_policy->{policy_mode}),
    'omit malformed policy evidence without inventing a ceiling');

my $public = {
    backend => 'redis', live_aof => 'matched', live_databases => 'matched',
    live_scheduled_rdb => 'matched', sampled_at => time, saved_databases => 8,
    service_state => 'running', success => JSON::PP::true,
    username => 'ormfixture', version => 1,
};
my $public_frame = encode_response($public);
is(Orm::Broker::Server::_validate_persistence_reply($public_frame, 'ormfixture'),
    $public_frame, 'broker forwards only a verified public persistence shape');
ok(defined(Orm::Broker::Server::_validate_persistence_reply(
    encode_response({ %{$public}, highest_populated_database => -1 }), 'ormfixture')),
    'accept an empty observed keyspace summary');
for my $invalid (-2, 8, '7', 'unknown', []) {
    ok(!defined(Orm::Broker::Server::_validate_persistence_reply(
        encode_response({ %{$public}, highest_populated_database => $invalid }), 'ormfixture')),
        'reject an invalid keyspace summary');
}
ok(!defined(Orm::Broker::Server::_validate_persistence_reply(
    encode_response({ %{$public}, live_databases => 'changed', highest_populated_database => 0 }), 'ormfixture')),
    'reject a keyspace summary when the database count differs');
ok(!Orm::Broker::Server::_validate_persistence_reply($public_frame, 'other'),
    'broker rejects a reply for a different account');
ok(!Orm::Broker::Server::_validate_persistence_reply(
    encode_response({ %{$public}, config_path => '/private/fixture' }), 'ormfixture'),
    'broker rejects private fields from a child');
ok(!Orm::Broker::Server::_validate_persistence_reply(
    encode_response({ %{$public}, live_aof => 'unknown' }), 'ormfixture'),
    'broker rejects inconsistent partial live observations');
ok(!Orm::Broker::Server::_validate_persistence_reply(
    encode_response({ %{$public}, sampled_at => time - 120 }), 'ormfixture'),
    'broker rejects stale child observations');
my $failure_frame = encode_response({
    error => 'account_unavailable', success => JSON::PP::false, version => 1,
});
is(Orm::Broker::Server::_validate_persistence_reply($failure_frame, 'ormfixture'),
    $failure_frame, 'broker allows only a fixed public error shape');
ok(!Orm::Broker::Server::_validate_persistence_reply(
    encode_response({ error => '/private/fixture', success => JSON::PP::false, version => 1 }),
    'ormfixture'), 'broker rejects private error text');

pipe(my $closed_reader, my $closed_writer) or die "could not open pipe fixture: $!";
close($closed_reader);
my $closed_fd = fileno($closed_writer);
my %closed_clients = ($closed_fd => { socket => $closed_writer });
my $closed_selector = IO::Select->new();
my $write_ok = eval {
    Orm::Broker::Server::_write_and_close_encoded(
        $closed_selector, \%closed_clients, $closed_fd, $public_frame
    );
    1;
};
ok($write_ok && !%closed_clients,
    'a disconnected client cannot terminate the broker via SIGPIPE');

# Admission refusal is a private control byte, never a public payload. A
# failure after the ready byte must still return the generic worker error.
for my $case (['D', 1], ['Dextra', 0], ['X', 0], ['RD', 0]) {
    pipe(my $reader, my $writer) or die 'could not open admission status pipe';
    syswrite($writer, $case->[0]) == length($case->[0]) or die 'could not send admission status';
    close($writer);
    my $job = { reader => $reader, ready => 0, buffer => '' };
    Orm::Broker::Server::_read_persistence_job($job);
    is($job->{denied} // 0, $case->[1], 'only a standalone admission refusal can suppress a frame');
    close($reader);
}

SKIP: {
    skip 'isolated worker and process-group cases require Linux', 1 if $^O ne 'linux';
    my $admit = sub {
        open(my $lease, '<', __FILE__) or return undef;
        return $lease;
    };
    for my $stage (qw(identity status cli)) {
        my $slow_manager = Local::PersistenceManager->new($account);
        $slow_manager->{block_stage} = $stage;
        my ($marker_handle, $marker_path) = tempfile();
        close($marker_handle);
        unlink($marker_path);
        $slow_manager->{marker_path} = $marker_path;
        my $slow_inventory = Orm::Broker::FleetInventory->new(
            resolver => $resolver, instance_manager => $slow_manager,
        );
        socketpair(my $broker_client, my $request_client, AF_UNIX, SOCK_STREAM, 0)
            or die "could not open client fixture: $!";
        my $client_fd = fileno($broker_client);
        my $started = clock_gettime(CLOCK_MONOTONIC);
        my $job = Orm::Broker::Server::_start_persistence_job(
            'ormfixture', $client_fd, $admit, sub {
                return Orm::Broker::Handler->handle_frame(
                    $frame, 0, undef, undef, $slow_inventory
                );
            }, 1.0,
        );
        ok(defined($job), "$stage probe starts in an isolated child");
        next if !defined($job);
        cmp_ok(clock_gettime(CLOCK_MONOTONIC) - $started, '<', 0.7,
            "$stage probe does not block the broker while starting");
        my $worker_fd = fileno($job->{reader});
        my %worker_jobs = ($worker_fd => $job);
        my %worker_clients = ($client_fd => { socket => $broker_client });
        my $selector = IO::Select->new($job->{reader});
        while (!-e $marker_path && clock_gettime(CLOCK_MONOTONIC) - $started < 0.8) {
            for my $ready ($selector->can_read(0.01)) {
                Orm::Broker::Server::_read_persistence_job($job)
                    if fileno($ready) == $worker_fd;
            }
        }
        ok(-e $marker_path, "$stage stage was actually entered before timeout");
        socketpair(my $other_reader, my $other_writer, AF_UNIX, SOCK_STREAM, 0)
            or die "could not open unrelated client fixture: $!";
        $selector->add($other_reader);
        syswrite($other_writer, 'x');
        my @readable = $selector->can_read(0.1);
        ok(scalar(grep { fileno($_) == fileno($other_reader) } @readable),
            "$stage selector reports an unrelated socket while the worker is pending");
        $selector->remove($other_reader);
        close($other_reader);
        close($other_writer);
        while (%worker_jobs && clock_gettime(CLOCK_MONOTONIC) - $started < 2.0) {
            for my $ready ($selector->can_read(0.02)) {
                next if fileno($ready) != $worker_fd;
                my $state = Orm::Broker::Server::_read_persistence_job($job);
                if ($state eq 'eof') {
                    $selector->remove($job->{reader});
                } elsif ($state eq 'error') {
                    Orm::Broker::Server::_finish_persistence_job(
                        $selector, \%worker_clients, \%worker_jobs, $worker_fd, undef
                    );
                }
            }
            Orm::Broker::Server::_progress_persistence_jobs(
                $selector, \%worker_clients, \%worker_jobs,
                clock_gettime(CLOCK_MONOTONIC),
            );
        }
        ok(!%worker_jobs && clock_gettime(CLOCK_MONOTONIC) - $started < 2.0,
            "$stage probe is terminated at the aggregate deadline");
        Orm::Broker::Server::_finish_persistence_job(
            $selector, \%worker_clients, \%worker_jobs, $worker_fd, undef
        ) if %worker_jobs;
        my $response = '';
        my $response_selector = IO::Select->new($request_client);
        sysread($request_client, $response, 1024)
            if $response_selector->can_read(0.2);
        is($response, encode_response({
            error => 'operation_failed', success => JSON::PP::false, version => 1,
        }), "$stage timeout returns only a fixed error");
        close($request_client);
        unlink($marker_path);
    }

    # A worker may close its pipe just before _exit(0). EOF is pending until
    # the parent observes a clean nonblocking reap, so this valid reply must
    # survive that ordering rather than being replaced with an error.
    socketpair(my $broker_client, my $request_client, AF_UNIX, SOCK_STREAM, 0)
        or die "could not open success client fixture: $!";
    my $client_fd = fileno($broker_client);
    my $job = Orm::Broker::Server::_start_persistence_job(
        'ormfixture', $client_fd, $admit, sub { return $public_frame }, 1.5,
    );
    ok(defined($job), 'clean worker starts in an isolated child');
    if (defined($job)) {
        my $worker_fd = fileno($job->{reader});
        my %worker_jobs = ($worker_fd => $job);
        my %worker_clients = ($client_fd => { socket => $broker_client });
        my $selector = IO::Select->new($job->{reader});
        my $started = clock_gettime(CLOCK_MONOTONIC);
        while (%worker_jobs && clock_gettime(CLOCK_MONOTONIC) - $started < 2.0) {
            for my $ready ($selector->can_read(0.02)) {
                next if fileno($ready) != $worker_fd;
                my $state = Orm::Broker::Server::_read_persistence_job($job);
                if ($state eq 'eof') {
                    $selector->remove($job->{reader});
                } elsif ($state eq 'error') {
                    Orm::Broker::Server::_finish_persistence_job(
                        $selector, \%worker_clients, \%worker_jobs, $worker_fd, undef
                    );
                }
            }
            Orm::Broker::Server::_progress_persistence_jobs(
                $selector, \%worker_clients, \%worker_jobs,
                clock_gettime(CLOCK_MONOTONIC),
            );
        }
        ok(!%worker_jobs, 'clean worker is reaped without blocking the broker');
        Orm::Broker::Server::_finish_persistence_job(
            $selector, \%worker_clients, \%worker_jobs, $worker_fd, undef
        ) if %worker_jobs;
        my $response = '';
        my $response_selector = IO::Select->new($request_client);
        sysread($request_client, $response, 1024)
            if $response_selector->can_read(0.2);
        is($response, $public_frame, 'clean EOF forwards the verified public reply');
    }
    close($request_client);
}

done_testing();
