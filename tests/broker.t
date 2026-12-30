use strict;
use warnings;
use Errno qw(EIO ENOSPC);
use Test::More;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use Fcntl qw(:mode :flock);
use IO::Socket::UNIX;
use MIME::Base64 qw(encode_base64);
use POSIX qw(mkfifo);
use Socket qw(AF_UNIX SOCK_STREAM PF_UNSPEC);
use lib 'src';
use Orm::Broker::AccountResolver;
use Orm::Broker::Handler;
use Orm::Broker::BackendPolicy;
use Orm::Broker::ProviderPolicy;
use Orm::Broker::InstanceManager;
use Orm::Broker::FleetInventory;
use Orm::Broker::PeerCredentials;
use Orm::Broker::Server;
use Orm::Broker::Protocol qw(parse_request encode_response max_frame_bytes);

{
    package Local::ProvisionFixtureResolver;
    sub resolve_name {
        my ($self, $name) = @_;
        return undef if !defined($name) || ref($name);
        return $name eq 'ormtest' ? $self->{base}->resolve_name($name)
            : exists($self->{fixtures}->{$name}) ? $self->{fixtures}->{$name}->resolve_name($name) : undef;
    }
    sub username_in_use { return $_[0]->{base}->username_in_use($_[1]); }
    sub uid_in_use { return $_[0]->{base}->uid_in_use($_[1]); }
    sub gid_in_use { return $_[0]->{base}->gid_in_use($_[1]); }
}

my $maintenance_dir = tempdir('orm-maintenance-admission-XXXXXX', TMPDIR => 1, CLEANUP => 1);
chmod 0700, $maintenance_dir or die "could not secure maintenance fixture directory: $!";
my $maintenance_lock_path = "$maintenance_dir/maintenance.lock";
my $maintenance_marker_path = "$maintenance_dir/maintenance.json";
open my $maintenance_lock_file, '>', $maintenance_lock_path
    or die "could not create maintenance lock fixture: $!";
close $maintenance_lock_file or die "could not close maintenance lock fixture: $!";
chmod 0600, $maintenance_lock_path or die "could not secure maintenance lock fixture: $!";
my @maintenance_directory_stat = stat($maintenance_dir);
my $maintenance_uid = $<;
my $maintenance_gid = $maintenance_directory_stat[5];
{
    package Local::PermitBackupRate;
    sub new { return bless {}, $_[0]; }
    sub reserve {
        my ($self, $accounts) = @_;
        return { status => 'ok', tokens => { map { $_->{name} => bless({}, 'Local::PermitBackupRateToken') } @{$accounts} }, limited => {} };
    }
    sub consume { return 1; }
}
my $admission = Orm::Broker::Server::_acquire_maintenance_admission(
    $maintenance_lock_path, $maintenance_marker_path, $maintenance_uid, $maintenance_gid
);
ok(defined($admission), 'admit requests through a root-private maintenance lock when no journal exists');
close $admission if defined $admission;

my $startup_action_called = 0;
my $startup_lock_check = Orm::Broker::Server::_with_maintenance_admission(
    $maintenance_lock_path, $maintenance_marker_path, $maintenance_uid, $maintenance_gid,
    sub {
        $startup_action_called = 1;
        open my $writer, '+<', $maintenance_lock_path
            or die "could not open maintenance lock from startup fixture: $!";
        my $exclusive_entered = flock($writer, LOCK_EX | LOCK_NB);
        flock($writer, LOCK_UN) if $exclusive_entered;
        close $writer or die "could not close maintenance lock startup fixture: $!";
        return $exclusive_entered ? 1 : 0;
    }
);
ok($startup_action_called && defined($startup_lock_check) && !$startup_lock_check,
    'hold shared maintenance admission while the startup callback binds and validates the listener');

for my $name (qw(uninstall-transaction uninstall-transaction.partial uninstall-timer-journal.tmp)) {
    my $path = "$maintenance_dir/$name";
    symlink('missing', $path) or die 'could not create unresolved uninstall fixture';
    ok(!defined(Orm::Broker::Server::_acquire_maintenance_admission(
        $maintenance_lock_path, $maintenance_marker_path, $maintenance_uid, $maintenance_gid
    )), "deny ordinary requests during $name");
    my $listener = Orm::Broker::Server::_acquire_maintenance_admission(
        $maintenance_lock_path, $maintenance_marker_path, $maintenance_uid, $maintenance_gid, 1
    );
    ok(defined($listener), 'allow recovery to bind its listener');
    close $listener if defined $listener;
    unlink $path or die 'could not clear unresolved uninstall fixture';
}
my $retired = "$maintenance_dir/.uninstall-transaction-retired-12345";
mkdir $retired, 0700 or die 'could not create retired fixture';
my $reopened = Orm::Broker::Server::_acquire_maintenance_admission(
    $maintenance_lock_path, $maintenance_marker_path, $maintenance_uid, $maintenance_gid
);
ok(defined($reopened), 'retired transaction permits ordinary work');
close $reopened if defined $reopened;
rmdir $retired or die 'could not clear retired fixture';

my $saved_maintenance_lock_path = "$maintenance_lock_path.saved";
rename $maintenance_lock_path, $saved_maintenance_lock_path
    or die "could not isolate regular maintenance lock fixture: $!";
ok(mkfifo($maintenance_lock_path, 0600), 'create a FIFO maintenance-lock fixture');
ok(!defined(Orm::Broker::Server::_acquire_maintenance_admission(
    $maintenance_lock_path, $maintenance_marker_path, $maintenance_uid, $maintenance_gid
)), 'reject a FIFO maintenance lock without waiting for a writer');
unlink $maintenance_lock_path or die "could not remove FIFO maintenance lock fixture: $!";
rename $saved_maintenance_lock_path, $maintenance_lock_path
    or die "could not restore regular maintenance lock fixture: $!";

open my $maintenance_marker, '>', $maintenance_marker_path
    or die "could not create maintenance marker fixture: $!";
print {$maintenance_marker} "{\"schema\":\"orm-maintenance-v1\",\"phase\":\"draining\"}\n";
close $maintenance_marker or die "could not close maintenance marker fixture: $!";
chmod 0600, $maintenance_marker_path or die "could not secure maintenance marker fixture: $!";
ok(!defined(Orm::Broker::Server::_acquire_maintenance_admission(
    $maintenance_lock_path, $maintenance_marker_path, $maintenance_uid, $maintenance_gid
)), 'refuse broker requests while a durable maintenance marker exists');
my $blocked_startup_called = 0;
my $blocked_startup = Orm::Broker::Server::_with_maintenance_admission(
    $maintenance_lock_path, $maintenance_marker_path, $maintenance_uid, $maintenance_gid,
    sub { $blocked_startup_called = 1; return 1; }
);
ok(!defined($blocked_startup) && !$blocked_startup_called,
    'refuse service startup before socket bind while a durable maintenance marker exists');
unlink $maintenance_marker_path or die "could not remove maintenance marker fixture: $!";

my $lifecycle_lock_path = "$maintenance_dir/lifecycle.lock";
open my $lifecycle_lock, '>', $lifecycle_lock_path or die "could not create lifecycle lock fixture: $!";
close $lifecycle_lock or die "could not close lifecycle lock fixture: $!";
chmod 0600, $lifecycle_lock_path or die "could not secure lifecycle lock fixture: $!";
open $lifecycle_lock, '+<', $lifecycle_lock_path or die "could not open lifecycle lock fixture: $!";
flock($lifecycle_lock, LOCK_EX | LOCK_NB) or die "could not hold lifecycle lock fixture: $!";
open my $coordinator_admission, '+<', $maintenance_lock_path
    or die "could not open coordinator admission descriptor fixture: $!";
my $coordinator_pid = $$;
open my $process_stat, '<', "/proc/$$/stat" or die "could not read coordinator process identity: $!";
my $process_stat_line = <$process_stat>;
close $process_stat or die "could not close coordinator process identity: $!";
$process_stat_line =~ /\A[0-9]+ \(.*\) (.*)\z/s or die "could not parse coordinator process identity";
my @process_stat_fields = split /\s+/, $1;
my $coordinator_start_ticks = $process_stat_fields[19];
$coordinator_start_ticks =~ /\A[1-9][0-9]*\z/ or die "coordinator process start identity is invalid";
my $job_id = 'a' x 32;
my $digest = 'b' x 64;
my $candidate_version = '0.2.0';
my $coordinator_identity = {
    coordinator_pid => "$coordinator_pid",
    coordinator_start_ticks => "$coordinator_start_ticks",
    lifecycle_fd => "" . fileno($lifecycle_lock),
    admission_fd => "" . fileno($coordinator_admission),
};
my $maintenance_journal = {
    schema => 'orm-maintenance-journal-v1', phase => 'broker_starting',
    job_id => $job_id, candidate_version => $candidate_version,
    artifact_sha256 => $digest, preview_plan_sha256 => $digest,
    %{$coordinator_identity},
};
my $maintenance_startup_marker = {
    schema => 'orm-maintenance-marker-v1', phase => 'broker_starting',
    job_id => $job_id, candidate_version => $candidate_version,
    artifact_sha256 => $digest, preview_plan_sha256 => $digest,
    %{$coordinator_identity},
};
for my $fixture ([$maintenance_marker_path, $maintenance_startup_marker],
    ["$maintenance_dir/maintenance.journal.json", $maintenance_journal]) {
    open my $fixture_file, '>', $fixture->[0] or die "could not create startup authorization fixture: $!";
    print {$fixture_file} JSON::PP->new->canonical->encode($fixture->[1]), "\n";
    close $fixture_file or die "could not close startup authorization fixture: $!";
    chmod 0600, $fixture->[0] or die "could not secure startup authorization fixture: $!";
}
my $fenced_startup_called = 0;
my $fenced_startup = Orm::Broker::Server::_with_maintenance_admission(
    $maintenance_lock_path, $maintenance_marker_path, $maintenance_uid, $maintenance_gid,
    sub { $fenced_startup_called = 1; return 1; }, 1, $lifecycle_lock_path
);
ok($fenced_startup_called && defined($fenced_startup) && $fenced_startup,
    'allow only the verified broker_starting phase while the live coordinator holds the lifecycle lock');
ok(!defined(Orm::Broker::Server::_acquire_maintenance_admission(
    $maintenance_lock_path, $maintenance_marker_path, $maintenance_uid, $maintenance_gid
)), 'keep ordinary broker requests blocked during the fenced broker startup phase');
my $saved_startup_marker = "$maintenance_marker_path.saved";
rename $maintenance_marker_path, $saved_startup_marker or die "could not save startup marker fixture: $!";
open my $invalid_startup_marker, '>', $maintenance_marker_path or die "could not create invalid startup marker fixture: $!";
print {$invalid_startup_marker} "{\"schema\":\"orm-maintenance-marker-v1\",\"phase\":\"broker_starting\",\"job_id\":\"", 'c' x 32, "\"}\n";
close $invalid_startup_marker or die "could not close invalid startup marker fixture: $!";
chmod 0600, $maintenance_marker_path or die "could not secure invalid startup marker fixture: $!";
ok(!defined(Orm::Broker::Server::_acquire_maintenance_admission(
    $maintenance_lock_path, $maintenance_marker_path, $maintenance_uid, $maintenance_gid, 1, $lifecycle_lock_path
)), 'reject a broker_starting marker without a matching durable journal and live coordinator descriptors');
unlink $maintenance_marker_path or die "could not remove invalid startup marker fixture: $!";
rename $saved_startup_marker, $maintenance_marker_path or die "could not restore startup marker fixture: $!";
unlink $maintenance_marker_path or die "could not remove startup marker fixture: $!";
unlink "$maintenance_dir/maintenance.journal.json" or die "could not remove startup journal fixture: $!";
flock($lifecycle_lock, LOCK_UN) or die "could not unlock lifecycle lock fixture: $!";
close $lifecycle_lock or die "could not close lifecycle lock fixture: $!";
close $coordinator_admission or die "could not close coordinator admission descriptor fixture: $!";

open my $maintenance_busy_lock, '+<', $maintenance_lock_path
    or die "could not open maintenance lock fixture for contention: $!";
flock($maintenance_busy_lock, LOCK_EX | LOCK_NB)
    or die "could not acquire maintenance lock fixture exclusively: $!";
ok(!defined(Orm::Broker::Server::_acquire_maintenance_admission(
    $maintenance_lock_path, $maintenance_marker_path, $maintenance_uid, $maintenance_gid
)), 'refuse new broker requests while updater holds the admission lock');
flock($maintenance_busy_lock, LOCK_UN) or die "could not unlock maintenance fixture: $!";
close $maintenance_busy_lock or die "could not close maintenance fixture: $!";

chmod 0644, $maintenance_lock_path or die "could not weaken maintenance fixture lock: $!";
ok(!defined(Orm::Broker::Server::_acquire_maintenance_admission(
    $maintenance_lock_path, $maintenance_marker_path, $maintenance_uid, $maintenance_gid
)), 'fail closed when the maintenance lock has group or world access');
chmod 0600, $maintenance_lock_path or die "could not restore maintenance fixture lock: $!";
link $maintenance_lock_path, "$maintenance_lock_path.link"
    or die "could not create linked maintenance fixture lock: $!";
ok(!defined(Orm::Broker::Server::_acquire_maintenance_admission(
    $maintenance_lock_path, $maintenance_marker_path, $maintenance_uid, $maintenance_gid
)), 'fail closed when the maintenance lock has multiple hard links');
unlink "$maintenance_lock_path.link" or die "could not remove linked maintenance fixture lock: $!";

my $request = '{"operation":"identity","version":1}' . "\n";
is(parse_request($request)->{operation}, 'identity', 'accept the one canonical identity request');
for my $operation (qw(instance.status instance.auth.status instance.auth.rotate instance.auth.disable instance.provision instance.start instance.stop instance.restart provider.cache.install.allowed provider.exposure provider.branding provider.resellers)) {
    my $frame = '{"operation":"' . $operation . '","version":1}' . "\n";
is(parse_request($frame)->{operation}, $operation, "accept fixed operation $operation");
}
ok(!parse_request('{"operation":"instance.restart","username":"other","version":1}' . "\n"),
    'reject a caller-selected account in a restart frame');
is(parse_request('{"operation":"fleet.summary","version":1}' . "\n")->{operation},
    'fleet.summary', 'accept the fixed root fleet summary request');
is(parse_request('{"operation":"fleet.summary.v2","version":1}' . "\n")->{operation},
    'fleet.summary.v2', 'accept the fixed versioned root fleet summary request');
is(Orm::Broker::Server::_rate_bucket_for({ operation => 'fleet.summary.v2' }, 1),
    Orm::Broker::Server::_rate_bucket_for({ operation => 'fleet.summary' }, 1),
    'share the rate limit between legacy and versioned fleet summaries');
is(parse_request('{"operation":"fleet.summary.v3","version":1}' . "\n")->{operation},
    'fleet.summary.v3', 'accept the v3 summary request');
my $fleet_settings_preview_frame = '{"operation":"fleet.settings.preview","username":"ormtest","version":1}' . "\n";
is(parse_request($fleet_settings_preview_frame)->{username}, 'ormtest',
    'accept a root settings preview for one named account');
my $fleet_settings_revision = 'a' x 64;
my $fleet_settings_apply_frame = '{"confirmed":true,"maxclients":50,"maxmemory_policy":"allkeys-lru","memory_mib":48,"operation":"fleet.settings.apply","revision":"'
    . $fleet_settings_revision . '","timeout":0,"username":"ormtest","version":1}' . "\n";
is(parse_request($fleet_settings_apply_frame)->{memory_mib}, 48,
    'accept only a confirmed bounded settings change with a snapshot revision');
ok(!parse_request($fleet_settings_apply_frame =~ s/"confirmed":true/"confirmed":false/r)
    && !parse_request($fleet_settings_apply_frame =~ s/"memory_mib":48/"memory_mib":65/r)
    && !parse_request($fleet_settings_apply_frame =~ s/"maxclients":50/"maxclients":101/r)
    && !parse_request($fleet_settings_apply_frame =~ s/"revision":"[a-f0-9]{64}"/"revision":"stale"/r)
    && !parse_request($fleet_settings_apply_frame =~ s/"username":"ormtest"/"username":"..\/root"/r)
    && !parse_request($fleet_settings_apply_frame =~ s/"timeout":0/"timeout":301/r)
    && !parse_request($fleet_settings_apply_frame =~ s/"version":1/"extra":1,"version":1/r),
    'reject unconfirmed, unsafe, over-cap, and noncanonical WHM setting frames');
is(Orm::Broker::Server::_rate_bucket_for({ operation => 'fleet.summary.v3' }, 1),
    Orm::Broker::Server::_rate_bucket_for({ operation => 'fleet.summary' }, 1), 'share the v3 summary rate limit');
my $auto_provision_frame = '{"operation":"fleet.auto_provision","username":"ormauto","version":1}' . "\n";
is(parse_request($auto_provision_frame)->{username}, 'ormauto',
    'accept the canonical root account-create provisioning frame');
ok(!parse_request('{"operation":"fleet.auto_provision","username":"../root","version":1}' . "\n")
    && !parse_request('{"operation":"fleet.auto_provision","username":"ormauto","plan":"starter","version":1}' . "\n")
    && !parse_request('{"username":"ormauto","operation":"fleet.auto_provision","version":1}' . "\n"),
    'reject unsafe, caller-selected package, and noncanonical automatic-provisioning frames');
my $account_removed_frame = '{"operation":"fleet.account_removed","username":"ormgone","version":1}' . "\n";
is(parse_request($account_removed_frame)->{username}, 'ormgone',
    'accept the canonical root account-removal cleanup frame');
ok(!parse_request('{"operation":"fleet.account_removed","username":"../root","version":1}' . "\n")
    && !parse_request('{"operation":"fleet.account_removed","username":"ormgone","extra":1,"version":1}' . "\n")
    && !parse_request('{"username":"ormgone","operation":"fleet.account_removed","version":1}' . "\n"),
    'reject unsafe, extra-field, and noncanonical account-removal frames');
is(Orm::Broker::Server::_rate_bucket_for({
    operation => 'fleet.account_removed', username => 'ormgone',
}, 60), 'fleet.account_removed:ormgone', 'rate-limit account cleanup independently per username');
is(parse_request('{"operation":"provider.cache.install.allowed","version":1}' . "\n")->{operation},
    'provider.cache.install.allowed', 'accept an account-scoped provider cache policy query');
is(Orm::Broker::Server::_rate_bucket_for({ operation => 'provider.cache.install.allowed' }, 1),
    'provider.cache.install.allowed', 'rate-limit provider cache policy checks independently');
is(parse_request('{"operation":"provider.events.status","version":1}' . "\n")->{operation},
    'provider.events.status', 'accept root provider event configuration status');
is(parse_request('{"operation":"provider.events.queue.status","version":1}' . "\n")->{operation},
    'provider.events.queue.status', 'accept root provider event queue status');
is(parse_request('{"backend":"redis","operation":"provider.backend.selected","version":1}' . "\n")->{backend},
    'redis', 'accept fixed backend selection telemetry');
ok(!parse_request('{"backend":"other","operation":"provider.backend.selected","version":1}' . "\n"),
    'reject unsupported backend telemetry values');
my $event_config_request = '{"destination":"https://hooks.example.net/orm","enabled":true,"operation":"provider.events.configure","rotate_key":false,"version":1}' . "\n";
my $parsed_event_config = parse_request($event_config_request);
ok($parsed_event_config && $parsed_event_config->{enabled} && !$parsed_event_config->{rotate_key}
    && $parsed_event_config->{destination} eq 'https://hooks.example.net/orm',
    'accept the fixed-shape root event configuration request');
ok(!parse_request('{"destination":"https://hooks.example.net/orm?token=x","enabled":true,"operation":"provider.events.configure","rotate_key":false,"version":1}' . "\n")
    && !parse_request('{"destination":"https://hooks.example.net/orm","enabled":true,"operation":"provider.events.configure","rotate_key":false,"signing_key":"secret","version":1}' . "\n"),
    'reject query strings and caller-supplied signing key material');
my $batch_create = parse_request('{"operation":"fleet.backup.batch.create","targets":["acct01","acct02"],"version":1}' . "\n");
ok($batch_create && $batch_create->{operation} eq 'fleet.backup.batch.create'
    && $batch_create->{targets}[1]->{username} eq 'acct02', 'accept a bounded batch snapshot request');
my $batch_restore = parse_request('{"operation":"fleet.backup.batch.restore","targets":[{"backup_id":"snapshot-1794760000-a1b2c3d4.rdb","username":"acct01"}],"version":1}' . "\n");
ok($batch_restore && $batch_restore->{targets}[0]->{backup_id} eq 'snapshot-1794760000-a1b2c3d4.rdb',
    'accept only account-scoped snapshot IDs in a batch restore');
ok(!parse_request('{"operation":"fleet.backup.batch.create","targets":["acct01","acct01"],"version":1}' . "\n")
    && !parse_request('{"operation":"fleet.backup.batch.restore","targets":[{"backup_id":"snapshot-1794760000-a1b2c3d4.rdb","username":"acct01"},{"backup_id":"snapshot-1794760000-a1b2c3d4.rdb","username":"acct01"}],"version":1}' . "\n")
    && !parse_request('{"operation":"fleet.backup.batch.create","targets":["acct01","acct02","acct03"],"version":1}' . "\n"),
    'reject duplicate and oversized fleet batch targets');
my $plan_request = parse_request('{"offset":16,"operation":"fleet.backup.plan","version":1}' . "\n");
ok($plan_request && $plan_request->{operation} eq 'fleet.backup.plan'
    && $plan_request->{offset} == 16, 'accept a fixed bounded read-only fleet backup plan request');
ok(!parse_request('{"offset":10001,"operation":"fleet.backup.plan","version":1}' . "\n")
    && !parse_request('{"offset":16,"operation":"fleet.backup.plan","scope":"all","version":1}' . "\n")
    && !parse_request('{"operation":"fleet.backup.plan","offset":16,"version":1}' . "\n"),
    'reject oversized, extended, and noncanonical backup plan frames');
is(parse_request('{"operation":"instance.metrics","version":1}' . "\n")->{operation},
    'instance.metrics', 'accept the fixed instance metrics request');
for my $operation (qw(backup.list backup.create)) {
    is(parse_request('{"operation":"' . $operation . '","version":1}' . "\n")->{operation},
        $operation, "accept fixed $operation request");
}
is(parse_request('{"operation":"fleet.backup.create","username":"acct01","version":1}' . "\n")->
    { operation }, 'fleet.backup.create', 'accept a canonical root fleet backup request');
my $fleet_diagnostics_request = '{"command_class":"info_memory","operation":"fleet.diagnostics","username":"acct01","version":1}' . "\n";
is(parse_request($fleet_diagnostics_request)->{command_class}, 'info_memory',
    'accept a canonical fixed read-only diagnostics command class');
my $fleet_command_arguments = ['SET', 'cache key', "line\none", "binary\0value"];
my $fleet_command_frame = '{"command_b64":['
    . join(',', map { '"' . encode_base64($_, '') . '"' } @{$fleet_command_arguments})
    . '],"confirmed":true,"operation":"fleet.command","username":"acct01","version":1}' . "\n";
is_deeply(parse_request($fleet_command_frame)->{command}, $fleet_command_arguments,
    'accept bounded base64 Redis argv without shell parsing');
ok(!parse_request($fleet_command_frame =~ s/"confirmed":true/"confirmed":false/r)
    && !parse_request($fleet_command_frame =~ s/"confirmed":true/"confirmed":true,"extra":1/r),
    'require an explicit confirmation and exact command request schema');
ok(!parse_request('{"command_b64":["MWJhZA=="],"confirmed":true,"operation":"fleet.command","username":"acct01","version":1}' . "\n")
    && !parse_request('{"command_b64":["%%%="],"confirmed":true,"operation":"fleet.command","username":"acct01","version":1}' . "\n"),
    'reject invalid command tokens and noncanonical base64 arguments');
for my $command_class (qw(ping info_server info_memory info_clients info_stats info_commandstats slowlog dbsize)) {
    is(parse_request('{"command_class":"' . $command_class . '","operation":"fleet.diagnostics","username":"acct01","version":1}' . "\n")
        ->{command_class}, $command_class, "accept the fixed $command_class diagnostic class");
}
ok(!parse_request('{"command_class":"info_commandstats","command":"INFO","operation":"fleet.diagnostics","username":"acct01","version":1}' . "\n"),
    'reject caller-provided Redis commands for command-stat visibility');
my $fleet_restore = parse_request('{"backup_id":"snapshot-1794760000-a1b2c3d4.rdb","operation":"fleet.backup.restore","username":"acct01","version":1}' . "\n");
ok($fleet_restore && $fleet_restore->{backup_id} eq 'snapshot-1794760000-a1b2c3d4.rdb'
    && $fleet_restore->{username} eq 'acct01', 'accept a canonical account-scoped fleet restore request');
my $fleet_migration_request = '{"operation":"fleet.migrate","target_backend":"valkey","username":"acct01","version":1,"writes_quiesced":true}' . "\n";
my $fleet_migration = parse_request($fleet_migration_request);
ok($fleet_migration && $fleet_migration->{operation} eq 'fleet.migrate'
    && $fleet_migration->{target_backend} eq 'valkey' && $fleet_migration->{writes_quiesced},
    'accept only an acknowledged root Redis-to-Valkey migration request');
my $fleet_auth_rotate = parse_request('{"operation":"fleet.auth.rotate","username":"acct01","version":1}' . "\n");
ok($fleet_auth_rotate && $fleet_auth_rotate->{operation} eq 'fleet.auth.rotate'
    && $fleet_auth_rotate->{username} eq 'acct01', 'accept a fixed root AUTH rotation request');
ok(!parse_request('{"operation":"fleet.auth.rotate","secret":"chosen","username":"acct01","version":1}' . "\n"),
    'reject client-selected AUTH secrets');
for my $range (qw(24h 7d)) {
    is(parse_request('{"operation":"metrics.history","range":"' . $range . '","version":1}' . "\n")->{range},
        $range, "accept a canonical $range metrics history request");
}
my $restore_request = '{"backup_id":"snapshot-1794760000-a1b2c3d4.rdb","operation":"backup.restore","version":1}' . "\n";
is(parse_request($restore_request)->{operation}, 'backup.restore', 'accept a canonical selected-backup restore request');
is(parse_request($restore_request)->{backup_id}, 'snapshot-1794760000-a1b2c3d4.rdb', 'retain only the selected snapshot identifier');
my $config_request = '{"maxclients":50,"maxmemory_policy":"allkeys-lru","memory_mib":48,"operation":"instance.configure","timeout":0,"version":1}' . "\n";
my $parsed_config = parse_request($config_request);
ok($parsed_config && $parsed_config->{operation} eq 'instance.configure'
    && $parsed_config->{memory_mib} == 48 && $parsed_config->{maxclients} == 50,
    'accept the canonical bounded instance configuration request');
for my $preset (qw(wordpress laravel magento session generic)) {
    my $frame = '{"operation":"instance.provision","preset":"' . $preset . '","version":1}' . "\n";
    is(parse_request($frame)->{preset}, $preset, "accept the fixed $preset provisioning preset");
    for my $mode (qw(redis valkey)) {
        my $preview = '{"expected_backend":"' . $mode . '",' . substr($frame, 1);
        is_deeply(parse_request($preview), {
            expected_backend => $mode, operation => 'instance.provision', preset => $preset, version => 1,
        }, "carry the $mode precondition and $preset preset together");
    }
}
for my $invalid (
    '', '{}', $request . "\n", '{"version":1,"operation":"identity"}' . "\n",
    '{"operation":"identity","version":2}' . "\n", ('x' x (max_frame_bytes() + 1)),
    '{"expected_backend":"auto","operation":"instance.provision","preset":"generic","version":1}' . "\n",
    '{"expected_backend":"redis","operation":"instance.start","preset":"generic","version":1}' . "\n",
    '{"expected_backend":"redis","operation":"instance.provision","version":1}' . "\n",
    '{"expected_backend":"valkey","operation":"instance.provision","preset":"generic","username":"fixture","version":1}' . "\n",
    '{"operation":"instance.provision","preset":"../../root","version":1}' . "\n",
    '{"operation":"instance.start","preset":"generic","version":1}' . "\n",
    '{"operation":"instance.auth.rotate","secret":"client-chosen","version":1}' . "\n",
    '{"maxclients":50,"maxmemory_policy":"allkeys-lru","memory_mib":65,"operation":"instance.configure","timeout":0,"version":1}' . "\n",
    '{"maxclients":50,"maxmemory_policy":"allkeys-lru","memory_mib":"48","operation":"instance.configure","timeout":0,"version":1}' . "\n",
    '{"maxclients":101,"maxmemory_policy":"allkeys-lru","memory_mib":48,"operation":"instance.configure","timeout":0,"version":1}' . "\n",
    '{"maxclients":50,"maxmemory_policy":"arbitrary","memory_mib":48,"operation":"instance.configure","timeout":0,"version":1}' . "\n",
    '{"maxclients":50,"maxmemory_policy":"allkeys-lru","memory_mib":48,"operation":"instance.configure","timeout":301,"version":1}' . "\n",
    '{"operation":"instance.configure","maxclients":50,"maxmemory_policy":"allkeys-lru","memory_mib":48,"timeout":0,"version":1}' . "\n",
    '{"backup_id":"../other.rdb","operation":"backup.restore","version":1}' . "\n",
    '{"operation":"fleet.backup.create","username":"acct01","path":"/tmp/x","version":1}' . "\n",
    '{"operation":"fleet.summary","version":1,"scope":"all"}' . "\n",
    '{"operation":"fleet.backup.batch.create","targets":["acct01","../root"],"version":1}' . "\n",
    '{"command_class":"flushall","operation":"fleet.diagnostics","username":"acct01","version":1}' . "\n",
    '{"command":"INFO","command_class":"info_memory","operation":"fleet.diagnostics","username":"acct01","version":1}' . "\n",
    '{"backup_id":"../x.rdb","operation":"fleet.backup.restore","username":"acct01","version":1}' . "\n",
    '{"backup_id":"snapshot-1794760000-a1b2c3d4.rdb","operation":"backup.restore","path":"/tmp/other.rdb","version":1}' . "\n",
    '{"operation":"fleet.migrate","target_backend":"redis","username":"acct01","version":1,"writes_quiesced":true}' . "\n",
    '{"operation":"fleet.migrate","target_backend":"valkey","username":"acct01","version":1,"writes_quiesced":false}' . "\n",
    '{"operation":"fleet.migrate","target_backend":"valkey","username":"acct01","path":"/tmp/x","version":1,"writes_quiesced":true}' . "\n",
    '{"operation":"backup.restore","backup_id":"snapshot-1794760000-a1b2c3d4.rdb","version":1}' . "\n",
    '{"operation":"metrics.history","range":"30d","version":1}' . "\n",
    '{"range":"24h","operation":"metrics.history","version":1}' . "\n",
) {
    ok(!parse_request($invalid), 'reject a non-canonical or oversized request');
}
like(encode_response({ success => JSON::PP::true, version => 1 }), qr/\n\z/, 'responses end in one line feed');
ok(!encode_response([]), 'response encoder rejects non-object payloads');
ok(!encode_response({ payload => 'x' x 262144 }), 'response encoder rejects oversized broker frames');

