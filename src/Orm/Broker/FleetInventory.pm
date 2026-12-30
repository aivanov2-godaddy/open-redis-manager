package Orm::Broker::FleetInventory;
use strict;
use warnings;
use Fcntl qw(:mode);
use JSON::PP ();
use MIME::Base64 qw(decode_base64 encode_base64);
use Sys::Syslog qw(:standard :macros);
use Time::HiRes ();
use Orm::Broker::PodmanMetricsCollector;

# Status checks use systemctl with a five-second timeout; four checks stay below the 35-second WHM client timeout.
my $PAGE_SIZE = 4;
my $MAX_METADATA_ENTRIES = 10_000;
my $MAX_HISTORY_IDENTITY_CHECKS = 256;
my $MAX_HISTORY_ACCOUNTS = 64;
my $MAX_HISTORY_SAMPLES = 2160;
my $HISTORY_WORK_BUDGET_SECONDS = 8;
my $MAINTENANCE_PAGE_SIZE = 16;
my $MAINTENANCE_WORK_BUDGET_SECONDS = 10;
my $MAINTENANCE_JOB_LIFETIME_SECONDS = 3600;
my $MAX_BACKUPS_PER_ACCOUNT = 3;
my $BACKUP_PLAN_PAGE_SIZE = 16;
my $MAX_BACKUP_BATCH_TARGETS = 2;
my $MAX_BACKUP_BYTES = 134_217_728;
my $SUPPORT_USAGE_FRESH_SECONDS = 15 * 60;

sub new {
    my ($class, %args) = @_;
    return bless {
        instance_root => $args{instance_root} // '/etc/orm-instances',
        expected_owner_uid => defined($args{expected_owner_uid}) ? $args{expected_owner_uid} : 0,
        resolver => $args{resolver},
        instance_manager => $args{instance_manager},
        provider_policy => $args{provider_policy},
        podman_snapshot_path => $args{podman_snapshot_path} // '/var/lib/orm-podman/summary.json',
        lookup_name => $args{lookup_name} // sub {
            my @entry = getpwnam($_[0]);
            return undef if !@entry || !defined($entry[2]);
            return { uid => 0 + $entry[2] };
        },
        read_names => $args{read_names},
        audit => $args{audit},
        clock => $args{clock} // sub { time },
        maintenance_clock => $args{maintenance_clock} // sub { Time::HiRes::time() },
        maintenance_id => $args{maintenance_id},
        maintenance_job => undef,
    }, $class;
}

sub control {
    my ($self, $username, $action) = @_;
    return _failure('invalid_request') if !defined($username) || ref($username)
        || $username !~ /\A[a-zA-Z0-9_-]{1,16}\z/ || !defined($action) || ref($action)
        || $action !~ /\A(?:start|stop|restart)\z/;

    my $account = eval { $self->{resolver}->resolve_name($username) };
    if (ref($account) ne 'HASH' || $account->{name} ne $username) {
        my $audited = _audit_control($self, $username, $action, 'account_unavailable');
        return _failure('account_unavailable', $audited);
    }
    my $status = eval { $self->{instance_manager}->status($account) };
    if (ref($status) ne 'HASH' || !$status->{success}) {
        my $audited = _audit_control($self, $username, $action, 'instance_unavailable', 'unavailable');
        return _failure('instance_unavailable', $audited);
    }
    if ($status->{state} eq 'not_configured') {
        my $audited = _audit_control($self, $username, $action, 'not_configured', $status->{state});
        return _failure('not_configured', $audited);
    }
    if ($action eq 'restart' && $status->{state} ne 'running' && $status->{state} ne 'starting') {
        my $audited = _audit_control($self, $username, $action, 'instance_unavailable', $status->{state});
        return _failure('instance_unavailable', $audited);
    }

    my $result = eval { $self->{instance_manager}->$action($account) };
    if (ref($result) ne 'HASH' || !$result->{success}
        || !defined($result->{state}) || $result->{state} !~ /\A(?:stopped|starting|running|stopping|failed)\z/) {
        my $error = ref($result) eq 'HASH' && defined($result->{error})
            && $result->{error} =~ /\A(?:service_failed|instance_unavailable|not_configured)\z/
            ? $result->{error} : 'service_failed';
        my $audited = _audit_control($self, $username, $action, $error, 'unavailable');
        return _failure($error, $audited);
    }
    my $audited = _audit_control($self, $username, $action, 'success', $result->{state});
    return {
        action => $action,
        audit_logged => $audited ? JSON::PP::true : JSON::PP::false,
        state => $result->{state},
        success => JSON::PP::true,
        username => $username,
        version => 1,
    };
}