my $tmp = tempdir(CLEANUP => 1);
my $account_root = "$tmp/accounts";
my @test_groups = split /\s+/, $);
my $test_gid = 0 + ($test_groups[0] // $<);
my $test_uid = 0 + $<;
if ($test_uid == 0) {
    my @unprivileged = getpwnam('nobody');
    die "root-run broker tests require the system nobody account" if @unprivileged < 4;
    ($test_uid, $test_gid) = @unprivileged[2, 3];
}
my $resolving_auto_account = 0;
make_path($account_root);
chmod(0755, $account_root) or die "chmod account root: $!";
my $account_file = "$account_root/ormtest";
open(my $file, '>', $account_file) or die "create account fixture: $!";
print {$file} "SHELL=/bin/bash\nPLAN=starter\nOWNER=reseller1\n";
close($file) or die "close account fixture: $!";
chmod(0644, $account_file) or die "chmod account fixture: $!";

my $resolver = Orm::Broker::AccountResolver->new(
    account_root => $account_root,
    expected_owner_uid => $<,
    restore_state_timeout => 1,
    lookup => sub {
        return { name => $resolving_auto_account ? 'ormauto' : 'ormtest', uid => $_[0], gid => $test_gid };
    },
    lookup_name => sub {
        return { name => $_[0], uid => 43210, gid => $test_gid } if $_[0] eq 'ormtest';
        return { name => $_[0], uid => $test_uid, gid => $test_gid } if $_[0] eq 'ormauto';
        return undef;
    },
);
is($resolver->resolve_uid(43210), 'ormtest', 'resolve a mapped UID through a trusted account record');
is_deeply($resolver->resolve_account(43210), { name => 'ormtest', uid => 43210, gid => $test_gid, plan => 'starter', owner => 'reseller1' }, 'resolve trusted UID, primary GID, package and owner');
is_deeply($resolver->resolve_name('ormtest'), { name => 'ormtest', uid => 43210, gid => $test_gid, plan => 'starter', owner => 'reseller1' },
    'resolve an administrator-selected account name through its trusted account record');
ok(!defined($resolver->resolve_name('../root')), 'reject unsafe target names before account lookup');
ok(!defined($resolver->resolve_name('missing')), 'reject names absent from trusted account lookup');
ok(!defined($resolver->resolve_uid(0)), 'reject root identity');
ok(!defined($resolver->resolve_uid(undef)), 'reject missing UID');

SKIP: {
    skip 'POSIX permission checks run on Linux CI', 1
        if $^O eq 'MSWin32' || ($^O eq 'cygwin' && $ENV{WINDIR});
    chmod(0666, $account_file) or die "make writable account fixture: $!";
    ok(!defined($resolver->resolve_uid(43210)), 'reject group/world-writable account file');
    chmod(0644, $account_file) or die "restore account fixture mode: $!";
}
unlink($account_file) or die "remove account fixture: $!";
SKIP: {
    skip 'POSIX symlink checks run on Linux CI', 1
        if $^O eq 'MSWin32' || ($^O eq 'cygwin' && $ENV{WINDIR});
    symlink("$tmp/outside", $account_file) or die "create symlink fixture: $!";
    ok(!defined($resolver->resolve_uid(43210)), 'reject a symlink account file');
    unlink($account_file) or die "remove symlink fixture: $!";
}
open($file, '>', $account_file) or die "recreate account fixture: $!";
print {$file} ('x' x 1_048_577);
close($file) or die "close oversized fixture: $!";
chmod(0644, $account_file) or die "chmod oversized fixture: $!";
ok(!defined($resolver->resolve_uid(43210)), 'reject oversized account file');
unlink($account_file) or die "remove oversized account fixture: $!";
open($file, '>', $account_file) or die "restore account fixture: $!";
print {$file} "SHELL=/bin/bash\nPLAN=starter\nOWNER=reseller1\n";
close($file) or die "close restored account fixture: $!";
chmod(0644, $account_file) or die "chmod restored account fixture: $!";

my $unsafe_resolver = Orm::Broker::AccountResolver->new(
    account_root => $account_root,
    expected_owner_uid => $<,
    lookup => sub { return { name => '../root', uid => $_[0], gid => $< }; },
);
ok(!defined($unsafe_resolver->resolve_uid(43210)), 'reject unsafe mapped account names');

my $denied = Orm::Broker::Handler->handle_frame($request, 0, $resolver);
like($denied, qr/"success":false/, 'handler denies root peer identity');
my $invalid = Orm::Broker::Handler->handle_frame('{}' . "\n", 43210, $resolver);
like($invalid, qr/"error":"invalid_request"/, 'handler returns a generic invalid-request response');
my $reseller_denied = Orm::Broker::Handler->handle_frame(
    '{"operation":"provider.resellers","version":1}' . "\n", 43210, $resolver,
);
like($reseller_denied, qr/"error":"not_authorized"/, 'reseller usage summary is root-only at the broker boundary');

my $etc_instances = "$tmp/etc/instances";
my $data_instances = "$tmp/var/lib/instances";
make_path($etc_instances, $data_instances);
chmod(0750, $etc_instances) or die "chmod instance config root: $!";
chmod(0700, $data_instances) or die "chmod instance data root: $!";
my $policy_path = "$tmp/etc/backend-policy.json";
open(my $policy_file, '>', $policy_path) or die "create backend policy: $!";
print {$policy_file} '{"backend":"redis","version":1}' . "\n";
close($policy_file) or die "close backend policy: $!";
chmod(0600, $policy_path) or die "chmod backend policy: $!";
my $policy = Orm::Broker::BackendPolicy->new(path => $policy_path, expected_owner_uid => $<);
is($policy->selected_backend(), 'redis', 'read a root-owned explicit backend policy');

my $provider_policy_path = "$tmp/etc/provider-policy.json";
my @policy_audit;
my $provider_policy = Orm::Broker::ProviderPolicy->new(
    path => $provider_policy_path,
    expected_owner_uid => $<,
    audit => sub { push @policy_audit, $_[0]; return 1; },
);
my $policy_account = { name => 'policyacct', uid => 43210, gid => $test_gid, plan => 'starter', owner => 'reseller1' };
my $default_decision = $provider_policy->provision_decision($policy_account, 64);
ok($default_decision && $default_decision->{allowed} && $default_decision->{mode} eq 'report-only'
    && $default_decision->{max_memory_mib} == 64, 'missing provider policy uses the non-blocking report-only default');
my $default_cache_decision = $provider_policy->cache_install_decision($policy_account);
ok($default_cache_decision && $default_cache_decision->{allowed},
    'allow account cache installation under the default report-only provider policy');
my $enforced_package_policy = {
    version => 1,
    mode => 'enforce',
    default => { enabled => JSON::PP::true, max_memory_mib => 64, backup_retention => 3 },
    packages => {
        starter => { enabled => JSON::PP::true, max_memory_mib => 16, backup_retention => 2 },
        blocked => { enabled => JSON::PP::false, max_memory_mib => 8, backup_retention => 2 },
    },
};
open(my $provider_policy_file, '>', $provider_policy_path) or die "create provider policy: $!";
print {$provider_policy_file} JSON::PP->new->canonical(1)->encode($enforced_package_policy) . "\n";
close($provider_policy_file) or die "close provider policy: $!";
chmod(0600, $provider_policy_path) or die "chmod provider policy: $!";
my $over_limit = $provider_policy->provision_decision($policy_account, 32);
ok($over_limit && !$over_limit->{allowed} && $over_limit->{violations}->[0] eq 'memory_limit_exceeded'
    && $over_limit->{max_memory_mib} == 16, 'enforce a package memory ceiling on new provisioning');
my $within_limit = $provider_policy->provision_decision($policy_account, 16);
ok($within_limit && $within_limit->{allowed}, 'allow provisioning within the package memory ceiling');
my $disabled_package = $provider_policy->provision_decision({%{$policy_account}, plan => 'blocked'}, 8);
ok($disabled_package && !$disabled_package->{allowed}
    && $disabled_package->{violations}->[0] eq 'package_disabled', 'deny new provisioning for a disabled package');
my $disabled_cache = $provider_policy->cache_install_decision({%{$policy_account}, plan => 'blocked'});
ok($disabled_cache && !$disabled_cache->{allowed}
    && $disabled_cache->{violations}->[0] eq 'package_disabled',
    'deny account cache installation when enforce mode disables the cPanel package');
my $config_limit = $provider_policy->memory_decision($policy_account, 32);
ok($config_limit && !$config_limit->{allowed}, 'enforce the package memory ceiling on later configuration requests');
$enforced_package_policy->{mode} = 'report-only';
open($provider_policy_file, '>', $provider_policy_path) or die "rewrite provider policy: $!";
print {$provider_policy_file} JSON::PP->new->canonical(1)->encode($enforced_package_policy) . "\n";
close($provider_policy_file) or die "close report-only provider policy: $!";
chmod(0600, $provider_policy_path) or die "chmod report-only provider policy: $!";
my $reported_only = $provider_policy->provision_decision({%{$policy_account}, plan => 'blocked'}, 32);
ok($reported_only && $reported_only->{allowed} && @{$reported_only->{violations}} == 2
    && $reported_only->{mode} eq 'warn' && @policy_audit == 5,
    'migrate version-one report-only policy to compatible warnings without blocking package provisioning');
my $reported_cache = $provider_policy->cache_install_decision({%{$policy_account}, plan => 'blocked'});
ok($reported_cache && $reported_cache->{allowed} && $reported_cache->{violations}->[0] eq 'package_disabled',
    'keep report-only provider policy non-blocking for account cache installation');
like($policy_audit[-1], qr/\Aprovider_policy actor_uid=43210 account=policyacct action=policy\.violation result=warn state=/,
    'emit provider policy violations with the trusted account actor and a fixed structured audit schema');
$enforced_package_policy->{version} = 3;
$enforced_package_policy->{mode} = 'enforce';
$enforced_package_policy->{exposure} = 'developer';
$enforced_package_policy->{resellers} = {
    reseller1 => { max_instances => 2, max_memory_mib => 64 },
};
$enforced_package_policy->{branding} = {
    product_name => 'Northstar Cache',
    logo_png_base64 => '',
    support_url => 'https://support.example.com/redis',
    preset => 'orm',
    primary_color => '#C92319',
    secondary_color => '#A91F18',
    surface_color => '#FFFFFF',
    text_color => '#172536',
    footer_visible => JSON::PP::true,
};
open(my $logo_file, '<', 'packaging/whm/icons/orm-whm.png') or die "read branded PNG fixture: $!";
binmode($logo_file);
my $logo_bytes = do { local $/; <$logo_file> };
close($logo_file) or die "close branded PNG fixture: $!";
$enforced_package_policy->{branding}->{logo_png_base64} = encode_base64($logo_bytes, '');
$enforced_package_policy->{packages}->{starter}->{max_memory_mib} = 64;
open($provider_policy_file, '>', $provider_policy_path) or die "write reseller provider policy: $!";
print {$provider_policy_file} JSON::PP->new->canonical(1)->encode($enforced_package_policy) . "\n";
close($provider_policy_file) or die "close reseller provider policy: $!";
chmod(0600, $provider_policy_path) or die "chmod reseller provider policy: $!";
is($provider_policy->exposure_mode(), 'developer', 'read the validated provider exposure tier');
is_deeply($provider_policy->branding_settings(), $enforced_package_policy->{branding},
    'read the validated product branding including a bounded PNG logo');
ok(Orm::Broker::ProviderPolicy::_valid_branding($enforced_package_policy->{branding}),
    'validate product branding at the broker policy boundary');
my $invalid_branding = { %{$enforced_package_policy->{branding}}, primary_color => '#FFFFFF' };
ok(!Orm::Broker::ProviderPolicy::_valid_branding($invalid_branding),
    'reject provider colors that do not meet the contrast minimum');
$invalid_branding = { %{$enforced_package_policy->{branding}}, surface_color => '#111111' };
ok(!Orm::Broker::ProviderPolicy::_valid_branding($invalid_branding),
    'reject a surface theme that makes its text unreadable');
$invalid_branding = { %{$enforced_package_policy->{branding}}, preset => 'unlisted' };
ok(!Orm::Broker::ProviderPolicy::_valid_branding($invalid_branding),
    'reject an unknown branding preset identifier');
$invalid_branding = { %{$enforced_package_policy->{branding}}, logo_png_base64 => encode_base64("\x89PNG\r\n\x1a\n" . pack('N', 13) . 'IHDR' . pack('N2', 16, 16), '') };
ok(!Orm::Broker::ProviderPolicy::_valid_branding($invalid_branding),
    'reject a truncated PNG at the broker policy boundary');
$invalid_branding = { %{$enforced_package_policy->{branding}}, support_url => 'https://bad..example.com/' };
ok(!Orm::Broker::ProviderPolicy::_valid_branding($invalid_branding),
    'reject malformed support hosts in the broker policy');
is_deeply($provider_policy->reseller_rules(), { reseller1 => { max_instances => 2, max_memory_mib => 64 } },
    'read exact reseller limits for the root WHM summary');
my $quota_at_boundary = $provider_policy->provision_decision($policy_account, 16,
    sub { return { instances => 1, memory_mib => 48 }; });
ok($quota_at_boundary && $quota_at_boundary->{allowed},
    'allow a new instance at the exact aggregate memory boundary and below the instance cap');
my $quota_memory_exceeded = $provider_policy->provision_decision($policy_account, 17,
    sub { return { instances => 1, memory_mib => 48 }; });
ok($quota_memory_exceeded && !$quota_memory_exceeded->{allowed}
    && $quota_memory_exceeded->{violations}->[0] eq 'reseller_memory_quota_exceeded',
    'enforce the aggregate reseller memory ceiling for new provisioning');
my $quota_instances_exceeded = $provider_policy->provision_decision($policy_account, 8,
    sub { return { instances => 2, memory_mib => 48 }; });
ok($quota_instances_exceeded && !$quota_instances_exceeded->{allowed}
    && $quota_instances_exceeded->{violations}->[0] eq 'reseller_instance_quota_exceeded',
    'enforce the reseller instance ceiling at its exact boundary');
my $quota_usage_unavailable = $provider_policy->provision_decision($policy_account, 8, sub { return undef; });
ok($quota_usage_unavailable && !$quota_usage_unavailable->{allowed}
    && $quota_usage_unavailable->{violations}->[0] eq 'reseller_usage_unavailable',
    'fail closed when enforced reseller usage cannot be established');
my $existing_memory_change = $provider_policy->memory_decision($policy_account, 64);
ok($existing_memory_change && $existing_memory_change->{allowed},
    'do not apply new-instance reseller quotas to existing instance configuration changes');
$enforced_package_policy->{version} = 5;
$enforced_package_policy->{default}->{max_clients} = 100;
$enforced_package_policy->{default}->{max_databases} = 16;
$enforced_package_policy->{packages}->{starter}->{max_clients} = 40;
$enforced_package_policy->{packages}->{starter}->{max_databases} = 6;
$enforced_package_policy->{packages}->{blocked}->{max_clients} = 100;
$enforced_package_policy->{packages}->{blocked}->{max_databases} = 16;
$enforced_package_policy->{instance_defaults} = {
    memory_mib => 64, maxmemory_policy => 'allkeys-lru', databases => 12,
    metrics_history_retention_days => 30,
};
$enforced_package_policy->{mode} = 'enforce';
open($provider_policy_file, '>', $provider_policy_path) or die "write resource ceiling policy: $!";
print {$provider_policy_file} JSON::PP->new->canonical(1)->encode($enforced_package_policy) . "\n";
close($provider_policy_file) or die "close resource ceiling policy: $!";
chmod(0600, $provider_policy_path) or die "chmod resource ceiling policy: $!";
my $resource_effective = $provider_policy->effective_for($policy_account);
is($resource_effective->{max_clients}, 40, 'resolve package-specific client ceilings from trusted package identity');
is($resource_effective->{max_databases}, 6, 'resolve package-specific database ceilings from trusted package identity');
is($resource_effective->{package_name}, 'starter', 'retain the verified package name for WHM context');
is($resource_effective->{package_source}, 'package', 'mark the selected package-specific rule');
my $resource_provision = $provider_policy->provision_decision($policy_account, 64,
    sub { return { instances => 0, memory_mib => 0 }; });
ok($resource_provision->{allowed} && $resource_provision->{provision_max_clients} == 40
    && $resource_provision->{provision_databases} == 6,
    'bound new instance client and database defaults by the package ceilings');
ok($provider_policy->memory_decision($policy_account, 64, 40, 40)->{allowed},
    'allow a configuration at the exact package client ceiling');
my $client_increase = $provider_policy->memory_decision($policy_account, 64, 50, 40);
ok(!$client_increase->{allowed} && $client_increase->{violations}->[0] eq 'client_limit_exceeded',
    'enforce a package client ceiling before an increase');
ok($provider_policy->memory_decision($policy_account, 64, 50, 50)->{allowed}
    && $provider_policy->memory_decision($policy_account, 64, 45, 50)->{allowed},
    'grandfather an existing over-cap client setting when it is unchanged or reduced');
ok(!$provider_policy->memory_decision($policy_account, 64, 55, 50)->{allowed},
    'reject an increase from an existing over-cap client setting');
$enforced_package_policy->{mode} = 'warn';
open($provider_policy_file, '>', $provider_policy_path) or die "write warning-mode policy: $!";
print {$provider_policy_file} JSON::PP->new->canonical(1)->encode($enforced_package_policy) . "\n";
close($provider_policy_file) or die "close warning-mode policy: $!";
chmod(0600, $provider_policy_path) or die "chmod warning-mode policy: $!";
my $warn_quota = $provider_policy->provision_decision($policy_account, 8,
    sub { return { instances => 2, memory_mib => 48 }; });
ok($warn_quota && $warn_quota->{allowed}
    && $warn_quota->{violations}->[0] eq 'reseller_instance_quota_exceeded',
    'allow a reseller quota violation with a fixed warning in warn mode');
$enforced_package_policy->{mode} = 'warn';
open($provider_policy_file, '>', $provider_policy_path) or die "write client warning policy: $!";
print {$provider_policy_file} JSON::PP->new->canonical(1)->encode($enforced_package_policy) . "\n";
close($provider_policy_file) or die "close client warning policy: $!";
chmod(0600, $provider_policy_path) or die "chmod client warning policy: $!";
my $warn_clients = $provider_policy->memory_decision($policy_account, 64, 50, 40);
ok($warn_clients->{allowed} && $warn_clients->{violations}->[0] eq 'client_limit_exceeded',
    'allow an over-cap client change with a fixed warning in warn mode');
$enforced_package_policy->{version} = 6;
$enforced_package_policy->{packages}->{starter}->{auto_provision} = JSON::PP::true;
$enforced_package_policy->{packages}->{blocked}->{auto_provision} = JSON::PP::false;
open($provider_policy_file, '>', $provider_policy_path) or die "write auto-provision policy: $!";
print {$provider_policy_file} JSON::PP->new->canonical(1)->encode($enforced_package_policy) . "\n";
close($provider_policy_file) or die "close auto-provision policy: $!";
chmod(0600, $provider_policy_path) or die "chmod auto-provision policy: $!";
is($provider_policy->auto_provision_enabled($policy_account), 1,
    'enable automatic provisioning only for an explicitly opted-in trusted package');
is($provider_policy->auto_provision_enabled({%{$policy_account}, plan => 'blocked'}), 0,
    'keep automatic provisioning disabled for a package whose opt-in is false');
is($provider_policy->auto_provision_enabled({%{$policy_account}, plan => 'default'}), 0,
    'never automatically provision the implicit default package');
is($provider_policy->auto_provision_enabled({%{$policy_account}, plan => '../starter'}), 0,
    'reject unsafe package names before automatic provisioning lookup');
$enforced_package_policy->{packages}->{starter}->{max_memory_mib} = 65;
open($provider_policy_file, '>', $provider_policy_path) or die "rewrite invalid provider policy: $!";
print {$provider_policy_file} JSON::PP->new->canonical(1)->encode($enforced_package_policy) . "\n";
close($provider_policy_file) or die "close invalid provider policy: $!";
chmod(0600, $provider_policy_path) or die "chmod invalid provider policy: $!";
ok(!defined($provider_policy->effective_for($policy_account)), 'reject malformed provider policy instead of falling back to unlimited defaults');

my $empty_map_policy = JSON::PP->new->decode(JSON::PP->new->encode($enforced_package_policy));
$empty_map_policy->{default}->{max_memory_mib} = 64;
$empty_map_policy->{packages} = [];
$empty_map_policy->{resellers} = [];
open($provider_policy_file, '>', $provider_policy_path) or die "write legacy empty-map policy: $!";
print {$provider_policy_file} JSON::PP->new->canonical(1)->encode($empty_map_policy) . "\n";
close($provider_policy_file) or die "close legacy empty-map policy: $!";
chmod(0600, $provider_policy_path) or die "chmod legacy empty-map policy: $!";
my $legacy_empty_maps = $provider_policy->effective_for($policy_account);
ok($legacy_empty_maps && $legacy_empty_maps->{max_memory_mib} == 64
    && $legacy_empty_maps->{package_source} eq 'default'
    && $legacy_empty_maps->{reseller_max_instances} == 0
    && $provider_policy->reseller_rules() && !keys %{$provider_policy->reseller_rules()},
    'accept legacy empty JSON arrays for package and reseller maps as empty objects');

$empty_map_policy->{packages} = ['unexpected'];
open($provider_policy_file, '>', $provider_policy_path) or die "write non-empty-array policy: $!";
print {$provider_policy_file} JSON::PP->new->canonical(1)->encode($empty_map_policy) . "\n";
close($provider_policy_file) or die "close non-empty-array policy: $!";
chmod(0600, $provider_policy_path) or die "chmod non-empty-array policy: $!";
ok(!defined($provider_policy->effective_for($policy_account)),
    'continue to reject non-empty JSON arrays for package maps');
unlink($provider_policy_path) or die "remove provider policy fixture: $!";

my $unit_state = 'inactive';
my $timer_state = 'inactive';
my $metrics_info = join("\r\n",
    'used_memory:1048576', 'used_memory_peak:2097152', 'connected_clients:3',
    'uptime_in_seconds:3600', 'instantaneous_ops_per_sec:12', 'keyspace_hits:90', 'keyspace_misses:10',
    'evicted_keys:4', 'total_commands_processed:50000', 'acl_access_denied_auth:100', '');
my @metrics_calls;
my @latency_calls;
my $latency_probe_result = 1250;
my @systemctl_calls;
my $invocation_id = 'a' x 32;
my @config_calls;
my $fail_config_once;
my $fail_config_always;
my $fail_config_commit_once;
my $fail_metrics_commit_once;
my $fail_backup_once;
my $fail_rdb_check;
my $fail_restore_start_once;
my $fail_auth_probe_once = 0;
my @auth_probe_calls;
my $current_snapshot = 'synthetic RDB snapshot';
my @restore_audit;
my @auth_audit;
my @account_operation_audit;
my @rdb_check_calls;
my $fail_config_get;
my $fail_config_get_once;
my $fail_config_get_after_set_once;
my $fail_config_get_after_set_always;
my $ack_without_apply_once;
my $safe_checker_mode = S_IFREG | 0755;
ok(Orm::Broker::InstanceManager::_rdb_checker_candidate_is_trusted(
    '/usr/bin/valkey-check-rdb', S_IFLNK | 0777, 0, $safe_checker_mode, 0,
    '/usr/bin/valkey-server', 1, 1),
    'allow a root-owned Valkey checker symlink to its protected server binary');
ok(Orm::Broker::InstanceManager::_rdb_checker_candidate_is_trusted(
    '/usr/local/bin/redis-check-rdb', $safe_checker_mode, 0, $safe_checker_mode, 0,
    '/usr/local/bin/redis-check-rdb', 1, 1),
    'allow a protected regular Redis checker binary');
ok(!Orm::Broker::InstanceManager::_rdb_checker_candidate_is_trusted(
    '/usr/bin/valkey-check-rdb', S_IFLNK | 0777, 0, $safe_checker_mode, 0,
    '/tmp/untrusted-checker', 1, 1),
    'reject checker symlinks outside the matching server binary path');
ok(!Orm::Broker::InstanceManager::_rdb_checker_candidate_is_trusted(
    '/usr/bin/valkey-check-rdb', S_IFLNK | 0777, 0, S_IFREG | 0777, 0,
    '/usr/bin/valkey-server', 1, 1),
    'reject group- or world-writable checker targets');
ok(!Orm::Broker::InstanceManager::_rdb_checker_candidate_is_trusted(
    '/usr/bin/valkey-check-rdb', S_IFLNK | 0777, 1000, $safe_checker_mode, 0,
    '/usr/bin/valkey-server', 1, 1),
    'reject checker symlinks not owned by root');
ok(!Orm::Broker::InstanceManager::_rdb_checker_candidate_is_trusted(
    '/usr/bin/valkey-check-rdb', S_IFLNK | 0777, 0, $safe_checker_mode, 0,
    '/usr/bin/valkey-server', 0, 1),
    'reject checker symlinks within writable or untrusted system directories');
my %runtime_settings = (memory_mib => 64, maxmemory_policy => 'allkeys-lru', maxclients => 100, timeout => 0);
my $configure_uid = $test_uid;
my $configure_gid = $test_gid;
my $configure_name = 'ormtest';
my $configure_account_present = 1;
my $write_account_record = sub {
    my ($plan, $owner, $name) = @_;
    $name //= 'ormtest';
    my $path = "$account_root/$name";
    open(my $record, '>', $path) or die "write account fixture: $!";
    print {$record} "SHELL=/bin/bash\nPLAN=$plan\nOWNER=$owner\n";
    close($record) or die "close account fixture: $!";
    chmod(0644, $path) or die "chmod account fixture: $!";
};
for my $name (qw(ormdiskfull ormdefaults ormmig ormwp ormcapped newacct autoacct)) {
    $write_account_record->('starter', 'reseller1', $name);
}
my $configure_resolver = Orm::Broker::AccountResolver->new(
    account_root => $account_root,
    expected_owner_uid => $<,
    lookup => sub {
        return { name => $configure_name, uid => $_[0], gid => $configure_gid };
    },
    lookup_name => sub {
        return undef if !$configure_account_present || $_[0] ne 'ormtest';
        return { name => 'ormtest', uid => $configure_uid, gid => $configure_gid };
    },
);
my %provision_fixture_resolvers;
for my $name (qw(ormdiskfull ormdefaults ormmig ormwp ormcapped newacct autoacct ormauto)) {
    my $fixture_name = $name;
    $provision_fixture_resolvers{$name} = Orm::Broker::AccountResolver->new(
        account_root => $account_root,
        expected_owner_uid => $<,
        lookup => sub {
            return undef if $_[0] != $test_uid;
            return { name => $fixture_name, uid => $test_uid, gid => $test_gid };
        },
        lookup_name => sub {
            return undef if $_[0] ne $fixture_name;
            return { name => $fixture_name, uid => $test_uid, gid => $test_gid };
        },
    );
}
my $provision_resolver = bless {
    base => $configure_resolver, fixtures => \%provision_fixture_resolvers,
}, 'Local::ProvisionFixtureResolver';
for my $name (qw(ormdiskfull ormdefaults ormmig ormwp ormcapped newacct autoacct)) {
    is_deeply($provision_resolver->resolve_name($name), {
        name => $name, uid => $test_uid, gid => $test_gid,
        plan => 'starter', owner => 'reseller1',
    }, "resolve the $name provisioning fixture with a coherent name and UID lookup");
}
my $manager = Orm::Broker::InstanceManager->new(
    etc_root => $etc_instances,
    data_root => $data_instances,
    policy => $policy,
    resolver => $provision_resolver,
    provider_policy => Orm::Broker::ProviderPolicy->new(
        path => "$tmp/etc/missing-instance-policy.json", expected_owner_uid => $<,
    ),
    expected_owner_uid => $<,
    backup_rate_ledger => Local::PermitBackupRate->new(),
    backup_admission_call => sub { open(my $admission, '<', $maintenance_lock_path); return $admission },
    restore_state_timeout => 1,
    binary_paths => { redis => ['/usr/bin/redis-server'], valkey => ['/usr/bin/valkey-server'] },
    binary_probe => sub { return $_[0] eq 'redis' && $_[1] =~ m{\A/usr/bin/redis-(?:server|cli)\z}; },
    metrics_probe => sub {
        push @metrics_calls, [@_];
        return $metrics_info;
    },
    latency_probe => sub {
        push @latency_calls, [@_];
        die "fixture latency failure\n" if defined($latency_probe_result) && $latency_probe_result eq 'die';
        return $latency_probe_result;
    },
    backup_create => sub {
        my ($backend, $socket, $path) = @_;
        if ($fail_backup_once) {
            $fail_backup_once = 0;
            open(my $partial, '>', $path) or return 0;
            print {$partial} 'partial RDB fixture';
            close($partial);
            return 0;
        }
        open(my $snapshot, '>', $path) or return 0;
        binmode($snapshot);
        print {$snapshot} $current_snapshot;
        return close($snapshot) ? 1 : 0;
    },
    rdb_check => sub {
        my ($backend, $path, $checked_account) = @_;
        push @rdb_check_calls, [$backend, $path, $checked_account->{name}];
        return 0 if $fail_rdb_check;
        open(my $checked, '<', $path) or return 0;
        local $/;
        my $content = <$checked>;
        close($checked);
        return defined($content) && $content =~ /\A(?:synthetic RDB snapshot|live pre-restore state|live before rollback)\z/;
    },
    restore_audit => sub { push @restore_audit, [@_]; return 1; },
    auth_audit => sub { push @auth_audit, [@_]; return 1; },
    account_operation_audit => sub { push @account_operation_audit, [@_]; return 1; },
    config_set => sub {
        my ($backend, $socket, $parameter, $value) = @_;
        push @config_calls, [$backend, $socket, $parameter, $value];
        if ($fail_config_get_after_set_once) {
            $fail_config_get_once = 1;
            undef $fail_config_get_after_set_once;
        }
        $fail_config_get = 1 if $fail_config_get_after_set_always;
        if (defined($fail_config_once) && $parameter eq $fail_config_once) {
            undef $fail_config_once;
            return 0;
        }
        return 0 if defined($fail_config_always) && $parameter eq $fail_config_always;
        if (ref($ack_without_apply_once) eq 'ARRAY'
            && $parameter eq $ack_without_apply_once->[0] && $value eq $ack_without_apply_once->[1]) {
            undef $ack_without_apply_once;
            return 1;
        }
        if ($parameter eq 'maxmemory') { $runtime_settings{memory_mib} = $value / (1024 * 1024); }
        elsif ($parameter eq 'maxmemory-policy') { $runtime_settings{maxmemory_policy} = $value; }
        elsif ($parameter eq 'maxclients') { $runtime_settings{maxclients} = 0 + $value; }
        elsif ($parameter eq 'timeout') { $runtime_settings{timeout} = 0 + $value; }
        return 1;
    },
    config_get => sub {
        if ($fail_config_get_once) { undef $fail_config_get_once; return undef; }
        return undef if $fail_config_get;
        return { %runtime_settings };
    },
    auth_probe => sub {
        my ($backend, $socket) = @_;
        push @auth_probe_calls, [$backend, $socket];
        if ($fail_auth_probe_once) {
            --$fail_auth_probe_once;
            return 0;
        }
        return 1;
    },
    atomic_commit => sub {
        my ($temporary, $path) = @_;
        if ($fail_metrics_commit_once && $path =~ /metrics[.]json\z/) {
            $fail_metrics_commit_once = 0;
            return 0;
        }
        if ($fail_config_commit_once && index($path, 'ormtest') >= 0 && $path =~ /redis[.]conf\z/) {
            $fail_config_commit_once = 0;
            return 0;
        }
        return rename($temporary, $path);
    },
    systemctl_call => sub {
        my (@args) = @_;
        push @systemctl_calls, [@args];
        if ($args[0] eq 'is-active') {
            return ($timer_state eq 'active', $timer_state) if ($args[1] // '') =~ /\.timer\z/;
            return ($unit_state eq 'active' || $unit_state eq 'activating' || $unit_state eq 'deactivating', $unit_state);
        }
        if ($args[0] eq 'show' && ($args[2] // '') eq 'ActiveState'
            && ($args[4] // '') eq 'InvocationID') {
            return (1, "ActiveState=$unit_state\nInvocationID=$invocation_id");
        }
        if ($args[0] eq 'start') {
            if (($args[1] // '') =~ /\.timer\z/) { $timer_state = 'active'; return (1, ''); }
            if ($fail_restore_start_once) { $fail_restore_start_once = 0; $unit_state = 'failed'; return (1, ''); }
            $unit_state = 'active'; return (1, '');
        }
        if ($args[0] eq 'stop') { $unit_state = 'inactive'; return (1, ''); }
        return (1, '');
    },
);
my $cache_install_policy = $manager->dispatch('provider.cache.install.allowed', $policy_account);
ok($cache_install_policy && $cache_install_policy->{success} && $cache_install_policy->{allowed},
    'resolve provider cache-install eligibility from the authenticated account policy');
my $native_status = $manager->dispatch('provider.backend.status', $policy_account);
ok($native_status->{success} && $native_status->{mode} =~ /\A(?:redis|valkey|auto|unconfigured)\z/,
    'report only the authenticated account native backend policy');
my @config_get_cli_calls;
my %config_get_cli_values = (
    maxmemory => '50331648',
    'maxmemory-policy' => 'allkeys-lfu',
    maxclients => '50',
    timeout => '60',
);
my $config_get_cli_manager = Orm::Broker::InstanceManager->new(
    redis_cli_call => sub {
        my ($backend, $socket, @arguments) = @_;
        push @config_get_cli_calls, [$backend, $socket, @arguments];
        return undef if @arguments != 3 || $arguments[0] ne 'CONFIG'
            || $arguments[1] ne 'GET' || !exists($config_get_cli_values{$arguments[2]});
        return "$arguments[2]\n$config_get_cli_values{$arguments[2]}\n";
    },
);
is_deeply($config_get_cli_manager->_redis_config_get('redis', '/var/lib/orm-instances/ormtest/redis.sock'),
    { memory_mib => 48, maxmemory_policy => 'allkeys-lfu', maxclients => 50, timeout => 60 },
    'read bounded runtime settings with individual CONFIG GET patterns');
is_deeply([map { [@{$_}[2 .. $#$_]] } @config_get_cli_calls], [
    ['CONFIG', 'GET', 'maxmemory'], ['CONFIG', 'GET', 'maxmemory-policy'],
    ['CONFIG', 'GET', 'maxclients'], ['CONFIG', 'GET', 'timeout'],
], 'use one CONFIG GET pattern per command for pre-7.0 compatibility');
my $account = { name => 'ormtest', uid => $test_uid, gid => $test_gid,
    plan => 'starter', owner => 'reseller1' };
is($manager->dispatch('instance.status', $account)->{state}, 'not_configured', 'status is scoped to an unconfigured account');
my $diskfull_account = { name => 'ormdiskfull', uid => $test_uid, gid => $test_gid,
    plan => 'starter', owner => 'reseller1' };
my $write_calls_before_diskfull = scalar @systemctl_calls;
$manager->{atomic_write_call} = sub {
    my ($handle, $content, $path) = @_;
    if ($path =~ m!ormdiskfull[/\\]redis[.]conf\z!) {
        my $partial = substr($content, 0, 32);
        my $written = syswrite($handle, $partial);
        die "write ENOSPC fixture prefix: $!" if !defined($written) || $written != length($partial);
        $! = ENOSPC;
        return 0;
    }
    return print {$handle} $content;
};
my $diskfull_result = $manager->provision($diskfull_account, 'generic');
is($diskfull_result->{error}, 'storage_unavailable', 'report storage failure when an atomic config write hits ENOSPC');
ok(!-e "$etc_instances/ormdiskfull" && !-l "$etc_instances/ormdiskfull"
    && !-e "$data_instances/ormdiskfull" && !-l "$data_instances/ormdiskfull",
    'remove the partial configuration, manifest, and instance data after ENOSPC');
is(scalar(@systemctl_calls), $write_calls_before_diskfull,
    'do not start or enable a service after an ENOSPC provisioning failure');
is_deeply($manager->dispatch('instance.status', $diskfull_account),
    { state => 'not_configured', success => JSON::PP::true, version => 1 },
    'leave the account unconfigured after partial state is rolled back');
delete $manager->{atomic_write_call};
my $quota_lock_acquire = Orm::Broker::InstanceManager->can('_acquire_reseller_quota_lock');
my $assert_quota_lock_released = sub {
    my ($label) = @_;
    open(my $probe, '+<', "$etc_instances/.orm-reseller-quota.lock")
        or die "open quota lock fixture: $!";
    my $released = flock($probe, LOCK_EX | LOCK_NB);
    ok($released, "release the reseller quota lock after $label");
    die "quota lock remained held after $label" if !$released;
    flock($probe, LOCK_UN) or die "unlock quota lock fixture: $!";
    close($probe) or die "close quota lock fixture: $!";
};
for my $identity_case (
    ['account removal', sub { $configure_account_present = 0 }],
    ['UID reuse', sub { $configure_uid = $test_uid + 1 }],
    ['GID change', sub { $configure_gid = $test_gid + 1 }],
    ['name rebound', sub { $configure_name = 'otheraccount' }],
    ['plan change', sub { $write_account_record->('restricted', 'reseller1') }],
    ['owner change', sub { $write_account_record->('starter', 'reseller2') }],
) {
    my ($label, $change) = @{$identity_case};
    my $calls_before = scalar @systemctl_calls;
    my $result;
    {
        no warnings 'redefine';
        local *Orm::Broker::InstanceManager::_acquire_reseller_quota_lock = sub {
            my $lock = $quota_lock_acquire->(@_);
            $change->() if defined($lock);
            return $lock;
        };
        $result = $manager->provision($account, 'generic');
    }
    is($result->{error}, 'account_unavailable', "reject provisioning after $label while acquiring the quota lock");
    ok(!-e "$etc_instances/ormtest" && !-e "$data_instances/ormtest"
        && scalar(@systemctl_calls) == $calls_before,
        "create no files or service for $label");
    $assert_quota_lock_released->($label);
    $configure_account_present = 1;
    $configure_uid = $test_uid;
    $configure_gid = $test_gid;
    $configure_name = 'ormtest';
    $write_account_record->('starter', 'reseller1');
}
my $provider_decision = Orm::Broker::ProviderPolicy->can('provision_decision');
my $prewrite_calls = scalar @systemctl_calls;
my $prewrite_result;
{
    no warnings 'redefine';
    local *Orm::Broker::ProviderPolicy::provision_decision = sub {
        my $decision = $provider_decision->(@_);
        $configure_uid = $test_uid + 1;
        return $decision;
    };
    $prewrite_result = $manager->provision($account, 'generic');
}
is($prewrite_result->{error}, 'account_unavailable',
    'reject identity reuse after provider policy evaluation and before the first mkdir');
ok(!-e "$etc_instances/ormtest" && !-e "$data_instances/ormtest"
    && scalar(@systemctl_calls) == $prewrite_calls,
    'leave files and services untouched when identity changes before the first mkdir');
$assert_quota_lock_released->('the pre-write identity recheck');
$configure_uid = $test_uid;
my $stale_frame = '{"expected_backend":"valkey","operation":"instance.provision","preset":"generic","version":1}' . "\n";
my $stale_preview = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $stale_frame, $account->{uid}, $resolver, $manager,
));
is($stale_preview->{error}, 'backend_selection_changed', 'a preview can never override the WHM default');
ok(!-e "$etc_instances/ormtest" && !-e "$data_instances/ormtest" && scalar(@systemctl_calls) == $prewrite_calls,
    'an outdated form produces no config, account data or unit start');
my $provision_frame = JSON::PP->new->canonical(1)->encode({ operation => 'instance.provision', version => 1 }) . "\n";
my $provisioned = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $provision_frame, $account->{uid}, $resolver, $manager,
));
ok($provisioned->{success} && $provisioned->{state} eq 'running', 'provision and start a private account instance');
is_deeply($account_operation_audit[-1], [$account->{uid}, 'ormtest', 'instance.provision', 'success', 'running'],
    'audit cPanel provisioning with the kernel peer UID and normalized outcome only');
my $account_audit_count = scalar @account_operation_audit;
ok(!$manager->audit_account_operation($account->{uid} + 1, $account, 'instance.start', { success => 1, state => 'running' })
    && !$manager->audit_account_operation($account->{uid}, $account, 'instance.metrics', { success => 1, state => 'running' })
    && scalar(@account_operation_audit) == $account_audit_count,
    'refuse mismatched actor UIDs and read-only actions at the account audit writer');
is($provisioned->{preset}, 'generic', 'default new instances to the generic preset');
my $instance_systemctl_call = $manager->{systemctl_call};
{
    my $before_outage = $manager->dispatch('instance.status', $account);
    my @lookups;
    no warnings 'redefine';
    local $manager->{binary_probe} = undef;
    local *Orm::Broker::AutoBackendEvidence::trusted_executable = sub {
        push @lookups, $_[1];
        return $_[1] eq '/usr/bin/redis-server';
    };
    my $existing = $manager->dispatch('instance.status', $account);
    is_deeply($existing, $before_outage, 'the CLI outage does not change installed instance metadata');
    ok($existing->{success} && $existing->{state} eq 'running',
        'a missing CLI leaves a provisioned Redis instance visible and running');
    is_deeply(\@lookups, ['/usr/bin/redis-server'],
        'reading an existing manifest needs only its original backend server');
}
$manager->{systemctl_call} = sub {
    my (@args) = @_;
    return (0, 'activating') if $args[0] eq 'is-active';
    return $instance_systemctl_call->(@args);
};
my $starting_status = $manager->dispatch('instance.status', $account);
ok($starting_status->{success} && $starting_status->{state} eq 'starting',
    'report a systemd activating result as a valid starting instance state');
$manager->{systemctl_call} = sub {
    my (@args) = @_;
    return (0, 'deactivating') if $args[0] eq 'is-active';
    return $instance_systemctl_call->(@args);
};
my $stopping_status = $manager->dispatch('instance.status', $account);
ok($stopping_status->{success} && $stopping_status->{state} eq 'stopping',
    'report a systemd deactivating result as a valid stopping instance state');
$manager->{systemctl_call} = $instance_systemctl_call;
my $start_calls_before_healthy_recovery = scalar grep { $_->[0] eq 'start' && $_->[1] eq '--no-block' } @systemctl_calls;
is($manager->recovery_start_if_stopped($account)->{error}, 'repair_not_applicable',
    'do not offer a start repair when the manifest is verified and service is already running');
is(scalar(grep { $_->[0] eq 'start' && $_->[1] eq '--no-block' } @systemctl_calls), $start_calls_before_healthy_recovery,
    'avoid a systemd start call for a healthy running instance');
my $held_instance_lock = $manager->_acquire_instance_lock($account);
ok(defined($held_instance_lock), 'acquire the root-owned per-account operation lock');
is($manager->start($account)->{error}, 'operation_in_progress',
    'serialize service lifecycle requests against migrations and restore operations');
is($manager->dispatch('instance.restart', $account)->{error}, 'operation_in_progress',
    'serialize account restart against other per-instance operations');
is($manager->recovery_start_if_stopped($account)->{error}, 'operation_in_progress',
    'serialize fixed recovery repairs against concurrent per-instance operations');
close($held_instance_lock) or die "close held instance lock: $!";
my $restarted = $manager->restart($account);
ok($restarted->{success} && $restarted->{state} eq 'running', 'restart a validated instance through its fixed systemd unit');
ok((grep { $_->[0] eq 'restart' && $_->[1] eq '--no-block' && $_->[2] eq 'orm-instance@ormtest.service' } @systemctl_calls),
    'restart uses a server-generated unit and fixed no-block invocation');
my $stopped_for_restart_test = $manager->stop($account);
ok($stopped_for_restart_test->{success}, 'stop the test instance before checking restart guards');
my $restart_calls_before_stopped = scalar grep { $_->[0] eq 'restart' } @systemctl_calls;
is($manager->restart($account)->{error}, 'instance_unavailable', 'refuse restart when the instance is not running');
is(scalar(grep { $_->[0] eq 'restart' } @systemctl_calls), $restart_calls_before_stopped,
    'do not invoke systemd restart for a stopped instance');
my $recovered_start = $manager->recovery_start_if_stopped($account);
ok($recovered_start->{success} && $recovered_start->{state} eq 'running',
    'start a verified stopped instance through the fixed recovery repair');
ok((grep { $_->[0] eq 'start' && $_->[1] eq '--no-block' && $_->[2] eq 'orm-instance@ormtest.service' } @systemctl_calls),
    'recovery repair uses only the server-generated unit and fixed start invocation');
my $stopped_for_config_recovery = $manager->stop($account);
ok($stopped_for_config_recovery->{success}, 'stop the instance before testing configuration recovery');
my $recovery_config_path = "$etc_instances/ormtest/redis.conf";
my $recovery_manifest = $manager->_read_manifest($account);
my $recovery_secret = 'A' x 43;
my $auth_config = Orm::Broker::InstanceManager::_redis_config(
    $recovery_manifest->{data}, $recovery_manifest->{socket}, $recovery_manifest->{settings},
    $recovery_secret, Orm::Broker::InstanceManager::_manifest_database_count($recovery_manifest));
open(my $drift_config, '>', $recovery_config_path) or die "write bounded AUTH recovery fixture: $!";
print {$drift_config} $auth_config, "# noncanonical recovery fixture\n";
close($drift_config) or die "close recovery fixture: $!";
my $config_drift_scan = $manager->recovery_config_scan($account);
ok($config_drift_scan->{success} && $config_drift_scan->{finding} eq 'config_drift'
    && $config_drift_scan->{state} eq 'stopped' && $config_drift_scan->{repair} eq 'config_rebuild',
    'offer canonical config rebuild for a stopped service with valid bounded directives and noncanonical additions');
$unit_state = 'active';
my $running_config_drift = $manager->recovery_config_scan($account);
ok($running_config_drift->{success} && $running_config_drift->{state} eq 'running'
    && !exists($running_config_drift->{repair}), 'do not offer config rebuild while the service is running');
is($manager->recovery_rebuild_config($account)->{error}, 'repair_not_applicable',
    'refuse config replacement while the service is running');
open($drift_config, '<', $recovery_config_path) or die "read running config fixture: $!";
my $drift_content = do { local $/; <$drift_config> };
close($drift_config) or die "close running config fixture: $!";
like($drift_content, qr/noncanonical recovery fixture/, 'leave a running service config untouched');
$unit_state = 'inactive';
my $rebuilt_config = $manager->recovery_rebuild_config($account);
ok($rebuilt_config->{success} && $rebuilt_config->{state} eq 'stopped',
    'atomically rebuild and verify a safely readable stopped service config');
unlike(join('', map { defined($_) ? $_ : '' } values %{$rebuilt_config}), qr/\Q$recovery_secret\E/,
    'never return the AUTH secret in the recovery receipt');
open($drift_config, '<', $recovery_config_path) or die "read rebuilt config: $!";
$drift_content = do { local $/; <$drift_config> };
close($drift_config) or die "close rebuilt config: $!";
like($drift_content, qr/^requirepass \Q$recovery_secret\E$/m, 'preserve the validated AUTH secret during rebuild');
unlike($drift_content, qr/noncanonical recovery fixture/, 'remove noncanonical config additions during rebuild');
my $malformed_auth_config = $auth_config;
$malformed_auth_config =~ s/^requirepass [A-Za-z0-9_-]{43}$/requirepass malformed secret/m;
my @unsafe_recovery_configs = (
    ['duplicate core directive', $auth_config . "maxmemory 8388608\n"],
    ['malformed AUTH directive', $malformed_auth_config],
    ['duplicate AUTH directive', $auth_config . "requirepass $recovery_secret\n"],
);
for my $unsafe_case (@unsafe_recovery_configs) {
    open($drift_config, '>', $recovery_config_path) or die "write unsafe recovery fixture: $!";
    print {$drift_config} $unsafe_case->[1];
    close($drift_config) or die "close unsafe recovery fixture: $!";
    my $malformed_scan = $manager->recovery_config_scan($account);
    ok($malformed_scan->{success} && $malformed_scan->{finding} eq 'config_malformed'
        && $malformed_scan->{repair} eq 'config_reset' && $malformed_scan->{state} eq 'stopped',
        "offer an explicit credential-reset repair for safely stored $unsafe_case->[0]");
    is($manager->recovery_rebuild_config($account)->{error}, 'repair_not_applicable',
        "refuse config replacement for $unsafe_case->[0]");
    open($drift_config, '<', $recovery_config_path) or die "read unsafe recovery fixture: $!";
    $drift_content = do { local $/; <$drift_config> };
    close($drift_config) or die "close unsafe recovery fixture: $!";
    is($drift_content, $unsafe_case->[1], "leave $unsafe_case->[0] unchanged");
}
open($drift_config, '>', $recovery_config_path) or die "write malformed config reset fixture: $!";
print {$drift_config} $malformed_auth_config;
close($drift_config) or die "close malformed config reset fixture: $!";
my $malformed_reset_scan = $manager->recovery_config_scan($account);
ok($malformed_reset_scan->{finding} eq 'config_malformed' && $malformed_reset_scan->{repair} eq 'config_reset',
    'offer the reset repair for a safely owned config with malformed AUTH syntax');
my $malformed_config_reset = $manager->recovery_reset_config($account);
ok($malformed_config_reset->{success} && $malformed_config_reset->{auth_configured}
    && $malformed_config_reset->{secret} =~ /\A[A-Za-z0-9_-]{43}\z/,
    'replace a safely owned malformed config and rotate AUTH');
open($drift_config, '<', $recovery_config_path) or die "read malformed config reset result: $!";
$drift_content = do { local $/; <$drift_config> };
close($drift_config) or die "close malformed config reset result: $!";
my $malformed_reset_secret = $malformed_config_reset->{secret};
like($drift_content, qr/^requirepass \Q$malformed_reset_secret\E$/m,
    'write the newly generated password into the canonical malformed-config recovery result');
ok(unlink($recovery_config_path), 'remove config for missing-file recovery test');
my $missing_config_scan = $manager->recovery_config_scan($account);
ok($missing_config_scan->{success} && $missing_config_scan->{finding} eq 'config_missing'
    && $missing_config_scan->{repair} eq 'config_reset' && $missing_config_scan->{state} eq 'stopped',
    'offer a reset repair for a missing config when the manifest and data directory remain trusted');
is($manager->recovery_rebuild_config($account)->{error}, 'repair_not_applicable',
    'do not use the settings-preserving rebuild when the config file is missing');
my $starts_before_config_reset = scalar grep { $_->[0] eq 'start' } @systemctl_calls;
my $config_reset = $manager->recovery_reset_config($account);
ok($config_reset->{success} && $config_reset->{state} eq 'stopped'
    && $config_reset->{auth_configured} && $config_reset->{secret} =~ /\A[A-Za-z0-9_-]{43}\z/,
    'reset missing config to a bounded profile with a new one-time AUTH password');
is(scalar(grep { $_->[0] eq 'start' } @systemctl_calls), $starts_before_config_reset,
    'leave the service stopped after a config reset');
my $reset_secret = $config_reset->{secret};
is($config_reset->{secret}, $reset_secret, 'return the generated credential only in the explicit reset receipt');
open($drift_config, '<', $recovery_config_path) or die "read reset config: $!";
$drift_content = do { local $/; <$drift_config> };
close($drift_config) or die "close reset config: $!";
like($drift_content, qr/^maxmemory 8388608$/m, 'reset config uses the fixed 8 MiB recovery ceiling');
like($drift_content, qr/^maxclients 10$/m, 'reset config uses the fixed low recovery client limit');
like($drift_content, qr/^requirepass \Q$reset_secret\E$/m, 'reset config installs the returned AUTH credential');
is($manager->recovery_config_scan($account), undef,
    'do not offer config recovery after writing a canonical reset config');
my $ownership_directory = $recovery_manifest->{data};
if ($test_uid != $<) {
    chown($<, $<, $ownership_directory) == 1 or die "damage data directory ownership fixture: $!";
} else {
    chmod(0710, $ownership_directory) or die "damage data directory mode fixture: $!";
}
my $ownership_sentinel = "$ownership_directory/ownership-recovery-sentinel.rdb";
open(my $ownership_sentinel_handle, '>', $ownership_sentinel) or die "create ownership sentinel: $!";
print {$ownership_sentinel_handle} "preserve redis data\n";
close($ownership_sentinel_handle) or die "close ownership sentinel: $!";
my $ownership_nested_directory = "$ownership_directory/appendonlydir";
mkdir($ownership_nested_directory, 0777) or die "create nested ownership fixture: $!";
my $ownership_nested_file = "$ownership_nested_directory/appendonly.aof.1.base.rdb";
open(my $ownership_nested_handle, '>', $ownership_nested_file) or die "create nested ownership data: $!";
print {$ownership_nested_handle} "preserve nested redis data\n";
close($ownership_nested_handle) or die "close nested ownership data: $!";
chmod(0644, $ownership_nested_file) or die "damage nested ownership mode: $!";
my $ownership_scan = $manager->recovery_ownership_scan($account);
ok($ownership_scan && $ownership_scan->{success}
    && $ownership_scan->{finding} eq 'data_directory_ownership'
    && $ownership_scan->{repair} eq 'ownership_fix' && $ownership_scan->{state} eq 'stopped',
    'offer data-directory ownership repair only for a stopped service and trusted manifest');
my $ownership_saved_state = $unit_state;
$unit_state = 'active';
my $running_ownership_scan = $manager->recovery_ownership_scan($account);
ok($running_ownership_scan && $running_ownership_scan->{state} eq 'running'
    && !exists($running_ownership_scan->{repair}), 'never offer data-directory ownership repair while the service is running');
is($manager->recovery_fix_ownership($account)->{error}, 'repair_not_applicable',
    'refuse data-directory ownership changes while the service is running');
$unit_state = $ownership_saved_state;
my $ownership_repair = $manager->recovery_fix_ownership($account);
ok($ownership_repair->{success} && $ownership_repair->{state} eq 'stopped',
    'restore canonical account ownership and private mode without starting the service');
my @repaired_directory_stat = lstat($ownership_directory);
ok(@repaired_directory_stat && $repaired_directory_stat[4] == $account->{uid}
    && $repaired_directory_stat[5] == $account->{gid} && ($repaired_directory_stat[2] & 07777) == 0700,
    'verify repaired directory ownership and 0700 mode');
my @repaired_nested_directory_stat = lstat($ownership_nested_directory);
my @repaired_nested_file_stat = lstat($ownership_nested_file);
ok(@repaired_nested_directory_stat && $repaired_nested_directory_stat[4] == $account->{uid}
    && $repaired_nested_directory_stat[5] == $account->{gid}
    && ($repaired_nested_directory_stat[2] & 07777) == 0700
    && @repaired_nested_file_stat && $repaired_nested_file_stat[4] == $account->{uid}
    && $repaired_nested_file_stat[5] == $account->{gid}
    && ($repaired_nested_file_stat[2] & 07777) == 0600,
    'repair nested directories and regular-file ownership with private modes');
open($ownership_sentinel_handle, '<', $ownership_sentinel) or die "read ownership sentinel: $!";
my $ownership_sentinel_content = do { local $/; <$ownership_sentinel_handle> };
close($ownership_sentinel_handle) or die "close ownership sentinel: $!";
is($ownership_sentinel_content, "preserve redis data\n", 'preserve the data-directory contents during ownership repair');
open($ownership_nested_handle, '<', $ownership_nested_file) or die "read nested ownership data: $!";
my $ownership_nested_content = do { local $/; <$ownership_nested_handle> };
close($ownership_nested_handle) or die "close nested ownership data: $!";
is($ownership_nested_content, "preserve nested redis data\n", 'preserve nested Redis file bytes during ownership repair');
my $ownership_link = "$ownership_directory/hardlink.rdb";
ok(link($ownership_sentinel, $ownership_link), 'create hard-linked data fixture');
is($manager->recovery_ownership_scan($account), undef, 'refuse ownership recovery when a data file has multiple hard links');
ok(unlink($ownership_link), 'remove hard-linked data fixture');
my $ownership_symlink = "$ownership_directory/unsafe.rdb";
ok(symlink($ownership_sentinel, $ownership_symlink), 'create symlinked data fixture');
is($manager->recovery_ownership_scan($account), undef, 'refuse ownership recovery when a managed data tree contains a symlink');
ok(unlink($ownership_symlink), 'remove symlinked data fixture');
my $ownership_fifo = "$ownership_directory/unsafe.fifo";
ok(mkfifo($ownership_fifo, 0600), 'create special-file ownership fixture');
is($manager->recovery_ownership_scan($account), undef, 'refuse ownership recovery when a managed data tree contains an unsupported special file');
ok(unlink($ownership_fifo), 'remove special-file ownership fixture');
my @ownership_deep_paths;
my $ownership_deep_parent = $ownership_directory;
for my $depth (1 .. 65) {
    $ownership_deep_parent = "$ownership_deep_parent/depth-$depth";
    mkdir($ownership_deep_parent, 0700) or die "create deep ownership fixture: $!";
    push @ownership_deep_paths, $ownership_deep_parent;
}
is($manager->recovery_ownership_scan($account), undef,
    'refuse ownership recovery when the data tree exceeds its depth limit');
for my $path (reverse @ownership_deep_paths) {
    rmdir($path) or die "remove deep ownership fixture: $!";
}
my $ownership_target = "$ownership_directory.ownership-target";
ok(rename($ownership_directory, $ownership_target), 'move managed data directory for symlink recovery test');
ok(symlink($ownership_target, $ownership_directory), 'replace managed data directory with a symlink');
is($manager->recovery_ownership_scan($account), undef, 'do not offer ownership recovery through a symlink');
ok(unlink($ownership_directory), 'remove data-directory symlink after rejection');
ok(rename($ownership_target, $ownership_directory), 'restore managed data directory after symlink rejection');
unlink($ownership_sentinel) or die "remove ownership sentinel: $!";
unlink($ownership_nested_file) or die "remove nested ownership file: $!";
rmdir($ownership_nested_directory) or die "remove nested ownership directory: $!";
ok(unlink($recovery_config_path), 'remove reset config before restoring the original fixture');
ok($manager->_atomic_write($recovery_config_path, $auth_config, 0640, $<, $test_gid),
    'restore the validated config before unsafe-path checks');
ok(chmod(0660, $recovery_config_path), 'make config group-writable for the unsafe-mode recovery test');
is($manager->recovery_config_scan($account), undef, 'do not offer config recovery for an unsafe config mode');
is($manager->recovery_rebuild_config($account)->{error}, 'repair_not_applicable',
    'refuse to replace config with unsafe permissions');
ok($manager->_atomic_write($recovery_config_path, $auth_config, 0640, $<, $test_gid),
    'restore safe ownership and mode before symlink checks');
my $recovery_config_target = "$recovery_config_path.recovery-target";
ok(rename($recovery_config_path, $recovery_config_target), 'move config aside for symlink recovery test');
ok(symlink($recovery_config_target, $recovery_config_path), 'replace config path with a symlink');
is($manager->recovery_config_scan($account), undef, 'do not offer config recovery through a symlink');
is($manager->recovery_rebuild_config($account)->{error}, 'repair_not_applicable',
    'refuse to replace a symlinked config path');
ok(unlink($recovery_config_path), 'remove config symlink after rejection');
ok(rename($recovery_config_target, $recovery_config_path), 'restore the regular config after symlink checks');
my $original_config = Orm::Broker::InstanceManager::_redis_config(
    $recovery_manifest->{data}, $recovery_manifest->{socket}, $recovery_manifest->{settings}, undef,
    Orm::Broker::InstanceManager::_manifest_database_count($recovery_manifest));
ok($manager->_atomic_write($recovery_config_path, $original_config, 0640, $<, $test_gid),
    'restore the original no-AUTH fixture for subsequent broker tests');
ok($manager->start($account)->{success}, 'start the instance again after config recovery checks');
{
    my $socket_root = "$tmp/transport-posture";
    my $socket_dir = "$socket_root/ormsock";
    my $socket_path = "$socket_dir/redis.sock";
    make_path($socket_dir);
    my $socket_account = { name => 'ormsock', uid => $test_uid, gid => $test_gid };
    local $manager->{data_root} = $socket_root;
    is($manager->_transport_socket_posture($socket_account, $socket_path), 'unknown',
        'a missing runtime socket has unknown exposure');
    my $listener = IO::Socket::UNIX->new(Type => SOCK_STREAM, Local => $socket_path, Listen => 1)
        or die "create transport socket fixture: $!";
    my @socket_stat = lstat($socket_path);
    if ($socket_stat[4] != $test_uid || $socket_stat[5] != $test_gid) {
        chown($test_uid, $test_gid, $socket_path) or die "chown transport socket fixture: $!";
    }
    chmod(0700, $socket_path) or die "chmod transport socket fixture: $!";
    is($manager->_transport_socket_posture($socket_account, $socket_path), 'verified',
        'verify live socket type, account owner, group, and 0700 mode');
    chmod(0777, $socket_path) or die "weaken transport socket fixture: $!";
    is($manager->_transport_socket_posture($socket_account, $socket_path), 'unexpected',
        'detect a live socket with world-accessible permissions');
    close($listener) or die "close transport socket fixture: $!";
    unlink($socket_path) or die "remove transport socket fixture: $!";
}
{
    my $runtime_port = "port\n0\n";
    my $runtime_socket = "unixsocket\n$data_instances/ormtest/redis.sock\n";
    my $auth_mode = 'disabled';
    my $runtime_tls = "tls-port\r\n0\r\n";
    my $path = $recovery_manifest->{socket};
    my $listen = sub {
        my $server = IO::Socket::UNIX->new(Type => SOCK_STREAM, Local => $path, Listen => 1)
            or die "create transport endpoint: $!";
        if ($< == 0) {
            chown($account->{uid}, $account->{gid}, $path) or die "chown transport endpoint: $!";
        }
        chmod(0700, $path) or die "chmod transport endpoint: $!";
        return $server;
    };
    my $listener = $listen->();
    my $stop_during_probe = 0;
    my $change_auth_during_probe = 0;
    my $auth_drift_write_ok = 0;
    my $changed_auth_config = Orm::Broker::InstanceManager::_redis_config(
        $recovery_manifest->{data}, $recovery_manifest->{socket}, $recovery_manifest->{settings},
        'Q' x 43, Orm::Broker::InstanceManager::_manifest_database_count($recovery_manifest));
    my @transport_commands;
    local $manager->{redis_cli_call} = sub {
        my ($backend, $socket, @args) = @_;
        push @transport_commands, [$backend, @args];
        return $runtime_port if join(' ', @args) eq 'CONFIG GET port';
        return $runtime_tls if join(' ', @args) eq 'CONFIG GET tls-port';
        if (join(' ', @args) eq 'CONFIG GET unixsocket') {
            $unit_state = 'inactive' if $stop_during_probe;
            if ($change_auth_during_probe) {
                $auth_drift_write_ok = $manager->_atomic_write(
                    $recovery_config_path, $changed_auth_config, 0640, $<, $test_gid);
                $change_auth_during_probe = 0;
            }
            return $runtime_socket;
        }
        return undef;
    };
    local $manager->{transport_auth_probe} = sub { return $auth_mode; };
    my $transport = $manager->transport_status($account);
    ok($transport->{success} && $transport->{backend} eq 'redis'
        && $transport->{service_state} eq 'running'
        && $transport->{config_plaintext_port} eq 'disabled' && $transport->{config_auth} eq 'disabled'
        && $transport->{live_tls_port} eq 'disabled'
        && $transport->{live_plaintext_port} eq 'disabled' && $transport->{live_socket} eq 'responding'
        && $transport->{live_auth} eq 'disabled' && $transport->{sampled_at} > 0,
        'report saved and live direct Redis transport separately without paths or secrets');
    is_deeply(\@transport_commands,
        [['redis', qw(CONFIG GET port)], ['redis', qw(CONFIG GET tls-port)], ['redis', qw(CONFIG GET unixsocket)]],
        'run only bounded read-only runtime configuration probes');
    my $serialized = JSON::PP->new->canonical(1)->encode($transport);
    unlike($serialized, qr/\Q$data_instances\E|requirepass|redis\.sock/,
        'redact private socket paths and AUTH material from the transport response');
    for my $tls_reply (undef, '', "port\n0\n", "tls-port\n00\n", "tls-port\n65536\n",
        "tls-port\n0\nprivate error\n", "tls-port\n-1\n", "NOPERM private error\n", "tls-port\n0\nport\n0\n") {
        $runtime_tls = $tls_reply;
        $transport = $manager->transport_status($account);
        ok($transport->{live_tls_port} eq 'unknown' && $transport->{live_plaintext_port} eq 'disabled'
            && JSON::PP->new->encode($transport) !~ /private error/,
            'missing, denied or malformed TLS settings leave plaintext evidence independent');
    }
    $runtime_tls = "tls-port\n65535\n";
    $transport = $manager->transport_status($account);
    ok($transport->{live_tls_port} eq 'unexpected' && $transport->{live_plaintext_port} eq 'disabled'
        && JSON::PP->new->encode($transport) !~ /65535/,
        'a nonzero TLS port is flagged separately even when plaintext is disabled');
    $runtime_tls = "tls-port\n0\n";
    {
        my @seen;
        local $manager->{redis_cli_call} = sub {
            my ($backend, $socket, @args) = @_;
            push @seen, join(' ', @args);
            unlink($path) or die "unlink endpoint during first probe: $!";
            $listener = $listen->();
            return $runtime_port;
        };
        local $manager->{transport_auth_probe} = sub { push @seen, 'PING'; return 'disabled'; };
        $transport = $manager->transport_status($account);
        is_deeply(\@seen, ['CONFIG GET port'], 'do not open the replacement socket for another CLI query');
        is_deeply([@{$transport}{qw(live_plaintext_port live_tls_port live_socket live_auth)}],
            [('unknown') x 4], 'discard the first port reading when the socket changes between commands');
    }
    for my $change (qw(restart replace_socket)) {
        local $manager->{transport_auth_probe} = sub {
            if ($change eq 'restart') {
                $invocation_id = 'e' x 32;
            } else {
                unlink($path) or die "unlink transport endpoint: $!";
                my $replacement = $listen->();
                $listener = $replacement;
            }
            return 'disabled';
        };
        $transport = $manager->transport_status($account);
        is_deeply([@{$transport}{qw(live_plaintext_port live_tls_port live_socket live_auth)}],
            [('unknown') x 4], "discard mixed transport observations after $change");
        $invocation_id = 'a' x 32;
    }
    {
        my $calls = scalar @transport_commands;
        $invocation_id = '0' x 32;
        $transport = $manager->transport_status($account);
        is(scalar @transport_commands, $calls, 'skip runtime commands when service identity is unknown');
        is($transport->{live_tls_port}, 'unknown', 'no TLS claim without a service identity');
        $invocation_id = 'a' x 32;
    }
    $runtime_port = "port\n6379\n";
    is($manager->transport_status($account)->{live_plaintext_port}, 'unexpected',
        'flag an unexpected running plaintext TCP port without returning its number');
    $runtime_port = "private error\n";
    is($manager->transport_status($account)->{live_plaintext_port}, 'unknown',
        'unparseable runtime plaintext port data is unknown, not disabled');
    $runtime_port = "port\n0\n";
    $runtime_socket = "unixsocket\n/tmp/other.sock\n";
    is($manager->transport_status($account)->{live_socket}, 'unexpected',
        'flag a running socket that differs from the verified manifest without exposing it');
    $runtime_socket = "unixsocket\n$data_instances/ormtest/redis.sock\n";
    my $commands_before_unsafe_socket = scalar(@transport_commands);
    chmod(0777, $path) or die "change transport fixture mode: $!";
    $transport = $manager->transport_status($account);
    is($transport->{live_socket}, 'unexpected', 'flag unsafe live socket type, owner, or mode');
    is($transport->{live_plaintext_port}, 'unknown', 'do not query a socket with an unexpected inode');
    is(scalar(@transport_commands), $commands_before_unsafe_socket,
        'unsafe socket metadata stops authenticated CLI probes');
    unlink($path) or die "unlink transport socket fixture: $!";
    is($manager->transport_status($account)->{live_socket}, 'unknown',
        'missing socket metadata does not prove a private live socket');
    $listener = $listen->();
    $auth_mode = 'enabled';
    is($manager->transport_status($account)->{live_auth}, 'enabled',
        'classify a live AUTH requirement without reading or returning its secret');
    $auth_mode = 'invalid';
    is($manager->transport_status($account)->{live_auth}, 'unknown',
        'a failed unauthenticated probe cannot claim an AUTH mode');
    $unit_state = 'inactive';
    $transport = $manager->transport_status($account);
    ok($transport->{success} && $transport->{service_state} eq 'stopped'
        && $transport->{live_plaintext_port} eq 'unknown' && $transport->{live_tls_port} eq 'unknown'
        && $transport->{live_socket} eq 'unknown'
        && $transport->{live_auth} eq 'unknown',
        'a stopped service reports only saved configuration, not invented live exposure');
    $unit_state = 'active';
    $stop_during_probe = 1;
    $auth_mode = 'disabled';
    $transport = $manager->transport_status($account);
    ok($transport->{success} && $transport->{service_state} eq 'stopped'
        && $transport->{live_plaintext_port} eq 'unknown' && $transport->{live_tls_port} eq 'unknown'
        && $transport->{live_socket} eq 'unknown'
        && $transport->{live_auth} eq 'unknown',
        'a running-to-stopped transition clears all live observations');
    $unit_state = 'active';
    $stop_during_probe = 0;
    $change_auth_during_probe = 1;
    $transport = $manager->transport_status($account);
    ok($auth_drift_write_ok && !$transport->{success} && $transport->{error} eq 'instance_unavailable',
        'a concurrent valid AUTH configuration change cannot pair old saved fields with live observations');
    ok($manager->_atomic_write($recovery_config_path, $original_config, 0640, $<, $test_gid),
        'restore the original canonical config after the transport drift fixture');
    {
        my $original_status = \&Orm::Broker::InstanceManager::status;
        for my $terminal_status (
            { success => JSON::PP::true, state => 'not_configured', version => 1 },
            { success => JSON::PP::true, state => 'unknown', version => 1 },
            { error => 'instance_unavailable', success => JSON::PP::false, version => 1 },
        ) {
            my $status_calls = 0;
            no warnings 'redefine';
            local *Orm::Broker::InstanceManager::status = sub {
                return $terminal_status if ++$status_calls == 2;
                return $original_status->(@_);
            };
            $transport = $manager->transport_status($account);
            ok(!$transport->{success} && $transport->{error} eq 'instance_unavailable'
                && $status_calls == 2,
                'removed or invalid instance state after probing fails closed');
        }
    }
    {
        my $manifest_path = $manager->_manifest_path($account->{name});
        open(my $handle, '<', $manifest_path) or die "read transport manifest fixture: $!";
        my $original = do { local $/; <$handle> };
        close($handle) or die "close transport manifest fixture: $!";
        my $valkey = JSON::PP->new->decode($original);
        $valkey->{backend} = 'valkey';
        local $manager->{binary_probe} = sub { return 1; };
        my $write_fixture = sub {
            open(my $output, '>', $manifest_path) or die "write transport manifest fixture: $!";
            print {$output} $_[0];
            close($output) or die "close transport manifest fixture: $!";
        };
        $write_fixture->(JSON::PP->new->canonical(1)->encode($valkey) . "\n");
        @transport_commands = ();
        $runtime_tls = "tls-port\n1\n";
        $transport = $manager->transport_status($account);
        $write_fixture->($original);
        ok($transport->{live_tls_port} eq 'unexpected'
            && $transport->{live_plaintext_port} eq 'disabled'
            && $transport_commands[1][0] eq 'valkey', 'query TLS through the direct Valkey client');
    }
    close($listener) or die "close transport endpoint: $!";
    unlink($path) or die "remove transport endpoint: $!";
}
{
    my @diagnostics_commands;
    local $manager->{redis_cli_call} = sub {
        my ($backend, $socket, @arguments) = @_;
        push @diagnostics_commands, [$backend, $socket, @arguments];
        return "PONG\n" if @arguments == 1 && $arguments[0] eq 'PING';
        if (@arguments == 2 && $arguments[0] eq 'INFO' && $arguments[1] eq 'server') {
            my $version_fields = $backend eq 'valkey'
                ? "redis_version:7.2.4\r\nvalkey_version:8.1.3\r\n"
                : "redis_version:7.2.4\r\n";
            return "# Server\r\n${version_fields}uptime_in_seconds:3600\r\n";
        }
        return "# Memory\r\nused_memory:1048576\r\nused_memory_peak:2097152\r\nmaxmemory:67108864\r\n" if @arguments == 2 && $arguments[0] eq 'INFO' && $arguments[1] eq 'memory';
        return "# Clients\r\nconnected_clients:3\r\nblocked_clients:0\r\nmaxclients:100\r\n" if @arguments == 2 && $arguments[0] eq 'INFO' && $arguments[1] eq 'clients';
        return "# Stats\r\ninstantaneous_ops_per_sec:12\r\nkeyspace_hits:90\r\nkeyspace_misses:10\r\nexpired_keys:4\r\nevicted_keys:2\r\n" if @arguments == 2 && $arguments[0] eq 'INFO' && $arguments[1] eq 'stats';
        return "# Commandstats\r\ncmdstat_get:calls=18,usec=45,usec_per_call=2.50,rejected_calls=0,failed_calls=1\r\ncmdstat_set:calls=7,usec=35,usec_per_call=5.00,rejected_calls=2,failed_calls=0\r\n" if @arguments == 2 && $arguments[0] eq 'INFO' && $arguments[1] eq 'commandstats';
        return "42\n" if @arguments == 1 && $arguments[0] eq 'DBSIZE';
        return undef;
    };
    my $recovery_health = $manager->recovery_health_check($account);
    ok($recovery_health->{success}, 'run one bounded fixed PING in the read-only recovery health check');
    is_deeply([map { [@{$_}[2 .. $#{$_}]] } @diagnostics_commands], [['PING']],
        'recovery health checks never issue commands beyond PING');
    @diagnostics_commands = ();
    {
        local $manager->{redis_cli_call} = sub { return "raw private error\n"; };
        my $failed_health = $manager->recovery_health_check($account);
        is($failed_health->{error}, 'health_probe_failed', 'map probe failures to a fixed safe result');
        is_deeply([sort keys %{$failed_health}], [qw(error success version)],
            'never return raw command output from recovery health checks');
    }
    my $diagnostics = $manager->read_diagnostics($account);
    ok($diagnostics->{success} && $diagnostics->{state} eq 'running',
        'collect safe read-only diagnostics only for a running instance');
    is_deeply([sort keys %{$diagnostics->{diagnostics}}], [sort qw(
        backend blocked_clients commands_per_second connected_clients database_keys evicted_keys expired_keys
        keyspace_hits keyspace_misses maxclients maxmemory_bytes memory_peak_bytes memory_used_bytes server_version uptime_seconds
    )], 'return only the fixed diagnostics field allowlist');
    is_deeply([@{$diagnostics->{diagnostics}}{qw(backend server_version memory_used_bytes database_keys)}],
        ['redis', '7.2.4', 1048576, 42], 'parse bounded values without returning raw INFO output');
    is_deeply([map { [@{$_}[2 .. $#{$_}]] } @diagnostics_commands], [
        ['PING'], ['INFO', 'server'], ['INFO', 'memory'], ['INFO', 'clients'], ['INFO', 'stats'], ['DBSIZE'],
    ], 'run only the fixed read-only Redis command and INFO section allowlist');
    @diagnostics_commands = ();
    my %expected_diagnostic_results = (
        ping => { response => 'PONG' },
        info_server => { server_version => '7.2.4', uptime_seconds => 3600 },
        info_memory => { maxmemory_bytes => 67108864, memory_peak_bytes => 2097152, memory_used_bytes => 1048576 },
        info_clients => { blocked_clients => 0, connected_clients => 3, maxclients => 100 },
        info_stats => { commands_per_second => 12, evicted_keys => 2, expired_keys => 4, keyspace_hits => 90, keyspace_misses => 10 },
        info_commandstats => { commands => [
            { command => 'get', calls => 18, usec => 45 },
            { command => 'set', calls => 7, usec => 35 },
        ], truncated => 0 },
        slowlog => { entries => [
            { command => 'get', duration_usec => 456, timestamp => 1700000000 },
        ], truncated => 0 },
        dbsize => { database_keys => 42 },
    );
    my $slowlog_bulk = sub { return '$' . length($_[0]) . "\r\n" . $_[0] . "\r\n"; };
    my @slowlog_calls;
    my $slowlog_reply = '*1' . "\r\n" . '*6' . "\r\n"
        . ':12' . "\r\n" . ':1700000000' . "\r\n" . ':456' . "\r\n"
        . '*2' . "\r\n" . $slowlog_bulk->('GET') . $slowlog_bulk->('secret-key')
        . $slowlog_bulk->('192.0.2.44:6390') . $slowlog_bulk->('private-client-name');
    local $manager->{slowlog_reply_call} = sub {
        push @slowlog_calls, [@_];
        return $slowlog_reply;
    };
    for my $command_class (qw(ping info_server info_memory info_clients info_stats info_commandstats slowlog dbsize)) {
        my $probe = $manager->read_diagnostic_command($account, $command_class);
        ok($probe->{success} && $probe->{command_class} eq $command_class,
            "run selected $command_class probe and return its fixed class");
        is_deeply($probe->{result}, $expected_diagnostic_results{$command_class},
            "return only the normalized $command_class result fields");
    }
    is_deeply([map { [@{$_}[0 .. 1]] } @slowlog_calls], [['redis', "$data_instances/ormtest/redis.sock"]],
        'read the slow log only from the trusted manifest socket');
    my $slowlog_json = JSON::PP->new->canonical->encode($expected_diagnostic_results{slowlog});
    unlike($slowlog_json, qr/secret-key|192\.0\.2\.44|private-client-name/,
        'discard command arguments and client metadata before building the diagnostic result');
    is_deeply([map { [@{$_}[2 .. $#{$_}]] } @diagnostics_commands], [
        ['PING'], ['INFO', 'server'], ['INFO', 'memory'], ['INFO', 'clients'], ['INFO', 'stats'],
        ['INFO', 'commandstats'], ['DBSIZE'],
    ], 'execute each selected class using only its fixed Redis arguments');
    my $commandstats = Orm::Broker::InstanceManager::_parse_commandstats(
        "# Commandstats\ncmdstat_get:calls=18,usec=45,usec_per_call=2.50,rejected_calls=0,failed_calls=1\n"
            . "cmdstat_acl|whoami:calls=2,usec=12,usec_per_call=6.00\n"
    );
    is_deeply($commandstats, { commands => [
        { command => 'get', calls => 18, usec => 45 },
        { command => 'acl|whoami', calls => 2, usec => 12 },
    ], truncated => 0 }, 'parse command names and counters while discarding timing details and all command arguments');
    is(Orm::Broker::InstanceManager::_parse_commandstats("cmdstat_get:calls=1,usec=2,secret=value\n"), undef,
        'reject malformed command-stat payloads instead of exposing unparsed data');
    is(Orm::Broker::InstanceManager::_parse_commandstats("cmdstat_get;keys:calls=1,usec=2\n"), undef,
        'reject unrecognized command-name characters');
    my $many_commandstats = join('', map { "cmdstat_cmd$_:calls=" . (100 - $_) . ",usec=10,usec_per_call=1.00\n" } 1 .. 61);
    my $bounded_commandstats = Orm::Broker::InstanceManager::_parse_commandstats($many_commandstats);
    ok($bounded_commandstats->{truncated} && @{$bounded_commandstats->{commands}} == 60
        && $bounded_commandstats->{commands}->[0]->{command} eq 'cmd1',
        'return only the 60 most-called command types in deterministic order');
    my $too_many_command_rows = { commands => [map { { command => "cmd$_", calls => 1, usec => 1 } } 1 .. 61], truncated => 1 };
    ok(!Orm::Broker::FleetInventory::_valid_diagnostic_result('info_commandstats', $too_many_command_rows),
        'reject command-stat structures above the shared output row bound');
    my $valid_commandstats = { commands => [
        { command => 'get', calls => 18, usec => 45 }, { command => 'set', calls => 7, usec => 35 },
    ], truncated => 0 };
    ok(Orm::Broker::FleetInventory::_valid_diagnostic_result('info_commandstats', $valid_commandstats),
        'accept the bounded command-stat result schema');
    ok(!Orm::Broker::FleetInventory::_valid_diagnostic_result('info_commandstats', {
        %{$valid_commandstats}, raw_output => 'private command data',
    }), 'reject unexpected raw diagnostic data');
    ok(!Orm::Broker::FleetInventory::_valid_diagnostic_result('info_memory', { memory_used_bytes => 'raw' }),
        'reject nonnumeric output from a selected diagnostic class');
    is(Orm::Broker::InstanceManager::_parse_info_fields("counter:9000000000000001\n", { counter => 'integer' }), undef,
        'reject counters above the numeric response boundary shared with PHP');
    my @command_calls;
    local $manager->{redis_command_call} = sub {
        push @command_calls, [ @_ ];
        return "OK\n";
    };
    my $command_result = $manager->execute_command($account, ['SET', 'cache key', "line\nvalue"]);
    ok($command_result->{success} && $command_result->{state} eq 'running'
        && MIME::Base64::decode_base64($command_result->{output_base64}) eq "OK\n",
        'execute one bounded argv request for a running, verified ORM account');
    is_deeply($command_calls[-1], ['redis', "$data_instances/ormtest/redis.sock", 'SET', 'cache key', "line\nvalue"],
        'dispatch argv through the trusted manifest backend and Unix socket without a shell');
    local $manager->{redis_command_call} = sub { return 'x' x 65537; };
    is($manager->execute_command($account, ['GET', 'key'])->{error}, 'command_unavailable',
        'reject command output above the 64 KiB response bound');
    is($manager->execute_command($account, ['bad command'])->{error}, 'invalid_request',
        'reject a noncanonical command verb before dispatch');
    is(Orm::Broker::SlowLogReader->read_command_output(do {
        pipe(my $reader, my $writer) or die "create RESP test pipe: $!";
        print {$writer} "*2\r\n\$2\r\nOK\r\n\$3\r\na\nb\r\n";
        close($writer) or die "close RESP test writer: $!";
        $reader;
    }), "OK\na\nb\n", 'normalize a bounded RESP array without losing embedded line breaks');
    my $valkey_info = Orm::Broker::InstanceManager::_parse_info_fields(
        "valkey_version:8.1.3\nuptime_in_seconds:3600\n",
        { valkey_version => 'version', uptime_in_seconds => 'integer' },
    );
    is($valkey_info->{valkey_version}, '8.1.3', 'parse Valkey version independently from Redis compatibility version');
    my $manifest_path = $manager->_manifest_path($account->{name});
    my $manifest;
    {
        local $/;
        open(my $manifest_handle, '<', $manifest_path) or die "read diagnostics manifest fixture: $!";
        $manifest = JSON::PP->new->decode(<$manifest_handle>);
        close($manifest_handle) or die "close diagnostics manifest fixture: $!";
    }
    my $redis_manifest_json = JSON::PP->new->canonical(1)->encode($manifest) . "\n";
    $manifest->{backend} = 'valkey';
    local $manager->{binary_probe} = sub { return 1; };
    open(my $valkey_manifest_handle, '>', $manifest_path) or die "write Valkey diagnostics manifest fixture: $!";
    print {$valkey_manifest_handle} JSON::PP->new->canonical(1)->encode($manifest) . "\n";
    close($valkey_manifest_handle) or die "close Valkey diagnostics manifest fixture: $!";
    my $valkey_diagnostics = $manager->read_diagnostics($account);
    my $valkey_version = ref($valkey_diagnostics->{diagnostics}) eq 'HASH'
        ? [@{$valkey_diagnostics->{diagnostics}}{qw(backend server_version)}]
        : undef;
    is_deeply($valkey_version, ['valkey', '8.1.3'],
        'report the actual Valkey version while keeping its Redis compatibility version private');
    open(my $redis_manifest_handle, '>', $manifest_path) or die "restore Redis diagnostics manifest fixture: $!";
    print {$redis_manifest_handle} $redis_manifest_json;
    close($redis_manifest_handle) or die "close restored diagnostics manifest fixture: $!";
    {
        local $manager->{redis_cli_call} = sub { return 'x' x 2048; };
        is(length(Orm::Broker::InstanceManager::_run_redis_cli(
            $manager, 'redis', '/var/lib/orm-instances/acct01/redis.sock', 'INFO', 'stats',
        )), 2048, 'accept INFO sections above 1 KiB within the fixed 32 KiB cap');
        local $manager->{redis_cli_call} = sub { return 'x' x 32769; };
        ok(!defined(Orm::Broker::InstanceManager::_run_redis_cli(
            $manager, 'redis', '/var/lib/orm-instances/acct01/redis.sock', 'INFO', 'stats',
        )), 'reject INFO output above its fixed 32 KiB cap');
    }
    my $bad_diagnostics = Orm::Broker::InstanceManager->new(
        etc_root => $etc_instances,
        data_root => $data_instances,
        policy => $policy,
        expected_owner_uid => $<,
        binary_paths => { redis => ['/usr/bin/redis-server'], valkey => ['/usr/bin/valkey-server'] },
        binary_probe => sub { return $_[0] eq 'redis'; },
        systemctl_call => sub { return (1, 'active'); },
        redis_cli_call => sub {
            my ($backend, $socket, @arguments) = @_;
            return "PONG\n" if $arguments[0] eq 'PING';
            return "redis_version:7.2.4\nuptime_in_seconds:1\n" if $arguments[0] eq 'INFO' && $arguments[1] eq 'server';
            return "used_memory:2097152\nused_memory_peak:1048576\nmaxmemory:67108864\n" if $arguments[0] eq 'INFO' && $arguments[1] eq 'memory';
            return "connected_clients:3\nblocked_clients:0\nmaxclients:100\n" if $arguments[0] eq 'INFO' && $arguments[1] eq 'clients';
            return "instantaneous_ops_per_sec:1\nkeyspace_hits:1\nkeyspace_misses:0\nexpired_keys:0\nevicted_keys:0\n" if $arguments[0] eq 'INFO' && $arguments[1] eq 'stats';
            return "42\n" if $arguments[0] eq 'DBSIZE';
            return undef;
        },
    );
    is($bad_diagnostics->read_diagnostics($account)->{error}, 'diagnostics_unavailable',
        'reject contradictory or incomplete Redis diagnostics');
}
is_deeply($provisioned->{config}, { memory_mib => 64, maxmemory_policy => 'allkeys-lru', maxclients => 100, timeout => 0 },
    'return validated saved settings in the instance status');
my $existing_config_path = "$etc_instances/ormtest/redis.conf";
open(my $existing_config_handle, '<', $existing_config_path) or die "read existing instance config: $!";
my $existing_config_before_defaults = do { local $/; <$existing_config_handle> };
close($existing_config_handle) or die "close existing instance config: $!";
my $custom_defaults_path = "$tmp/etc/missing-instance-policy.json";
my $custom_defaults_policy = {
    version => 5,
    mode => 'enforce',
    exposure => 'advanced',
    default => {
        enabled => JSON::PP::true, max_memory_mib => 64, backup_retention => 2,
        max_clients => 100, max_databases => 16,
    },
    instance_defaults => {
        memory_mib => 24,
        maxmemory_policy => 'allkeys-lfu',
        databases => 5,
        metrics_history_retention_days => 7,
    },
    packages => { starter => {
        enabled => JSON::PP::true, max_memory_mib => 24, backup_retention => 2,
        max_clients => 40, max_databases => 3,
    } },
    resellers => {},
    branding => {
        product_name => 'Open Redis Manager', logo_png_base64 => '', support_url => '', preset => 'orm',
        primary_color => '#C92319', secondary_color => '#A91F18', surface_color => '#FFFFFF',
        text_color => '#172536', footer_visible => JSON::PP::true,
    },
};
open(my $custom_defaults_file, '>', $custom_defaults_path) or die "write custom defaults policy: $!";
print {$custom_defaults_file} JSON::PP->new->canonical(1)->encode($custom_defaults_policy) . "\n";
close($custom_defaults_file) or die "close custom defaults policy: $!";
chmod(0600, $custom_defaults_path) or die "chmod custom defaults policy: $!";
my $defaults_account = { name => 'ormdefaults', uid => $test_uid, gid => $test_gid,
    plan => 'starter', owner => 'reseller1' };
my $defaults_provisioned = $manager->provision($defaults_account, 'generic');
ok($defaults_provisioned->{success} && $defaults_provisioned->{config}->{memory_mib} == 24
    && $defaults_provisioned->{config}->{maxmemory_policy} eq 'allkeys-lfu'
    && $defaults_provisioned->{config}->{maxclients} == 40,
    'apply global memory and eviction defaults while capping clients to the package ceiling');
my $defaults_config_path = "$etc_instances/ormdefaults/redis.conf";
open(my $defaults_config_handle, '<', $defaults_config_path) or die "read new defaults config: $!";
my $defaults_config_text = do { local $/; <$defaults_config_handle> };
close($defaults_config_handle) or die "close new defaults config: $!";
like($defaults_config_text, qr/^databases 3$/m, 'cap the configured database count for the newly provisioned instance');
my $defaults_manifest = $manager->_read_manifest($defaults_account);
is_deeply($defaults_manifest->{provisioned_defaults}, {
    backup_retention => 2, databases => 3, metrics_history_retention_days => 7,
}, 'record the effective package-capped database count and other defaults in the new root-owned manifest');
my $old_history_sample = {
    commands_per_second => 1, connected_clients => 1, keyspace_hits => 1, keyspace_misses => 0,
    memory_peak_bytes => 1024, memory_used_bytes => 512, uptime_seconds => 100,
    sampled_at => int(time - 8 * 24 * 60 * 60),
};
my $old_history_path = "$etc_instances/ormdefaults/metrics-history.json";
open(my $old_history_handle, '>', $old_history_path) or die "write expired history fixture: $!";
print {$old_history_handle} JSON::PP->new->canonical(1)->encode([$old_history_sample]) . "\n";
close($old_history_handle) or die "close expired history fixture: $!";
chmod(0600, $old_history_path) or die "chmod expired history fixture: $!";
chown($<, $<, $old_history_path) or die "chown expired history fixture: $!";
my $new_history_sample = { %{$old_history_sample}, sampled_at => int(time) };
ok($manager->_write_metrics_history($defaults_account, $new_history_sample),
    'prune history using the instance-specific retention while preserving bounded root-owned storage');
my $retained_defaults_history = $manager->dispatch('metrics.history', $defaults_account, undef, undef, undef, '7d');
ok($retained_defaults_history->{success} && @{$retained_defaults_history->{history}} == 1,
    'keep only samples inside the configured seven-day retention window');
open($existing_config_handle, '<', $existing_config_path) or die "recheck existing instance config: $!";
my $existing_config_after_defaults = do { local $/; <$existing_config_handle> };
close($existing_config_handle) or die "close existing instance config: $!";
is($existing_config_after_defaults, $existing_config_before_defaults,
    'leave an existing instance configuration unchanged after global defaults change');
is_deeply($manager->_read_manifest($account)->{provisioned_defaults}, {
    backup_retention => 3, databases => 16, metrics_history_retention_days => 30,
}, 'leave an existing instance snapshot, database, and history defaults unchanged after a global default change');
$custom_defaults_policy->{instance_defaults}->{memory_mib} = 32;
open($custom_defaults_file, '>', $custom_defaults_path) or die "rewrite package memory ceiling policy: $!";
print {$custom_defaults_file} JSON::PP->new->canonical(1)->encode($custom_defaults_policy) . "\n";
close($custom_defaults_file) or die "close package memory ceiling policy: $!";
chmod(0600, $custom_defaults_path) or die "chmod package memory ceiling policy: $!";
my $capped_account = { name => 'ormcapped', uid => $test_uid, gid => $test_gid,
    plan => 'starter', owner => 'reseller1' };
is($manager->provision($capped_account, 'generic')->{error}, 'provider_policy_denied',
    'continue enforcing the package memory ceiling against global defaults');
ok(!-e "$etc_instances/ormcapped" && !-e "$data_instances/ormcapped",
    'do not create instance files when a package ceiling rejects the configured default');
unlink($custom_defaults_path) or die "remove custom defaults policy: $!";

my $migration_etc = "$tmp/migration-etc";
my $migration_data = "$tmp/migration-data";
make_path($migration_etc, $migration_data);
chmod(0755, $migration_etc, $migration_data) or die "chmod migration roots: $!";
my $migration_unit_state = 'inactive';
my $migration_source_version = '7.4.0';
my $migration_target_version = 'Valkey server v=7.2.5';
my $migration_valkey_binary_available = 1;
my $migration_source_info_available = 1;
my $migration_keyspace_available = 1;
my $fail_target_rdb_check = 0;
my $fail_valkey_ping_once = 0;
my $fail_valkey_start_once = 0;
my $fail_pause_ack_once = 0;
my $fail_unpause_once = 0;
my $throw_migration_stop = 0;
my $throw_migration_stop_after_transition = 0;
my @migration_control_commands;
my @migration_cli_calls;
my @migration_systemctl_commands;
my $migration_backup_calls = 0;
my $migration_rdb_check_calls = 0;
my $migration_manager = Orm::Broker::InstanceManager->new(
    etc_root => $migration_etc,
    data_root => $migration_data,
    policy => $policy,
    resolver => $provision_resolver,
    provider_policy => Orm::Broker::ProviderPolicy->new(
        path => "$tmp/etc/missing-migration-policy.json", expected_owner_uid => $<,
    ),
    expected_owner_uid => $<,
    restore_state_timeout => 1,
    binary_paths => { redis => ['/usr/bin/redis-server'], valkey => ['/usr/bin/valkey-server'] },
    binary_probe => sub { return $_[0] ne 'valkey' || $migration_valkey_binary_available; },
    backend_version_probe => sub { return $migration_target_version; },
    redis_cli_call => sub {
        my ($backend, $socket, @arguments) = @_;
        push @migration_cli_calls, [$backend, [@arguments]];
        push @migration_control_commands, join(' ', @arguments)
            if $backend eq 'redis' && $arguments[0] eq 'CLIENT';
        if ($backend eq 'redis' && $arguments[0] eq 'CLIENT' && $arguments[1] eq 'PAUSE'
            && $fail_pause_ack_once) {
            $fail_pause_ack_once = 0;
            return "TIMEOUT\n";
        }
        if ($backend eq 'redis' && $arguments[0] eq 'CLIENT' && $arguments[1] eq 'UNPAUSE'
            && $fail_unpause_once) {
            $fail_unpause_once = 0;
            return "ERROR\n";
        }
        return undef if !$migration_source_info_available && $arguments[0] eq 'INFO' && $arguments[1] eq 'server';
        return "redis_version:$migration_source_version\r\n" if $backend eq 'redis' && $arguments[0] eq 'INFO' && $arguments[1] eq 'server';
        return undef if !$migration_keyspace_available && $arguments[0] eq 'INFO' && $arguments[1] eq 'keyspace';
        return "# Keyspace\r\ndb0:keys=2,expires=1,avg_ttl=10\r\n" if $arguments[0] eq 'INFO' && $arguments[1] eq 'keyspace';
        return "PONG\n" if $arguments[0] eq 'PING' && $backend eq 'redis';
        if ($arguments[0] eq 'PING' && $backend eq 'valkey' && $fail_valkey_ping_once) {
            $fail_valkey_ping_once = 0;
            return "NOAUTH\n";
        }
        return "PONG\n" if $arguments[0] eq 'PING';
        return "OK\n" if $arguments[0] eq 'CLIENT';
        return undef;
    },
    backup_create => sub {
        $migration_backup_calls++;
        my ($backend, $socket, $path) = @_;
        open(my $snapshot, '>', $path) or return 0;
        binmode($snapshot);
        print {$snapshot} 'synthetic RDB snapshot';
        return close($snapshot) ? 1 : 0;
    },
    rdb_check => sub {
        $migration_rdb_check_calls++;
        my ($backend, $path) = @_;
        return 0 if $backend eq 'valkey' && $fail_target_rdb_check;
        open(my $snapshot, '<', $path) or return 0;
        local $/;
        my $content = <$snapshot>;
        close($snapshot);
        return defined($content) && $content eq 'synthetic RDB snapshot';
    },
    systemctl_call => sub {
        my (@args) = @_;
        push @migration_systemctl_commands, [@args];
        return ($migration_unit_state eq 'active', $migration_unit_state) if $args[0] eq 'is-active';
        if ($args[0] eq 'start') {
            if ($fail_valkey_start_once) {
                $fail_valkey_start_once = 0;
                $migration_unit_state = 'inactive';
                return (0, 'inactive');
            }
            $migration_unit_state = 'active';
            return (1, '');
        }
        if ($args[0] eq 'stop') {
            if ($throw_migration_stop) {
                $throw_migration_stop = 0;
                die "synthetic migration stop exception\n";
            }
            $migration_unit_state = 'inactive';
            if ($throw_migration_stop_after_transition) {
                $throw_migration_stop_after_transition = 0;
                die "synthetic post-stop migration exception\n";
            }
            return (1, '');
        }
        return (1, '');
    },
);
my $migration_account = { name => 'ormmig', uid => $test_uid, gid => $test_gid,
    plan => 'starter', owner => 'reseller1' };
my $migration_provisioned = $migration_manager->provision($migration_account, 'generic');
ok($migration_provisioned->{success}, 'provision an isolated Redis fixture for migration tests');
my $run_migration = sub {
    return $migration_manager->migrate_to_valkey($migration_account);
};
my $migration_manifest_path = "$migration_etc/ormmig/manifest.json";
my $legacy_manifest;
{
    local $/;
    open(my $legacy_manifest_handle, '<', $migration_manifest_path) or die "read migration manifest fixture: $!";
    $legacy_manifest = JSON::PP->new->decode(<$legacy_manifest_handle>);
    close($legacy_manifest_handle) or die "close migration manifest fixture: $!";
}
delete $legacy_manifest->{preset};
delete $legacy_manifest->{provisioned_defaults};
$legacy_manifest->{version} = 1;
open(my $legacy_manifest_write, '>', $migration_manifest_path) or die "write legacy migration manifest fixture: $!";
print {$legacy_manifest_write} JSON::PP->new->canonical(1)->encode($legacy_manifest) . "\n";
close($legacy_manifest_write) or die "close legacy migration manifest fixture: $!";
chmod(0640, $migration_manifest_path) or die "chmod legacy migration manifest fixture: $!";
chown($<, $migration_account->{gid}, $migration_manifest_path) or die "chown legacy migration manifest fixture: $!";
my $migration_preflight_manifest_before;
{
    local $/;
    open(my $preflight_manifest_handle, '<', $migration_manifest_path) or die "read migration preflight manifest: $!";
    $migration_preflight_manifest_before = <$preflight_manifest_handle>;
    close($preflight_manifest_handle) or die "close migration preflight manifest: $!";
}
my ($preflight_cli_before, $preflight_systemctl_before) = (scalar @migration_cli_calls, scalar @migration_systemctl_commands);
my ($preflight_backup_before, $preflight_rdb_before) = ($migration_backup_calls, $migration_rdb_check_calls);
my $unsupported_preflight = $migration_manager->migration_preflight($migration_account);
ok($unsupported_preflight->{readiness} eq 'blocked'
    && $unsupported_preflight->{reason} eq 'source_version_unsupported'
    && $unsupported_preflight->{source_version} eq '7.4.0',
    'report a blocked preflight when the Redis source version is outside migration support');
ok($migration_unit_state eq 'active' && $migration_manager->backend($migration_account) eq 'redis'
    && !-e "$migration_data/ormmig/backups" && $migration_backup_calls == $preflight_backup_before
    && $migration_rdb_check_calls == $preflight_rdb_before,
    'keep the running Redis instance and backup/RDB state untouched during a blocked preflight');
is(scalar(grep { $_->[1]->[0] eq 'CLIENT' } @migration_cli_calls[$preflight_cli_before .. $#migration_cli_calls]), 0,
    'do not send CLIENT pause or unpause commands during migration preflight');
is_deeply([map { $_->[0] } @migration_systemctl_commands[$preflight_systemctl_before .. $#migration_systemctl_commands]], ['is-active'],
    'limit the migration preflight service check to a read-only active-state query');
my $migration_preflight_manifest_after;
{
    local $/;
    open(my $preflight_manifest_handle, '<', $migration_manifest_path) or die "recheck migration preflight manifest: $!";
    $migration_preflight_manifest_after = <$preflight_manifest_handle>;
    close($preflight_manifest_handle) or die "close rechecked migration preflight manifest: $!";
}
is($migration_preflight_manifest_after, $migration_preflight_manifest_before,
    'preserve the manifest bytes during migration preflight');
$migration_source_version = '7.2.5';
my $eligible_preflight = $migration_manager->migration_preflight($migration_account);
ok($eligible_preflight->{readiness} eq 'ready' && $eligible_preflight->{reason} eq 'checks_passed'
    && $eligible_preflight->{source_version} eq '7.2.5' && $eligible_preflight->{target_version} eq '7.2.5',
    'report eligible only after fixed source, target, service, and keyspace checks pass');
my $preflight_client_pause_commands = scalar grep { $_->[1]->[0] eq 'CLIENT' }
    @migration_cli_calls[$preflight_cli_before .. $#migration_cli_calls];
ok($migration_unit_state eq 'active' && $migration_manager->backend($migration_account) eq 'redis'
    && !-e "$migration_data/ormmig/backups" && $migration_backup_calls == $preflight_backup_before
    && $migration_rdb_check_calls == $preflight_rdb_before
    && $preflight_client_pause_commands == 0,
    'keep Redis, service, and snapshot state untouched when the preflight reports eligibility');
$migration_target_version = 'Valkey server v=7.1.9';
is($migration_manager->migration_preflight($migration_account)->{reason}, 'target_version_unsupported',
    'block the preflight when installed Valkey is below the supported minimum');
$migration_target_version = 'Valkey server v=7.2.5';
$migration_valkey_binary_available = 0;
is($migration_manager->migration_preflight($migration_account)->{reason}, 'target_unavailable',
    'block the preflight when Valkey is not installed');
$migration_valkey_binary_available = 1;
$migration_unit_state = 'inactive';
is($migration_manager->migration_preflight($migration_account)->{reason}, 'service_not_running',
    'block migration preflight while the Redis service is not active');
$migration_unit_state = 'active';
$migration_source_info_available = 0;
is($migration_manager->migration_preflight($migration_account)->{readiness}, 'unknown',
    'keep source version probe failures unknown instead of treating them as a supported version');
$migration_source_info_available = 1;
$migration_keyspace_available = 0;
is($migration_manager->migration_preflight($migration_account)->{reason}, 'keyspace_unavailable',
    'keep keyspace probe failures unknown and block migration eligibility');
$migration_keyspace_available = 1;
$migration_source_version = '7.4.0';
is($run_migration->()->{error}, 'migration_unsupported',
    'reject Redis 7.4 before pausing or modifying the instance');
is($migration_unit_state, 'active', 'keep Redis running when the source version is unsupported');
$migration_source_version = '7.2.5';
$fail_pause_ack_once = 1;
my $pause_ack_failure = $run_migration->();
is($pause_ack_failure->{error}, 'migration_pause_failed',
    'report a missing pause acknowledgement after attempting to clear any ambiguous write pause');
ok($migration_unit_state eq 'active' && $migration_manager->backend($migration_account) eq 'redis'
    && $migration_control_commands[-2] eq 'CLIENT PAUSE 180000 WRITE'
    && $migration_control_commands[-1] eq 'CLIENT UNPAUSE',
    'clear the write barrier when the pause command may have succeeded without a verified reply');
$fail_pause_ack_once = 1;
$fail_unpause_once = 1;
my $pause_recovery_retry = $run_migration->();
is($pause_recovery_retry->{error}, 'migration_failed',
    'report a recovered migration failure after retrying an unsuccessful unpause');
ok(@migration_control_commands >= 3
    && $migration_control_commands[-3] eq 'CLIENT PAUSE 180000 WRITE'
    && $migration_control_commands[-2] eq 'CLIENT UNPAUSE'
    && $migration_control_commands[-1] eq 'CLIENT UNPAUSE'
    && $migration_unit_state eq 'active' && $migration_manager->backend($migration_account) eq 'redis',
    'retry and verify unpause after the first recovery command fails');
my $original_migration_cli_command = \&Orm::Broker::InstanceManager::_redis_cli_command;
my $throw_migration_pause = 1;
my $pause_exception_migration;
{
    local *Orm::Broker::InstanceManager::_redis_cli_command = sub {
        my ($self, $backend, $socket, @arguments) = @_;
        if ($throw_migration_pause && $backend eq 'redis'
            && @arguments >= 2 && $arguments[0] eq 'CLIENT' && $arguments[1] eq 'PAUSE') {
            $throw_migration_pause = 0;
            push @migration_control_commands, join(' ', @arguments);
            die "synthetic ambiguous pause exception\n";
        }
        return $original_migration_cli_command->(@_);
    };
    $pause_exception_migration = $run_migration->();
}
is($pause_exception_migration->{error}, 'migration_failed',
    'recover an unexpected exception during the ambiguous pause-command boundary');
ok($migration_control_commands[-2] eq 'CLIENT PAUSE 180000 WRITE'
    && $migration_control_commands[-1] eq 'CLIENT UNPAUSE'
    && $migration_unit_state eq 'active' && $migration_manager->backend($migration_account) eq 'redis',
    'clear the possible write pause when the pause call throws before returning');
$fail_target_rdb_check = 1;
is($run_migration->()->{error}, 'migration_validation_failed',
    'refuse to stop Redis when the Valkey checker rejects the snapshot');
is($migration_unit_state, 'active', 'leave the Redis service active after target snapshot validation fails');
$fail_target_rdb_check = 0;
$throw_migration_stop = 1;
my $exception_migration = $run_migration->();
ok(!$exception_migration->{success} && $exception_migration->{error} eq 'migration_failed'
    && defined($exception_migration->{safety_backup_id}),
    'report an unexpected migration exception after recovering its safety state');
ok($migration_unit_state eq 'active' && $migration_manager->backend($migration_account) eq 'redis',
    'keep the original Redis service and backend after an exception before service stop');
ok(@migration_control_commands >= 2
    && $migration_control_commands[-2] eq 'CLIENT PAUSE 180000 WRITE'
    && $migration_control_commands[-1] eq 'CLIENT UNPAUSE',
    'unpause Redis when an exception escapes after the write barrier is set');
$throw_migration_stop_after_transition = 1;
my $post_stop_exception_migration = $run_migration->();
ok(!$post_stop_exception_migration->{success}
    && $post_stop_exception_migration->{error} eq 'migration_failed'
    && defined($post_stop_exception_migration->{safety_backup_id}),
    'report an exception after service stop with the retained rollback snapshot');
ok($migration_unit_state eq 'active' && $migration_manager->backend($migration_account) eq 'redis',
    'restore the Redis manifest and service after an exception immediately after stopping');
$fail_valkey_start_once = 1;
my $target_start_failure = $run_migration->();
ok(!$target_start_failure->{success} && $target_start_failure->{error} eq 'migration_failed'
    && defined($target_start_failure->{safety_backup_id}),
    'retain the safety snapshot when Valkey fails to start');
ok($migration_unit_state eq 'active' && $migration_manager->backend($migration_account) eq 'redis',
    'roll back Redis from a known inactive state after the Valkey start command fails');
$fail_valkey_ping_once = 1;
my $rolled_back_migration = $run_migration->();
diag('migration rollback fixture response: ' . JSON::PP->new->canonical(1)->encode($rolled_back_migration))
    if !$rolled_back_migration->{success};
ok(!$rolled_back_migration->{success} && $rolled_back_migration->{error} eq 'migration_failed'
    && defined($rolled_back_migration->{safety_backup_id}), 'roll back a target health failure and return its retained snapshot');
is($migration_manager->backend($migration_account), 'redis', 'restore the Redis backend manifest after a failed Valkey start check');
is($migration_manager->_read_manifest($migration_account)->{version}, 1,
    'restore the original version-one manifest exactly after migration rollback');
is($migration_unit_state, 'active', 'restart the Redis service after a failed migration');
my $successful_migration = $run_migration->();
diag('migration success fixture response: ' . JSON::PP->new->canonical(1)->encode($successful_migration))
    if !$successful_migration->{success};
ok($successful_migration->{success} && $successful_migration->{source_backend} eq 'redis'
    && $successful_migration->{target_backend} eq 'valkey', 'switch a validated Redis instance to Valkey');
is($migration_manager->backend($migration_account), 'valkey', 'persist the Valkey backend only after verification');
is($migration_manager->_read_manifest($migration_account)->{version}, 2,
    'write a version-two manifest when the Valkey backend is committed');
is($migration_unit_state, 'active', 'leave the verified Valkey service running');

my $backup_root_path = "$data_instances/.orm-backups";
my $account_backup_path = "$backup_root_path/ormtest";
my $backup_create_frame = JSON::PP->new->canonical(1)->encode({ operation => 'backup.create', version => 1 }) . "\n";
{
    local *Orm::Broker::InstanceManager::_sync_backup_parent = sub { return 0; };
    is($manager->dispatch('backup.create', $account)->{error}, 'backup_storage_unavailable',
        'refuse first snapshot when backup parent directory entries cannot be synced');
}
my $created_backup = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $backup_create_frame, $account->{uid}, $resolver, $manager,
));
ok($created_backup->{success} && $created_backup->{backup}->{size_bytes} > 0,
    'create an account-scoped RDB snapshot for a running instance');
is_deeply($account_operation_audit[-1], [$account->{uid}, 'ormtest', 'backup.create', 'success', 'running'],
    'audit cPanel backup creation with the kernel peer UID and normalized outcome only');
like($created_backup->{backup}->{id}, qr/\Asnapshot-[0-9]{10}-[a-f0-9]{8}[.]rdb\z/, 'return only the generated snapshot identifier');
my @backup_root_stat = stat($backup_root_path);
is($backup_root_stat[4], $<, 'shared backup root is controlled by the privileged manager');
is($backup_root_stat[2] & 0777, 0711, 'shared backup root cannot be listed or modified by accounts');
my @account_backup_stat = stat($account_backup_path);
is($account_backup_stat[4], $<, 'per-account backup directory is root-owned');
is($account_backup_stat[5], $account->{gid}, 'per-account backup directory is group-readable only by its account');
is($account_backup_stat[2] & 0777, 0750, 'account can list backups but cannot replace them');
my $backup_file_path = "$account_backup_path/$created_backup->{backup}->{id}";
my @backup_file_stat = stat($backup_file_path);
is($backup_file_stat[4], $<, 'snapshot is owned by the privileged manager');
is($backup_file_stat[5], $account->{gid}, 'snapshot is readable by its cPanel account group');
is($backup_file_stat[2] & 0777, 0640, 'snapshot is not writable by the cPanel account');
my $listed_backups = $manager->dispatch('backup.list', $account);
ok($listed_backups->{success} && @{$listed_backups->{backups}} == 1
    && $listed_backups->{backups}->[0]->{id} eq $created_backup->{backup}->{id},
    'list only validated account snapshots with their metadata');
for (1 .. 3) {
    sleep 1;
    my $additional_backup = $manager->dispatch('backup.create', $account);
    ok($additional_backup->{success}, 'create a subsequent bounded retained backup');
}
$listed_backups = $manager->dispatch('backup.list', $account);
ok($listed_backups->{success} && @{$listed_backups->{backups}} == 3,
    'retain only the three most recent account snapshots');
ok(!(grep { $_->{id} eq $created_backup->{backup}->{id} } @{$listed_backups->{backups}}),
    'remove the oldest snapshot only after its replacements complete');
my @transaction_baseline = map { $_->{id} } @{$listed_backups->{backups}};
my %transaction_sizes = map { $_->{id} => $_->{size_bytes} } @{$listed_backups->{backups}};
{
    my $next = \&Orm::Broker::BackupTransaction::_next_directory_entry;
    my $read = 0;
    local *Orm::Broker::BackupTransaction::_next_directory_entry = sub {
        return $next->(@_) if ++$read == 1;
        $! = EIO;
        return undef;
    };
    is($manager->dispatch('backup.list', $account)->{error}, 'backup_recovery_required',
        'partial transaction directory read fails closed instead of hiding journal or stage residue');
}
{
    my $next = \&Orm::Broker::InstanceManager::_next_backup_directory_entry;
    my $read = 0;
    local *Orm::Broker::InstanceManager::_next_backup_directory_entry = sub {
        return $next->(@_) if ++$read == 1;
        $! = EIO;
        return undef;
    };
    is($manager->dispatch('backup.list', $account)->{error}, 'backup_storage_unavailable',
        'partial snapshot directory read cannot return a truncated backup listing');
}
{
    my $read = 0;
    local *Orm::Broker::BackupTransaction::_next_directory_entry = sub {
        return 'unexpected-' . ++$read;
    };
    is($manager->dispatch('backup.list', $account)->{error}, 'backup_recovery_required',
        'transaction directory scan rejects more than the bounded number of entries');
}
{
    my $read = 0;
    local *Orm::Broker::InstanceManager::_next_backup_directory_entry = sub {
        return 'unexpected-' . ++$read;
    };
    ok(!defined($manager->_read_backup_entries($account_backup_path, $account)),
        'snapshot directory scan rejects excessive entries before returning an empty listing');
}
ok($manager->dispatch('backup.list', $account)->{success},
    'normal backup listing recovers after injected directory read failures');
my %transaction_bytes;
for my $id (@transaction_baseline) {
    open(my $saved, '<', "$account_backup_path/$id") or die "read isolated snapshot: $!";
    binmode($saved);
    $transaction_bytes{$id} = do { local $/; <$saved> };
    close($saved) or die "close isolated snapshot: $!";
}
for my $fault_point (qw(stage_fsync publish_rename retire_rename receipt_write)) {
    my $injected = 0;
    {
        local $manager->{backup_fault} = sub {
            my ($point) = @_;
            if ($point eq $fault_point) {
                $injected++;
                die "isolated backup transaction fault\n";
            }
        };
        my $response = $manager->dispatch('backup.create', $account);
        ok(!$response->{success} && $injected == 1,
            "fault at $fault_point interrupts backup without a success receipt");
    }
    open(my $fault_journal, '<', "$account_backup_path/.backup-transaction.json")
        or die "read interrupted backup journal: $!";
    my $fault_record = JSON::PP->new->decode(do { local $/; <$fault_journal> });
    close($fault_journal) or die "close interrupted backup journal: $!";
    ok(!defined($fault_record->{preserve_id}),
        "fault at $fault_point records an ordinary backup without a restore preserve target");
    is_deeply($fault_record->{retire}, [$transaction_baseline[-1]],
        "fault at $fault_point retains the retirement plan written before the backup CLI");
    is($manager->dispatch('backup.list', $account)->{error}, 'backup_recovery_required',
        "fault at $fault_point exposes read-only recovery state");
    is($manager->dispatch('backup.create', $account)->{error}, 'backup_recovery_required',
        "fault at $fault_point blocks an automatic second backup");
    is($manager->dispatch('backup.restore', $account, undef, undef, $transaction_baseline[0])->{error},
        'backup_recovery_required', "fault at $fault_point blocks restore before data mutation");
    for my $id (@transaction_baseline) {
        my $original = "$account_backup_path/$id";
        my $retired = "$account_backup_path/.retired-$id";
        my $present = -f $original ? $original : $retired;
        ok(-f $present && -s $present == $transaction_sizes{$id},
            "fault at $fault_point preserves old snapshot bytes for $id");
        rename($retired, $original) or die "restore isolated fixture: $!" if $present eq $retired;
    }
    opendir(my $transaction_dir, $account_backup_path) or die "open isolated fixture: $!";
    my @residue = grep { /\A(?:[.]snapshot-|[.]retired-|[.]backup-txn-|[.]backup-transaction[.]json|snapshot-)/ }
        readdir($transaction_dir);
    closedir($transaction_dir) or die "close isolated fixture: $!";
    my %baseline = map { $_ => 1 } @transaction_baseline;
    for my $name (@residue) {
        next if $baseline{$name};
        unlink("$account_backup_path/$name") or die "clear isolated fixture residue: $!";
    }
    my $after_recovery = $manager->dispatch('backup.list', $account);
    ok($after_recovery->{success} && @{$after_recovery->{backups}} == 3,
        "isolated fixture reconciliation restores prior backup listing after $fault_point");
}
my $orphan_restore = "$account_backup_path/.restore-99999999-deadbeef.tmp";
open(my $orphan_file, '>', $orphan_restore) or die "create isolated orphan restore stage: $!";
print {$orphan_file} 'partial restore stage';
close($orphan_file) or die "close isolated orphan restore stage: $!";
is($manager->dispatch('backup.list', $account)->{error}, 'backup_recovery_required',
    'legacy backup directory with an orphan restore stage requires review');
unlink($orphan_restore) or die "clear isolated orphan restore stage: $!";
ok($manager->dispatch('backup.list', $account)->{success},
    'legacy backup directory without a journal or residue remains readable');
{
    local $manager->{backup_fault} = sub {
        die "isolated final fsync fault\n" if $_[0] eq 'retirement_fsync';
    };
    ok(!$manager->dispatch('backup.create', $account)->{success},
        'interrupted final retirement sync cannot report backup success');
}
is($manager->dispatch('backup.list', $account)->{error}, 'backup_recovery_required',
    'durable receipt without final clean phase still blocks new work even after retired names disappear');
open(my $final_journal, '<', "$account_backup_path/.backup-transaction.json")
    or die "read isolated final journal: $!";
my $final_record = JSON::PP->new->decode(do { local $/; <$final_journal> });
close($final_journal) or die "close isolated final journal: $!";
is($final_record->{phase}, 'complete', 'final fsync fault preserves an inspectable durable receipt');
for my $id (@transaction_baseline) {
    next if -f "$account_backup_path/$id";
    open(my $restore_old, '>', "$account_backup_path/$id") or die "rebuild isolated fixture: $!";
    binmode($restore_old);
    print {$restore_old} $transaction_bytes{$id} or die "write isolated fixture: $!";
    close($restore_old) or die "close isolated fixture: $!";
    chown($<, $account->{gid}, "$account_backup_path/$id")
        && chmod(0640, "$account_backup_path/$id") or die "secure isolated fixture: $!";
}
unlink("$account_backup_path/$final_record->{backup_id}") or die "remove isolated new snapshot: $!";
unlink("$account_backup_path/.backup-transaction.json") or die "remove isolated receipt: $!";
ok($manager->dispatch('backup.list', $account)->{success},
    'isolated fixture resumes normal listing after explicit reconciliation');
my $excess_backup_id = sprintf('snapshot-%010d-deadbeef.rdb', time);
my $excess_backup_path = "$account_backup_path/$excess_backup_id";
open(my $excess_backup, '>', $excess_backup_path) or die "create excess backup fixture: $!";
print {$excess_backup} 'synthetic RDB snapshot';
close($excess_backup) or die "close excess backup fixture: $!";
chown($<, $account->{gid}, $excess_backup_path) or die "chown excess backup fixture: $!";
chmod(0640, $excess_backup_path) or die "chmod excess backup fixture: $!";
$fail_backup_once = 1;
is($manager->dispatch('backup.list', $account)->{error}, 'backup_storage_unavailable',
    'report an excess snapshot directory as requiring inspection');
is($manager->dispatch('backup.create', $account)->{error}, 'backup_storage_unavailable',
    'refuse to publish or prune when the directory already exceeds retention bounds');
ok($fail_backup_once && -e $excess_backup_path,
    'excess-entry preflight leaves both the backup CLI and existing snapshots untouched');
unlink($excess_backup_path) or die "remove excess backup fixture: $!";
$fail_backup_once = 1;
my $failed_backup = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $backup_create_frame, $account->{uid}, $resolver, $manager,
));
is($failed_backup->{error}, 'backup_failed',
    'reject a failed RDB transfer and remove its partial temporary file');
is_deeply($account_operation_audit[-1], [$account->{uid}, 'ormtest', 'backup.create', 'failure', 'running'],
    'audit failed backup creation without recording snapshot identifiers or raw errors');
$listed_backups = $manager->dispatch('backup.list', $account);
ok($listed_backups->{success} && @{$listed_backups->{backups}} == 3,
    'preserve existing snapshots after a failed backup');
my $rdb_checks_before_invalid_backup = scalar @rdb_check_calls;
$fail_rdb_check = 1;
is($manager->dispatch('backup.create', $account)->{error}, 'backup_invalid',
    'reject a transferred RDB that fails backend validation before publication');
$fail_rdb_check = 0;
ok(@rdb_check_calls == $rdb_checks_before_invalid_backup + 1,
    'run the backend checker against the new staged backup');
{
    local $manager->{rdb_check} = undef;
    local $manager->{rdb_check_paths} = { redis => [], valkey => [] };
    is($manager->dispatch('backup.create', $account)->{error}, 'backup_validation_unavailable',
        'distinguish an unavailable trusted RDB checker from an invalid transfer');
}
$listed_backups = $manager->dispatch('backup.list', $account);
ok($listed_backups->{success} && @{$listed_backups->{backups}} == 3,
    'invalid new RDB does not prune previously retained snapshots');
opendir(my $invalid_backup_dir, $account_backup_path) or die "list invalid backup fixture directory: $!";
my @invalid_backup_stages = grep { /\A[.]snapshot-.*[.]tmp\z/ } readdir($invalid_backup_dir);
closedir($invalid_backup_dir) or die "close invalid backup fixture directory: $!";
is(scalar @invalid_backup_stages, 0, 'invalid new RDB leaves no staged file');
my $restore_id = $listed_backups->{backups}->[1]->{id};
my $dump_path = "$data_instances/ormtest/dump.rdb";
open(my $old_dump, '>', $dump_path) or die "create previous dump fixture: $!";
binmode($old_dump);
print {$old_dump} 'old on-disk cache state';
close($old_dump) or die "close previous dump fixture: $!";
chmod(0600, $dump_path) or die "chmod previous dump fixture: $!";
chown($test_uid, $test_gid, $dump_path) or die "chown previous dump fixture: $!";
$current_snapshot = 'live pre-restore state';
my $restored = $manager->dispatch('backup.restore', $account, undef, undef, $restore_id);
ok($restored->{success} && $restored->{backup_id} eq $restore_id && $restored->{state} eq 'running',
    'restore only the selected validated account snapshot and verify the service is running');
like($restored->{safety_backup_id}, qr/\Asnapshot-[0-9]{10}-[a-f0-9]{8}[.]rdb\z/,
    'return the safety snapshot created before replacing cache data');
open(my $restored_dump, '<', $dump_path) or die "read restored dump fixture: $!";
binmode($restored_dump);
local $/;
is(<$restored_dump>, 'synthetic RDB snapshot', 'replace dump.rdb with the validated selected snapshot');
close($restored_dump) or die "close restored dump fixture: $!";
$listed_backups = $manager->dispatch('backup.list', $account);
ok($listed_backups->{success} && @{$listed_backups->{backups}} == 3
    && (grep { $_->{id} eq $restore_id } @{$listed_backups->{backups}})
    && (grep { $_->{id} eq $restored->{safety_backup_id} } @{$listed_backups->{backups}}),
    'retain both the selected snapshot and safety snapshot within the three-backup limit');
open(my $restore_journal, '<', "$account_backup_path/.backup-transaction.json")
    or die "read restore transaction journal: $!";
my $restore_record = JSON::PP->new->decode(do { local $/; <$restore_journal> });
close($restore_journal) or die "close restore transaction journal: $!";
is($restore_record->{preserve_id}, $restore_id,
    'durably identify the selected snapshot that restore must preserve');
my %restore_retained = map { $_->{id} => 1 } @{$listed_backups->{backups}};
is_deeply([sort @{$restore_record->{retire}}],
    [sort grep { !$restore_retained{$_} } @{$restore_record->{baseline}}],
    'durably record the exact baseline snapshots retired by the restore safety backup');
my $restore_transaction = $manager->_backup_transaction($account_backup_path, $account);
is($restore_transaction->_valid_record({ %{$restore_record}, preserve_id => 'snapshot-0000000000-00000000.rdb' }), 0,
    'reject a journal that preserves a snapshot absent from its baseline');
is($restore_transaction->_valid_record({ %{$restore_record}, retire => [$restore_id] }), 0,
    'reject a journal that retires the selected restore snapshot');
is_deeply($restore_audit[-1], [$account->{uid}, 'ormtest', $restore_id, $restored->{safety_backup_id}, 'success', 'running'],
    'audit restore actor, account, snapshot IDs, result, and service state');
my $missing_restore = $manager->dispatch('backup.restore', $account, undef, undef, 'snapshot-0000000000-00000000.rdb');
is($missing_restore->{error}, 'backup_not_found', 'reject a validly-shaped snapshot ID absent from this account');
my $stop_calls_before_bad_rdb = scalar grep { $_->[0] eq 'stop' } @systemctl_calls;
$fail_rdb_check = 1;
is($manager->dispatch('backup.restore', $account, undef, undef, $restore_id)->{error}, 'backup_invalid',
    'reject a snapshot that fails backend RDB validation');
$fail_rdb_check = 0;
is(scalar(grep { $_->[0] eq 'stop' } @systemctl_calls), $stop_calls_before_bad_rdb,
    'do not stop or replace data when the selected RDB is invalid');
$current_snapshot = 'live before rollback';
$fail_restore_start_once = 1;
my $rolled_back_restore = $manager->dispatch('backup.restore', $account, undef, undef, $restore_id);
is($rolled_back_restore->{error}, 'restore_failed', 'report a rejected restored RDB after rollback succeeds');
like($rolled_back_restore->{safety_backup_id}, qr/\Asnapshot-[0-9]{10}-[a-f0-9]{8}[.]rdb\z/,
    'identify the fresh safety snapshot when the attempted restore fails');
$listed_backups = $manager->dispatch('backup.list', $account);
ok($listed_backups->{success} && (grep { $_->{id} eq $rolled_back_restore->{safety_backup_id} } @{$listed_backups->{backups}}),
    'retain the failed attempt safety snapshot for manual recovery');
open(my $rollback_dump, '<', $dump_path) or die "read rollback dump fixture: $!";
binmode($rollback_dump);
is(<$rollback_dump>, 'live before rollback', 'restore the safety snapshot after the selected backup fails to start');
close($rollback_dump) or die "close rollback dump fixture: $!";
is($unit_state, 'active', 'restart the service after automatic rollback');
my $retention_policy_path = "$tmp/etc/missing-instance-policy.json";
open($provider_policy_file, '>', $retention_policy_path) or die "create retention policy fixture: $!";
print {$provider_policy_file} JSON::PP->new->canonical(1)->encode({
    version => 1, mode => 'enforce',
    default => { enabled => JSON::PP::true, max_memory_mib => 64, backup_retention => 2 },
    packages => {},
}) . "\n";
close($provider_policy_file) or die "close retention policy fixture: $!";
chmod(0600, $retention_policy_path) or die "chmod retention policy fixture: $!";
sleep 1;
ok($manager->dispatch('backup.create', $account)->{success}, 'create a snapshot under an enforced two-snapshot retention policy');
sleep 1;
ok($manager->dispatch('backup.create', $account)->{success}, 'create the next snapshot under the enforced retention policy');
$listed_backups = $manager->dispatch('backup.list', $account);
ok($listed_backups->{success} && @{$listed_backups->{backups}} == 3,
    'retain the existing instance snapshot policy captured when it was provisioned');
{
    package Local::OneBackupRetentionPolicy;
    sub effective_for { return { mode => 'enforce', backup_retention => 1 }; }
}
my $legacy_one_manifest = { %{$manager->_read_manifest($account)}, version => 1 };
my $journal_before_one = do {
    open(my $fh, '<', "$account_backup_path/.backup-transaction.json") or die "read journal fixture: $!";
    my $bytes = do { local $/; <$fh> };
    close($fh) or die "close journal fixture: $!";
    $bytes;
};
{
    local $manager->{provider_policy} = bless {}, 'Local::OneBackupRetentionPolicy';
    is($manager->_create_backup_locked($account, $legacy_one_manifest, $account_backup_path, $restore_id)->{error},
        'backup_retention_failed', 'reject a one-snapshot restore policy before any safety backup mutation');
}
open(my $after_one, '<', "$account_backup_path/.backup-transaction.json") or die "read journal fixture: $!";
is(do { local $/; <$after_one> }, $journal_before_one,
    'one-snapshot preflight leaves the previous durable receipt unchanged');
close($after_one) or die "close journal fixture: $!";
unlink($retention_policy_path) or die "remove retention policy fixture: $!";
my $metrics = $manager->dispatch('instance.metrics', $account);
ok($metrics->{success}, 'collect current metrics for the running account instance');
is_deeply([@{$metrics}{qw(memory_used_bytes memory_peak_bytes connected_clients uptime_seconds commands_per_second keyspace_hits keyspace_misses)}],
    [1048576, 2097152, 3, 3600, 12, 90, 10], 'return only parsed numeric metrics');
is($metrics->{ping_latency_us}, 1250, 'include bounded local PING time without changing INFO metrics');
is_deeply($latency_calls[-1], ['redis', "$data_instances/ormtest/redis.sock"],
    'probe only the manifest-selected Redis socket for the current account');
ok(!$metrics->{stale} && $metrics->{retained} && $metrics->{sampled_at} =~ /\A[0-9]{10}\z/,
    'mark the live sample fresh, retained, and record its capture time');
is_deeply([sort keys %{$metrics}], [qw(commands_per_second connected_clients keyspace_hits keyspace_misses memory_peak_bytes memory_used_bytes ping_latency_us retained sampled_at stale success uptime_seconds version)],
    'metrics response contains only the fixed numeric allowlist and envelope');
my $metrics_path = "$etc_instances/ormtest/metrics.json";
ok(-f $metrics_path, 'persist the latest metrics sample in the root-owned account metadata directory');
my @metrics_stat = stat($metrics_path);
is($metrics_stat[4], $<, 'metrics snapshot is owned by the privileged manager');
is($metrics_stat[5], $<, 'metrics snapshot is not readable through the cPanel account group');
is($metrics_stat[2] & 0777, 0600, 'metrics snapshot permissions are root-only');
my $service_mutations_before_latency_fail = scalar grep { $_->[0] =~ /\A(?:start|stop|restart)\z/ } @systemctl_calls;
for my $invalid_latency (undef, 0, 250001, 'not-a-number', 'die') {
    $latency_probe_result = $invalid_latency;
    my $without_latency = $manager->dispatch('instance.metrics', $account);
    ok($without_latency->{success} && $without_latency->{memory_used_bytes} == 1048576
        && !exists($without_latency->{ping_latency_us}),
        'failed or invalid PING remains unavailable without degrading INFO metrics');
}
$latency_probe_result = 1;
is($manager->dispatch('instance.metrics', $account)->{ping_latency_us}, 1,
    'accept the smallest measurable local PING value');
$latency_probe_result = 250000;
is($manager->dispatch('instance.metrics', $account)->{ping_latency_us}, 250000,
    'accept the configured upper bound without extrapolating beyond it');
$latency_probe_result = undef;
my $collector_without_latency = $manager->dispatch('instance.metrics', $account);
my $history_without_latency = $manager->_read_metrics_history_file($account);
ok($collector_without_latency->{success} && !exists($collector_without_latency->{ping_latency_us})
    && ref($history_without_latency) eq 'ARRAY'
    && !exists($history_without_latency->[-1]->{ping_latency_us}),
    'a failed hourly PING stores INFO metrics without carrying forward a prior latency value');
$latency_probe_result = 1250;
is(scalar(grep { $_->[0] =~ /\A(?:start|stop|restart)\z/ } @systemctl_calls),
    $service_mutations_before_latency_fail, 'failed PING does not start, stop, or restart a service');
my $restored_latency = $manager->dispatch('instance.metrics', $account);
is($restored_latency->{ping_latency_us}, 1250, 'a successful PING restores a current latency value');
my %invalid_latency_sample = (map { $_ => $metrics->{$_} } qw(
    commands_per_second connected_clients keyspace_hits keyspace_misses memory_peak_bytes
    memory_used_bytes uptime_seconds sampled_at
));
$invalid_latency_sample{ping_latency_us} = 250001;
ok(!$manager->_write_metrics_snapshot($account, \%invalid_latency_sample)
    && !$manager->_write_metrics_history($account, \%invalid_latency_sample),
    'reject out-of-range latency before writing either protected metrics file');
my $probe_calls_before_fleet_usage = scalar @metrics_calls;
my $fresh_fleet_usage = $manager->fleet_usage($account);
is_deeply($fresh_fleet_usage, {
    connected_clients => 3, client_limit => 100, memory_limit_bytes => 64 * 1024 * 1024,
    memory_used_bytes => 1048576, sampled_at => 0 + $restored_latency->{sampled_at}, state => 'fresh',
    generation => 'verified', keyspace_hits => 90, keyspace_misses => 10,
}, 'show fresh account usage and validated limits from the root-owned snapshot');
is(scalar @metrics_calls, $probe_calls_before_fleet_usage,
    'read fleet row usage without probing Redis or Valkey');
$invocation_id = 'b' x 32;
is($manager->fleet_usage($account)->{generation}, 'changed',
    'withhold sample generation after a service invocation changes');
$invocation_id = '0' x 32;
is($manager->fleet_usage($account)->{generation}, 'unknown',
    'withhold sample generation when systemd cannot supply a valid invocation ID');
$invocation_id = 'a' x 32;
my $config_path = "$etc_instances/ormtest/redis.conf";
open(my $config_read, '<', $config_path) or die "read config fixture: $!";
my $same_config = do { local $/; <$config_read> };
close($config_read) or die "close config fixture: $!";
ok($manager->_atomic_write($config_path, $same_config, 0640, $<, $account->{gid}),
    'write an identical but new config file generation');
is($manager->fleet_usage($account)->{generation}, 'changed',
    'withhold sample generation even when a config rewrite preserves setting values');
my $refreshed_metrics = $manager->dispatch('instance.metrics', $account);
ok($refreshed_metrics->{success} && $manager->fleet_usage($account)->{generation} eq 'verified',
    'restore generation verification only after a new sample');
my $private_generation_sample = $manager->_read_metrics_snapshot($account);
ok(ref($private_generation_sample) eq 'HASH'
    && exists($private_generation_sample->{config_generation})
    && exists($private_generation_sample->{process_generation}),
    'retain generation tokens only in the root-owned metrics snapshot');
my $good_info_before_stale = $metrics_info;
$metrics_info = "used_memory:not-a-number\n";
my $generation_stale_metrics = $manager->dispatch('instance.metrics', $account);
$metrics_info = $good_info_before_stale;
is_deeply([sort keys %{$generation_stale_metrics}], [sort qw(
    commands_per_second connected_clients keyspace_hits keyspace_misses memory_peak_bytes
    memory_used_bytes ping_latency_us retained sampled_at stale success uptime_seconds version
)], 'stale broker metrics project the public allowlist without generation tokens');
ok($generation_stale_metrics->{success} && $generation_stale_metrics->{stale}
    && $generation_stale_metrics->{retained},
    'serve the generation-bound snapshot through the public stale fallback');
{
    # Change one identity during PING, after INFO was parsed. Observe the
    # writers directly since a same-second security sample could be skipped.
    my @writes;
    no warnings 'redefine';
    local *Orm::Broker::InstanceManager::_write_metrics_snapshot = sub { push @writes, 'latest'; return 0 };
    local *Orm::Broker::InstanceManager::_write_metrics_history = sub { push @writes, 'history'; return 0 };
    local *Orm::Broker::InstanceManager::_write_security_metrics_snapshot = sub { push @writes, 'security'; return 0 };
    for my $change ('invocation', 'config') {
        local $manager->{latency_probe} = sub {
            if ($change eq 'invocation') {
                $invocation_id = 'b' x 32;
            } else {
                $manager->_atomic_write($config_path, $same_config, 0640, $<, $account->{gid})
                    or die "replace config during probe: $!";
            }
            return 500;
        };
        is_deeply($manager->dispatch('instance.metrics', $account), $generation_stale_metrics,
            "return only the saved public sample after a mid-probe $change change");
        is_deeply(\@writes, [], "no snapshot, history or security write after a mid-probe $change change");
    }
}
my $stable_metrics = $manager->dispatch('instance.metrics', $account);
ok($stable_metrics->{success} && !$stable_metrics->{stale} && $stable_metrics->{retained}
    && $stable_metrics->{ping_latency_us} == 1250
    && $manager->fleet_usage($account)->{generation} eq 'verified',
    'a stable follow-up probe publishes a fresh sample for the new generation');
$invocation_id = '0' x 32;
my $unsupported_metrics = $manager->dispatch('instance.metrics', $account);
ok($unsupported_metrics->{success} && !$unsupported_metrics->{stale} && $unsupported_metrics->{retained}
    && $manager->fleet_usage($account)->{generation} eq 'unknown',
    'missing invocation metadata permits live metrics without generation verification');
$invocation_id = 'a' x 32;
ok($manager->_write_metrics_snapshot($account, {
    commands_per_second => 12, connected_clients => 3, keyspace_hits => 90, keyspace_misses => 10,
    memory_peak_bytes => 2097152, memory_used_bytes => 1048576, uptime_seconds => 3600,
    ping_latency_us => 1250, sampled_at => int(time - 16 * 60),
}), 'write a valid stale metrics fixture');
is($manager->_read_metrics_snapshot($account)->{ping_latency_us}, 1250,
    'retain the optional local PING value with its original stale sample time');
my $stale_fleet_usage = $manager->fleet_usage($account);
ok($stale_fleet_usage->{state} eq 'stale' && $stale_fleet_usage->{memory_used_bytes} == 1048576
    && $stale_fleet_usage->{client_limit} == 100,
    'retain stale snapshot measurements with configured per-account limits');
ok($manager->_write_metrics_snapshot($account, {
    commands_per_second => 12, connected_clients => 3, keyspace_hits => 90, keyspace_misses => 10,
    memory_peak_bytes => 2097152, memory_used_bytes => 1048576, uptime_seconds => 3600,
    ping_latency_us => 1250, sampled_at => int(time + 120),
}), 'write a bounded future-dated metrics fixture');
my $future_fleet_usage = $manager->fleet_usage($account);
ok($future_fleet_usage->{state} eq 'unknown' && !defined($future_fleet_usage->{memory_used_bytes})
    && !defined($future_fleet_usage->{sampled_at}),
    'treat future-dated snapshots as unknown instead of fresh');
unlink($metrics_path) or die "remove metrics fixture: $!";
my $missing_fleet_usage = $manager->fleet_usage($account);
ok($missing_fleet_usage->{state} eq 'unknown' && !defined($missing_fleet_usage->{connected_clients})
    && $missing_fleet_usage->{client_limit} == 100,
    'keep missing usage unknown while retaining validated configured limits');
{
    local $manager->{metrics_probe} = sub {
        $invocation_id = 'b' x 32;
        return $metrics_info;
    };
    is($manager->dispatch('instance.metrics', $account)->{error}, 'metrics_unavailable',
        'discard an interrupted live sample when no saved sample exists');
    ok(!-e $metrics_path, 'a crossed probe cannot create the first metrics snapshot');
    $invocation_id = 'a' x 32;
}
ok($manager->_write_metrics_snapshot($account, {
    commands_per_second => 12, connected_clients => 3, keyspace_hits => 90, keyspace_misses => 10,
    memory_peak_bytes => 2097152, memory_used_bytes => 1048576, uptime_seconds => 3600,
    sampled_at => int(time),
}), 'restore a fresh metrics fixture for fleet aggregation');
my $security_metrics_path = "$etc_instances/ormtest/security-metrics.json";
unlink($security_metrics_path) if -e $security_metrics_path;
my $security_now = time - 3600;
ok($manager->_write_security_metrics_snapshot($account, {
    sampled_at => $security_now - 7200, uptime_seconds => 3600,
    evicted_keys => 4, total_commands_processed => 50000, acl_access_denied_auth => 100,
}), 'store the first bounded security counter sample as a baseline');
my $baseline_security_sample = $manager->_read_security_metrics_snapshot($account);
ok($baseline_security_sample && $baseline_security_sample->{available} == 1
    && !defined($baseline_security_sample->{window_seconds}),
    'keep rate evidence unknown until a second valid counter sample exists');
ok($manager->_write_security_metrics_snapshot($account, {
    sampled_at => $security_now - 3600, uptime_seconds => 7200,
    evicted_keys => 6, total_commands_processed => 68000, acl_access_denied_auth => 107,
}), 'store a later security counter sample');
my $measured_security_sample = $manager->_read_security_metrics_snapshot($account);
is_deeply([@{$measured_security_sample}{qw(evicted_keys_delta total_commands_processed_delta window_seconds window_start_at)}],
    [2, 18000, 3600, $security_now - 7200],
    'derive eviction and operation counter deltas over the actual one-hour sample interval');
is_deeply([@{$measured_security_sample}{qw(auth_failures_delta auth_window_seconds auth_window_start_at)}],
    [7, 3600, $security_now - 7200],
    'derive anonymous backend authentication-failure deltas over their own bounded sample window');
my $measured_fleet_summary = $manager->fleet_summary([$account]);
ok($measured_fleet_summary->{metrics}->{fresh_accounts} == 1
    && $measured_fleet_summary->{metrics}->{oldest_sampled_at} == $measured_fleet_summary->{metrics}->{latest_sampled_at},
    'report the same oldest and newest timestamp for a single fresh sample');
ok($measured_fleet_summary && $measured_fleet_summary->{metrics}->{rate_accounts} == 1
    && $measured_fleet_summary->{backend_counts}->{redis} == 1
    && $measured_fleet_summary->{backend_counts}->{valkey} == 0
    && $measured_fleet_summary->{metrics}->{eviction_activity_accounts} == 1
    && $measured_fleet_summary->{metrics}->{max_evictions_per_window} == 2
    && $measured_fleet_summary->{metrics}->{max_operations_per_second} == 5
    && $measured_fleet_summary->{metrics}->{rate_window_min_seconds} == 3600
    && $measured_fleet_summary->{metrics}->{auth_rate_accounts} == 1
    && $measured_fleet_summary->{metrics}->{auth_rate_missing_accounts} == 0
    && $measured_fleet_summary->{metrics}->{auth_failure_accounts} == 1
    && $measured_fleet_summary->{metrics}->{max_auth_failures_per_window} == 7
    && $measured_fleet_summary->{metrics}->{auth_rate_window_min_seconds} == 3600
    && $measured_fleet_summary->{backend_metrics}->{redis}->{max_operations_per_second} == 5
    && $measured_fleet_summary->{backend_metrics}->{redis}->{max_auth_failures_per_window} == 7
    && $measured_fleet_summary->{backend_metrics}->{redis}->{rate_missing_accounts} == 0,
    'aggregate fleet and backend-specific bounded counter rates without retaining account identities');
my $empty_fleet_summary = $manager->fleet_summary([]);
is($empty_fleet_summary->{metrics}->{oldest_sampled_at}, 0, 'use zero oldest timestamp for an empty fleet');
is_deeply($empty_fleet_summary->{backend_counts}, { redis => 0, valkey => 0 },
    'report zero Redis and Valkey accounts for an empty managed fleet');
is_deeply([$empty_fleet_summary->{backend_metrics}->{redis}->{rate_missing_accounts},
    $empty_fleet_summary->{backend_metrics}->{valkey}->{auth_rate_missing_accounts}], [0, 0],
    'report complete zero backend counter coverage for an empty fleet');
my $backend_count_manifest_path = $manager->_manifest_path($account->{name});
my $redis_backend_manifest;
{
    local $/;
    open(my $manifest_file, '<', $backend_count_manifest_path)
        or die "read backend-count manifest fixture: $!";
    $redis_backend_manifest = JSON::PP->new->decode(<$manifest_file>);
    close($manifest_file) or die "close backend-count manifest fixture: $!";
}
{
    local $manager->{binary_probe} = sub { return 1; };
    $redis_backend_manifest->{backend} = 'valkey';
    open(my $manifest_file, '>', $backend_count_manifest_path)
        or die "write Valkey backend-count manifest fixture: $!";
    print {$manifest_file} JSON::PP->new->canonical(1)->encode($redis_backend_manifest) . "\n";
    close($manifest_file) or die "close Valkey backend-count manifest fixture: $!";
    chmod(0600, $backend_count_manifest_path) or die "chmod Valkey backend-count manifest fixture: $!";
    chown($<, $account->{gid}, $backend_count_manifest_path)
        or die "chown Valkey backend-count manifest fixture: $!";
    my $valkey_fleet_summary = $manager->fleet_summary([$account]);
    is_deeply($valkey_fleet_summary->{backend_counts}, { redis => 0, valkey => 1 },
        'count a managed Valkey account from its validated manifest');
    ok($valkey_fleet_summary->{backend_metrics}->{valkey}->{max_operations_per_second} == 5
        && $valkey_fleet_summary->{backend_metrics}->{valkey}->{rate_accounts} == 1
        && $valkey_fleet_summary->{backend_metrics}->{redis}->{rate_missing_accounts} == 0,
        'attribute validated counter samples to the manifest backend without including account details');
    $redis_backend_manifest->{backend} = 'redis';
    open(my $restore_manifest_file, '>', $backend_count_manifest_path)
        or die "restore Redis backend-count manifest fixture: $!";
    print {$restore_manifest_file} JSON::PP->new->canonical(1)->encode($redis_backend_manifest) . "\n";
    close($restore_manifest_file) or die "close restored Redis backend-count manifest fixture: $!";
    chmod(0600, $backend_count_manifest_path) or die "chmod restored Redis backend-count manifest fixture: $!";
    chown($<, $account->{gid}, $backend_count_manifest_path)
        or die "chown restored Redis backend-count manifest fixture: $!";
}
my @security_metrics_stat = stat($security_metrics_path);
is($security_metrics_stat[4], $<, 'keep the security counter snapshot owned by the privileged manager');
is($security_metrics_stat[2] & 0777, 0600, 'keep the security counter snapshot private to root');
ok($manager->_write_security_metrics_snapshot($account, {
    sampled_at => $security_now - 1800, uptime_seconds => 10,
    evicted_keys => 1, total_commands_processed => 200, acl_access_denied_auth => 1,
}), 'record a lower counter sample as a new post-reset baseline');
my $reset_security_sample = $manager->_read_security_metrics_snapshot($account);
ok($reset_security_sample && !defined($reset_security_sample->{window_seconds})
    && $reset_security_sample->{evicted_keys} == 1,
    'treat counter decreases and uptime resets as unknown instead of negative rates');
ok($manager->_write_security_metrics_snapshot($account, {
    sampled_at => $security_now - 900, uptime_seconds => 910,
    evicted_keys => 3, total_commands_processed => 9200, acl_access_denied_auth => 3,
}), 'resume rate measurement from the post-reset baseline');
my $recovered_security_sample = $manager->_read_security_metrics_snapshot($account);
ok($recovered_security_sample && $recovered_security_sample->{window_seconds} == 900
    && $recovered_security_sample->{evicted_keys_delta} == 2
    && $recovered_security_sample->{auth_window_seconds} == 900
    && $recovered_security_sample->{auth_failures_delta} == 2,
    'recover with a valid rate window after a counter reset');
ok($manager->_write_security_metrics_snapshot($account, {
    sampled_at => $security_now - 600, uptime_seconds => 1210,
    evicted_keys => 4, total_commands_processed => 10000, acl_access_denied_auth => 0,
}), 'record an authentication counter reset without changing the process uptime');
my $auth_reset_sample = $manager->_read_security_metrics_snapshot($account);
ok($auth_reset_sample && $auth_reset_sample->{window_seconds} == 300
    && $auth_reset_sample->{evicted_keys_delta} == 1
    && !defined($auth_reset_sample->{auth_window_seconds})
    && !defined($auth_reset_sample->{auth_failures_delta}),
    'keep unrelated monotonic rates while treating an independently reset auth counter as unknown');
ok($manager->_write_security_metrics_snapshot($account, {
    sampled_at => $security_now - 300, uptime_seconds => 1510,
    evicted_keys => 5, total_commands_processed => 15000, acl_access_denied_auth => 2,
}), 'resume auth counter sampling after its reset baseline');
my $auth_recovered_sample = $manager->_read_security_metrics_snapshot($account);
ok($auth_recovered_sample && $auth_recovered_sample->{auth_window_seconds} == 300
    && $auth_recovered_sample->{auth_failures_delta} == 2,
    'recover anonymous authentication-failure deltas from the new monotonic baseline');
ok($manager->_write_security_metrics_snapshot($account, {
    sampled_at => $security_now - 150, uptime_seconds => 1660,
    evicted_keys => 6, total_commands_processed => 20000, acl_access_denied_auth => 2,
}), 'store a compatible authentication sample with no counter increase');
my $zero_auth_delta_sample = $manager->_read_security_metrics_snapshot($account);
ok($zero_auth_delta_sample && $zero_auth_delta_sample->{auth_window_seconds} == 150
    && $zero_auth_delta_sample->{auth_failures_delta} == 0,
    'distinguish a measured zero authentication-failure delta from unavailable evidence');
ok($manager->_write_security_metrics_snapshot($account, {
    sampled_at => $security_now, uptime_seconds => 1810,
    evicted_keys => 8, total_commands_processed => 50000, acl_access_denied_auth => 4,
}), 'record the next current security counter sample');
ok(defined($manager->_read_security_metrics_snapshot($account)),
    'keep the latest root-owned security counter sample readable');
ok($manager->_write_security_metrics_snapshot($account, {
    sampled_at => $security_now + 900, uptime_seconds => 30,
    evicted_keys => 1, total_commands_processed => 100, acl_access_denied_auth => 5,
}), 'store a post-restart sample when the authentication counter itself increased');
my $auth_restart_sample = $manager->_read_security_metrics_snapshot($account);
ok($auth_restart_sample && !defined($auth_restart_sample->{auth_window_seconds})
    && !defined($auth_restart_sample->{auth_failures_delta}),
    'invalidate auth deltas across process restart even when the cumulative auth counter increased');
ok($manager->_write_security_metrics_snapshot($account, {
    sampled_at => $security_now + 1800, uptime_seconds => 930,
    evicted_keys => 2, total_commands_processed => 2000, acl_access_denied_auth => 6,
}), 'record a follow-up sample after the restarted process establishes its baseline');
my $auth_restart_recovered = $manager->_read_security_metrics_snapshot($account);
ok($auth_restart_recovered && $auth_restart_recovered->{auth_window_seconds} == 900
    && $auth_restart_recovered->{auth_failures_delta} == 1,
    'resume authentication-failure evidence only after a compatible post-restart interval');
unlink($security_metrics_path) or die "reset security metrics fixture for gap test: $!";
$manager->_write_security_metrics_snapshot($account, {
    sampled_at => $security_now - 27 * 3600, uptime_seconds => 1000,
    evicted_keys => 8, total_commands_processed => 50000, acl_access_denied_auth => 8,
});
$manager->_write_security_metrics_snapshot($account, {
    sampled_at => $security_now - 60, uptime_seconds => 27 * 3600 + 940,
    evicted_keys => 9, total_commands_processed => 51000, acl_access_denied_auth => 9,
});
my $gapped_security_sample = $manager->_read_security_metrics_snapshot($account);
ok($gapped_security_sample && !defined($gapped_security_sample->{window_seconds}),
    'leave rate evidence unknown when the sample gap exceeds the 26-hour bound');
$manager->_write_security_metrics_snapshot($account, {
    sampled_at => $security_now, uptime_seconds => 3601,
});
my $unavailable_security_sample = $manager->_read_security_metrics_snapshot($account);
ok($unavailable_security_sample && $unavailable_security_sample->{available} == 0
    && !defined($unavailable_security_sample->{evicted_keys})
    && $unavailable_security_sample->{auth_available} == 0,
    'represent missing Redis counter fields explicitly as unavailable');
unlink($security_metrics_path) or die "reset security metrics fixture for unsupported-auth test: $!";
$manager->_write_security_metrics_snapshot($account, {
    sampled_at => $security_now - 7200, uptime_seconds => 3600,
    evicted_keys => 4, total_commands_processed => 50000,
});
$manager->_write_security_metrics_snapshot($account, {
    sampled_at => $security_now - 3600, uptime_seconds => 7200,
    evicted_keys => 6, total_commands_processed => 68000,
});
my $unsupported_auth_sample = $manager->_read_security_metrics_snapshot($account);
ok($unsupported_auth_sample && $unsupported_auth_sample->{available} == 1
    && $unsupported_auth_sample->{window_seconds} == 3600
    && $unsupported_auth_sample->{auth_available} == 0
    && !defined($unsupported_auth_sample->{auth_failures_delta}),
    'preserve supported eviction and operation rates when older Redis lacks the optional auth counter');
unlink($security_metrics_path) or die "remove security metrics fixture: $!";
my $last_good_info = $metrics_info;
$metrics_info = join("\n", 'used_memory:3145728', 'used_memory_peak:4194304', 'connected_clients:7',
    'uptime_in_seconds:7200', 'instantaneous_ops_per_sec:24', 'keyspace_hits:180', 'keyspace_misses:20',
    'evicted_keys:8', 'total_commands_processed:68000', 'acl_access_denied_auth:107', '');
$fail_metrics_commit_once = 1;
my $uncached_metrics = $manager->dispatch('instance.metrics', $account);
ok($uncached_metrics->{success} && !$uncached_metrics->{stale} && !$uncached_metrics->{retained}
    && $uncached_metrics->{memory_used_bytes} == 3145728,
    'return a live-only sample and flag a snapshot persistence failure');
$metrics_info = undef;
my $stale_metrics = $manager->dispatch('instance.metrics', $account);
ok($stale_metrics->{success} && $stale_metrics->{stale} && $stale_metrics->{retained}
    && $stale_metrics->{memory_used_bytes} == 1048576,
    'retain and mark the last successfully saved sample when probing fails');
$metrics_info = $last_good_info;
is_deeply($metrics_calls[0], ['redis', "$data_instances/ormtest/redis.sock"],
    'probe the trusted account socket with the manifest backend');
my $metrics_manifest_path = $manager->_manifest_path($account->{name});
my $redis_metrics_manifest_json;
my $valkey_metrics_manifest;
{
    local $/;
    open(my $manifest_file, '<', $metrics_manifest_path) or die "read metrics manifest fixture: $!";
    $redis_metrics_manifest_json = <$manifest_file>;
    close($manifest_file) or die "close metrics manifest fixture: $!";
    $valkey_metrics_manifest = JSON::PP->new->decode($redis_metrics_manifest_json);
}
{
    local $manager->{binary_probe} = sub { return 1; };
    $valkey_metrics_manifest->{backend} = 'valkey';
    open(my $valkey_metrics_manifest_file, '>', $metrics_manifest_path)
        or die "write Valkey metrics manifest fixture: $!";
    print {$valkey_metrics_manifest_file} JSON::PP->new->canonical(1)->encode($valkey_metrics_manifest) . "\n";
    close($valkey_metrics_manifest_file) or die "close Valkey metrics manifest fixture: $!";
    chmod(0600, $metrics_manifest_path) or die "chmod Valkey metrics manifest fixture: $!";
    chown($<, $account->{gid}, $metrics_manifest_path) or die "chown Valkey metrics manifest fixture: $!";
    $metrics_info = join("\r\n",
        'valkey_version:8.1.3', 'used_memory:3145728', 'used_memory_peak:4194304', 'connected_clients:3',
        'uptime_in_seconds:7200', 'instantaneous_ops_per_sec:24', 'keyspace_hits:180', 'keyspace_misses:20',
        'evicted_keys:12', 'total_commands_processed:72000', 'acl_access_denied_auth:9', '');
    unlink($security_metrics_path) or die "reset security metrics fixture for Valkey baseline: $!";
    my $valkey_metrics = $manager->dispatch('instance.metrics', $account);
    ok($valkey_metrics->{success} && $valkey_metrics->{memory_used_bytes} == 3145728,
        'collect bounded account metrics from the selected Valkey backend');
    is_deeply($metrics_calls[-1], ['valkey', "$data_instances/ormtest/redis.sock"],
        'probe Valkey metrics using the backend recorded in the trusted instance manifest');
    my $valkey_security_metrics = $manager->_read_security_metrics_snapshot($account);
    my $valkey_security_values = ref($valkey_security_metrics) eq 'HASH'
        ? [@{$valkey_security_metrics}{qw(evicted_keys total_commands_processed acl_access_denied_auth)}]
        : undef;
    is_deeply($valkey_security_values, [12, 72000, 9],
        'retain Valkey INFO security counters in the root-owned counter snapshot');
    ok(ref($valkey_security_metrics) eq 'HASH' && $valkey_security_metrics->{available} == 1
        && $valkey_security_metrics->{auth_available} == 1
        && !defined($valkey_security_metrics->{window_seconds})
        && !exists($valkey_metrics->{evicted_keys}) && !exists($valkey_metrics->{acl_access_denied_auth}),
        'keep a Valkey counter baseline unknown until a second sample and exclude raw counters from the account response');
    $metrics_info = join("\r\n",
        'valkey_version:8.1.10', 'used_memory:3145728', 'used_memory_peak:4194304', 'connected_clients:3',
        'uptime_in_seconds:7200', 'instantaneous_ops_per_sec:24', 'keyspace_hits:180', 'keyspace_misses:20',
        'evicted_keys:12', 'total_commands_processed:72000', '');
    unlink($security_metrics_path) or die "reset security metrics fixture for Valkey without auth counter: $!";
    my $valkey_without_auth_metrics = $manager->dispatch('instance.metrics', $account);
    ok($valkey_without_auth_metrics->{success} && $valkey_without_auth_metrics->{memory_used_bytes} == 3145728,
        'collect Valkey account metrics when its optional authentication counter is absent');
    is_deeply($metrics_calls[-1], ['valkey', "$data_instances/ormtest/redis.sock"],
        'keep the Valkey backend selected when the optional authentication counter is absent');
    my $valkey_without_auth_sample = $manager->_read_security_metrics_snapshot($account);
    ok(ref($valkey_without_auth_sample) eq 'HASH' && $valkey_without_auth_sample->{available} == 1
        && $valkey_without_auth_sample->{evicted_keys} == 12
        && $valkey_without_auth_sample->{total_commands_processed} == 72000
        && $valkey_without_auth_sample->{auth_available} == 0
        && !defined($valkey_without_auth_sample->{auth_failures_delta})
        && !exists($valkey_without_auth_metrics->{acl_access_denied_auth}),
        'retain Valkey eviction and command evidence while marking the absent auth signal unknown');
    open(my $restore_metrics_manifest_file, '>', $metrics_manifest_path)
        or die "restore Redis metrics manifest fixture: $!";
    print {$restore_metrics_manifest_file} $redis_metrics_manifest_json;
    close($restore_metrics_manifest_file) or die "close restored Redis metrics manifest fixture: $!";
    chmod(0600, $metrics_manifest_path) or die "chmod restored Redis metrics manifest fixture: $!";
    chown($<, $account->{gid}, $metrics_manifest_path) or die "chown restored Redis metrics manifest fixture: $!";
}
$metrics_info = $last_good_info;
my $metrics_frame = '{"operation":"instance.metrics","version":1}' . "\n";
my $audit_count_before_read = scalar @account_operation_audit;
my $metrics_response = Orm::Broker::Handler->handle_frame($metrics_frame, $account->{uid}, $resolver, $manager);
my $decoded_metrics = JSON::PP->new->decode($metrics_response);
ok($decoded_metrics->{success} && $decoded_metrics->{connected_clients} == 3,
    'route account metrics through peer-credential resolution');
is(scalar @account_operation_audit, $audit_count_before_read, 'do not create account operation audit events for read-only metrics');
my $history = $manager->dispatch('metrics.history', $account, undef, undef, undef, '24h');
diag('initial history response: ' . JSON::PP->new->canonical(1)->encode($history))
    if !$history->{success} || !$history->{scheduled} || !@{$history->{history} // []};
ok($history->{success} && $history->{range} eq '24h' && $history->{scheduled}
    && @{$history->{history}} <= 24 && @{$history->{history}} > 0
    && $history->{history}->[-1]->{connected_clients} == 3,
    'return bounded account-scoped hourly metrics history and report scheduled collection');
is($history->{history}->[-1]->{ping_latency_us}, 1250,
    'retain the optional local PING time in the current account hourly history');
my $history_file = "$etc_instances/ormtest/metrics-history.json";
my @history_stat = stat($history_file);
is($history_stat[4], $<, 'keep hourly history owned by the privileged manager');
is($history_stat[2] & 0777, 0600, 'keep hourly history private to root');
is((stat("$etc_instances/ormtest/metrics-history.lock"))[2] & 0777, 0600,
    'keep the history coordination lock private to root');
my $history_frame = '{"operation":"metrics.history","range":"7d","version":1}' . "\n";
my $history_response = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $history_frame, $account->{uid}, $resolver, $manager));
ok($history_response->{success} && $history_response->{range} eq '7d',
    'route the selected history range through peer-credential account resolution');
is($manager->dispatch('metrics.history', $account, undef, undef, undef, '30d')->{error}, 'invalid_request',
    'reject unsupported metrics history ranges');
is($manager->dispatch('metrics.history', { name => 'ormother', uid => $< + 1, gid => $account->{gid} }, undef, undef, undef, '24h')->{error}, 'not_configured',
    'keep metric history isolated to the authenticated account');
my $same_hour_history = $manager->dispatch('metrics.history', $account, undef, undef, undef, '24h');
my $repeated_sample = {
    commands_per_second => 12, connected_clients => 9, keyspace_hits => 90, keyspace_misses => 10,
    memory_peak_bytes => 2097152, memory_used_bytes => 1048576, uptime_seconds => 3600,
    sampled_at => $same_hour_history->{history}->[-1]->{sampled_at},
};
ok($manager->_write_metrics_history($account, $repeated_sample), 'persist a replacement for a sampled hour');
my $replaced_history = $manager->dispatch('metrics.history', $account, undef, undef, undef, '24h');
is(scalar @{$replaced_history->{history}}, scalar @{$same_hour_history->{history}},
    'replace repeated samples in the same hourly bucket instead of adding duplicate points');
is($replaced_history->{history}->[-1]->{connected_clients}, 9, 'keep the latest sample values for a repeated hour');
ok(!exists($replaced_history->{history}->[-1]->{ping_latency_us}),
    'a later same-hour sample with unavailable PING clears an older latency value');
my $history_lock_path = "$etc_instances/ormtest/metrics-history.lock";
open(my $held_history_lock, '+<', $history_lock_path) or die "open metrics history lock: $!";
flock($held_history_lock, LOCK_EX) or die "hold metrics history lock: $!";
ok($manager->dispatch('metrics.history', $account, undef, undef, undef, '24h')->{success},
    'read the atomically replaced history while another process holds the writer lock');
close($held_history_lock) or die "release metrics history lock: $!";
unlink($history_lock_path) or die "remove disposable history lock: $!";
ok($manager->dispatch('metrics.history', $account, undef, undef, undef, '24h')->{success}
    && !-e $history_lock_path, 'a history GET does not create the writer lock');
my @history_fixture;
my $history_now = time;
for my $index (0 .. 719) {
    push @history_fixture, {
        commands_per_second => 12, connected_clients => 3, keyspace_hits => 90, keyspace_misses => 10,
        memory_peak_bytes => 2097152, memory_used_bytes => 1048576, uptime_seconds => 3600,
        sampled_at => int($history_now - (720 - $index) * 3600),
    };
}
open(my $history_fixture_file, '>', $history_file) or die "write bounded history fixture: $!";
print {$history_fixture_file} JSON::PP->new->canonical(1)->encode(\@history_fixture) . "\n";
close($history_fixture_file) or die "close bounded history fixture: $!";
chmod(0600, $history_file) or die "chmod bounded history fixture: $!";
chown($<, $<, $history_file) or die "chown bounded history fixture: $!";
my $bounded_history = $manager->dispatch('metrics.history', $account, undef, undef, undef, '7d');
diag('bounded history response: ' . JSON::PP->new->canonical(1)->encode($bounded_history))
    if !$bounded_history->{success} || @{$bounded_history->{history} // []} > 168;
ok($bounded_history->{success} && @{$bounded_history->{history}} <= 168,
    'return at most one week of hourly points from retained history');
ok(!exists($bounded_history->{history}->[-1]->{ping_latency_us}),
    'keep legacy history without a latency field readable as unavailable');
my $invalid_history_path = "$etc_instances/ormtest/metrics-history.json";
open(my $invalid_history_file, '>', $invalid_history_path) or die "write invalid history fixture: $!";
print {$invalid_history_file} '{"unexpected":[]}' . "\n";
close($invalid_history_file) or die "close invalid history fixture: $!";
chmod(0600, $invalid_history_path) or die "chmod invalid history fixture: $!";
chown($<, $<, $invalid_history_path) or die "chown invalid history fixture: $!";
is($manager->dispatch('metrics.history', $account, undef, undef, undef, '24h')->{error}, 'metrics_history_unavailable',
    'reject malformed history instead of returning partial data');
my @future_history = @history_fixture;
push @future_history, {
    commands_per_second => 12, connected_clients => 3, keyspace_hits => 90, keyspace_misses => 10,
    memory_peak_bytes => 2097152, memory_used_bytes => 1048576, uptime_seconds => 3600,
    ping_latency_us => 1250, sampled_at => time + 3600,
};
open(my $future_history_file, '>', $history_file) or die "write future history fixture: $!";
print {$future_history_file} JSON::PP->new->canonical(1)->encode(\@future_history) . "\n";
close($future_history_file) or die "close future history fixture: $!";
chmod(0600, $history_file) or die "chmod future history fixture: $!";
chown($<, $<, $history_file) or die "chown future history fixture: $!";
ok(!defined($manager->fleet_metrics_history($account)), 'exclude a future-dated protected history');
unlink($history_file) or die "remove disposable future history fixture: $!";
my $history_target = "$history_file.target";
open(my $history_target_file, '>', $history_target) or die "write history symlink target: $!";
print {$history_target_file} "[]\n";
close($history_target_file) or die "close history symlink target: $!";
symlink($history_target, $history_file) or die "create history symlink fixture: $!";
ok(!defined($manager->fleet_metrics_history($account)), 'exclude a symlinked protected history');
unlink($history_file) or die "remove disposable history symlink: $!";
unlink($history_target) or die "remove disposable history symlink target: $!";
open(my $oversized_history_file, '>', $history_file) or die "write oversized history fixture: $!";
print {$oversized_history_file} ' ' x 1_048_577;
close($oversized_history_file) or die "close oversized history fixture: $!";
chmod(0600, $history_file) or die "chmod oversized history fixture: $!";
chown($<, $<, $history_file) or die "chown oversized history fixture: $!";
ok(!defined($manager->fleet_metrics_history($account)), 'exclude an oversized protected history');
is($manager->dispatch('instance.status', { name => 'ormother', uid => $< + 1, gid => $account->{gid} })->{state},
    'not_configured', 'another account cannot see the first account manifest');
my $stop_frame = JSON::PP->new->canonical(1)->encode({ operation => 'instance.stop', version => 1 }) . "\n";
my $stopped_by_handler = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $stop_frame, $account->{uid}, $resolver, $manager,
));
is($stopped_by_handler->{state}, 'stopped', 'stop the account-scoped unit through the authenticated handler');
is_deeply($account_operation_audit[-1], [$account->{uid}, 'ormtest', 'instance.stop', 'success', 'stopped'],
    'audit the cPanel stop request and final normalized state');
my $latency_probe_calls_before_stop = scalar @latency_calls;
my $stopped_metrics = $manager->dispatch('instance.metrics', $account);
ok($stopped_metrics->{success} && $stopped_metrics->{stale} && $stopped_metrics->{retained}
    && $stopped_metrics->{memory_used_bytes} == 1048576,
    'show the last sample with a stale marker while the instance is stopped');
is(scalar(@latency_calls), $latency_probe_calls_before_stop,
    'do not PING a stopped service when serving a stale snapshot');
my $start_frame = JSON::PP->new->canonical(1)->encode({ operation => 'instance.start', version => 1 }) . "\n";
my $started_by_handler = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $start_frame, $account->{uid}, $resolver, $manager,
));
is($started_by_handler->{state}, 'running', 'start the account-scoped unit through the authenticated handler');
is_deeply($account_operation_audit[-1], [$account->{uid}, 'ormtest', 'instance.start', 'success', 'running'],
    'audit the cPanel start request');
my $restart_frame = JSON::PP->new->canonical(1)->encode({ operation => 'instance.restart', version => 1 }) . "\n";
my $restarted_by_handler = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $restart_frame, $account->{uid}, $resolver, $manager,
));
ok($restarted_by_handler->{success} && $restarted_by_handler->{state} eq 'running',
    'accept restart for the peer-resolved account without claiming completion');
is_deeply($account_operation_audit[-1], [$account->{uid}, 'ormtest', 'instance.restart', 'success', 'running'],
    'audit the accepted restart and observed state without command details');
my $restart_calls_before_forged_peer = scalar grep { $_->[0] eq 'restart' } @systemctl_calls;
my $forged_restart = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $restart_frame, $account->{uid} + 1, $resolver, $manager,
));
ok(!$forged_restart->{success}
    && scalar(grep { $_->[0] eq 'restart' } @systemctl_calls) == $restart_calls_before_forged_peer,
    'a different peer UID cannot restart the recorded account instance');
{
    package Local::RestartEmitter;
    sub emit { push @{$_[0]->{events}}, [@_[1..$#_]]; return 1; }
}
my $restart_emitter = bless { events => [] }, 'Local::RestartEmitter';
Orm::Broker::Handler::_emit_operation_event($restart_emitter, { operation => 'instance.restart' },
    { success => JSON::PP::true, backend => 'redis', state => 'running' }, $manager, $account);
is_deeply($restart_emitter->{events}, [], 'an accepted asynchronous restart does not emit a completed event');
my %restart_rates;
my $restart_bucket = Orm::Broker::Server::_rate_bucket_for({ operation => 'instance.restart' }, 1);
ok(Orm::Broker::Server::_rate_allowed(\%restart_rates, $account->{uid}, 100, 2, 0, 1, $restart_bucket)
    && Orm::Broker::Server::_rate_allowed(\%restart_rates, $account->{uid}, 100.1, 2, 0, 1, $restart_bucket)
    && !Orm::Broker::Server::_rate_allowed(\%restart_rates, $account->{uid}, 100.2, 2, 0, 1, $restart_bucket),
    'account restart uses the bounded mutation rate bucket');
my $settings = { memory_mib => 48, maxmemory_policy => 'allkeys-lfu', maxclients => 50, timeout => 60 };
my $config_calls_before_invalid = scalar @config_calls;
is_deeply($configure_resolver->resolve_name('ormtest'), $account,
    'restored account fixture retains the plan and owner used by locked configuration');
is($manager->dispatch('instance.configure', $account, undef, { %{$settings}, memory_mib => 65 })->{error},
    'invalid_request', 'reject an over-cap configuration in the manager');
is(scalar @config_calls, $config_calls_before_invalid, 'do not call Redis for invalid settings');
my $saved_config_before_identity_checks;
open(my $identity_config, '<', "$etc_instances/ormtest/redis.conf") or die "read identity fixture config: $!";
$saved_config_before_identity_checks = do { local $/; <$identity_config> };
close($identity_config);
my %live_before_identity_checks = %runtime_settings;
my $locked_acquire = Orm::Broker::InstanceManager->can('_acquire_instance_lock');
for my $identity_case (
    ['removed', sub { $configure_account_present = 0 }],
    ['UID rebound', sub { $configure_uid = $test_uid + 1 }],
    ['GID changed', sub { $configure_gid = $test_gid + 1 }],
    ['name rebound', sub { $configure_name = 'otheraccount' }],
    ['plan changed', sub { $write_account_record->('restricted', 'reseller1') }],
    ['owner changed', sub { $write_account_record->('starter', 'reseller2') }],
) {
    my ($label, $change) = @{$identity_case};
    my $result;
    {
        no warnings 'redefine';
        local *Orm::Broker::InstanceManager::_acquire_instance_lock = sub {
            my $lock = $locked_acquire->(@_);
            $change->() if defined($lock);
            return $lock;
        };
        $result = $manager->dispatch('instance.configure', $account, undef, $settings);
    }
    is($result->{error}, 'account_unavailable', "reject configure after $label while acquiring the account lock");
    $configure_account_present = 1;
    $configure_uid = $test_uid;
    $configure_gid = $test_gid;
    $configure_name = 'ormtest';
    $write_account_record->('starter', 'reseller1');
}
my $restricted_configure_policy = JSON::PP->new->decode(JSON::PP->new->encode($enforced_package_policy));
$restricted_configure_policy->{mode} = 'enforce';
$restricted_configure_policy->{packages}->{starter}->{max_memory_mib} = 32;
my $configure_policy_path = "$tmp/etc/missing-instance-policy.json";
my $policy_result;
{
    no warnings 'redefine';
    local *Orm::Broker::InstanceManager::_acquire_instance_lock = sub {
        my $lock = $locked_acquire->(@_);
        if (defined($lock)) {
            open(my $policy_record, '>', $configure_policy_path) or die "write changed policy fixture: $!";
            print {$policy_record} JSON::PP->new->canonical(1)->encode($restricted_configure_policy) . "\n";
            close($policy_record) or die "close changed policy fixture: $!";
            chmod(0600, $configure_policy_path) or die "chmod changed policy fixture: $!";
        }
        return $lock;
    };
    $policy_result = $manager->dispatch('instance.configure', $account, undef, $settings);
}
is($policy_result->{error}, 'provider_policy_denied',
    'use the current package ceiling when policy changes after the request identity was resolved');
unlink($configure_policy_path) or die "remove changed policy fixture: $!";
is(scalar @config_calls, $config_calls_before_invalid, 'identity and changed policy rejection issue no CONFIG SET');
is_deeply(\%runtime_settings, \%live_before_identity_checks,
    'identity and changed policy rejection preserve the previous live values');
open($identity_config, '<', "$etc_instances/ormtest/redis.conf") or die "reread identity fixture config: $!";
my $saved_config_after_identity_checks = do { local $/; <$identity_config> };
close($identity_config);
is($saved_config_after_identity_checks, $saved_config_before_identity_checks,
    'identity and changed policy rejection preserve the saved config');
my @identity_staged_configs = glob("$etc_instances/ormtest/redis.conf.tmp-*");
is(scalar @identity_staged_configs, 0,
    'identity and changed policy rejection leave no staged config');
my $first_settings_preview = $manager->settings_preview($account);
ok($first_settings_preview->{success}
    && $first_settings_preview->{backend} eq 'redis'
    && $first_settings_preview->{state} eq 'running'
    && $first_settings_preview->{revision} =~ /\A[a-f0-9]{64}\z/
    && $first_settings_preview->{limits}->{max_memory_mib} == 64,
    'preview trusted current settings, service state, and package ceiling');
my $first_settings_revision = $first_settings_preview->{revision};
is($manager->configure_with_revision($account, $settings, 'bad')->{error}, 'invalid_request',
    'reject missing or malformed WHM settings revision');
$runtime_settings{timeout} = 30;
is($manager->settings_preview($account)->{error}, 'instance_unavailable',
    'refuse a settings preview when live values drift from the saved manifest');
is($manager->configure_with_revision($account, $settings, $first_settings_revision)->{error},
    'provider_policy_unavailable', 'refuse a stale live configuration before any mutation');
$runtime_settings{timeout} = 0;
is(scalar @config_calls, $config_calls_before_invalid, 'preview and rejected revisions issue no CONFIG SET');
$unit_state = 'activating';
is($manager->dispatch('instance.configure', $account, undef, $settings)->{error},
    'instance_unavailable', 'reject configuration while the service is changing state');
is(scalar @config_calls, $config_calls_before_invalid, 'do not apply settings during a service transition');
$unit_state = 'active';
my $configured = $manager->dispatch('instance.configure', $account, undef, $settings);
ok($configured->{success} && $configured->{state} eq 'running', 'apply bounded settings to a running instance');
is_deeply($configured->{config}, $settings, 'return the selected settings after a successful update');
is_deeply(\%runtime_settings, $settings, 'apply the settings to the live runtime');
is_deeply([map { $_->[2] } @config_calls], ['maxmemory-policy', 'maxclients', 'timeout', 'maxmemory'],
    'use only the four fixed Redis CONFIG parameters');
is($config_calls[3]->[3], 48 * 1024 * 1024, 'apply the potentially evicting memory change last and send bytes');
my $config_file_text;
open(my $configured_file, '<', "$etc_instances/ormtest/redis.conf") or die "read configured Redis config: $!";
$config_file_text = do { local $/; <$configured_file> };
close($configured_file);
like($config_file_text, qr/^maxmemory 50331648$/m, 'persist the configured memory ceiling');
like($config_file_text, qr/^maxmemory-policy allkeys-lfu$/m, 'persist the selected eviction policy');
my $handler_config = Orm::Broker::Handler->handle_frame($config_request, $account->{uid}, $resolver, $manager);
my $decoded_config = JSON::PP->new->decode($handler_config);
ok($decoded_config->{success} && $decoded_config->{config}->{memory_mib} == 48,
    'route only allowlisted settings through the peer-credential handler');
is_deeply($account_operation_audit[-1], [$account->{uid}, 'ormtest', 'instance.configure', 'success', 'running'],
    'audit successful cPanel configuration without recording submitted setting values');
my $handler_settings = { memory_mib => 48, maxmemory_policy => 'allkeys-lru', maxclients => 50, timeout => 0 };
is_deeply(\%runtime_settings, $handler_settings, 'apply the canonical handler request values');
my @whm_settings_audit;
my $whm_settings_inventory = Orm::Broker::FleetInventory->new(
    resolver => $configure_resolver, instance_manager => $manager, expected_owner_uid => $<,
    audit => sub { push @whm_settings_audit, [@_]; return 1; },
);
my $whm_settings_preview = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $fleet_settings_preview_frame, 0, $configure_resolver, $manager, $whm_settings_inventory,
));
ok($whm_settings_preview->{success} && $whm_settings_preview->{username} eq 'ormtest'
    && $whm_settings_preview->{config}->{maxmemory_policy} eq 'allkeys-lru'
    && $whm_settings_preview->{revision} ne $first_settings_revision,
    'root WHM preview reads one verified direct instance and refreshes the revision');
my $calls_before_denied_preview = scalar @config_calls;
my $denied_settings_preview = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $fleet_settings_preview_frame, $account->{uid}, $configure_resolver, $manager, $whm_settings_inventory,
));
is($denied_settings_preview->{error}, 'not_authorized', 'deny a non-root WHM settings preview');
is_deeply($whm_settings_audit[-1], [$account->{uid}, 'ormtest', 'instance.configure', 'not_authorized', 'unavailable'],
    'audit a denied WHM settings preview without config values');
is(scalar @config_calls, $calls_before_denied_preview,
    'denied WHM settings preview issues no CONFIG SET');
my $stale_whm_frame = $fleet_settings_apply_frame =~ s/\Q$fleet_settings_revision\E/$first_settings_revision/r;
my $calls_before_whm_apply = scalar @config_calls;
my $stale_whm = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $stale_whm_frame, 0, $configure_resolver, $manager, $whm_settings_inventory,
));
is($stale_whm->{error}, 'stale_request', 'reject a WHM edit based on an older saved configuration');
is(scalar @config_calls, $calls_before_whm_apply, 'stale WHM edit does not touch the live instance');
open(my $whm_policy_file, '>', $configure_policy_path) or die "write changed WHM policy fixture: $!";
print {$whm_policy_file} JSON::PP->new->canonical(1)->encode($restricted_configure_policy) . "\n";
close($whm_policy_file) or die "close changed WHM policy fixture: $!";
chmod(0600, $configure_policy_path) or die "chmod changed WHM policy fixture: $!";
my $policy_stale_whm = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $fleet_settings_apply_frame =~ s/\Q$fleet_settings_revision\E/$whm_settings_preview->{revision}/r,
    0, $configure_resolver, $manager, $whm_settings_inventory,
));
is($policy_stale_whm->{error}, 'stale_request',
    'reject WHM form data after the verified package policy changes');
my $lower_ceiling_preview = $whm_settings_inventory->settings_preview('ormtest');
ok($lower_ceiling_preview->{success} && $lower_ceiling_preview->{limits}->{max_memory_mib} == 32,
    'show the new effective package ceiling on a fresh preview');
is($whm_settings_inventory->settings_apply('ormtest', $lower_ceiling_preview->{revision}, $handler_settings)->{error},
    'provider_policy_denied', 'reject a value above the refreshed package ceiling even in a valid frame');
is(scalar @config_calls, $calls_before_whm_apply, 'package change and cap denial issue no CONFIG SET');
unlink($configure_policy_path) or die "remove changed WHM policy fixture: $!";
my $current_whm_frame = $fleet_settings_apply_frame =~ s/\Q$fleet_settings_revision\E/$whm_settings_preview->{revision}/r;
my $whm_apply = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $current_whm_frame, 0, $configure_resolver, $manager, $whm_settings_inventory,
));
ok($whm_apply->{success} && $whm_apply->{audit_logged}
    && $whm_apply->{username} eq 'ormtest' && $whm_apply->{state} eq 'running'
    && $whm_apply->{config}->{memory_mib} == 48,
    'apply and verify one account-scoped root WHM settings change');
is_deeply($whm_settings_audit[-1], [0, 'ormtest', 'instance.configure', 'success', 'running'],
    'audit successful WHM settings changes with fixed metadata only');
my $calls_before_denied_whm = scalar @config_calls;
my %runtime_before_denied_whm = %runtime_settings;
my $denied_whm = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $current_whm_frame, $account->{uid}, $configure_resolver, $manager, $whm_settings_inventory,
));
is($denied_whm->{error}, 'not_authorized', 'deny a non-root WHM settings apply');
is_deeply($whm_settings_audit[-1], [$account->{uid}, 'ormtest', 'instance.configure', 'not_authorized', 'unavailable'],
    'audit a denied WHM settings apply without config values');
is(scalar @config_calls, $calls_before_denied_whm,
    'denied WHM settings apply issues no CONFIG SET');
is_deeply(\%runtime_settings, \%runtime_before_denied_whm,
    'denied WHM settings apply leaves runtime configuration unchanged');
my $cross_account_whm = $whm_settings_inventory->settings_preview('ormother');
is($cross_account_whm->{error}, 'account_unavailable',
    'refuse a settings preview for a name without a matching trusted cPanel identity');
my $identity_bound_preview = $whm_settings_inventory->settings_preview('ormtest');
my $identity_bound_result;
{
    no warnings 'redefine';
    local *Orm::Broker::InstanceManager::_acquire_instance_lock = sub {
        my $lock = $locked_acquire->(@_);
        $configure_uid = $test_uid + 1 if defined($lock);
        return $lock;
    };
    $identity_bound_result = $whm_settings_inventory->settings_apply(
        'ormtest', $identity_bound_preview->{revision}, $handler_settings);
}
is($identity_bound_result->{error}, 'account_unavailable',
    'reject WHM settings apply when the trusted UID changes during lock acquisition');
$configure_uid = $test_uid;
{
    no warnings 'redefine';
    local *Orm::Broker::InstanceManager::_read_manifest = sub { return undef };
    is($manager->settings_preview($account)->{error}, 'instance_unavailable',
        'refuse a malformed or unverified managed-instance manifest');
}
my %whm_settings_rates;
ok(Orm::Broker::Server::_rate_allowed(\%whm_settings_rates, 0, 100, 1, 1, 5,
        Orm::Broker::Server::_rate_bucket_for({ operation => 'fleet.settings.apply', username => 'ormtest' }, 5))
    && !Orm::Broker::Server::_rate_allowed(\%whm_settings_rates, 0, 101, 1, 1, 5,
        Orm::Broker::Server::_rate_bucket_for({ operation => 'fleet.settings.apply', username => 'ormtest' }, 5))
    && Orm::Broker::Server::_rate_allowed(\%whm_settings_rates, 0, 101, 1, 1, 5,
        Orm::Broker::Server::_rate_bucket_for({ operation => 'fleet.settings.apply', username => 'other' }, 5)),
    'rate-limit WHM settings applies per account without blocking another account');