sub transport_status {
    my ($self, $username) = @_;
    return _failure('invalid_request') if !defined($username) || ref($username)
        || $username !~ /\A[a-zA-Z0-9_-]{1,16}\z/;
    my $account = eval { $self->{resolver}->resolve_name($username) };
    return _failure('account_unavailable') if ref($account) ne 'HASH'
        || ($account->{name} // '') ne $username;
    my $manager = $self->{instance_manager};
    return _failure('operation_failed') if !defined($manager)
        || !eval { $manager->can('transport_status') };
    my $result = eval { $manager->transport_status($account) };
    return _failure('instance_unavailable') if ref($result) ne 'HASH';
    return $result if !$result->{success};
    return { %{$result}, username => $username };
}

sub persistence_status {
    my ($self, $username) = @_;
    return _failure('invalid_request') if !defined($username) || ref($username)
        || $username !~ /\A[a-zA-Z0-9_-]{1,16}\z/;
    my $account = eval { $self->{resolver}->resolve_name($username) };
    return _failure('account_unavailable') if ref($account) ne 'HASH'
        || ($account->{name} // '') ne $username;
    my $manager = $self->{instance_manager};
    return _failure('operation_failed') if !defined($manager)
        || !eval { $manager->can('persistence_status') };
    my $result = eval { $manager->persistence_status($account) };
    return _failure('instance_unavailable') if ref($result) ne 'HASH';
    return $result if !$result->{success};
    return { %{$result}, username => $username };
}

sub settings_preview {
    my ($self, $username) = @_;
    return _failure('invalid_request') if !defined($username) || ref($username)
        || $username !~ /\A[a-zA-Z0-9_-]{1,16}\z/;
    my $account = eval { $self->{resolver}->resolve_name($username) };
    return _failure('account_unavailable') if ref($account) ne 'HASH'
        || ($account->{name} // '') ne $username;
    my $manager = $self->{instance_manager};
    my $status = eval { $manager->status($account) };
    return _failure('not_configured') if ref($status) eq 'HASH' && $status->{success}
        && ($status->{state} // '') eq 'not_configured';
    return _failure('instance_unavailable') if ref($status) ne 'HASH' || !$status->{success};
    my $preview = eval { $manager->settings_preview($account) };
    return _failure('instance_unavailable') if ref($preview) ne 'HASH';
    return $preview if !$preview->{success};
    return { %{$preview}, username => $username };
}

sub settings_apply {
    my ($self, $username, $revision, $settings) = @_;
    my $action = 'instance.configure';
    return _failure('invalid_request') if !defined($username) || ref($username)
        || $username !~ /\A[a-zA-Z0-9_-]{1,16}\z/
        || !defined($revision) || ref($revision) || $revision !~ /\A[a-f0-9]{64}\z/
        || !_valid_support_config($settings);
    my $account = eval { $self->{resolver}->resolve_name($username) };
    if (ref($account) ne 'HASH' || ($account->{name} // '') ne $username) {
        my $audited = _audit_event($self, 0, $username, $action, 'account_unavailable', 'unavailable');
        return _fleet_failure('account_unavailable', $username, $action, $audited);
    }
    my $manager = $self->{instance_manager};
    my $result = eval { $manager->configure_with_revision($account, $settings, $revision) }
        if defined($manager) && eval { $manager->can('configure_with_revision') };
    my $state = ref($result) eq 'HASH' && defined($result->{state}) && !ref($result->{state})
        && $result->{state} =~ /\A(?:running|stopped|failed)\z/ ? $result->{state} : 'unavailable';
    my $success = ref($result) eq 'HASH' && $result->{success} && $state ne 'unavailable'
        && _valid_support_config($result->{config})
        && !grep { $result->{config}->{$_} ne $settings->{$_} }
            qw(memory_mib maxmemory_policy maxclients timeout);
    my $error = $success ? 'success' : ref($result) eq 'HASH' && defined($result->{error})
        && !ref($result->{error}) && $result->{error} =~ /\A(?:account_unavailable|not_configured|instance_unavailable|operation_in_progress|invalid_request|stale_request|provider_policy_unavailable|provider_policy_denied|configuration_unavailable|configuration_storage_unavailable|configuration_failed|configuration_uncertain)\z/
        ? $result->{error} : 'operation_failed';
    my $audited = _audit_event($self, 0, $username, $action, $error, $state);
    return {
        success => $success ? JSON::PP::true : JSON::PP::false, version => 1,
        action => $action, username => $username,
        audit_logged => $audited ? JSON::PP::true : JSON::PP::false,
        ($success ? (state => $state, config => { %{$result->{config}} }) : (error => $error)),
    };
}

sub auto_provision {
    my ($self, $username) = @_;
    return _fleet_failure('invalid_request', 'invalid', 'auto_provision', 0)
        if !defined($username) || ref($username) || $username !~ /\A[a-zA-Z0-9_-]{1,16}\z/;
    my $account = eval { $self->{resolver}->resolve_name($username) };
    if (ref($account) ne 'HASH' || ($account->{name} // '') ne $username) {
        my $audited = _audit_event($self, 0, $username, 'auto_provision', 'account_unavailable', 'unavailable');
        return _fleet_failure('account_unavailable', $username, 'auto_provision', $audited);
    }
    my $result = eval { $self->{instance_manager}->auto_provision($account) }
        if defined($self->{instance_manager}) && eval { $self->{instance_manager}->can('auto_provision') };
    if (ref($result) ne 'HASH') {
        my $audited = _audit_event($self, 0, $username, 'auto_provision', 'operation_failed', 'unavailable');
        return _fleet_failure('operation_failed', $username, 'auto_provision', $audited);
    }
    my $state = defined($result->{state}) && !ref($result->{state})
        && $result->{state} =~ /\A(?:not_configured|stopped|starting|running|stopping|failed)\z/
        ? $result->{state} : 'unavailable';
    my $outcome = $result->{success} ? 'success'
        : defined($result->{error}) && !ref($result->{error})
            && $result->{error} =~ /\A(?:account_unavailable|provider_policy_denied|provider_policy_unavailable|backend_policy_required|backend_unavailable|backend_auto_(?:unsupported|unknown|missing|incomplete|ambiguous)|storage_unavailable|service_failed|instance_unavailable)\z/
            ? $result->{error} : 'operation_failed';
    my $audited = _audit_event($self, 0, $username, 'auto_provision', $outcome, $state);
    my %response = (
        action => 'auto_provision',
        audit_logged => $audited ? JSON::PP::true : JSON::PP::false,
        outcome => defined($result->{outcome}) && !ref($result->{outcome})
            && $result->{outcome} =~ /\A(?:disabled|already_present|provisioned|failed)\z/
            ? $result->{outcome} : 'failed',
        state => $state,
        success => $result->{success} ? JSON::PP::true : JSON::PP::false,
        username => $username,
        version => 1,
    );
    $response{error} = $outcome if !$result->{success};
    return \%response;
}

sub account_removed {
    my ($self, $username) = @_;
    my $action = 'account.remove.cleanup';
    return _fleet_failure('invalid_request', 'invalid', $action, 0)
        if !defined($username) || ref($username) || $username !~ /\A[a-zA-Z0-9_-]{1,16}\z/;
    my $manager = $self->{instance_manager};
    my $result = eval { $manager->remove_removed_account($username) }
        if defined($manager) && eval { $manager->can('remove_removed_account') };
    if (ref($result) ne 'HASH') {
        my $audited = _audit_event($self, 0, $username, $action, 'operation_failed', 'unavailable');
        return _fleet_failure('operation_failed', $username, $action, $audited);
    }
    my $outcome = defined($result->{outcome}) && !ref($result->{outcome})
        && $result->{outcome} =~ /\A(?:removed|not_managed|already_clean|cleanup_pending)\z/
        ? $result->{outcome} : 'cleanup_pending';
    my $success = $result->{success} && $outcome ne 'cleanup_pending';
    my $audit_result = $success ? 'success'
        : defined($result->{error}) && !ref($result->{error})
            && $result->{error} =~ /\A(?:account_still_present|identity_reused|service_unavailable|operation_in_progress|manifest_unavailable|storage_unavailable)\z/
            ? $result->{error} : 'cleanup_pending';
    my $state = $success && $outcome eq 'not_managed' ? 'not_configured'
        : $success ? 'stopped' : 'unavailable';
    my $audited = _audit_event($self, 0, $username, $action, $audit_result, $state);
    my %response = (
        action => $action,
        audit_logged => $audited ? JSON::PP::true : JSON::PP::false,
        outcome => $outcome,
        success => $success ? JSON::PP::true : JSON::PP::false,
        username => $username,
        version => 1,
    );
    $response{error} = $audit_result if !$success;
    return \%response;
}

sub backup {
    my ($self, $username, $action, $backup_id, $reservation) = @_;
    return _failure('invalid_request') if !defined($username) || ref($username)
        || $username !~ /\A[a-zA-Z0-9_-]{1,16}\z/ || !defined($action) || ref($action)
        || $action !~ /\A(?:backup\.create|backup\.restore)\z/
        || ($action eq 'backup.create' && defined($backup_id))
        || ($action eq 'backup.restore' && (!defined($backup_id) || ref($backup_id)
            || $backup_id !~ /\Asnapshot-[0-9]{10}-[a-f0-9]{8}[.]rdb\z/));

    my $account = eval { $self->{resolver}->resolve_name($username) };
    if (ref($account) ne 'HASH' || $account->{name} ne $username) {
        my $audited = _audit_event($self, 0, $username, $action, 'account_unavailable', 'unavailable');
        return _fleet_failure('account_unavailable', $username, $action, $audited);
    }

    my $manager = $self->{instance_manager};
    my $method = $action eq 'backup.create' ? 'create_backup' : 'restore_backup';
    my $result = eval {
        $action eq 'backup.create'
            ? $manager->$method($account, $reservation)
            : $manager->$method($account, $backup_id, $reservation)
    }
        if defined($manager) && eval { $manager->can($method) };
    if (ref($result) ne 'HASH') {
        my $audited = _audit_event($self, 0, $username, $action, 'operation_failed', 'unavailable');
        return _fleet_failure('operation_failed', $username, $action, $audited);
    }

    if ($result->{success}) {
        my %response = (
            action => $action,
            username => $username,
            success => JSON::PP::true,
            version => 1,
        );
        if ($action eq 'backup.create') {
            my $backup = $result->{backup};
            if (!_valid_backup_entry($backup)) {
                my $audited = _audit_event($self, 0, $username, $action, 'operation_failed', 'unavailable');
                return _fleet_failure('operation_failed', $username, $action, $audited);
            }
            $response{backup} = {
                id => $backup->{id},
                created_at => 0 + $backup->{created_at},
                size_bytes => 0 + $backup->{size_bytes},
            };
        } else {
            if (!defined($result->{backup_id}) || $result->{backup_id} ne $backup_id
                || !_valid_backup_id($result->{safety_backup_id}) || ($result->{state} // '') ne 'running') {
                my $audited = _audit_event($self, 0, $username, $action, 'operation_failed', 'unavailable');
                return _fleet_failure('operation_failed', $username, $action, $audited);
            }
            $response{backup_id} = $backup_id;
            $response{safety_backup_id} = $result->{safety_backup_id};
            $response{state} = 'running';
        }
        my $audited = _audit_event($self, 0, $username, $action, 'success', 'running');
        $response{audit_logged} = $audited ? JSON::PP::true : JSON::PP::false;
        return \%response;
    }

    my $error = defined($result->{error}) && !ref($result->{error})
        && $result->{error} =~ /\A(?:invalid_request|operation_failed|not_configured|not_running|backup_not_found|backup_failed|backup_invalid|backup_validation_unavailable|backup_in_progress|backup_retention_failed|backup_recovery_required|backup_storage_unavailable|restore_validation_unavailable|restore_failed|restore_rollback_failed|rate_limited)\z/
        ? $result->{error} : 'operation_failed';
    my $safety_id = _valid_backup_id($result->{safety_backup_id}) ? $result->{safety_backup_id} : undef;
    my $audited = _audit_event($self, 0, $username, $action, $error, 'unavailable');
    return _fleet_failure($error, $username, $action, $audited, $safety_id);
}

sub backup_batch {
    my ($self, $action, $targets) = @_;
    return _failure('invalid_request') if !defined($action) || ref($action)
        || $action !~ /\A(?:create|restore)\z/ || ref($targets) ne 'ARRAY'
        || @{$targets} < 1 || @{$targets} > $MAX_BACKUP_BATCH_TARGETS;
    my %seen;
    for my $target (@{$targets}) {
        return _failure('invalid_request') if ref($target) ne 'HASH'
            || !defined($target->{username}) || ref($target->{username})
            || $target->{username} !~ /\A[a-zA-Z0-9_-]{1,16}\z/
            || $seen{$target->{username}}++
            || ($action eq 'create' && join(',', sort keys %{$target}) ne 'username')
            || ($action eq 'restore' && (join(',', sort keys %{$target}) ne 'backup_id,username'
                || !_valid_backup_id($target->{backup_id})));
    }
    my $eventAction = 'backup.' . $action;
    my %resolved;
    my @accounts;
    for my $target (@{$targets}) {
        my $username = $target->{username};
        my $account = eval { $self->{resolver}->resolve_name($username) };
        next if ref($account) ne 'HASH' || ($account->{name} // '') ne $username;
        $resolved{$username} = $account;
        push @accounts, $account;
    }
    my $manager = $self->{instance_manager};
    my $reservation = eval { $manager->reserve_backup_batch(\@accounts) }
        if @accounts && defined($manager) && eval { $manager->can('reserve_backup_batch') };
    $reservation = { status => 'unavailable' } if ref($reservation) ne 'HASH';
    my @results;
    for my $target (@{$targets}) {
        my $username = $target->{username};
        if (!$resolved{$username}) {
            my $audited = _audit_event($self, 0, $username, $eventAction, 'account_unavailable', 'unavailable');
            push @results, _fleet_failure('account_unavailable', $username, $eventAction, $audited);
            next;
        }
        if ($reservation->{status} ne 'ok' || !$reservation->{tokens}->{$username}) {
            my $error = $reservation->{status} eq 'rate_limited' || $reservation->{limited}->{$username}
                ? 'rate_limited' : 'backup_storage_unavailable';
            my $audited = _audit_event($self, 0, $username, $eventAction, $error, 'unavailable');
            push @results, _fleet_failure($error, $username, $eventAction, $audited);
            next;
        }
        my $token = $reservation->{tokens}->{$username};
        my $result = eval { $self->backup($username, $eventAction, $target->{backup_id}, $token) };
        eval { $manager->release_backup_reservation($token) };
        if (ref($result) ne 'HASH') {
            my $audited = _audit_event($self, 0, $username, $eventAction, 'operation_failed', 'unavailable');
            $result = _fleet_failure('operation_failed', $username, $eventAction, $audited);
        }
        push @results, $result;
    }
    my $succeeded = scalar grep { $_->{success} } @results;
    return {
        action => $eventAction,
        partial => $succeeded != @results ? JSON::PP::true : JSON::PP::false,
        requested_count => scalar(@results),
        results => \@results,
        succeeded_count => $succeeded,
        success => JSON::PP::true,
        version => 1,
    };
}

# Read-only candidate page for a future asynchronous fleet backup worker.
# Pages are live reads, not an atomic inventory snapshot or backup authorization.
# A worker must durably snapshot targets, then re-resolve and recheck each one.
sub backup_plan_page {
    my ($self, $offset) = @_;
    return _failure('invalid_request') if !defined($offset) || ref($offset)
        || $offset !~ /\A(?:0|[1-9][0-9]{0,4})\z/ || $offset > $MAX_METADATA_ENTRIES;
    return _failure('operation_failed') if !defined($self->{resolver})
        || !eval { $self->{resolver}->can('resolve_account') }
        || !defined($self->{instance_manager})
        || !eval { $self->{instance_manager}->can('backend') };

    my @root_stat = lstat($self->{instance_root});
    return _failure('operation_failed') if !@root_stat || !S_ISDIR($root_stat[2])
        || $root_stat[4] != $self->{expected_owner_uid} || ($root_stat[2] & 0022) != 0;
    my @names;
    if (ref($self->{read_names}) eq 'CODE') {
        @names = eval { $self->{read_names}->($self->{instance_root}) };
        return _failure('operation_failed') if $@;
    } else {
        opendir(my $directory, $self->{instance_root}) or return _failure('operation_failed');
        my $read_error = 0;
        while (1) {
            $! = 0;
            my $name = $self->_next_backup_plan_name($directory);
            if (!defined($name)) {
                $read_error = 0 + $!;
                last;
            }
            next if $name eq '.' || $name eq '..';
            push @names, $name;
            if (@names > $MAX_METADATA_ENTRIES) {
                closedir($directory);
                return _failure('operation_failed');
            }
        }
        my $closed = closedir($directory);
        return _failure('operation_failed') if $read_error || !$closed;
    }
    return _failure('operation_failed') if @names > $MAX_METADATA_ENTRIES;
    my (@candidates, $malformed);
    $malformed = 0;
    my %seen;
    for my $name (@names) {
        return _failure('operation_failed') if !defined($name) || ref($name) || $seen{$name}++;
        if ($name =~ /\A[a-zA-Z0-9_-]{1,16}\z/) {
            push @candidates, $name;
        } elsif ($name ne '.orm-reseller-quota.lock') {
            ++$malformed;
        }
    }
    @candidates = sort @candidates;
    my $total = scalar(@candidates);
    return _failure('invalid_request') if $offset > $total;
    my $next_offset = $offset + $BACKUP_PLAN_PAGE_SIZE;
    $next_offset = $total if $next_offset > $total;
    my (@entries, $unverified);
    $unverified = 0;
    if ($offset < $next_offset) {
        for my $name (@candidates[$offset .. $next_offset - 1]) {
            my @directory_stat = lstat("$self->{instance_root}/$name");
            if (!@directory_stat || !S_ISDIR($directory_stat[2])
                || $directory_stat[4] != $self->{expected_owner_uid}
                || ($directory_stat[2] & 0027) != 0) {
                ++$unverified;
                next;
            }
            my $identity = eval { $self->{lookup_name}->($name) };
            if (ref($identity) ne 'HASH' || !defined($identity->{uid}) || ref($identity->{uid})
                || $identity->{uid} !~ /\A[1-9][0-9]{0,9}\z/
                || $identity->{uid} > 4_294_967_295) {
                ++$unverified;
                next;
            }
            my $account = eval { $self->{resolver}->resolve_account($identity->{uid}) };
            if (ref($account) ne 'HASH' || !defined($account->{name}) || ref($account->{name})
                || $account->{name} ne $name
                || !defined($account->{uid}) || ref($account->{uid})
                || $account->{uid} !~ /\A[1-9][0-9]{0,9}\z/
                || $account->{uid} > 4_294_967_295
                || $account->{uid} != $identity->{uid}
                || !defined($account->{gid}) || ref($account->{gid})
                || $account->{gid} !~ /\A[1-9][0-9]{0,9}\z/
                || $account->{gid} > 4_294_967_295) {
                ++$unverified;
                next;
            }
            my $backend = eval { $self->{instance_manager}->backend($account) };
            my $policy = _package_policy_context($self, $account);
            if (!defined($backend) || ref($backend) || $backend !~ /\A(?:redis|valkey)\z/
                || !defined($policy)) {
                ++$unverified;
                next;
            }
            push @entries, {
                backend => $backend,
                package_backup_retention => $policy->{backup_retention},
                gid => 0 + $account->{gid},
                uid => 0 + $account->{uid},
                username => $name,
            };
        }
    }
    return {
        entries => \@entries,
        has_more => $next_offset < $total ? JSON::PP::true : JSON::PP::false,
        malformed => $malformed,
        next_offset => $next_offset,
        offset => 0 + $offset,
        scanned => $next_offset - $offset,
        success => JSON::PP::true,
        total => $total,
        unverified => $unverified,
        version => 1,
    };
}

sub _next_backup_plan_name {
    my ($self, $directory) = @_;
    return scalar readdir($directory);
}

sub diagnostics {
    my ($self, $username, $command_class) = @_;
    return _fleet_failure('invalid_request', $username, 'diagnostics.read', 0)
        if !defined($command_class) || ref($command_class)
        || $command_class !~ /\A(?:ping|info_server|info_memory|info_clients|info_stats|info_commandstats|slowlog|dbsize)\z/;
    my $action = 'diagnostics.' . $command_class;
    return _fleet_failure('invalid_request', $username, $action, 0)
        if !defined($username) || ref($username) || $username !~ /\A[a-zA-Z0-9_-]{1,16}\z/;

    my $account = eval { $self->{resolver}->resolve_name($username) };
    if (ref($account) ne 'HASH' || $account->{name} ne $username) {
        my $audited = _audit_event($self, 0, $username, $action, 'account_unavailable', 'unavailable');
        return _fleet_failure('account_unavailable', $username, $action, $audited);
    }

    my $result = eval { $self->{instance_manager}->read_diagnostic_command($account, $command_class) }
        if defined($self->{instance_manager}) && eval { $self->{instance_manager}->can('read_diagnostic_command') };
    if (ref($result) ne 'HASH') {
        my $audited = _audit_event($self, 0, $username, $action, 'diagnostics_unavailable', 'unavailable');
        return _fleet_failure('diagnostics_unavailable', $username, $action, $audited);
    }
    if ($result->{success}) {
        if (($result->{state} // '') ne 'running'
            || ($result->{command_class} // '') ne $command_class
            || !_valid_diagnostic_result($command_class, $result->{result})) {
            my $audited = _audit_event($self, 0, $username, $action, 'operation_failed', 'unavailable');
            return _fleet_failure('operation_failed', $username, $action, $audited);
        }
        my $audited = _audit_event($self, 0, $username, $action, 'success', 'running');
        return {
            action => $action,
            audit_logged => $audited ? JSON::PP::true : JSON::PP::false,
            command_class => $command_class,
            result => $result->{result},
            state => 'running',
            success => JSON::PP::true,
            username => $username,
            version => 1,
        };
    }

    my $error = defined($result->{error}) && !ref($result->{error})
        && $result->{error} =~ /\A(?:not_configured|not_running|diagnostics_unavailable|rate_limited)\z/
        ? $result->{error} : 'operation_failed';
    my $audited = _audit_event($self, 0, $username, $action, $error, 'unavailable');
    return _fleet_failure($error, $username, $action, $audited);
}

sub support_export {
    my ($self, $username) = @_;
    my $action = 'diagnostics.export';
    return _fleet_failure('invalid_request', 'invalid', $action, 0)
        if !defined($username) || ref($username) || $username !~ /\A[a-zA-Z0-9_-]{1,16}\z/;

    my $account = eval { $self->{resolver}->resolve_name($username) };
    if (ref($account) ne 'HASH' || ($account->{name} // '') ne $username) {
        my $audited = _audit_event($self, 0, $username, $action, 'account_unavailable', 'unavailable');
        return _fleet_failure('account_unavailable', $username, $action, $audited);
    }
    my $manager = $self->{instance_manager};
    my $status = eval { $manager->status($account) };
    if (ref($status) eq 'HASH' && $status->{success} && ($status->{state} // '') eq 'not_configured') {
        my $audited = _audit_event($self, 0, $username, $action, 'not_configured', 'not_configured');
        return _fleet_failure('not_configured', $username, $action, $audited);
    }
    my $backend = eval { $manager->backend($account) };
    if (!defined($backend) || ref($backend) || $backend !~ /\A(?:redis|valkey)\z/) {
        my $audited = _audit_event($self, 0, $username, $action, 'instance_unavailable', 'unavailable');
        return _fleet_failure('instance_unavailable', $username, $action, $audited);
    }

    my $status_coverage = 'unavailable';
    my ($state, $preset, $configuration) = ('unavailable', undef, undef);
    if (ref($status) eq 'HASH' && $status->{success}
        && defined($status->{state}) && !ref($status->{state})
        && $status->{state} =~ /\A(?:stopped|starting|running|stopping|failed)\z/
        && defined($status->{preset}) && !ref($status->{preset})
        && $status->{preset} =~ /\A(?:wordpress|laravel|magento|session|generic)\z/
        && _valid_support_config($status->{config})) {
        $status_coverage = 'verified';
        $state = $status->{state};
        $preset = $status->{preset};
        $configuration = {
            memory_mib => 0 + $status->{config}->{memory_mib},
            maxmemory_policy => $status->{config}->{maxmemory_policy},
            maxclients => 0 + $status->{config}->{maxclients},
            timeout => 0 + $status->{config}->{timeout},
        };
    }

    my $usage = eval { $manager->fleet_usage($account) };
    my $diagnostics_coverage = $state eq 'running' ? 'unavailable'
        : $state eq 'unavailable' ? 'unavailable' : 'not_running';
    my ($diagnostics, $diagnostics_captured_at) = (undef, undef);
    if ($state eq 'running') {
        my $result = eval { $manager->read_diagnostics($account) };
        if (ref($result) eq 'HASH' && $result->{success}
            && ($result->{state} // '') eq 'running'
            && _valid_diagnostics($result->{diagnostics})
            && $result->{diagnostics}->{backend} eq $backend) {
            my $captured_at = eval { $self->{clock}->() };
            if (defined($captured_at) && !ref($captured_at)
                && $captured_at =~ /\A[1-9][0-9]{0,9}\z/ && $captured_at <= 9_999_999_999) {
                $diagnostics = {
                    (map { $_ => 0 + $result->{diagnostics}->{$_} }
                        qw(blocked_clients commands_per_second connected_clients database_keys
                        evicted_keys expired_keys keyspace_hits keyspace_misses maxclients
                        maxmemory_bytes memory_peak_bytes memory_used_bytes uptime_seconds)),
                    backend => $backend,
                    server_version => $result->{diagnostics}->{server_version},
                };
                $diagnostics_captured_at = 0 + $captured_at;
                $diagnostics_coverage = 'fresh';
            }
        }
    }
    # Only the limits come directly from the current manifest. Check sample
    # age again in case the live probes crossed the freshness boundary.
    my $valid = _valid_fleet_usage($usage);
    if (!$valid || ($usage->{generation} // '') ne 'verified') {
        $usage = {
            client_limit => $valid ? $usage->{client_limit} : undef,
            memory_limit_bytes => $valid ? $usage->{memory_limit_bytes} : undef,
            connected_clients => undef, memory_used_bytes => undef, sampled_at => undef, state => 'unknown',
        };
    } elsif ($usage->{state} eq 'fresh' && defined($diagnostics_captured_at)
        && $diagnostics_captured_at - $usage->{sampled_at} > $SUPPORT_USAGE_FRESH_SECONDS) {
        $usage = { %{$usage}, state => 'stale' };
    }
    my $partial = $status_coverage ne 'verified' || $usage->{state} ne 'fresh'
        || $diagnostics_coverage ne 'fresh';
    my $audited = _audit_event($self, 0, $username, $action, $partial ? 'partial' : 'success', $state);
    return {
        action => $action,
        audit_logged => $audited ? JSON::PP::true : JSON::PP::false,
        backend => $backend,
        configuration => $configuration,
        diagnostics => $diagnostics,
        diagnostics_captured_at => $diagnostics_captured_at,
        diagnostics_coverage => $diagnostics_coverage,
        preset => $preset,
        state => $state,
        status_coverage => $status_coverage,
        success => JSON::PP::true,
        username => $username,
        usage => $usage,
        version => 1,
    };
}

sub execute_command {
    my ($self, $username, $arguments) = @_;
    my $action = 'cli.execute';
    return _fleet_failure('invalid_request', $username, $action, 0)
        if !defined($username) || ref($username) || $username !~ /\A[a-zA-Z0-9_-]{1,16}\z/
        || ref($arguments) ne 'ARRAY' || !@{$arguments} || @{$arguments} > 64;

    my $account = eval { $self->{resolver}->resolve_name($username) };
    if (ref($account) ne 'HASH' || $account->{name} ne $username) {
        my $audited = _audit_event($self, 0, $username, $action, 'account_unavailable', 'unavailable');
        return _fleet_failure('account_unavailable', $username, $action, $audited);
    }

    my $result = eval { $self->{instance_manager}->execute_command($account, $arguments) }
        if defined($self->{instance_manager}) && eval { $self->{instance_manager}->can('execute_command') };
    if (ref($result) eq 'HASH' && $result->{success}) {
        my $encoded = $result->{output_base64};
        my $output = defined($encoded) && !ref($encoded) && length($encoded) <= 87384
            && $encoded =~ /\A(?:[A-Za-z0-9+\/]{4})*(?:[A-Za-z0-9+\/]{2}==|[A-Za-z0-9+\/]{3}=)?\z/
            ? decode_base64($encoded) : undef;
        if (!defined($output) || length($output) > 65536 || encode_base64($output, '') ne $encoded
            || ($result->{state} // '') ne 'running') {
            my $audited = _audit_event($self, 0, $username, $action, 'operation_failed', 'unavailable');
            return _fleet_failure('operation_failed', $username, $action, $audited);
        }
        my $audited = _audit_event($self, 0, $username, $action, 'success', 'running');
        return {
            action => $action,
            audit_logged => $audited ? JSON::PP::true : JSON::PP::false,
            output_base64 => $encoded,
            state => 'running',
            success => JSON::PP::true,
            username => $username,
            version => 1,
        };
    }

    my $error = ref($result) eq 'HASH' && defined($result->{error}) && !ref($result->{error})
        && $result->{error} =~ /\A(?:not_configured|not_running|command_unavailable|rate_limited)\z/
        ? $result->{error} : 'command_unavailable';
    my $audited = _audit_event($self, 0, $username, $action, $error, 'unavailable');
    return _fleet_failure($error, $username, $action, $audited);
}

sub maintenance_start {
    my ($self) = @_;
    my $now = eval { $self->{maintenance_clock}->() };
    return _failure('operation_failed') if !defined($now) || ref($now)
        || $now !~ /\A[0-9]+(?:[.][0-9]+)?\z/ || $now > 9_999_999_999;
    my $job = $self->{maintenance_job};
    if (ref($job) eq 'HASH' && !$job->{finished} && $now <= $job->{expires_at}) {
        if (!$self->_maintenance_inventory_unchanged($job)) {
            $self->{maintenance_job} = undef;
            return _failure('inventory_changed');
        }
        # A lost first response can be retried without advancing the private
        # cursor. Once another page was requested, Start begins a fresh scan
        # below instead of silently omitting those earlier rows.
        return $job->{last_response}
            if defined($job->{last_response}) && $job->{last_before} == 0;
    }
    my ($names, $invalid, $fingerprint) = $self->_maintenance_inventory();
    return _failure('inventory_unavailable') if ref($names) ne 'ARRAY';
    my $id = ref($self->{maintenance_id}) eq 'CODE'
        ? eval { $self->{maintenance_id}->() } : _maintenance_random_id();
    return _failure('operation_failed') if !defined($id) || ref($id)
        || $id !~ /\A[a-f0-9]{32}\z/;
    my $audited = _audit_event($self, 0, 'global', 'maintenance.scan', 'started', 'unavailable');
    return _failure('audit_unavailable') if !$audited;
    my %counts = map { $_ => 0 } qw(identity_unavailable manifest_unavailable
        service_unavailable service_failed service_stopped service_transitioning
        metrics_stale metrics_unavailable service_running scan_unavailable);
    $counts{identity_unavailable} = $invalid;
    $self->{maintenance_job} = {
        id => $id, names => $names, fingerprint => $fingerprint,
        index => 0, processed => $invalid, total => @{$names} + $invalid,
        counts => \%counts, expires_at => $now + $MAINTENANCE_JOB_LIFETIME_SECONDS,
        finished => 0,
    };
    return $self->_maintenance_step();
}

sub maintenance_next {
    my ($self, $id, $after_scanned) = @_;
    return _failure('invalid_request') if !defined($id) || ref($id)
        || $id !~ /\A[a-f0-9]{32}\z/
        || !defined($after_scanned) || ref($after_scanned)
        || $after_scanned !~ /\A(?:0|[1-9][0-9]{0,4})\z/
        || $after_scanned > $MAX_METADATA_ENTRIES;
    my $job = $self->{maintenance_job};
    return _failure('job_unavailable') if ref($job) ne 'HASH' || $job->{id} ne $id;
    my $now = eval { $self->{maintenance_clock}->() };
    if (!defined($now) || ref($now) || $now !~ /\A[0-9]+(?:[.][0-9]+)?\z/
        || $now > $job->{expires_at}) {
        $self->{maintenance_job} = undef;
        return _failure('job_expired');
    }
    if (!$self->_maintenance_inventory_unchanged($job)) {
        $self->{maintenance_job} = undef;
        return _failure('inventory_changed');
    }
    my $last = $job->{last_response};
    return _failure('job_unavailable') if ref($last) ne 'HASH';
    # The first page is retried with Start. Only a prior Next has a cursor
    # that can replay the last page.
    return $last if $job->{last_before} > 0
        && $after_scanned == $job->{last_before};
    return _failure('invalid_request') if $after_scanned != $last->{scanned};
    return _failure('job_unavailable') if !$last->{remaining};
    return $self->_maintenance_step();
}

sub maintenance_cancel {
    my ($self, $id) = @_;
    return _failure('invalid_request') if !defined($id) || ref($id)
        || $id !~ /\A[a-f0-9]{32}\z/;
    my $job = $self->{maintenance_job};
    return _failure('job_unavailable') if ref($job) ne 'HASH' || $job->{id} ne $id;
    my $audited = _audit_event($self, 0, 'global', 'maintenance.scan', 'cancelled', 'unavailable');
    return _failure('audit_unavailable') if !$audited;
    $self->{maintenance_job} = undef;
    return { success => JSON::PP::true, version => 1, cancelled => JSON::PP::true };
}

sub _maintenance_inventory {
    my ($self) = @_;
    my @root = Time::HiRes::lstat($self->{instance_root});
    return (undef, 0, undef) if !@root || !S_ISDIR($root[2])
        || $root[4] != $self->{expected_owner_uid} || ($root[2] & 0022) != 0;
    my @names;
    if (ref($self->{read_names}) eq 'CODE') {
        @names = eval { $self->{read_names}->($self->{instance_root}) };
        return (undef, 0, undef) if $@;
    } else {
        opendir(my $directory, $self->{instance_root}) or return (undef, 0, undef);
        while (my $name = readdir($directory)) {
            next if $name eq '.' || $name eq '..';
            push @names, $name;
            if (@names > $MAX_METADATA_ENTRIES) {
                closedir($directory);
                return (undef, 0, undef);
            }
        }
        closedir($directory) or return (undef, 0, undef);
    }
    return (undef, 0, undef) if @names > $MAX_METADATA_ENTRIES;
    my (@valid, $invalid, %seen);
    $invalid = 0;
    for my $name (@names) {
        next if defined($name) && !ref($name) && $name eq '.orm-reseller-quota.lock';
        if (!defined($name) || ref($name) || $name !~ /\A[a-zA-Z0-9_-]{1,16}\z/) {
            ++$invalid;
            next;
        }
        return (undef, 0, undef) if $seen{$name}++;
        push @valid, $name;
    }
    @valid = sort @valid;
    return (\@valid, $invalid, [@root[0, 1, 3, 7, 9, 10]]);
}

sub _maintenance_random_id {
    open(my $random, '<:raw', '/dev/urandom') or return undef;
    my $read = read($random, my $bytes, 16);
    my $closed = close($random);
    return defined($read) && $read == 16 && $closed ? unpack('H*', $bytes) : undef;
}

sub _maintenance_unknown_row {
    my ($name, $finding) = @_;
    return { username => $name, backend => 'unknown', state => 'unavailable',
        metrics_coverage => 'unknown', finding => $finding };
}

sub _valid_maintenance_row {
    my ($row, $name) = @_;
    return 0 if ref($row) ne 'HASH'
        || join(',', sort keys %{$row}) ne 'backend,finding,metrics_coverage,state,username';
    for my $field (qw(username backend state metrics_coverage finding)) {
        return 0 if !defined($row->{$field}) || ref($row->{$field});
    }
    return 0 if $row->{username} ne $name || $row->{backend} !~ /\A(?:redis|valkey|unknown)\z/
        || $row->{state} !~ /\A(?:running|stopped|starting|stopping|failed|unavailable)\z/
        || $row->{metrics_coverage} !~ /\A(?:fresh|stale|unknown)\z/;
    my $finding = $row->{finding};
    return 0 if !defined($finding) || ref($finding)
        || $finding !~ /\A(?:manifest_unavailable|service_unavailable|service_failed|service_stopped|service_transitioning|metrics_stale|metrics_unavailable|service_running)\z/;
    return $row->{backend} eq 'unknown' && $row->{state} eq 'unavailable'
        && $row->{metrics_coverage} eq 'unknown' if $finding eq 'manifest_unavailable';
    return 0 if $row->{backend} eq 'unknown';
    return $row->{state} eq 'unavailable' && $row->{metrics_coverage} eq 'unknown'
        if $finding eq 'service_unavailable';
    return $row->{state} eq 'failed' && $row->{metrics_coverage} eq 'unknown'
        if $finding eq 'service_failed';
    return $row->{state} eq 'stopped' && $row->{metrics_coverage} eq 'unknown'
        if $finding eq 'service_stopped';
    return ($row->{state} eq 'starting' || $row->{state} eq 'stopping')
        && $row->{metrics_coverage} eq 'unknown' if $finding eq 'service_transitioning';
    return $row->{state} eq 'running' && $row->{metrics_coverage} eq 'stale'
        if $finding eq 'metrics_stale';
    return $row->{state} eq 'running' && $row->{metrics_coverage} eq 'unknown'
        if $finding eq 'metrics_unavailable';
    return $row->{state} eq 'running' && $row->{metrics_coverage} eq 'fresh'
        if $finding eq 'service_running';
    return 1;
}

sub _maintenance_step {
    my ($self) = @_;
    my $job = $self->{maintenance_job};
    return _failure('job_unavailable') if ref($job) ne 'HASH';
    if (!$self->_maintenance_inventory_unchanged($job)) {
        $self->{maintenance_job} = undef;
        return _failure('inventory_changed');
    }
    my $before_scanned = defined($job->{last_response}) ? $job->{processed} : 0;
    my $deadline = Time::HiRes::time() + $MAINTENANCE_WORK_BUDGET_SECONDS;
    my (@selected, @accounts, %unknown);
    while ($job->{index} < @{$job->{names}} && @selected < $MAINTENANCE_PAGE_SIZE) {
        last if @selected && Time::HiRes::time() >= $deadline;
        my $name = $job->{names}->[$job->{index}++];
        push @selected, $name;
        my @directory = lstat("$self->{instance_root}/$name");
        if (!@directory || !S_ISDIR($directory[2])
            || $directory[4] != $self->{expected_owner_uid} || ($directory[2] & 0027) != 0) {
            $unknown{$name} = _maintenance_unknown_row($name, 'identity_unavailable');
            next;
        }
        my $identity = eval { $self->{lookup_name}->($name) };
        if (ref($identity) ne 'HASH' || !defined($identity->{uid}) || ref($identity->{uid})
            || $identity->{uid} !~ /\A[1-9][0-9]*\z/) {
            $unknown{$name} = _maintenance_unknown_row($name, 'identity_unavailable');
            next;
        }
        my $account = eval { $self->{resolver}->resolve_account($identity->{uid}) };
        if (ref($account) ne 'HASH' || ($account->{name} // '') ne $name
            || ($account->{uid} // -1) != $identity->{uid}) {
            $unknown{$name} = _maintenance_unknown_row($name, 'identity_unavailable');
            next;
        }
        push @accounts, $account;
    }
    my $manager = $self->{instance_manager};
    my $managed = @accounts && defined($manager) && eval { $manager->can('maintenance_rows') }
        ? eval { $manager->maintenance_rows(\@accounts) } : [];
    my %managed;
    if (ref($managed) eq 'ARRAY' && @{$managed} == @accounts) {
        for my $i (0 .. $#accounts) {
            my $name = $accounts[$i]->{name};
            $managed{$name} = _valid_maintenance_row($managed->[$i], $name)
                ? $managed->[$i] : _maintenance_unknown_row($name, 'scan_unavailable');
        }
    } else {
        $managed{$_->{name}} = _maintenance_unknown_row($_->{name}, 'scan_unavailable') for @accounts;
    }
    my @rows;
    for my $name (@selected) {
        my $row = $unknown{$name} // $managed{$name}
            // _maintenance_unknown_row($name, 'scan_unavailable');
        # Never disclose a candidate name whose cPanel identity could not be verified.
        push @rows, $row if $row->{finding} ne 'identity_unavailable';
        ++$job->{counts}->{$row->{finding}};
        ++$job->{processed};
    }
    my $remaining = $job->{total} - $job->{processed};
    my $incomplete = grep { $job->{counts}->{$_} }
        qw(identity_unavailable manifest_unavailable service_unavailable
            metrics_stale metrics_unavailable scan_unavailable);
    my $coverage = $remaining > 0 || $incomplete ? 'partial' : 'complete';
    if (!$remaining && !$job->{finished}) {
        my $audited = _audit_event($self, 0, 'global', 'maintenance.scan', $coverage, 'unavailable');
        if (!$audited) {
            # A failed final-page audit must not leave an advanced cursor whose
            # unreturned rows could be skipped by the next request.
            $self->{maintenance_job} = undef;
            return _failure('audit_unavailable');
        }
        $job->{finished} = 1;
    }
    my $response = {
        success => JSON::PP::true, version => 1, job_id => $job->{id},
        coverage => $coverage, scanned => $job->{processed}, total => $job->{total},
        remaining => $remaining, counts => { %{$job->{counts}} }, entries => \@rows,
        audit_logged => JSON::PP::true,
    };
    $job->{last_before} = $before_scanned;
    $job->{last_response} = $response;
    return $response;
}

sub _maintenance_inventory_unchanged {
    my ($self, $job) = @_;
    my @root = Time::HiRes::lstat($self->{instance_root});
    return @root && S_ISDIR($root[2])
        && $root[4] == $self->{expected_owner_uid} && ($root[2] & 0022) == 0
        && join(',', @root[0, 1, 3, 7, 9, 10]) eq join(',', @{$job->{fingerprint}});
}

sub recovery_scan {
    my ($self, $username) = @_;
    my $action = 'recovery.scan';
    return _fleet_failure('invalid_request', $username, $action, 0)
        if !defined($username) || ref($username) || $username !~ /\A[a-zA-Z0-9_-]{1,16}\z/;

    my $account = eval { $self->{resolver}->resolve_name($username) };
    if (ref($account) ne 'HASH' || $account->{name} ne $username) {
        my $audited = _audit_event($self, 0, $username, $action, 'account_unavailable', 'unavailable');
        return _fleet_failure('account_unavailable', $username, $action, $audited);
    }

    my $config_scan = eval { $self->{instance_manager}->recovery_config_scan($account) }
        if defined($self->{instance_manager}) && eval { $self->{instance_manager}->can('recovery_config_scan') };
    if (ref($config_scan) eq 'HASH' && $config_scan->{success}
        && ($config_scan->{finding} // '') =~ /\A(?:config_drift|config_missing|config_malformed)\z/
        && defined($config_scan->{state}) && $config_scan->{state} =~ /\A(?:running|starting|stopping|stopped|failed)\z/) {
        my $repair = $config_scan->{repair};
        my $expected_repair = $config_scan->{finding} eq 'config_drift' ? 'config_rebuild' : 'config_reset';
        $repair = undef if !defined($repair) || ref($repair) || $repair ne $expected_repair;
        $repair = undef if $config_scan->{state} ne 'stopped' && $config_scan->{state} ne 'failed';
        my $audited = _audit_event($self, 0, $username, $action, 'success', $config_scan->{state});
        return _recovery_scan_response($username, $config_scan->{finding}, $repair, $config_scan->{state}, $audited);
    }

    my $ownership_scan = eval { $self->{instance_manager}->recovery_ownership_scan($account) }
        if defined($self->{instance_manager}) && eval { $self->{instance_manager}->can('recovery_ownership_scan') };
    if (ref($ownership_scan) eq 'HASH' && $ownership_scan->{success}
        && ($ownership_scan->{finding} // '') eq 'data_directory_ownership'
        && defined($ownership_scan->{state})
        && $ownership_scan->{state} =~ /\A(?:running|starting|stopping|stopped|failed)\z/) {
        my $repair = $ownership_scan->{repair};
        $repair = undef if !defined($repair) || ref($repair) || $repair ne 'ownership_fix';
        $repair = undef if $ownership_scan->{state} ne 'stopped' && $ownership_scan->{state} ne 'failed';
        my $audited = _audit_event($self, 0, $username, $action, 'success', $ownership_scan->{state});
        return _recovery_scan_response(
            $username, $ownership_scan->{finding}, $repair, $ownership_scan->{state}, $audited
        );
    }

    my $status = eval { $self->{instance_manager}->status($account) }
        if defined($self->{instance_manager}) && eval { $self->{instance_manager}->can('status') };
    if (ref($status) ne 'HASH' || !$status->{success}) {
        my $audited = _audit_event($self, 0, $username, $action, 'instance_unavailable', 'unavailable');
        return _fleet_failure('instance_unavailable', $username, $action, $audited);
    }

    my $state = $status->{state};
    if (!defined($state) || ref($state)
        || $state !~ /\A(?:not_configured|stopped|starting|running|stopping|failed)\z/) {
        my $audited = _audit_event($self, 0, $username, $action, 'instance_unavailable', 'unavailable');
        return _fleet_failure('instance_unavailable', $username, $action, $audited);
    }
    if ($state eq 'not_configured') {
        my $audited = _audit_event($self, 0, $username, $action, 'success', 'unavailable');
        return _recovery_scan_response($username, 'not_configured', undef, 'not_configured', $audited);
    }
    if ($state eq 'stopped' || $state eq 'failed') {
        my $finding = $state eq 'stopped' ? 'service_stopped' : 'service_failed';
        my $audited = _audit_event($self, 0, $username, $action, 'success', $state);
        return _recovery_scan_response($username, $finding, 'start', $state, $audited);
    }
    if ($state eq 'starting' || $state eq 'stopping') {
        my $audited = _audit_event($self, 0, $username, $action, 'success', $state);
        return _recovery_scan_response($username, 'service_transitioning', undef, $state, $audited);
    }
    if ($state ne 'running') {
        my $audited = _audit_event($self, 0, $username, $action, 'instance_unavailable', 'unavailable');
        return _fleet_failure('instance_unavailable', $username, $action, $audited);
    }

    my $probe = eval { $self->{instance_manager}->recovery_health_check($account) }
        if defined($self->{instance_manager}) && eval { $self->{instance_manager}->can('recovery_health_check') };
    my $healthy = ref($probe) eq 'HASH' && $probe->{success};
    my $finding = $healthy ? 'service_healthy' : 'health_probe_failed';
    my $audited = _audit_event($self, 0, $username, $action,
        $healthy ? 'success' : 'health_probe_failed', 'running');
    return _recovery_scan_response($username, $finding, undef, 'running', $audited);
}

sub recovery_repair {
    my ($self, $username, $repair) = @_;
    my $action = defined($repair) && !ref($repair) && $repair eq 'config_rebuild'
        ? 'recovery.config_rebuild' : defined($repair) && !ref($repair) && $repair eq 'config_reset'
            ? 'recovery.config_reset' : defined($repair) && !ref($repair) && $repair eq 'ownership_fix'
                ? 'recovery.ownership_fix' : 'recovery.start';
    return _fleet_failure('invalid_request', $username, $action, 0)
        if !defined($username) || ref($username) || $username !~ /\A[a-zA-Z0-9_-]{1,16}\z/
        || !defined($repair) || ref($repair) || $repair !~ /\A(?:start|config_rebuild|config_reset|ownership_fix)\z/;

    my $scan = $self->recovery_scan($username);
    if (ref($scan) ne 'HASH' || !$scan->{success}) {
        my $audited = _audit_event($self, 0, $username, $action, 'scan_failed', 'unavailable');
        return _fleet_failure('instance_unavailable', $username, $action, $audited);
    }
    if (($scan->{repair} // '') ne $repair) {
        my $audited = _audit_event($self, 0, $username, $action, 'repair_not_applicable', $scan->{state});
        return _fleet_failure('repair_not_applicable', $username, $action, $audited);
    }

    my $account = eval { $self->{resolver}->resolve_name($username) };
    if (ref($account) ne 'HASH' || $account->{name} ne $username) {
        my $audited = _audit_event($self, 0, $username, $action, 'account_unavailable', 'unavailable');
        return _fleet_failure('account_unavailable', $username, $action, $audited);
    }
    my $result = eval {
        $repair eq 'start' ? $self->{instance_manager}->recovery_start_if_stopped($account)
            : $repair eq 'config_reset' ? $self->{instance_manager}->recovery_reset_config($account)
            : $repair eq 'ownership_fix' ? $self->{instance_manager}->recovery_fix_ownership($account)
            : $self->{instance_manager}->recovery_rebuild_config($account)
    } if defined($self->{instance_manager}) && eval {
        $self->{instance_manager}->can($repair eq 'start' ? 'recovery_start_if_stopped'
            : $repair eq 'config_reset' ? 'recovery_reset_config'
            : $repair eq 'ownership_fix' ? 'recovery_fix_ownership' : 'recovery_rebuild_config')
    };
    my $state_valid = ref($result) eq 'HASH' && defined($result->{state})
        && ($repair eq 'start' ? $result->{state} =~ /\A(?:starting|running)\z/ : $result->{state} =~ /\A(?:stopped|failed)\z/);
    if (ref($result) eq 'HASH' && $result->{success} && $state_valid) {
        if ($repair eq 'config_reset' && (!JSON::PP::is_bool($result->{auth_configured})
            || !$result->{auth_configured} || !defined($result->{secret}) || ref($result->{secret})
            || $result->{secret} !~ /\A[A-Za-z0-9_-]{43}\z/)) {
            my $audited = _audit_event($self, 0, $username, $action, 'operation_failed', 'unavailable');
            return _fleet_failure('operation_failed', $username, $action, $audited);
        }
        my $audited = _audit_event($self, 0, $username, $action, 'success', $result->{state});
        my $response = {
            action => $action,
            audit_logged => $audited ? JSON::PP::true : JSON::PP::false,
            state => $result->{state},
            success => JSON::PP::true,
            username => $username,
            version => 1,
        };
        if ($repair eq 'config_reset') {
            $response->{auth_configured} = JSON::PP::true;
            $response->{secret} = $result->{secret};
        }
        return $response;
    }
    my %allowed_errors = map { $_ => 1 } qw(
        auth_generation_failed configuration_storage_unavailable instance_unavailable not_configured operation_in_progress repair_not_applicable service_failed
    );
    my $error = ref($result) eq 'HASH' && defined($result->{error}) && $allowed_errors{$result->{error}}
        ? $result->{error} : 'instance_unavailable';
    my $audited = _audit_event($self, 0, $username, $action, $error, 'unavailable');
    return _fleet_failure($error, $username, $action, $audited);
}

sub _recovery_scan_response {
    my ($username, $finding, $repair, $state, $audited) = @_;
    my $response = {
        action => 'recovery.scan',
        audit_logged => $audited ? JSON::PP::true : JSON::PP::false,
        finding => $finding,
        state => $state,
        success => JSON::PP::true,
        username => $username,
        version => 1,
    };
    $response->{repair} = $repair if defined($repair);
    return $response;
}

sub rotate_auth {
    my ($self, $username) = @_;
    my $action = 'auth.rotate';
    return _fleet_failure('invalid_request', $username, $action, 0)
        if !defined($username) || ref($username) || $username !~ /\A[a-zA-Z0-9_-]{1,16}\z/;
    my $account = eval { $self->{resolver}->resolve_name($username) };
    if (ref($account) ne 'HASH' || ($account->{name} // '') ne $username) {
        my $audited = _audit_event($self, 0, $username, $action, 'account_unavailable', 'unavailable');
        return _fleet_failure('account_unavailable', $username, $action, $audited);
    }
    my $manager = $self->{instance_manager};
    my $result = eval { $manager->rotate_auth($account, 0) }
        if defined($manager) && eval { $manager->can('rotate_auth') };
    if (ref($result) eq 'HASH' && $result->{success}
        && JSON::PP::is_bool($result->{auth_configured}) && $result->{auth_configured}
        && defined($result->{secret}) && !ref($result->{secret})
        && $result->{secret} =~ /\A[A-Za-z0-9_-]{43}\z/) {
        my $audited = _audit_event($self, 0, $username, $action, 'success', 'running');
        return {
            action => $action,
            audit_logged => $audited ? JSON::PP::true : JSON::PP::false,
            auth_configured => JSON::PP::true,
            secret => $result->{secret},
            state => 'running',
            success => JSON::PP::true,
            username => $username,
            version => 1,
        };
    }
    my %allowed_errors = map { $_ => 1 } qw(
        auth_generation_failed auth_recovery_required auth_rotation_failed configuration_storage_unavailable
        configuration_unavailable instance_unavailable not_configured not_running operation_in_progress
    );
    my $error = ref($result) eq 'HASH' && defined($result->{error}) && $allowed_errors{$result->{error}}
        ? $result->{error} : 'operation_failed';
    my $audited = _audit_event($self, 0, $username, $action, $error, 'unavailable');
    return _fleet_failure($error, $username, $action, $audited);
}

sub migrate {
    my ($self, $username, $target_backend, $writes_quiesced) = @_;
    my $action = 'migration.to-valkey';
    return _fleet_failure('invalid_request', $username, $action, 0)
        if !defined($username) || ref($username) || $username !~ /\A[a-zA-Z0-9_-]{1,16}\z/
        || !defined($target_backend) || ref($target_backend) || $target_backend ne 'valkey'
        || !defined($writes_quiesced) || ref($writes_quiesced) || !$writes_quiesced;

    my $account = eval { $self->{resolver}->resolve_name($username) };
    if (ref($account) ne 'HASH' || $account->{name} ne $username) {
        my $audited = _audit_event($self, 0, $username, $action, 'account_unavailable', 'unavailable');
        return _fleet_failure('account_unavailable', $username, $action, $audited);
    }

    my $manager = $self->{instance_manager};
    my $result = eval { $manager->migrate_to_valkey($account) }
        if defined($manager) && eval { $manager->can('migrate_to_valkey') };
    if (ref($result) ne 'HASH') {
        my $audited = _audit_event($self, 0, $username, $action, 'operation_failed', 'unavailable');
        return _fleet_failure('operation_failed', $username, $action, $audited);
    }

    if ($result->{success}) {
        my $backup_id = _valid_backup_id($result->{backup_id}) ? $result->{backup_id} : undef;
        if (!defined($backup_id) || ($result->{source_backend} // '') ne 'redis'
            || ($result->{target_backend} // '') ne 'valkey' || ($result->{state} // '') ne 'running') {
            my $audited = _audit_event($self, 0, $username, $action, 'operation_failed', 'unavailable');
            return _fleet_failure('operation_failed', $username, $action, $audited);
        }
        my $audited = _audit_event($self, 0, $username, $action, 'success', 'running');
        return {
            action => $action,
            audit_logged => $audited ? JSON::PP::true : JSON::PP::false,
            safety_backup_id => $backup_id,
            source_backend => 'redis',
            state => 'running',
            success => JSON::PP::true,
            target_backend => 'valkey',
            username => $username,
            version => 1,
        };
    }

    my %allowed_errors = map { $_ => 1 } qw(
        account_unavailable backend_unavailable backup_storage_unavailable backup_recovery_required invalid_request
        migration_failed migration_pause_failed migration_recovery_required migration_rollback_failed
        migration_state_unavailable migration_timeout migration_unsupported migration_validation_failed
        migration_validation_unavailable migration_snapshot_failed not_configured not_running
        operation_in_progress rate_limited
    );
    my $error = defined($result->{error}) && !ref($result->{error}) && $allowed_errors{$result->{error}}
        ? $result->{error} : 'operation_failed';
    my $safety_id = _valid_backup_id($result->{safety_backup_id}) ? $result->{safety_backup_id} : undef;
    my $audited = _audit_event($self, 0, $username, $action, $error, 'unavailable');
    return _fleet_failure($error, $username, $action, $audited, $safety_id);
}

sub migration_preflight {
    my ($self, $username) = @_;
    my $action = 'migration.preflight';
    return _fleet_failure('invalid_request', $username, $action, 0)
        if !defined($username) || ref($username) || $username !~ /\A[a-zA-Z0-9_-]{1,16}\z/;

    my $account = eval { $self->{resolver}->resolve_name($username) };
    if (ref($account) ne 'HASH' || ($account->{name} // '') ne $username) {
        my $audited = _audit_event($self, 0, $username, $action, 'account_unavailable', 'unavailable');
        return _fleet_failure('account_unavailable', $username, $action, $audited);
    }

    my $result = eval { $self->{instance_manager}->migration_preflight($account) }
        if defined($self->{instance_manager}) && eval { $self->{instance_manager}->can('migration_preflight') };
    my %readiness_values = map { $_ => 1 } qw(ready blocked unknown);
    my %reason_values = map { $_ => 1 } qw(
        checks_passed not_configured source_backend_unsupported target_unavailable service_not_running
        source_state_unavailable source_version_unsupported target_version_unavailable
        target_version_unsupported keyspace_unavailable
    );
    if (ref($result) ne 'HASH' || !defined($result->{readiness}) || ref($result->{readiness})
        || !defined($result->{reason}) || ref($result->{reason})
        || !$readiness_values{$result->{readiness}} || !$reason_values{$result->{reason}}) {
        my $audited = _audit_event($self, 0, $username, $action, 'operation_failed', 'unavailable');
        return _fleet_failure('operation_failed', $username, $action, $audited);
    }

    my %response = (
        action => $action,
        audit_logged => JSON::PP::false,
        readiness => $result->{readiness},
        reason => $result->{reason},
        source_version => undef,
        target_version => undef,
        success => JSON::PP::true,
        username => $username,
        version => 1,
    );
    for my $field (qw(source_version target_version)) {
        next if !defined($result->{$field});
        if (ref($result->{$field}) || $result->{$field} !~ /\A[0-9]+\.[0-9]+\.[0-9]+\z/) {
            my $audited = _audit_event($self, 0, $username, $action, 'operation_failed', 'unavailable');
            return _fleet_failure('operation_failed', $username, $action, $audited);
        }
        $response{$field} = $result->{$field};
    }
    if ($response{readiness} eq 'ready'
        && ($response{reason} ne 'checks_passed' || !defined($response{source_version})
            || !defined($response{target_version}))) {
        my $audited = _audit_event($self, 0, $username, $action, 'operation_failed', 'unavailable');
        return _fleet_failure('operation_failed', $username, $action, $audited);
    }

    my $outcome = $response{readiness} eq 'ready' ? 'success' : $response{reason};
    my $audited = _audit_event($self, 0, $username, $action, $outcome,
        $response{readiness} eq 'ready' ? 'running' : 'unavailable');
    $response{audit_logged} = $audited ? JSON::PP::true : JSON::PP::false;
    return \%response;
}

sub page {
    my ($self, $offset) = @_;
    return _failure('invalid_request') if !defined($offset) || ref($offset)
        || $offset !~ /\A(?:0|[1-9][0-9]{0,5})\z/;
    return _failure('operation_failed') if !eval { $self->{instance_manager}->can('backups') };
    my ($accounts, $scanError) = $self->_verified_accounts();
    return _failure($scanError) if defined($scanError);
    return $self->_page_verified($accounts, $offset, undef);
}

# Search scans at most four verified name matches per request. A state filter
# retains unverifiable entries so an unavailable status is never hidden.
sub search_page {
    my ($self, $offset, $query, $state) = @_;
    return _failure('invalid_request') if !defined($offset) || ref($offset)
        || $offset !~ /\A(?:0|[1-9][0-9]{0,4})\z/ || $offset > 10000
        || !defined($query) || ref($query) || $query !~ /\A[a-zA-Z0-9_-]{0,16}\z/
        || !defined($state) || ref($state) || $state !~ /\A(?:all|running|starting|stopping|stopped|failed|unhealthy)\z/;
    return _failure('operation_failed') if !eval { $self->{instance_manager}->can('backups') };
    my ($accounts, $scanError, $unverified) = $self->_verified_accounts();
    return _failure($scanError) if defined($scanError);
    my @matched = grep { index(lc($_->{username}), lc($query)) >= 0 } @{$accounts};
    return $self->_page_verified(\@matched, $offset, $state, $unverified);
}

sub _page_verified {
    my ($self, $accounts, $offset, $state_filter, $unverified) = @_;
    my @accounts = @{$accounts};
    my $total = scalar @accounts;
    return _failure('invalid_request') if $offset > $total;
    my $end = $offset + $PAGE_SIZE;
    $end = $total if $end > $total;
    my @page;
    if ($offset < $end) {
        for my $candidate (@accounts[$offset .. $end - 1]) {
            my $status = eval { $self->{instance_manager}->status($candidate->{account}) };
            my $state = ref($status) eq 'HASH' && $status->{success}
                ? $status->{state} : 'unhealthy';
            $state = 'unhealthy' if !defined($state)
                || $state !~ /\A(?:stopped|starting|running|stopping|failed)\z/;
            next if defined($state_filter) && $state_filter ne 'all' && $state ne $state_filter
                && $state ne 'unhealthy';
            my $backend = eval { $self->{instance_manager}->backend($candidate->{account}) };
            $backend = 'unknown' if !defined($backend) || ref($backend) || $backend !~ /\A(?:redis|valkey)\z/;
            my $backup_response = eval { $self->{instance_manager}->backups($candidate->{account}) };
            my @backups;
            my $backups_available = 0;
            if (ref($backup_response) eq 'HASH' && $backup_response->{success}
                && ref($backup_response->{backups}) eq 'ARRAY'
                && @{$backup_response->{backups}} <= $MAX_BACKUPS_PER_ACCOUNT) {
                $backups_available = 1;
                for my $backup (@{$backup_response->{backups}}) {
                    if (!_valid_backup_entry($backup)) {
                        $backups_available = 0;
                        @backups = ();
                        last;
                    }
                    push @backups, {
                        id => $backup->{id},
                        created_at => 0 + $backup->{created_at},
                        size_bytes => 0 + $backup->{size_bytes},
                    };
                }
            } else {
                $backups_available = 0;
            }
            my $usage = {
                connected_clients => undef,
                client_limit => undef,
                memory_limit_bytes => undef,
                memory_used_bytes => undef,
                sampled_at => undef,
                state => 'unknown',
            };
            if (eval { $self->{instance_manager}->can('fleet_usage') }) {
                my $candidate_usage = eval { $self->{instance_manager}->fleet_usage($candidate->{account}) };
                $usage = $candidate_usage if _valid_fleet_usage($candidate_usage);
            }
            push @page, {
                backups => \@backups,
                backups_available => $backups_available ? JSON::PP::true : JSON::PP::false,
                backend => $backend,
                package_policy => _package_policy_context($self, $candidate->{account}),
                username => $candidate->{username},
                state => $state,
                usage => $usage,
            };
        }
    }
    my $response = {
        entries => \@page,
        offset => 0 + $offset,
        success => JSON::PP::true,
        total => $total,
        version => 1,
    };
    if (defined($state_filter)) {
        $response->{scanned} = $end - $offset;
        $response->{unverified} = 0 + $unverified;
    }
    return $response;
}

sub _package_policy_context {
    my ($self, $account) = @_;
    my $policy_store = $self->{provider_policy};
    return undef if !defined($policy_store) || !eval { $policy_store->can('effective_for') };
    my $effective = eval { $policy_store->effective_for($account) };
    return undef if ref($effective) ne 'HASH'
        || !defined($effective->{package_name}) || ref($effective->{package_name})
        || $effective->{package_name} !~ /\A[a-zA-Z0-9_.-]{1,64}\z/
        || !defined($effective->{package_source}) || ref($effective->{package_source})
        || $effective->{package_source} !~ /\A(?:default|package)\z/
        || !JSON::PP::is_bool($effective->{enabled})
        || !_is_integer($effective->{max_memory_mib}) || $effective->{max_memory_mib} < 8
        || $effective->{max_memory_mib} > 64
        || !_is_integer($effective->{max_clients}) || $effective->{max_clients} < 10
        || $effective->{max_clients} > 100
        || !_is_integer($effective->{max_databases}) || $effective->{max_databases} < 1
        || $effective->{max_databases} > 16
        || !_is_integer($effective->{backup_retention}) || $effective->{backup_retention} < 2
        || $effective->{backup_retention} > 3;
    return {
        backup_retention => 0 + $effective->{backup_retention},
        enabled => $effective->{enabled},
        max_clients => 0 + $effective->{max_clients},
        max_databases => 0 + $effective->{max_databases},
        max_memory_mib => 0 + $effective->{max_memory_mib},
        package_name => $effective->{package_name},
        source => $effective->{package_source},
    };
}

sub _is_integer {
    return defined($_[0]) && !ref($_[0]) && $_[0] =~ /\A(?:0|[1-9][0-9]*)\z/;
}

sub summary {
    my ($self, $include_oldest, $include_rate_oldest) = @_;
    return _failure('operation_failed') if !eval { $self->{instance_manager}->can('fleet_summary') };
    my ($accounts, $scanError, $unverified) = $self->_verified_accounts();
    return _failure($scanError) if defined($scanError);
    my @resolved = map { $_->{account} } @{$accounts};
    my $summary = eval { $self->{instance_manager}->fleet_summary(\@resolved) };
    return _failure('operation_failed') if ref($summary) ne 'HASH' || !$summary->{success};
    delete $summary->{metrics}->{oldest_sampled_at}
        if !$include_oldest && ref($summary->{metrics}) eq 'HASH';
    if (!$include_rate_oldest) {
        for my $bucket ($summary->{metrics}, values %{ $summary->{backend_metrics} || {} }) {
            next if ref($bucket) ne 'HASH';
            delete @{$bucket}{qw(rate_window_earliest_end_at auth_rate_window_earliest_end_at)};
        }
    }
    my $podman = eval {
        Orm::Broker::PodmanMetricsCollector->read_snapshot($self->{podman_snapshot_path}, now => $self->{clock}->());
    };
    $summary->{podman_metrics} = ref($podman) eq 'HASH' ? $podman : undef;
    $summary->{partial} = JSON::PP::true if ref($podman) ne 'HASH' || $podman->{partial};
    $summary->{unverified_count} += $unverified;
    $summary->{account_count} += $unverified;
    $summary->{partial} = JSON::PP::true if $unverified > 0;
    return $summary;
}

# Only ORM-managed direct instances are included. Names are enumerated with a
# fixed cap, identities are checked with a smaller cap, and at most 64 protected
# histories are opened. Unchecked entries are explicit coverage, never zeros.
sub history {
    my ($self, $range) = @_;
    return _failure('invalid_request') if !defined($range) || ref($range)
        || $range !~ /\A(?:24h|7d)\z/;
    return _failure('operation_failed') if !eval { $self->{instance_manager}->can('fleet_metrics_history') };
    my $now = eval { $self->{clock}->() };
    return _failure('operation_failed') if !defined($now) || ref($now)
        || $now !~ /\A[0-9]{1,10}\z/;
    $now = 0 + $now;
    my $count = $range eq '24h' ? 24 : 168;
    my $first_hour = int($now / 3600) * 3600 - ($count - 1) * 3600;
    return _failure('operation_failed') if $first_hour < 0;
    my $deadline = Time::HiRes::time() + $HISTORY_WORK_BUDGET_SECONDS;

    my ($accounts, $scan_error, $unverified, $unscanned) = $self->_verified_accounts(
        $MAX_HISTORY_ACCOUNTS, $MAX_HISTORY_IDENTITY_CHECKS, $deadline,
    );
    return _failure($scan_error) if defined($scan_error);
    return _failure('operation_failed') if ref($accounts) ne 'ARRAY'
        || @{$accounts} > $MAX_HISTORY_ACCOUNTS
        || !defined($unverified) || $unverified !~ /\A[0-9]+\z/
        || !defined($unscanned) || $unscanned !~ /\A[0-9]+\z/
        || @{$accounts} + $unverified + $unscanned > $MAX_METADATA_ENTRIES;
    my $scanned = 0;
    my @buckets = map {
        +{
            bucket_start_at => $first_hour + $_ * 3600,
            connected_clients => undef,
            coverage => 'unavailable',
            measured_count => 0,
            memory_used_bytes => undef,
            missing_count => 0,
            sampled_at => undef,
        }
    } 0 .. $count - 1;

    my $timed_out = 0;
    for my $candidate (@{$accounts}) {
        $timed_out ||= Time::HiRes::time() >= $deadline;
        if ($timed_out) {
            ++$unscanned;
            next;
        }
        ++$scanned;
        my $samples = eval { $self->{instance_manager}->fleet_metrics_history($candidate->{account}) };
        next if !_valid_history_series($samples, $now);
        for my $sample (@{$samples}) {
            my $sampled_at = 0 + $sample->{sampled_at};
            next if $sampled_at < $first_hour || $sampled_at > $now;
            my $index = int(($sampled_at - $first_hour) / 3600);
            my $bucket = $buckets[$index];
            $bucket->{memory_used_bytes} = 0 if !defined($bucket->{memory_used_bytes});
            $bucket->{connected_clients} = 0 if !defined($bucket->{connected_clients});
            $bucket->{memory_used_bytes} += 0 + $sample->{memory_used_bytes};
            $bucket->{connected_clients} += 0 + $sample->{connected_clients};
            ++$bucket->{measured_count};
            $bucket->{sampled_at} = $sampled_at
                if !defined($bucket->{sampled_at}) || $sampled_at > $bucket->{sampled_at};
        }
    }

    my $measured_any = 0;
    my $complete = $scanned > 0 && !$unverified && !$unscanned;
    for my $bucket (@buckets) {
        $bucket->{missing_count} = $scanned - $bucket->{measured_count};
        $bucket->{coverage} = $bucket->{measured_count} == 0 ? 'unavailable'
            : $bucket->{missing_count} == 0 && !$unverified && !$unscanned ? 'complete' : 'partial';
        $measured_any ||= $bucket->{measured_count} > 0;
        $complete &&= $bucket->{coverage} eq 'complete';
    }
    my $coverage = $complete ? 'complete' : $measured_any ? 'partial' : 'unavailable';
    return {
        bucket_seconds => 3600,
        buckets => \@buckets,
        coverage => $coverage,
        partial => $complete ? JSON::PP::false : JSON::PP::true,
        range => $range,
        scanned_count => $scanned,
        source => 'orm_managed_direct',
        success => JSON::PP::true,
        unscanned_count => 0 + $unscanned,
        unverified_count => 0 + $unverified,
        version => 1,
    };
}

sub _valid_history_series {
    my ($samples, $now) = @_;
    return 0 if ref($samples) ne 'ARRAY' || @{$samples} > $MAX_HISTORY_SAMPLES;
    my $previous_hour = -1;
    for my $sample (@{$samples}) {
        return 0 if ref($sample) ne 'HASH';
        for my $field (qw(sampled_at memory_used_bytes connected_clients)) {
            return 0 if !defined($sample->{$field}) || ref($sample->{$field})
                || $sample->{$field} !~ /\A[0-9]{1,15}\z/;
        }
        return 0 if $sample->{sampled_at} > $now + 300;
        my $hour = int($sample->{sampled_at} / 3600);
        return 0 if $hour <= $previous_hour;
        $previous_hour = $hour;
    }
    return 1;
}

sub _verified_accounts {
    my ($self, $max_accounts, $max_identity_checks, $deadline) = @_;
    return (undef, 'operation_failed', 0) if !eval { $self->{resolver}->can('resolve_account') };
    my @root_stat = lstat($self->{instance_root});
    return (undef, 'operation_failed', 0) if !@root_stat || !S_ISDIR($root_stat[2])
        || $root_stat[4] != $self->{expected_owner_uid} || ($root_stat[2] & 0022) != 0;
    my @names;
    if (ref($self->{read_names}) eq 'CODE') {
        @names = eval { $self->{read_names}->($self->{instance_root}) };
        return (undef, 'operation_failed', 0) if $@;
    } else {
        opendir(my $directory, $self->{instance_root}) or return (undef, 'operation_failed', 0);
        while (my $name = readdir($directory)) {
            next if $name eq '.' || $name eq '..';
            push @names, $name;
            if (@names > $MAX_METADATA_ENTRIES) {
                closedir($directory);
                return (undef, 'operation_failed', 0);
            }
        }
        closedir($directory) or return (undef, 'operation_failed', 0);
    }
    return (undef, 'operation_failed', 0) if @names > $MAX_METADATA_ENTRIES;
    my @accounts;
    my @candidate_names;
    my $unverified = 0;
    for my $name (@names) {
        if (!defined($name) || ref($name) || $name !~ /\A[a-zA-Z0-9_-]{1,16}\z/) {
            ++$unverified if defined($name) && !ref($name) && $name ne '.orm-reseller-quota.lock';
            next;
        }
        push @candidate_names, $name;
    }
    my $identity_checks = 0;
    my $unscanned = 0;
    for my $name (sort @candidate_names) {
        if (defined($max_accounts) && (@accounts >= $max_accounts
            || (defined($max_identity_checks) && $identity_checks >= $max_identity_checks)
            || (defined($deadline) && Time::HiRes::time() >= $deadline))) {
            ++$unscanned;
            next;
        }
        ++$identity_checks;
        my @directory_stat = lstat("$self->{instance_root}/$name");
        if (!@directory_stat || !S_ISDIR($directory_stat[2])
            || $directory_stat[4] != $self->{expected_owner_uid} || ($directory_stat[2] & 0027) != 0) {
            ++$unverified;
            next;
        }
        my $identity = eval { $self->{lookup_name}->($name) };
        if (ref($identity) ne 'HASH' || !defined($identity->{uid}) || ref($identity->{uid})
            || $identity->{uid} !~ /\A[1-9][0-9]*\z/) {
            ++$unverified;
            next;
        }
        my $account = eval { $self->{resolver}->resolve_account($identity->{uid}) };
        if (ref($account) ne 'HASH' || ($account->{name} // '') ne $name
            || ($account->{uid} // -1) != $identity->{uid}) {
            ++$unverified;
            next;
        }
        push @accounts, { account => $account, username => $name };
    }
    my %seen;
    for my $candidate (@accounts) {
        return (undef, 'operation_failed', 0) if $seen{$candidate->{username}}++;
    }
    @accounts = sort { $a->{username} cmp $b->{username} } @accounts;
    return (\@accounts, undef, $unverified, $unscanned);
}

sub _failure {
    my ($error, $audited) = @_;
    my $response = { error => $error, success => JSON::PP::false, version => 1 };
    $response->{audit_logged} = $audited ? JSON::PP::true : JSON::PP::false if defined($audited);
    return $response;
}

sub _fleet_failure {
    my ($error, $username, $action, $audited, $safety_backup_id) = @_;
    my $response = {
        action => $action,
        audit_logged => $audited ? JSON::PP::true : JSON::PP::false,
        error => $error,
        success => JSON::PP::false,
        username => $username,
        version => 1,
    };
    $response->{safety_backup_id} = $safety_backup_id if defined($safety_backup_id);
    return $response;
}

sub _valid_backup_id {
    my ($backup_id) = @_;
    return defined($backup_id) && !ref($backup_id)
        && $backup_id =~ /\Asnapshot-([0-9]{10})-[a-f0-9]{8}[.]rdb\z/;
}

sub _valid_backup_entry {
    my ($backup) = @_;
    return 0 if ref($backup) ne 'HASH' || !_valid_backup_id($backup->{id});
    return 0 if !defined($backup->{created_at}) || ref($backup->{created_at})
        || $backup->{created_at} !~ /\A[0-9]{10}\z/;
    return 0 if $backup->{created_at} != substr($backup->{id}, 9, 10);
    return 0 if !defined($backup->{size_bytes}) || ref($backup->{size_bytes})
        || $backup->{size_bytes} !~ /\A[1-9][0-9]*\z/ || $backup->{size_bytes} > $MAX_BACKUP_BYTES;
    return 1;
}

sub _valid_fleet_usage {
    my ($usage) = @_;
    return 0 if ref($usage) ne 'HASH';
    my %base = %{$usage};
    if (exists($base{keyspace_hits}) || exists($base{keyspace_misses})) {
        for my $field (qw(keyspace_hits keyspace_misses)) {
            return 0 if !defined($base{$field}) || ref($base{$field})
                || $base{$field} !~ /\A(?:0|[1-9][0-9]{0,15})\z/
                || $base{$field} > 9_000_000_000_000_000;
            delete $base{$field};
        }
        return 0 if ($usage->{state} // '') eq 'unknown';
    }
    my $keys = join(',', sort keys %base);
    return 0 if $keys ne 'client_limit,connected_clients,memory_limit_bytes,memory_used_bytes,sampled_at,state'
        && $keys ne 'client_limit,connected_clients,generation,memory_limit_bytes,memory_used_bytes,sampled_at,state';
    return 0 if exists($usage->{generation})
        && (!defined($usage->{generation}) || ref($usage->{generation})
            || $usage->{generation} !~ /\A(?:verified|changed|unknown)\z/);
    return 0 if !defined($usage->{state}) || ref($usage->{state})
        || $usage->{state} !~ /\A(?:fresh|stale|unknown)\z/;
    for my $field (qw(connected_clients client_limit memory_limit_bytes memory_used_bytes sampled_at)) {
        next if !defined($usage->{$field});
        return 0 if ref($usage->{$field}) || $usage->{$field} !~ /\A(?:0|[1-9][0-9]{0,15})\z/;
    }
    return 0 if defined($usage->{client_limit}) && $usage->{client_limit} < 1;
    return 0 if defined($usage->{memory_limit_bytes}) && $usage->{memory_limit_bytes} < 1;
    if ($usage->{state} eq 'unknown') {
        return !defined($usage->{connected_clients}) && !defined($usage->{memory_used_bytes})
            && !defined($usage->{sampled_at});
    }
    return defined($usage->{connected_clients}) && defined($usage->{memory_used_bytes})
        && defined($usage->{sampled_at}) && defined($usage->{client_limit})
        && defined($usage->{memory_limit_bytes});
}

sub _valid_support_config {
    my ($config) = @_;
    return 0 if ref($config) ne 'HASH'
        || join(',', sort keys %{$config}) ne 'maxclients,maxmemory_policy,memory_mib,timeout';
    for my $field (qw(memory_mib maxclients timeout)) {
        return 0 if !defined($config->{$field}) || ref($config->{$field})
            || $config->{$field} !~ /\A(?:0|[1-9][0-9]{0,2})\z/;
    }
    return 0 if $config->{memory_mib} < 8 || $config->{memory_mib} > 64
        || $config->{maxclients} < 10 || $config->{maxclients} > 100
        || $config->{timeout} > 300;
    return 0 if !defined($config->{maxmemory_policy}) || ref($config->{maxmemory_policy})
        || $config->{maxmemory_policy} !~ /\A(?:allkeys-(?:lru|lfu|random)|volatile-(?:lru|lfu|random|ttl)|noeviction)\z/;
    return 1;
}

sub _audit_control {
    my ($self, $username, $action, $outcome, $state) = @_;
    return _audit_event($self, 0, $username, $action, $outcome, $state);
}

sub _audit_event {
    my ($self, $peer_uid, $username, $action, $outcome, $state) = @_;
    $peer_uid = 0 if !defined($peer_uid) || ref($peer_uid) || $peer_uid !~ /\A[0-9]{1,10}\z/;
    $state = 'unavailable' if !defined($state) || ref($state)
        || $state !~ /\A(?:not_configured|stopped|starting|running|stopping|failed|unavailable)\z/;
    if (ref($self->{audit}) eq 'CODE') {
        my $recorded = eval { $self->{audit}->($peer_uid, $username, $action, $outcome, $state) };
        return $recorded ? 1 : 0;
    }
    my $recorded = eval {
        openlog('orm-broker', 'pid', 'authpriv');
        syslog(LOG_NOTICE, 'fleet_operation actor_uid=%s account=%s action=%s result=%s state=%s', $peer_uid, $username, $action, $outcome, $state)
            or die "syslog write failed";
        closelog();
        1;
    };
    eval { closelog(); };
    return $recorded ? 1 : 0;
}

sub audit_denial {
    my ($self, $peer_uid, $username, $action) = @_;
    $peer_uid = 'unknown' if !defined($peer_uid) || ref($peer_uid) || $peer_uid !~ /\A[0-9]{1,10}\z/;
    $username = 'invalid' if !defined($username) || ref($username) || $username !~ /\A[a-zA-Z0-9_-]{1,16}\z/;
    $action = 'invalid' if !defined($action) || ref($action)
        || $action !~ /\A(?:start|stop|restart|auto_provision|account\.remove\.cleanup|instance\.configure|auth\.rotate|backup\.create|backup\.restore|backup\.batch\.create|backup\.batch\.restore|cli\.execute|migration\.to-valkey|migration\.preflight|maintenance\.scan|diagnostics\.(?:export|ping|info_server|info_memory|info_clients|info_stats|info_commandstats|slowlog|dbsize)|recovery\.scan|recovery\.start|recovery\.config_rebuild|recovery\.config_reset|recovery\.ownership_fix)\z/;
    return _audit_event($self, $peer_uid, $username, $action, 'not_authorized', 'unavailable');
}

sub audit_rate_limited {
    my ($self, $peer_uid, $username, $action) = @_;
    $peer_uid = 'unknown' if !defined($peer_uid) || ref($peer_uid) || $peer_uid !~ /\A[0-9]{1,10}\z/;
    $username = 'invalid' if !defined($username) || ref($username) || $username !~ /\A[a-zA-Z0-9_-]{1,16}\z/;
    $action = 'recovery.scan' if !defined($action) || ref($action)
        || $action !~ /\A(?:auth\.rotate|cli\.execute|maintenance\.scan|diagnostics\.(?:export|ping|info_server|info_memory|info_clients|info_stats|info_commandstats|slowlog|dbsize)|migration\.preflight|recovery\.scan|recovery\.start|recovery\.config_rebuild|recovery\.config_reset|recovery\.ownership_fix)\z/;
    return _audit_event($self, $peer_uid, $username, $action, 'rate_limited', 'unavailable');
}

sub _valid_diagnostics {
    my ($diagnostics) = @_;
    my $max_integer = 9_000_000_000_000_000;
    return 0 if ref($diagnostics) ne 'HASH';
    my @expected = qw(
        backend blocked_clients commands_per_second connected_clients database_keys
        evicted_keys expired_keys keyspace_hits keyspace_misses maxclients maxmemory_bytes
        memory_peak_bytes memory_used_bytes server_version uptime_seconds
    );
    return 0 if join(',', sort keys %{$diagnostics}) ne join(',', @expected);
    return 0 if !defined($diagnostics->{backend}) || $diagnostics->{backend} !~ /\A(?:redis|valkey)\z/;
    return 0 if !defined($diagnostics->{server_version}) || $diagnostics->{server_version} !~ /\A[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}(?:[-+][A-Za-z0-9.-]{1,24})?\z/;
    for my $field (@expected) {
        next if $field eq 'backend' || $field eq 'server_version';
        return 0 if !defined($diagnostics->{$field}) || ref($diagnostics->{$field})
            || $diagnostics->{$field} !~ /\A(?:0|[1-9][0-9]{0,15})\z/
            || $diagnostics->{$field} > $max_integer;
    }
    return 0 if $diagnostics->{memory_peak_bytes} < $diagnostics->{memory_used_bytes}
        || $diagnostics->{connected_clients} > $diagnostics->{maxclients}
        || $diagnostics->{maxclients} > 100000;
    return 1;
}

sub _valid_diagnostic_result {
    my ($command_class, $result) = @_;
    return 0 if ref($result) ne 'HASH';
    my $max_integer = 9_000_000_000_000_000;
    my %expected = (
        ping => [qw(response)],
        dbsize => [qw(database_keys)],
        info_server => [qw(server_version uptime_seconds)],
        info_memory => [qw(maxmemory_bytes memory_peak_bytes memory_used_bytes)],
        info_clients => [qw(blocked_clients connected_clients maxclients)],
        info_stats => [qw(commands_per_second evicted_keys expired_keys keyspace_hits keyspace_misses)],
        info_commandstats => [qw(commands truncated)],
        slowlog => [qw(entries truncated)],
    );
    my $fields = $expected{$command_class};
    return 0 if !defined($fields) || join(',', sort keys %{$result}) ne join(',', sort @{$fields});
    if ($command_class eq 'info_commandstats') {
        return 0 if ref($result->{truncated}) || ($result->{truncated} ne '0' && $result->{truncated} ne '1')
            || ref($result->{commands}) ne 'ARRAY' || @{$result->{commands}} > 60;
        my %seen;
        for my $command (@{$result->{commands}}) {
            return 0 if ref($command) ne 'HASH' || join(',', sort keys %{$command}) ne 'calls,command,usec'
                || !defined($command->{command}) || ref($command->{command})
                || $command->{command} !~ /\A[A-Za-z0-9_.|]{1,64}\z/ || $seen{$command->{command}}++;
            for my $counter (qw(calls usec)) {
                return 0 if !defined($command->{$counter}) || ref($command->{$counter})
                    || $command->{$counter} !~ /\A(?:0|[1-9][0-9]{0,15})\z/
                    || $command->{$counter} > $max_integer;
            }
        }
        return 1;
    }
    if ($command_class eq 'slowlog') {
        return 0 if ref($result->{truncated}) || ($result->{truncated} ne '0' && $result->{truncated} ne '1')
            || ref($result->{entries}) ne 'ARRAY' || @{$result->{entries}} > 10;
        for my $entry (@{$result->{entries}}) {
            return 0 if ref($entry) ne 'HASH' || join(',', sort keys %{$entry}) ne 'command,duration_usec,timestamp'
                || !defined($entry->{command}) || ref($entry->{command})
                || $entry->{command} !~ /\A(?:[A-Za-z][A-Za-z0-9_.|]{0,63}|other)\z/;
            for my $counter (qw(duration_usec timestamp)) {
                return 0 if !defined($entry->{$counter}) || ref($entry->{$counter})
                    || $entry->{$counter} !~ /\A(?:0|[1-9][0-9]{0,15})\z/
                    || $entry->{$counter} > $max_integer;
            }
            return 0 if $entry->{timestamp} > 253402300799;
        }
        return 1;
    }
    if ($command_class eq 'ping') {
        return defined($result->{response}) && !ref($result->{response}) && $result->{response} eq 'PONG';
    }
    if ($command_class eq 'info_server') {
        return 0 if !defined($result->{server_version}) || ref($result->{server_version})
            || $result->{server_version} !~ /\A[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}(?:[-+][A-Za-z0-9.-]{1,24})?\z/;
    }
    for my $field (@{$fields}) {
        next if $field eq 'server_version' || $field eq 'response';
        return 0 if !defined($result->{$field}) || ref($result->{$field})
            || $result->{$field} !~ /\A(?:0|[1-9][0-9]{0,15})\z/ || $result->{$field} > $max_integer;
    }
    return 0 if $command_class eq 'info_memory'
        && ($result->{memory_peak_bytes} < $result->{memory_used_bytes});
    return 0 if $command_class eq 'info_clients'
        && ($result->{maxclients} < 1 || $result->{maxclients} > 100000
            || $result->{connected_clients} > $result->{maxclients});
    return 1;
}

1;