$unit_state = 'inactive';
my $state_stale_whm = $whm_settings_inventory->settings_apply(
    'ormtest', $whm_settings_preview->{revision}, $handler_settings);
is($state_stale_whm->{error}, 'stale_request',
    'reject a WHM edit when the service stopped after the running preview');
my $stopped_whm_preview = $whm_settings_inventory->settings_preview('ormtest');
is($stopped_whm_preview->{state}, 'stopped', 'show a freshly observed stopped service in the settings preview');
my $config_calls_before_stopped_apply = scalar @config_calls;
my $stopped_whm_apply = $whm_settings_inventory->settings_apply(
    'ormtest', $stopped_whm_preview->{revision}, $handler_settings);
ok($stopped_whm_apply->{success} && $stopped_whm_apply->{state} eq 'stopped'
    && scalar(@config_calls) == $config_calls_before_stopped_apply,
    'save stopped-account settings for the next start without sending live CONFIG SET');
$unit_state = 'active';
my $readback_settings = { memory_mib => 56, maxmemory_policy => 'allkeys-lfu', maxclients => 60, timeout => 90 };
$ack_without_apply_once = ['timeout', 90];
my $failed_whm_revision = $whm_settings_inventory->settings_preview('ormtest')->{revision};
my $failed_whm_apply = $whm_settings_inventory->settings_apply('ormtest', $failed_whm_revision, $readback_settings);
is($failed_whm_apply->{error}, 'configuration_failed',
    'WHM settings apply does not claim success after a live readback mismatch');
is_deeply(\%runtime_settings, $handler_settings,
    'WHM settings apply restores prior live values after a rejected live change');
my $uncertain_whm_revision = $whm_settings_inventory->settings_preview('ormtest')->{revision};
$fail_config_get_after_set_always = 1;
my $uncertain_whm_apply = $whm_settings_inventory->settings_apply('ormtest', $uncertain_whm_revision, $readback_settings);
is($uncertain_whm_apply->{error}, 'configuration_uncertain',
    'WHM settings apply reports an unverified rollback without claiming success');
$fail_config_get_after_set_always = 0;
undef $fail_config_get;
%runtime_settings = %{$handler_settings};
$ack_without_apply_once = ['timeout', 90];
is($manager->dispatch('instance.configure', $account, undef, $readback_settings)->{error},
    'configuration_failed', 'reject acknowledged CONFIG SET when the live readback does not match');
is_deeply(\%runtime_settings, $handler_settings,
    'verify restoration of the previous live values after an acknowledged no-op');
is($manager->dispatch('instance.status', $account)->{config}->{timeout}, 0,
    'do not persist settings whose live readback mismatched');
$fail_config_get_after_set_once = 1;
is($manager->dispatch('instance.configure', $account, undef, $readback_settings)->{error},
    'configuration_failed', 'reject unavailable post-SET readback after verified rollback');
is_deeply(\%runtime_settings, $handler_settings,
    'restore live values after a one-time post-SET readback failure');
$fail_config_get_after_set_always = 1;
is($manager->dispatch('instance.configure', $account, undef, $readback_settings)->{error},
    'configuration_uncertain', 'report uncertainty when rollback readback is also unavailable');
$fail_config_get_after_set_always = 0;
undef $fail_config_get;
is($manager->dispatch('instance.status', $account)->{config}->{timeout}, 0,
    'keep the saved configuration after an unverified rollback');
$fail_config_once = 'timeout';
my $failed_settings = { memory_mib => 56, maxmemory_policy => 'allkeys-lru', maxclients => 60, timeout => 90 };
my $failed_config_frame = JSON::PP->new->canonical(1)->encode({
    %{$failed_settings}, operation => 'instance.configure', version => 1,
}) . "\n";
my $config_failure = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $failed_config_frame, $account->{uid}, $resolver, $manager,
));
is($config_failure->{error}, 'configuration_failed', 'report a rejected setting after restoring changed runtime values');
is_deeply($account_operation_audit[-1], [$account->{uid}, 'ormtest', 'instance.configure', 'failure', 'running'],
    'audit failed cPanel configuration without exposing raw error details or values');
is($manager->dispatch('instance.status', $account)->{config}->{memory_mib}, 48,
    'preserve the saved configuration after a rolled-back update');
is_deeply(\%runtime_settings, $handler_settings, 'restore the exact prior live values after a failed update');

my $calls_before_unavailable = scalar @config_calls;
$fail_config_get = 1;
is($manager->dispatch('instance.configure', $account, undef, $failed_settings)->{error},
    'configuration_unavailable', 'refuse changes when current runtime settings cannot be read');
$fail_config_get = 0;
is(scalar @config_calls, $calls_before_unavailable, 'do not change runtime values when the initial read fails');

%runtime_settings = (memory_mib => 40, maxmemory_policy => 'allkeys-random', maxclients => 70, timeout => 45);
$fail_config_once = 'timeout';
is($manager->dispatch('instance.configure', $account, undef, $failed_settings)->{error},
    'configuration_failed', 'rollback a failed update to out-of-band runtime values');
is_deeply(\%runtime_settings, { memory_mib => 40, maxmemory_policy => 'allkeys-random', maxclients => 70, timeout => 45 },
    'preserve tenant runtime changes when a configuration update fails');

%runtime_settings = %{$settings};
$fail_config_commit_once = 1;
my $commit_failure_settings = { memory_mib => 40, maxmemory_policy => 'volatile-lfu', maxclients => 45, timeout => 90 };
is($manager->dispatch('instance.configure', $account, undef, $commit_failure_settings)->{error},
    'configuration_storage_unavailable', 'roll back runtime changes when atomic file replacement fails');
is_deeply(\%runtime_settings, $settings, 'restore live values after a config-file commit failure');
is($manager->dispatch('instance.status', $account)->{config}->{memory_mib}, 48,
    'keep the prior saved config when the atomic commit fails');

$fail_config_commit_once = 1;
$ack_without_apply_once = ['timeout', 60];
is($manager->dispatch('instance.configure', $account, undef, $commit_failure_settings)->{error},
    'configuration_uncertain', 'detect a falsely acknowledged rollback after config-file commit failure');
is($runtime_settings{timeout}, 90, 'observe the unrestored live timeout in the test fixture');
is($manager->dispatch('instance.status', $account)->{config}->{timeout}, $handler_settings->{timeout},
    'retain the previous saved timeout when rollback readback fails');
%runtime_settings = %{$settings};

my $config_calls_before_uncertain = scalar @config_calls;
$fail_config_always = 'timeout';
my $uncertain_settings = { memory_mib => 56, maxmemory_policy => 'allkeys-lru', maxclients => 60, timeout => 120 };
is($manager->dispatch('instance.configure', $account, undef, $uncertain_settings)->{error},
    'configuration_uncertain', 'report when runtime rollback cannot be confirmed');
undef $fail_config_always;
ok(scalar(@config_calls) > $config_calls_before_uncertain, 'attempt rollback after an uncertain runtime update');
my $calls_before_stopped_config = scalar @config_calls;
is($manager->dispatch('instance.stop', $account)->{state}, 'stopped', 'stop the account-scoped unit');
my $stopped_settings = { memory_mib => 32, maxmemory_policy => 'volatile-lru', maxclients => 40, timeout => 30 };
my $stopped_config = $manager->dispatch('instance.configure', $account, undef, $stopped_settings);
ok($stopped_config->{success} && $stopped_config->{state} eq 'stopped', 'save settings without starting a stopped service');
is(scalar @config_calls, $calls_before_stopped_config, 'do not issue runtime commands when the service is stopped');
is($manager->dispatch('instance.status', $account)->{config}->{memory_mib}, 32,
    'read stopped-service settings back from its trusted config file');
$unit_state = 'failed';
my $failed_service_config = { memory_mib => 40, maxmemory_policy => 'allkeys-lfu', maxclients => 45, timeout => 15 };
my $failed_service_result = $manager->dispatch('instance.configure', $account, undef, $failed_service_config);
ok($failed_service_result->{success} && $failed_service_result->{state} eq 'failed',
    'keep a failed service state when saving configuration for its next start');
is(scalar @config_calls, $calls_before_stopped_config, 'do not issue runtime commands for a failed service');
$unit_state = 'inactive';
is($manager->dispatch('instance.start', $account)->{state}, 'running', 'start the account-scoped unit');
my $auth_status = $manager->dispatch('instance.auth.status', $account);
ok($auth_status->{success} && JSON::PP::is_bool($auth_status->{auth_configured})
    && !$auth_status->{auth_configured}, 'report passwordless AUTH state as a boolean only');
my $auth_config_path = "$etc_instances/ormtest/redis.conf";
$fail_auth_probe_once = 1;
my $delayed_auth_rotation = $manager->dispatch('instance.auth.rotate', $account);
ok($delayed_auth_rotation->{success} && $delayed_auth_rotation->{secret} =~ /\A[A-Za-z0-9_-]{43}\z/,
    'retry a transient AUTH probe while the restarted service creates its socket');
is_deeply($auth_audit[-1], [$account->{uid}, 'ormtest', 'auth.rotate', 'success', 'running'],
    'audit successful AUTH verification after a transient startup delay');
my $delayed_auth_disable = $manager->dispatch('instance.auth.disable', $account);
ok($delayed_auth_disable->{success} && !$delayed_auth_disable->{auth_configured},
    'disable AUTH after recovering from a transient startup delay');
is($manager->dispatch('instance.auth.status', $account)->{auth_configured}, JSON::PP::false,
    'confirm the previous disabled AUTH state after the retry check');
$fail_config_commit_once = 1;
is($manager->dispatch('instance.auth.rotate', $account)->{error}, 'configuration_storage_unavailable',
    'do not restart the service when the atomic AUTH config commit fails');
is($manager->dispatch('instance.auth.status', $account)->{auth_configured}, JSON::PP::false,
    'leave AUTH disabled after an atomic credential write failure');
my $auth_rotation = $manager->dispatch('instance.auth.rotate', $account);
ok($auth_rotation->{success} && $auth_rotation->{auth_configured}
    && $auth_rotation->{secret} =~ /\A[A-Za-z0-9_-]{43}\z/,
    'generate and return a one-time URL-safe per-account AUTH credential after restart verification');
my $rotated_secret = $auth_rotation->{secret};
is_deeply($auth_audit[-1], [$account->{uid}, 'ormtest', 'auth.rotate', 'success', 'running'],
    'audit successful AUTH rotation without adding the password to the audit event');
open(my $auth_config_file, '<', $auth_config_path) or die "read rotated AUTH config: $!";
my $auth_config_text = do { local $/; <$auth_config_file> };
close($auth_config_file) or die "close rotated AUTH config: $!";
like($auth_config_text, qr/^requirepass \Q$rotated_secret\E$/m,
    'persist the generated AUTH secret only in the private instance config');
my $auth_configured_status = $manager->dispatch('instance.auth.status', $account);
ok($auth_configured_status->{success} && $auth_configured_status->{auth_configured} == JSON::PP::true,
    'report AUTH as configured after a verified rotation');
my @auth_config_stat = stat($auth_config_path);
ok(@auth_config_stat && $auth_config_stat[4] == $< && $auth_config_stat[5] == $test_gid
    && ($auth_config_stat[2] & 0777) == 0640,
    'keep the generated password in the manager-owned account-group-readable config mode');
my $auth_status_json = JSON::PP->new->canonical(1)->encode($manager->dispatch('instance.auth.status', $account));
unlike($auth_status_json, qr/\Q$rotated_secret\E/, 'never return the credential from the masked AUTH status operation');
my $status_json = JSON::PP->new->canonical(1)->encode($manager->dispatch('instance.status', $account));
unlike($status_json, qr/\Q$rotated_secret\E/, 'never return the credential in ordinary instance status');
my $metrics_after_auth = $manager->dispatch('instance.metrics', $account);
unlike(JSON::PP->new->canonical(1)->encode($metrics_after_auth), qr/\Q$rotated_secret\E/,
    'never include AUTH material in metrics');
my $config_after_auth = $manager->dispatch('instance.configure', $account, undef, $failed_service_config);
ok($config_after_auth->{success}, 'continue bounded configuration updates after enabling AUTH');
open(my $preserved_auth_file, '<', $auth_config_path) or die "read AUTH config after configure: $!";
my $preserved_auth_config = do { local $/; <$preserved_auth_file> };
close($preserved_auth_file) or die "close AUTH config after configure: $!";
like($preserved_auth_config, qr/^requirepass \Q$rotated_secret\E$/m,
    'preserve the credential when ordinary configuration is updated');
unlike(JSON::PP->new->canonical(1)->encode(\@auth_probe_calls), qr/\Q$rotated_secret\E/,
    'keep credentials out of AUTH verification callback arguments');
unlike(JSON::PP->new->canonical(1)->encode(\@auth_audit), qr/\Q$rotated_secret\E/,
    'keep credentials out of AUTH audit metadata');
$fail_auth_probe_once = 1;
my $delayed_auth_disable = $manager->dispatch('instance.auth.disable', $account);
ok($delayed_auth_disable->{success} && !$delayed_auth_disable->{auth_configured},
    'retry a transient passwordless AUTH probe while the restarted service creates its socket');
is_deeply($auth_audit[-1], [$account->{uid}, 'ormtest', 'auth.disable', 'success', 'running'],
    'audit successful AUTH disable verification after a transient startup delay');
is($manager->dispatch('instance.auth.status', $account)->{auth_configured}, JSON::PP::false,
    'confirm AUTH remains disabled after the retry check');
my $auth_disabled = $manager->dispatch('instance.auth.disable', $account);
ok($auth_disabled->{success} && JSON::PP::is_bool($auth_disabled->{auth_configured})
    && !$auth_disabled->{auth_configured}, 'disable AUTH only after passwordless PING verification');
open(my $disabled_auth_file, '<', $auth_config_path) or die "read disabled AUTH config: $!";
my $disabled_auth_config = do { local $/; <$disabled_auth_file> };
close($disabled_auth_file) or die "close disabled AUTH config: $!";
unlike($disabled_auth_config, qr/^requirepass /m, 'remove the password directive after verified AUTH disable');
is($auth_audit[-1]->[2], 'auth.disable', 'audit AUTH disable with a fixed action name');
unlike(JSON::PP->new->canonical(1)->encode(\@auth_audit), qr/\Q$rotated_secret\E/,
    'never include the disabled password in the audit record');
my $root_auth_rotation = $manager->rotate_auth($account, 0);
ok($root_auth_rotation->{success} && $root_auth_rotation->{secret} =~ /\A[A-Za-z0-9_-]{43}\z/,
    'allow the root fleet path to reuse the verified one-time AUTH rotation flow');
is($auth_audit[-1]->[0], 0, 'attribute WHM AUTH rotation to the privileged root actor');
unlike(JSON::PP->new->canonical(1)->encode(\@auth_audit), qr/\Q$root_auth_rotation->{secret}\E/,
    'exclude the WHM-generated credential from all AUTH audit entries');
$metrics_info = "used_memory:not-a-number\n";
my $malformed_stale_metrics = $manager->dispatch('instance.metrics', $account);
ok($malformed_stale_metrics->{success} && $malformed_stale_metrics->{stale} && $malformed_stale_metrics->{retained},
    'serve the last sample when live metric output is malformed');
open(my $corrupt_metrics_file, '>', $metrics_path) or die "corrupt metrics fixture: $!";
print {$corrupt_metrics_file} '{"unexpected":"field"}' . "\n";
close($corrupt_metrics_file) or die "close corrupt metrics fixture: $!";
chmod(0600, $metrics_path) or die "chmod corrupt metrics fixture: $!";
chown($<, $<, $metrics_path) or die "chown corrupt metrics fixture: $!";
is($manager->dispatch('instance.metrics', $account)->{error}, 'metrics_unavailable',
    'reject malformed cached fields instead of serving them');
open(my $outside_metrics_file, '>', "$tmp/outside_metrics.json") or die "write outside metrics fixture: $!";
print {$outside_metrics_file} JSON::PP->new->canonical(1)->encode({
    commands_per_second => 12, connected_clients => 3, keyspace_hits => 90, keyspace_misses => 10,
    memory_peak_bytes => 2097152, memory_used_bytes => 1048576, sampled_at => time,
    uptime_seconds => 3600,
}) . "\n";
close($outside_metrics_file) or die "close outside metrics fixture: $!";
chmod(0600, "$tmp/outside_metrics.json") or die "chmod outside metrics fixture: $!";
chown($<, $<, "$tmp/outside_metrics.json") or die "chown outside metrics fixture: $!";
unlink($metrics_path) or die "remove corrupt metrics fixture: $!";
symlink("$tmp/outside_metrics.json", $metrics_path) or die "symlink metrics fixture: $!";
is($manager->dispatch('instance.metrics', $account)->{error}, 'metrics_unavailable',
    'refuse a symlink even when its target contains a valid sample');
unlink($metrics_path) or die "remove metrics symlink fixture: $!";
open(my $expired_metrics_file, '>', $metrics_path) or die "write expired metrics fixture: $!";
print {$expired_metrics_file} JSON::PP->new->canonical(1)->encode({
    commands_per_second => 12, connected_clients => 3, keyspace_hits => 90, keyspace_misses => 10,
    memory_peak_bytes => 2097152, memory_used_bytes => 1048576, sampled_at => time - 31 * 24 * 60 * 60,
    uptime_seconds => 3600,
}) . "\n";
close($expired_metrics_file) or die "close expired metrics fixture: $!";
chmod(0600, $metrics_path) or die "chmod expired metrics fixture: $!";
chown($<, $<, $metrics_path) or die "chown expired metrics fixture: $!";
$unit_state = 'inactive';
is($manager->dispatch('instance.metrics', $account)->{error}, 'not_running',
    'preserve the stopped error when the saved sample is expired');
ok(!-e $metrics_path, 'remove an expired root-owned snapshot on access');
ok(!(grep { $_->[0] ne 'is-active' && $_->[-1] !~ /\A(?:orm-instance\@(?:ormtest|ormdefaults)\.service|orm-metrics-collect\@(?:ormtest|ormdefaults)\.timer)\z/ } @systemctl_calls),
    'only the account-specific service and metrics timer templates are controlled');
ok(!(grep { $_->[0] eq 'is-active' && $_->[1] !~ /\A(?:orm-instance\@(?:ormtest|ormdefaults)\.service|orm-metrics-collect\@(?:ormtest|ormdefaults)\.timer)\z/ } @systemctl_calls),
    'status never queries a global Redis, Valkey or metrics unit');
my %root_rates;
ok(!Orm::Broker::Server::_rate_allowed(\%root_rates, 0, 1, 1, 0), 'deny root broker requests by default');
ok(Orm::Broker::Server::_rate_allowed(\%root_rates, 0, 1, 1, 1), 'allow the explicitly gated root inventory operation');
ok(!Orm::Broker::Server::_rate_allowed(\%root_rates, 0, 1.1, 1, 1), 'rate-limit root inventory requests');
ok(Orm::Broker::Server::_rate_allowed(\%root_rates, 0, 2, 1, 1, 1, 'fleet.control'),
    'allow a root control action in its separate rate bucket');
ok(Orm::Broker::Server::_rate_allowed(\%root_rates, 0, 2.1, 1, 1, 1, 1),
    'keep root inventory reads available after a fleet control action');
ok(!Orm::Broker::Server::_rate_allowed(\%root_rates, 0, 2.2, 1, 1, 1, 'fleet.control'),
    'rate-limit repeated fleet control actions independently');
my %root_read_rates;
my $setup_status_bucket = Orm::Broker::Server::_rate_bucket_for(
    { operation => 'instance.status', username => 'ormsetup' }, 1);
is($setup_status_bucket, 'instance.status:ormsetup',
    'keep account status reads in a dedicated per-account rate bucket');
my @account_page_operations = qw(instance.auth.status instance.metrics metrics.history backup.list);
my @account_page_buckets = map {
    Orm::Broker::Server::_rate_bucket_for({ operation => $_ }, 1)
} @account_page_operations;
my %account_page_buckets;
ok(!(grep { $account_page_buckets{$_}++ } @account_page_buckets),
    'keep cPanel AUTH, metrics, history, and backup inventory reads in independent rate buckets');
is(Orm::Broker::Server::_rate_bucket_for(
    { operation => 'backup.create', username => 'ormsetup' }, 60), 'backup.lifecycle:ormsetup',
    'share the backup create and restore cooldown within the account lifecycle bucket');
my %setup_page_rates;
ok(Orm::Broker::Server::_rate_allowed(\%setup_page_rates, 43210, 10, 4, 0, 1, $setup_status_bucket),
    'allow the initial setup page status read');
ok(Orm::Broker::Server::_rate_allowed(\%setup_page_rates, 43210, 10, 2, 0, 1, 'provider.exposure'),
    'keep provider exposure reads separate from setup status');
ok(Orm::Broker::Server::_rate_allowed(\%setup_page_rates, 43210, 10, 2, 0, 1, 'provider.branding'),
    'keep provider branding reads separate from setup status');
ok(Orm::Broker::Server::_rate_allowed(\%setup_page_rates, 43210, 10.1, 4, 0, 1, $setup_status_bucket),
    'allow an immediate native or Podman setup page status read');
ok(Orm::Broker::Server::_rate_allowed(\%setup_page_rates, 43210, 10.2, 4, 0, 1, $setup_status_bucket),
    'allow repeated setup page status reads up to the explicit page limit');
ok(Orm::Broker::Server::_rate_allowed(\%setup_page_rates, 43210, 10.3, 4, 0, 1, $setup_status_bucket),
    'allow a fourth setup page status read within one second');
ok(!Orm::Broker::Server::_rate_allowed(\%setup_page_rates, 43210, 10.4, 4, 0, 1, $setup_status_bucket),
    'retain a bounded per-account status read limit');
ok(Orm::Broker::Server::_rate_allowed(\%root_read_rates, 0, 10, 1, 1, 1, 'fleet.list'),
    'allow the fleet page read in its operation-specific bucket');
ok(Orm::Broker::Server::_rate_allowed(\%root_read_rates, 0, 10, 1, 1, 1, 'provider.resellers'),
    'allow reseller usage on the same WHM page without colliding with fleet inventory');
ok(Orm::Broker::Server::_rate_allowed(\%root_read_rates, 43210, 10, 2, 0, 1, 'provider.exposure'),
    'allow the account exposure lookup independently of ordinary status and metrics reads');
ok(!Orm::Broker::Server::_rate_allowed(\%root_read_rates, 0, 10.1, 1, 1, 1, 'provider.resellers'),
    'rate-limit repeated reseller summaries in their own bucket');
my %fleet_diagnostics_rates;
ok(Orm::Broker::Server::_rate_allowed(\%fleet_diagnostics_rates, 0, 20, 1, 1, 5, 'fleet.diagnostics:acct01'),
    'allow one root diagnostics request per account');
ok(Orm::Broker::Server::_rate_allowed(\%fleet_diagnostics_rates, 0, 20, 1, 1, 5, 'fleet.diagnostics:acct02'),
    'keep diagnostics rate limits independent between accounts');
ok(!Orm::Broker::Server::_rate_allowed(\%fleet_diagnostics_rates, 0, 21, 1, 1, 5, 'fleet.diagnostics:acct01'),
    'rate-limit repeated diagnostics for one account within five seconds');
ok(Orm::Broker::Server::_rate_allowed(\%fleet_diagnostics_rates, 0, 25, 1, 1, 5, 'fleet.diagnostics:acct01'),
    'allow diagnostics again when the five-second window expires');
my %fleet_recovery_rates;
ok(Orm::Broker::Server::_rate_allowed(\%fleet_recovery_rates, 0, 30, 1, 1, 15, 'fleet.recovery.scan:acct01'),
    'allow one read-only recovery scan per account in its bounded window');
ok(Orm::Broker::Server::_rate_allowed(\%fleet_recovery_rates, 0, 30, 1, 1, 15, 'fleet.recovery.scan:acct02'),
    'keep recovery scan limits independent between accounts');
ok(!Orm::Broker::Server::_rate_allowed(\%fleet_recovery_rates, 0, 44, 1, 1, 15, 'fleet.recovery.scan:acct01'),
    'rate-limit repeated scans for the same account within fifteen seconds');
ok(Orm::Broker::Server::_rate_allowed(\%fleet_recovery_rates, 0, 45, 1, 1, 15, 'fleet.recovery.scan:acct01'),
    'allow a recovery scan when its per-account window expires');
ok(Orm::Broker::Server::_rate_allowed(\%fleet_recovery_rates, 0, 30, 1, 1, 60, 'fleet.recovery.repair:acct01'),
    'allow a fixed recovery repair in its per-account slow-operation bucket');
ok(!Orm::Broker::Server::_rate_allowed(\%fleet_recovery_rates, 0, 89, 1, 1, 60, 'fleet.recovery.repair:acct01'),
    'rate-limit repeated recovery repairs within sixty seconds');
my %backup_rates;
my %backup_spam_rates;
my $spam_bucket = Orm::Broker::Server::_rate_bucket_for(
    { operation => 'backup.create', username => 'ormtest' }, 1);
ok(Orm::Broker::Server::_rate_allowed(\%backup_spam_rates, 43210, 100, 1, 0, 1, $spam_bucket),
    'admit the first account backup to the durable ledger');
for (1 .. 20) {
    ok(!Orm::Broker::Server::_rate_allowed(\%backup_spam_rates, 43210, 100.1, 1, 0, 1, $spam_bucket),
        'cheap peer guard rejects repeated backup submissions before ledger access');
}
ok(Orm::Broker::Server::_rate_allowed(\%backup_spam_rates, 43210, 101, 1, 0, 1, $spam_bucket),
    'peer guard readmits after its short window; durable ledger still enforces global cooldown');
ok(Orm::Broker::Server::_rate_allowed(\%backup_rates, 43210, 100, 1, 0, 60, 60),
    'allow one account backup operation in its sixty-second window');
ok(!Orm::Broker::Server::_rate_allowed(\%backup_rates, 43210, 101, 1, 0, 60, 60),
    'share the slow-operation limit between backup creation and restore');
ok(Orm::Broker::Server::_rate_allowed(\%backup_rates, 43210, 101, 4, 0, 1, 1),
    'keep ordinary account operations available while backup restore is rate-limited');
my %fleet_backup_rates;
ok(Orm::Broker::Server::_rate_allowed(\%fleet_backup_rates, 0, 100, 1, 1, 60, 'fleet.backup:acct01'),
    'allow a root fleet backup in its per-account slow-operation bucket');
ok(Orm::Broker::Server::_rate_allowed(\%fleet_backup_rates, 0, 101, 1, 1, 60, 'fleet.backup:acct02'),
    'rate-limit fleet backup actions per account instead of blocking the whole fleet');
ok(!Orm::Broker::Server::_rate_allowed(\%fleet_backup_rates, 0, 101, 1, 1, 60, 'fleet.backup:acct01'),
    'share the slow-operation limit between snapshot creation and restore for one account');
my %fleet_migration_rates;
ok(Orm::Broker::Server::_rate_allowed(\%fleet_migration_rates, 0, 100, 1, 1, 60, 'fleet.migrate:acct01'),
    'allow one root migration per account in its bounded slow-operation bucket');
ok(Orm::Broker::Server::_rate_allowed(\%fleet_migration_rates, 0, 101, 1, 1, 60, 'fleet.migrate:acct02'),
    'rate-limit long migrations per account rather than blocking other accounts');
ok(!Orm::Broker::Server::_rate_allowed(\%fleet_migration_rates, 0, 101, 1, 1, 60, 'fleet.migrate:acct01'),
    'rate-limit repeated migration attempts for the same account');
my %fleet_migration_preflight_rates;
ok(Orm::Broker::Server::_rate_allowed(\%fleet_migration_preflight_rates, 0, 100, 1, 1, 5, 'fleet.migration.preflight:acct01'),
    'allow one migration eligibility check in its per-account read bucket');
ok(Orm::Broker::Server::_rate_allowed(\%fleet_migration_preflight_rates, 0, 100, 1, 1, 5, 'fleet.migration.preflight:acct02'),
    'keep migration eligibility rate limits isolated between accounts');
ok(!Orm::Broker::Server::_rate_allowed(\%fleet_migration_preflight_rates, 0, 101, 1, 1, 5, 'fleet.migration.preflight:acct01'),
    'rate-limit repeated migration eligibility checks for one account');
my %fleet_auth_rates;
ok(Orm::Broker::Server::_rate_allowed(\%fleet_auth_rates, 0, 100, 1, 1, 60, 'fleet.auth.rotate:acct01'),
    'allow the first per-account AUTH rotation within its cooldown');
ok(Orm::Broker::Server::_rate_allowed(\%fleet_auth_rates, 0, 101, 1, 1, 60, 'fleet.auth.rotate:acct02'),
    'keep AUTH rotation cooldowns isolated between accounts');
ok(!Orm::Broker::Server::_rate_allowed(\%fleet_auth_rates, 0, 101, 1, 1, 60, 'fleet.auth.rotate:acct01'),
    'rate-limit repeated AUTH rotation for the same account');
my %auto_provision_rates;
ok(Orm::Broker::Server::_rate_allowed(\%auto_provision_rates, 0, 100, 1, 1, 60, 'fleet.auto_provision:ormauto'),
    'allow one account-create provisioning event in its per-account rate bucket');
ok(Orm::Broker::Server::_rate_allowed(\%auto_provision_rates, 0, 100, 1, 1, 60, 'fleet.auto_provision:otheracct'),
    'keep automatic provisioning rate limits isolated per account');
ok(!Orm::Broker::Server::_rate_allowed(\%auto_provision_rates, 0, 101, 1, 1, 60, 'fleet.auto_provision:ormauto'),
    'rate-limit duplicate automatic provisioning events for one account');
my $manifest_path = "$etc_instances/ormtest/manifest.json";
ok(-f $manifest_path, 'provisioning writes a trusted manifest');
my @manifest_stat = stat($manifest_path);
is($manifest_stat[4], $<, 'manifest is owned by the privileged manager');
is($manifest_stat[5], $account->{gid}, 'manifest is readable by only the account group');
my $data_path = "$data_instances/ormtest";
my @data_stat = stat($data_path);
is($data_stat[4], $account->{uid}, 'runtime data belongs to the cPanel account');
is($data_stat[2] & 0777, 0700, 'runtime data is private to the cPanel account');
open(my $config_file, '<', "$etc_instances/ormtest/redis.conf") or die "read generated config: $!";
my $generated_config = do { local $/; <$config_file> };
close($config_file);
like($generated_config, qr/^port 0$/m, 'Redis TCP listener is disabled');
like($generated_config, qr/^unixsocketperm 700$/m, 'Redis Unix socket is account-private');
like($generated_config, qr/^maxmemory 41943040$/m, 'saved failed-service config keeps its selected memory setting');
my $wordpress_account = { name => 'ormwp', uid => $account->{uid}, gid => $account->{gid},
    plan => 'starter', owner => 'reseller1' };
my $wordpress_provisioned = $manager->dispatch('instance.provision', $wordpress_account, 'wordpress');
ok($wordpress_provisioned->{success} && $wordpress_provisioned->{preset} eq 'wordpress',
    'provision an account with its selected fixed preset');
open(my $wordpress_config, '<', "$etc_instances/ormwp/redis.conf") or die "read WordPress config: $!";
my $wordpress_config_text = do { local $/; <$wordpress_config> };
close($wordpress_config);
like($wordpress_config_text, qr/^maxmemory 50331648$/m, 'WordPress preset applies its bounded memory value');
my $bad_preset = $manager->dispatch('instance.provision', { name => 'badpreset', uid => $account->{uid}, gid => $account->{gid} }, '../root');
is($bad_preset->{error}, 'invalid_request', 'reject unknown provisioning presets');
my $forged = $manager->dispatch('instance.start', { name => 'ormtest', uid => $< + 1, gid => $account->{gid} });
ok(!$forged->{success}, 'manifest UID mismatch fails closed');
ok(!$manager->dispatch('instance.some-other-action', $account)->{success}, 'unknown lifecycle operation is rejected');
open(my $legacy_manifest_file, '>', $manifest_path) or die "rewrite legacy manifest fixture: $!";
print {$legacy_manifest_file} JSON::PP->new->canonical(1)->encode({
    backend => 'redis', config => "$etc_instances/ormtest/redis.conf", data => $data_path,
    gid => $account->{gid}, socket => "$data_instances/ormtest/redis.sock", uid => $account->{uid}, version => 1,
}) . "\n";
close($legacy_manifest_file) or die "close legacy manifest fixture: $!";
chmod(0640, $manifest_path) or die "chmod legacy manifest fixture: $!";
chown($<, $account->{gid}, $manifest_path) or die "chown legacy manifest fixture: $!";
is($manager->dispatch('instance.status', $account)->{preset}, 'generic', 'read legacy v1 manifests as the generic preset');
my $no_policy = Orm::Broker::BackendPolicy->new(path => "$tmp/etc/missing-policy.json", expected_owner_uid => $<);
my $no_policy_manager = Orm::Broker::InstanceManager->new(
    etc_root => $etc_instances, data_root => $data_instances, policy => $no_policy,
    resolver => $provision_resolver,
    expected_owner_uid => $<, binary_probe => sub { 1 },
);
is($no_policy_manager->dispatch('instance.provision', { name => 'newacct', uid => $test_uid,
    gid => $account->{gid}, plan => 'starter', owner => 'reseller1' })->{error},
    'backend_policy_required', 'provisioning requires an explicit provider backend policy');

my $auto_backend_path = "$tmp/etc/auto-backend-policy.json";
open(my $auto_backend_file, '>', $auto_backend_path) or die "create auto backend policy: $!";
print {$auto_backend_file} '{"mode":"auto","version":2}' . "\n";
close($auto_backend_file) or die "close auto backend policy: $!";
chmod(0600, $auto_backend_path) or die "chmod auto backend policy: $!";
my $auto_backend_policy = Orm::Broker::BackendPolicy->new(path => $auto_backend_path, expected_owner_uid => $<);
my $auto_backend_manager = Orm::Broker::InstanceManager->new(
    etc_root => $etc_instances, data_root => $data_instances, policy => $auto_backend_policy,
    resolver => $provision_resolver,
    expected_owner_uid => $<, binary_probe => sub { 1 },
);
is($auto_backend_manager->dispatch('provider.backend.status',
    { name => 'autoacct', uid => $test_uid, gid => $account->{gid},
        plan => 'starter', owner => 'reseller1' })->{state},
    'auto_unavailable', 'do not claim automatic provisioning is available');
is($auto_backend_manager->dispatch('instance.provision',
    { name => 'autoacct', uid => $test_uid, gid => $account->{gid},
        plan => 'starter', owner => 'reseller1' })->{error},
    'backend_auto_unsupported', 'auto policy refuses a new instance without a reviewed host row');
ok(!-e "$etc_instances/autoacct" && !-e "$data_instances/autoacct",
    'unresolved auto mode leaves the account config and data absent');
my $auto_account = { name => 'autoacct', uid => $test_uid, gid => $test_gid,
    plan => 'starter', owner => 'reseller1' };
my $auto_identity_result;
{
    no warnings 'redefine';
    local *Orm::Broker::InstanceManager::_acquire_reseller_quota_lock = sub {
        my $lock = $quota_lock_acquire->(@_);
        $write_account_record->('restricted', 'reseller1', 'autoacct') if defined($lock);
        return $lock;
    };
    $auto_identity_result = $auto_backend_manager->provision($auto_account, 'generic');
}
is($auto_identity_result->{error}, 'account_unavailable',
    'recheck account identity after the quota lock in Auto backend mode too');
ok(!-e "$etc_instances/autoacct" && !-e "$data_instances/autoacct",
    'leave Auto mode files absent when the account plan changes');
$assert_quota_lock_released->('the Auto backend identity recheck');
$write_account_record->('starter', 'reseller1', 'autoacct');

my $auto_policy = {
    version => 6, mode => 'report-only', exposure => 'simple',
    default => {
        enabled => JSON::PP::true, max_memory_mib => 64, backup_retention => 3,
        max_clients => 100, max_databases => 16,
    },
    instance_defaults => {
        memory_mib => 64, maxmemory_policy => 'allkeys-lru', databases => 16,
        metrics_history_retention_days => 30,
    },
    packages => {
        starter => {
            enabled => JSON::PP::true, max_memory_mib => 64, backup_retention => 3,
            max_clients => 100, max_databases => 16, auto_provision => JSON::PP::true,
        },
        blocked => {
            enabled => JSON::PP::true, max_memory_mib => 64, backup_retention => 3,
            max_clients => 100, max_databases => 16, auto_provision => JSON::PP::false,
        },
    },
    resellers => {},
    branding => {
        product_name => 'Open Redis Manager', logo_png_base64 => '', support_url => '', preset => 'orm',
        primary_color => '#C92319', secondary_color => '#A91F18', surface_color => '#FFFFFF',
        text_color => '#172536', footer_visible => JSON::PP::true,
    },
};
open($provider_policy_file, '>', $provider_policy_path) or die "write automatic provisioning policy: $!";
print {$provider_policy_file} JSON::PP->new->canonical(1)->encode($auto_policy) . "\n";
close($provider_policy_file) or die "close automatic provisioning policy: $!";
chmod(0600, $provider_policy_path) or die "chmod automatic provisioning policy: $!";
$manager->{provider_policy} = $provider_policy;
my $disabled_auto = $manager->auto_provision({
    name => 'ormblock', uid => 43212, gid => $test_gid, plan => 'blocked', owner => 'root',
});
ok($disabled_auto->{success} && $disabled_auto->{outcome} eq 'disabled'
    && !-e "$etc_instances/ormblock/manifest.json",
    'do not provision a package whose auto-provision option remains off');

my $auto_account_file = "$account_root/ormauto";
open(my $auto_account_fh, '>', $auto_account_file) or die "create automatic account fixture: $!";
print {$auto_account_fh} "SHELL=/bin/bash\nPLAN=starter\nOWNER=reseller1\n";
close($auto_account_fh) or die "close automatic account fixture: $!";
chmod(0644, $auto_account_file) or die "chmod automatic account fixture: $!";
$resolving_auto_account = 1;
is_deeply($resolver->resolve_name('ormauto'), {
    name => 'ormauto', uid => $test_uid, gid => $test_gid, plan => 'starter', owner => 'reseller1',
}, 'resolve the new account package only from trusted cPanel account metadata');
my @auto_audit;
my $fleet_inventory = Orm::Broker::FleetInventory->new(
    resolver => $resolver, instance_manager => $manager, expected_owner_uid => $<,
    audit => sub { push @auto_audit, [@_]; return 1; },
);
my $auto_frame = JSON::PP->new->canonical(1)->encode({
    operation => 'fleet.auto_provision', username => 'ormauto', version => 1,
}) . "\n";
my $auto_response = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $auto_frame, 0, $resolver, $manager, $fleet_inventory,
));
ok($auto_response->{success} && $auto_response->{outcome} eq 'provisioned'
    && $auto_response->{state} eq 'running',
    'provision a newly created account through the root-only trusted fleet path');
my $auto_repeat = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $auto_frame, 0, $resolver, $manager, $fleet_inventory,
));
ok($auto_repeat->{success} && $auto_repeat->{outcome} eq 'already_present',
    'treat duplicate create-account events as an idempotent no-op');
my $auto_denied = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $auto_frame, 43210, $resolver, $manager, $fleet_inventory,
));
ok(!$auto_denied->{success} && $auto_denied->{error} eq 'not_authorized'
    && $auto_audit[-1]->[2] eq 'auto_provision',
    'deny non-root hook peers and record a normalized denial');

{
    package Local::RemovalManager;
    sub new { return bless { calls => [], response => $_[1] }, $_[0]; }
    sub remove_removed_account {
        my ($self, $username) = @_;
        push @{$self->{calls}}, $username;
        return { %{$self->{response}} };
    }
}
my @removal_audit;
my $removal_manager = Local::RemovalManager->new({ outcome => 'removed', success => 1 });
my $removal_inventory = Orm::Broker::FleetInventory->new(
    resolver => $resolver, instance_manager => $removal_manager, expected_owner_uid => $<,
    audit => sub { push @removal_audit, [@_]; return 1; },
);
my $removed_response = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $account_removed_frame, 0, $resolver, $manager, $removal_inventory,
));
ok($removed_response->{success} && $removed_response->{outcome} eq 'removed'
    && $removal_manager->{calls}[0] eq 'ormgone'
    && $removal_audit[-1]->[2] eq 'account.remove.cleanup',
    'dispatch root account-removal events through the manager and normalized audit');
my $removed_denied = JSON::PP->new->decode(Orm::Broker::Handler->handle_frame(
    $account_removed_frame, 43210, $resolver, $manager, $removal_inventory,
));
ok(!$removed_denied->{success} && $removed_denied->{error} eq 'not_authorized'
    && @{$removal_manager->{calls}} == 1
    && $removal_audit[-1]->[2] eq 'account.remove.cleanup',
    'deny non-root account-removal requests without invoking cleanup');

socketpair(my $left, my $right, AF_UNIX, SOCK_STREAM, PF_UNSPEC) or die "socketpair: $!";
is(Orm::Broker::PeerCredentials->uid_from_socket($left), $<, 'read peer UID from Linux socket credentials');
close($left);
close($right);

done_testing();
