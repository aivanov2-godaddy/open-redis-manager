package Orm::Broker::Handler;
use strict;
use warnings;
use JSON::PP ();
use Orm::Broker::Protocol qw(parse_request encode_response);
use Orm::Broker::FleetInventory;
use Orm::Broker::FleetBackupJobStore;

sub _not_authorized {
    return { error => 'not_authorized', success => JSON::PP::false, version => 1 };
}

sub _emit_operation_event {
    my ($emitter, $request, $response, $instance_manager, $account) = @_;
    return if !ref($emitter) || !eval { $emitter->can('emit') }
        || ref($request) ne 'HASH' || ref($response) ne 'HASH';
    my %events = (
        'instance.provision' => 'instance.provisioned',
        'instance.start' => 'instance.started',
        'instance.stop' => 'instance.stopped',
        'instance.restart' => 'instance.restarted',
    );
    my $operation = $request->{operation} // '';
    my $event = $events{$operation};
    return if !defined($event);
    if ($response->{success}) {
        # A non-blocking restart can return the pre-restart running state.
        # Do not publish a completed event until completion can be verified.
        return if $operation eq 'instance.restart';
        my $backend = $response->{backend} // '';
        return if $backend !~ /\A(?:redis|valkey)\z/;
        eval { $emitter->emit($event, { backend => $backend }); };
        return;
    }
    return if ($response->{error} // '') ne 'service_failed';
    my $state = eval { $instance_manager->status($account) };
    return if ref($state) ne 'HASH' || ($state->{backend} // '') !~ /\A(?:redis|valkey)\z/;
    eval { $emitter->emit('instance.failed', {
        backend => $state->{backend}, operation => $operation, reason_code => 'service_failed',
    }); };
}

sub _provider_event_admin_response {
    my ($request, $config_store, $queue) = @_;
    return { error => 'operation_failed', success => JSON::PP::false, version => 1 }
        if !ref($config_store) || !ref($queue);
    if ($request->{operation} eq 'provider.events.status') {
        my ($config) = $config_store->load();
        return { error => 'operation_failed', success => JSON::PP::false, version => 1 }
            if ref($config) ne 'HASH';
        my $public = $config_store->public_view($config);
        return { %$public, success => JSON::PP::true, version => 1 } if ref($public) eq 'HASH';
    } elsif ($request->{operation} eq 'provider.events.queue.status') {
        my ($status) = $queue->status();
        return { %$status, success => JSON::PP::true, version => 1 } if ref($status) eq 'HASH';
    } elsif ($request->{operation} eq 'provider.events.configure') {
        my ($saved) = $config_store->save(
            $request->{destination}, $request->{enabled} ? '1' : '0', $request->{rotate_key} ? '1' : '0',
        );
        return { error => 'invalid_destination', success => JSON::PP::false, version => 1 }
            if ref($saved) ne 'HASH';
        my $public = $config_store->public_view($saved);
        return { %$public, key_rotated => $saved->{key_rotated} ? JSON::PP::true : JSON::PP::false,
            success => JSON::PP::true, version => 1 } if ref($public) eq 'HASH';
    }
    return { error => 'operation_failed', success => JSON::PP::false, version => 1 };
}

sub _fleet_job_failure {
    my ($error) = @_;
    return { error => $error // 'operation_failed', success => JSON::PP::false, version => 1 };
}

# No packaged, verified root worker schedule exists in this release. Keep the
# capability probe and the submit admission on this same fail-closed predicate.
# A future release must verify the installed worker before changing it.
sub _fleet_job_submit_ready { return 0 }

sub _fleet_job_history {
    my ($store) = @_;
    my ($recent, $state) = eval { $store->list_recent() };
    return _fleet_job_failure() if $@ || !defined($state) || $state ne 'valid'
        || ref($recent) ne 'HASH' || ref($recent->{jobs}) ne 'ARRAY'
        || @{$recent->{jobs}} > 16
        || !Orm::Broker::FleetBackupJobStore::_uint($recent->{total_jobs}, 17)
        || $recent->{total_jobs} < @{$recent->{jobs}}
        || !defined($recent->{truncated}) || ref($recent->{truncated})
        || $recent->{truncated} !~ /\A[01]\z/
        || ($recent->{truncated} ? $recent->{total_jobs} != 17
            || @{$recent->{jobs}} != 16 : $recent->{total_jobs} != @{$recent->{jobs}});
    my @jobs;
    my %seen;
    for my $item (@{$recent->{jobs}}) {
        return _fleet_job_failure() if ref($item) ne 'HASH'
            || ($item->{job_id} // '') !~ /\A[a-f0-9]{32}\z/
            || $seen{$item->{job_id}}++
            || ($item->{state} // '') !~ /\A(?:queued|inventory|ready|running|complete|partial|unknown)\z/
            || !Orm::Broker::FleetBackupJobStore::_uint($item->{created}, 9_999_999_999)
            || !Orm::Broker::FleetBackupJobStore::_uint($item->{updated}, 9_999_999_999)
            || $item->{updated} < $item->{created}
            || !Orm::Broker::FleetBackupJobStore::_valid_counts($item->{counts});
        my %counts = map { $_ => 0 + $item->{counts}{$_} } qw(
            discovered eligible skipped unknown pending completed failed in_progress malformed cap_exceeded
        );
        push @jobs, { job_id => $item->{job_id}, state => $item->{state},
            created => 0 + $item->{created}, updated => 0 + $item->{updated},
            counts => \%counts };
    }
    return { jobs => \@jobs, total_jobs => 0 + $recent->{total_jobs},
        truncated => $recent->{truncated} ? JSON::PP::true : JSON::PP::false,
        success => JSON::PP::true, version => 1 };
}

sub _fleet_job_status {
    my ($store, $request) = @_;
    my $id = $request->{job_id};
    if (!defined($id)) {
        my ($active, $state) = eval { $store->read_active() };
        return _fleet_job_failure() if $@ || !defined($state);
        return { active => JSON::PP::false, success => JSON::PP::true, version => 1 }
            if $state eq 'absent';
        return _fleet_job_failure() if $state ne 'valid' || ref($active) ne 'HASH';
        $id = $active->{id};
    }
    my ($seals, $state) = eval { $store->read_seals($id) };
    return _fleet_job_failure() if $@ || !defined($state);
    return _fleet_job_failure('job_not_found') if $state eq 'absent';
    return _fleet_job_failure() if $state ne 'valid' || ref($seals) ne 'HASH';
    my $record = $seals->{record};
    return _fleet_job_failure() if !Orm::Broker::FleetBackupJobStore::_valid_record($record)
        || $record->{id} ne $id;
    my $rows = $seals->{rows};
    return _fleet_job_failure() if defined($rows) && (ref($rows) ne 'ARRAY' || @$rows > 10_000);
    $rows //= [];
    my $outcomes = $seals->{outcomes};
    return _fleet_job_failure() if defined($record->{outcomes_sha256}) && !defined($outcomes);
    return _fleet_job_failure() if defined($outcomes)
        && (ref($outcomes) ne 'ARRAY'
            || !Orm::Broker::FleetBackupJobStore::_valid_outcomes($outcomes, $rows));
    my $offset = $request->{offset};
    my @entries;
    my $eligible_index = 0;
    for my $position (0 .. $#$rows) {
        my $row = $rows->[$position];
        return _fleet_job_failure() if ref($row) ne 'HASH'
            || ($row->{name} // '') !~ /\A[a-zA-Z0-9_-]{1,16}\z/
            || ($row->{classification} // '') !~ /\A(?:eligible|skipped|unknown)\z/;
        my ($entry_state, $reason) = ($row->{classification}, $row->{reason});
        if ($entry_state eq 'eligible') {
            my $outcome = defined($outcomes) ? $outcomes->[$eligible_index] : undef;
            ($entry_state, $reason) = defined($outcome)
                ? ($outcome->[0], $outcome->[1]) : ('pending', 'none');
            ++$eligible_index;
        }
        next if $position < $offset;
        last if @entries >= 16;
        return _fleet_job_failure() if !defined($reason) || ref($reason)
            || $reason !~ /\A[a-z_]{1,32}\z/;
        push @entries, { name => $row->{name}, state => $entry_state, reason => $reason };
    }
    my %counts = map { $_ => 0 + $record->{counts}{$_} } qw(
        discovered eligible skipped unknown pending completed failed in_progress malformed cap_exceeded
    );
    my $total = scalar(@$rows);
    my $next = $offset + @entries < $total ? $offset + @entries : undef;
    return { active => $record->{state} =~ /\A(?:complete|partial|unknown)\z/
            ? JSON::PP::false : JSON::PP::true,
        job_id => $id, state => $record->{state}, created => 0 + $record->{created},
        updated => 0 + $record->{updated}, counts => \%counts,
        entries => \@entries, offset => $offset, next_offset => $next,
        total_rows => $total, success => JSON::PP::true, version => 1 };
}

sub handle_frame {
    my ($class, $frame, $peer_uid, $resolver, $instance_manager, $fleet_inventory,
        $provider_event_config, $provider_event_queue, $event_emitter,
        $fleet_backup_job_store) = @_;
    my $request = parse_request($frame);
    my $response;
    if (!$request) {
        $response = { error => 'invalid_request', success => JSON::PP::false, version => 1 };
    } else {
        if ($request->{operation} eq 'provider.backend.selected') {
            if ($peer_uid != 0) {
                $response = _not_authorized();
            } else {
                my ($queued) = ref($event_emitter) && eval { $event_emitter->can('emit') }
                    ? eval { $event_emitter->emit('backend.selected', { backend => $request->{backend} }) }
                    : (0);
                $response = { queued => $queued ? JSON::PP::true : JSON::PP::false,
                    success => JSON::PP::true, version => 1 };
            }
        }
        if ($request->{operation} =~ /\Aprovider\.events\./) {
            $response = $peer_uid != 0 ? _not_authorized()
                : _provider_event_admin_response($request, $provider_event_config, $provider_event_queue);
        }
        if ($request->{operation} eq 'provider.resellers') {
            if ($peer_uid != 0) {
                $response = _not_authorized();
            } elsif (!defined($instance_manager)) {
                $response = { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            } else {
                my $summary = eval { $instance_manager->reseller_summary() };
                $response = ref($summary) eq 'HASH' ? $summary
                    : { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            }
        }
        if ($request->{operation} eq 'fleet.list') {
            if ($peer_uid != 0) {
                $response = _not_authorized();
            } elsif (!defined($fleet_inventory)) {
                $response = { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            } else {
                my $fleet_response = eval { $fleet_inventory->page($request->{offset}) };
                $response = ref($fleet_response) eq 'HASH' ? $fleet_response
                    : { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            }
        }
        if ($request->{operation} eq 'fleet.backup.plan') {
            if ($peer_uid != 0) {
                $response = _not_authorized();
            } elsif (!defined($fleet_inventory)) {
                $response = { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            } else {
                my $plan = eval { $fleet_inventory->backup_plan_page($request->{offset}) };
                $response = ref($plan) eq 'HASH' ? $plan
                    : { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            }
        }
        if ($request->{operation} eq 'fleet.transport.status') {
            if ($peer_uid != 0) {
                $response = _not_authorized();
            } elsif (!defined($fleet_inventory)) {
                $response = { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            } else {
                my $transport = eval { $fleet_inventory->transport_status($request->{username}) };
                $response = ref($transport) eq 'HASH' ? $transport
                    : { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            }
        }
        if ($request->{operation} eq 'fleet.persistence.status') {
            if ($peer_uid != 0) {
                $response = _not_authorized();
            } elsif (!defined($fleet_inventory)) {
                $response = { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            } else {
                my $persistence = eval { $fleet_inventory->persistence_status($request->{username}) };
                $response = ref($persistence) eq 'HASH' ? $persistence
                    : { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            }
        }
        if ($request->{operation} eq 'fleet.backup.job.submit'
            || $request->{operation} eq 'fleet.backup.job.status'
            || $request->{operation} eq 'fleet.backup.job.history'
            || $request->{operation} eq 'fleet.backup.job.capabilities') {
            if ($peer_uid != 0) {
                $response = _not_authorized();
            } elsif (!ref($fleet_backup_job_store)) {
                $response = _fleet_job_failure();
            } elsif ($request->{operation} eq 'fleet.backup.job.capabilities') {
                # The installed worker has no scheduled launcher yet. This
                # read-only response cannot initialize a queue or enable submit.
                my $ready = _fleet_job_submit_ready();
                $response = eval { $fleet_backup_job_store->can('supports_idempotent_submit')
                    && $fleet_backup_job_store->supports_idempotent_submit() }
                    ? { reason => $ready ? 'ready' : 'worker_unavailable',
                        submit_ready => $ready ? JSON::PP::true : JSON::PP::false,
                        success => JSON::PP::true, version => 1 }
                    : _fleet_job_failure();
            } elsif ($request->{operation} eq 'fleet.backup.job.history') {
                $response = _fleet_job_history($fleet_backup_job_store);
            } elsif ($request->{operation} eq 'fleet.backup.job.submit'
                && !eval { $fleet_backup_job_store->can('supports_idempotent_submit')
                    && $fleet_backup_job_store->supports_idempotent_submit() }) {
                $response = _fleet_job_failure();
            } elsif ($request->{operation} eq 'fleet.backup.job.submit'
                && !_fleet_job_submit_ready()) {
                $response = _fleet_job_failure('worker_unavailable');
            } elsif ($request->{operation} eq 'fleet.backup.job.submit') {
                my ($record, $state) = eval { $fleet_backup_job_store->create_job(
                    $request->{request_id}, $request->{issued_at}) };
                $response = $@ || !defined($state) ? _fleet_job_failure()
                    : $state eq 'active' ? _fleet_job_failure('job_active')
                    : $state eq 'valid' && ref($record) eq 'HASH'
                        && Orm::Broker::FleetBackupJobStore::_valid_record($record)
                        && $record->{schema} eq 'orm-fleet-backup-job-v2'
                        && $record->{request_id} eq $request->{request_id}
                        && $record->{issued_at} == $request->{issued_at}
                        ? { job_id => $record->{id}, state => $record->{state},
                            success => JSON::PP::true, version => 1 }
                    : _fleet_job_failure();
            } else {
                $response = _fleet_job_status($fleet_backup_job_store, $request);
            }
        }
        if ($request->{operation} eq 'fleet.search') {
            if ($peer_uid != 0) {
                $response = _not_authorized();
            } elsif (!defined($fleet_inventory)) {
                $response = { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            } else {
                my $fleet_response = eval { $fleet_inventory->search_page($request->{offset}, $request->{query}, $request->{state}) };
                $response = ref($fleet_response) eq 'HASH' ? $fleet_response
                    : { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            }
        }
        if ($request->{operation} eq 'fleet.summary' || $request->{operation} eq 'fleet.summary.v2' || $request->{operation} eq 'fleet.summary.v3') {
            if ($peer_uid != 0) {
                $response = _not_authorized();
            } elsif (!defined($fleet_inventory)) {
                $response = { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            } else {
                my $summary = eval { $fleet_inventory->summary($request->{operation} ne 'fleet.summary', $request->{operation} eq 'fleet.summary.v3') };
                $response = ref($summary) eq 'HASH' ? $summary
                    : { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            }
        }
        if ($request->{operation} eq 'fleet.history') {
            if ($peer_uid != 0) {
                $response = _not_authorized();
            } elsif (!defined($fleet_inventory)) {
                $response = { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            } else {
                my $history = eval { $fleet_inventory->history($request->{range}) };
                $response = ref($history) eq 'HASH' ? $history
                    : { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            }
        }
        if ($request->{operation} =~ /\Afleet\.maintenance\.(?:start|next|cancel)\z/) {
            if ($peer_uid != 0) {
                # The broker handles this fixed denial and its best-effort
                # audit in a separate private worker before reaching here.
                $response = _not_authorized();
            } elsif (!defined($fleet_inventory)) {
                $response = { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            } else {
                my $method = $request->{operation} eq 'fleet.maintenance.start' ? 'maintenance_start'
                    : $request->{operation} eq 'fleet.maintenance.next' ? 'maintenance_next'
                    : 'maintenance_cancel';
                my @args = $request->{operation} eq 'fleet.maintenance.next'
                    ? ($request->{job_id}, $request->{after_scanned}) : ($request->{job_id});
                my $result = eval { $fleet_inventory->$method(@args) };
                $response = ref($result) eq 'HASH' ? $result
                    : { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            }
        }
        if ($request->{operation} eq 'fleet.auto_provision') {
            if ($peer_uid != 0) {
                eval { $fleet_inventory->audit_denial($peer_uid, $request->{username}, 'auto_provision') }
                    if defined($fleet_inventory) && eval { $fleet_inventory->can('audit_denial') };
                $response = _not_authorized();
            } elsif (!defined($fleet_inventory)) {
                $response = { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            } else {
                my $provision_response = eval { $fleet_inventory->auto_provision($request->{username}) };
                $response = ref($provision_response) eq 'HASH' ? $provision_response
                    : { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            }
        }
        if ($request->{operation} eq 'fleet.account_removed') {
            if ($peer_uid != 0) {
                eval { $fleet_inventory->audit_denial($peer_uid, $request->{username}, 'account.remove.cleanup') }
                    if defined($fleet_inventory) && eval { $fleet_inventory->can('audit_denial') };
                $response = _not_authorized();
            } elsif (!defined($fleet_inventory)) {
                $response = { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            } else {
                my $cleanup_response = eval { $fleet_inventory->account_removed($request->{username}) };
                $response = ref($cleanup_response) eq 'HASH' ? $cleanup_response
                    : { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            }
        }
        if ($request->{operation} eq 'fleet.diagnostics') {
            my $action = 'diagnostics.' . $request->{command_class};
            if ($peer_uid != 0) {
                eval { $fleet_inventory->audit_denial($peer_uid, $request->{username}, $action) }
                    if defined($fleet_inventory) && eval { $fleet_inventory->can('audit_denial') };
                $response = _not_authorized();
            } elsif (!defined($fleet_inventory)) {
                $response = { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            } else {
                my $diagnostics_response = eval {
                    $fleet_inventory->diagnostics($request->{username}, $request->{command_class})
                };
                $response = ref($diagnostics_response) eq 'HASH' ? $diagnostics_response
                    : { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            }
        }
        if ($request->{operation} eq 'fleet.support_export') {
            if ($peer_uid != 0) {
                eval { $fleet_inventory->audit_denial($peer_uid, $request->{username}, 'diagnostics.export') }
                    if defined($fleet_inventory) && eval { $fleet_inventory->can('audit_denial') };
                $response = _not_authorized();
            } elsif (!defined($fleet_inventory)) {
                $response = { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            } else {
                my $export = eval { $fleet_inventory->support_export($request->{username}) };
                $response = ref($export) eq 'HASH' ? $export
                    : { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            }
        }
        if ($request->{operation} eq 'fleet.command') {
            if ($peer_uid != 0) {
                eval { $fleet_inventory->audit_denial($peer_uid, $request->{username}, 'cli.execute') }
                    if defined($fleet_inventory) && eval { $fleet_inventory->can('audit_denial') };
                $response = _not_authorized();
            } elsif (!defined($fleet_inventory)) {
                $response = { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            } else {
                my $command_response = eval { $fleet_inventory->execute_command($request->{username}, $request->{command}) };
                $response = ref($command_response) eq 'HASH' ? $command_response
                    : { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            }
        }
        if ($request->{operation} eq 'fleet.recovery.scan'
            || $request->{operation} eq 'fleet.recovery.repair') {
            my $action = $request->{operation} eq 'fleet.recovery.scan' ? 'recovery.scan'
                : $request->{repair} eq 'config_rebuild' ? 'recovery.config_rebuild'
                : $request->{repair} eq 'config_reset' ? 'recovery.config_reset'
                : $request->{repair} eq 'ownership_fix' ? 'recovery.ownership_fix' : 'recovery.start';
            if ($peer_uid != 0) {
                eval { $fleet_inventory->audit_denial($peer_uid, $request->{username}, $action) }
                    if defined($fleet_inventory) && eval { $fleet_inventory->can('audit_denial') };
                $response = _not_authorized();
            } elsif (!defined($fleet_inventory)) {
                $response = { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            } else {
                my $recovery_response = eval {
                    $request->{operation} eq 'fleet.recovery.scan'
                        ? $fleet_inventory->recovery_scan($request->{username})
                        : $fleet_inventory->recovery_repair($request->{username}, $request->{repair})
                };
                $response = ref($recovery_response) eq 'HASH' ? $recovery_response
                    : { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            }
        }
        if ($request->{operation} eq 'fleet.auth.rotate') {
            if ($peer_uid != 0) {
                eval { $fleet_inventory->audit_denial($peer_uid, $request->{username}, 'auth.rotate') }
                    if defined($fleet_inventory) && eval { $fleet_inventory->can('audit_denial') };
                $response = _not_authorized();
            } elsif (!defined($fleet_inventory)) {
                $response = { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            } else {
                my $rotation_response = eval { $fleet_inventory->rotate_auth($request->{username}) };
                $response = ref($rotation_response) eq 'HASH' ? $rotation_response
                    : { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            }
        }
        if ($request->{operation} eq 'fleet.control') {
            if ($peer_uid != 0) {
                eval { $fleet_inventory->audit_denial($peer_uid, $request->{username}, $request->{action}) }
                    if defined($fleet_inventory) && eval { $fleet_inventory->can('audit_denial') };
                $response = _not_authorized();
            } elsif (!defined($fleet_inventory)) {
                $response = { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            } else {
                my $control_response = eval {
                    $fleet_inventory->control($request->{username}, $request->{action})
                };
                $response = ref($control_response) eq 'HASH' ? $control_response
                    : { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            }
        }
        if ($request->{operation} eq 'fleet.settings.preview'
            || $request->{operation} eq 'fleet.settings.apply') {
            if ($peer_uid != 0) {
                eval { $fleet_inventory->audit_denial($peer_uid, $request->{username}, 'instance.configure') }
                    if defined($fleet_inventory) && eval { $fleet_inventory->can('audit_denial') };
                $response = _not_authorized();
            } elsif (!defined($fleet_inventory)) {
                $response = { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            } else {
                my $settings_response = eval {
                    $request->{operation} eq 'fleet.settings.preview'
                        ? $fleet_inventory->settings_preview($request->{username})
                        : $fleet_inventory->settings_apply($request->{username}, $request->{revision}, {
                            memory_mib => $request->{memory_mib},
                            maxmemory_policy => $request->{maxmemory_policy},
                            maxclients => $request->{maxclients}, timeout => $request->{timeout},
                        })
                };
                $response = ref($settings_response) eq 'HASH' ? $settings_response
                    : { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            }
        }
        if ($request->{operation} eq 'fleet.backup.create' || $request->{operation} eq 'fleet.backup.restore') {
            my $action = $request->{operation} eq 'fleet.backup.create' ? 'backup.create' : 'backup.restore';
            if ($peer_uid != 0) {
                eval { $fleet_inventory->audit_denial($peer_uid, $request->{username}, $action) }
                    if defined($fleet_inventory) && eval { $fleet_inventory->can('audit_denial') };
                $response = _not_authorized();
            } elsif (!defined($fleet_inventory)) {
                $response = { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            } else {
                my $backup_response = eval {
                    $fleet_inventory->backup($request->{username}, $action, $request->{backup_id})
                };
                $response = ref($backup_response) eq 'HASH' ? $backup_response
                    : { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            }
        }
        if ($request->{operation} eq 'fleet.backup.batch.create' || $request->{operation} eq 'fleet.backup.batch.restore') {
            my $action = $request->{operation} eq 'fleet.backup.batch.create' ? 'create' : 'restore';
            if ($peer_uid != 0) {
                if (defined($fleet_inventory) && eval { $fleet_inventory->can('audit_denial') }) {
                    for my $target (@{$request->{targets}}) {
                        eval { $fleet_inventory->audit_denial($peer_uid, $target->{username}, 'backup.batch.' . $action) };
                    }
                }
                $response = _not_authorized();
            } elsif (!defined($fleet_inventory)) {
                $response = { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            } else {
                my $batch_response = eval {
                    $fleet_inventory->backup_batch($action, $request->{targets})
                };
                $response = ref($batch_response) eq 'HASH' ? $batch_response
                    : { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            }
        }
        if ($request->{operation} eq 'fleet.migrate') {
            if ($peer_uid != 0) {
                eval { $fleet_inventory->audit_denial($peer_uid, $request->{username}, 'migration.to-valkey') }
                    if defined($fleet_inventory) && eval { $fleet_inventory->can('audit_denial') };
                $response = _not_authorized();
            } elsif (!defined($fleet_inventory)) {
                $response = { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            } else {
                my $migration_response = eval {
                    $fleet_inventory->migrate($request->{username}, $request->{target_backend}, $request->{writes_quiesced})
                };
                $response = ref($migration_response) eq 'HASH' ? $migration_response
                    : { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            }
        }
        if ($request->{operation} eq 'fleet.migration.preflight') {
            if ($peer_uid != 0) {
                eval { $fleet_inventory->audit_denial($peer_uid, $request->{username}, 'migration.preflight') }
                    if defined($fleet_inventory) && eval { $fleet_inventory->can('audit_denial') };
                $response = _not_authorized();
            } elsif (!defined($fleet_inventory)) {
                $response = { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            } else {
                my $preflight_response = eval { $fleet_inventory->migration_preflight($request->{username}) };
                $response = ref($preflight_response) eq 'HASH' ? $preflight_response
                    : { error => 'operation_failed', success => JSON::PP::false, version => 1 };
            }
        }

        my $account = defined($resolver) ? eval { $resolver->resolve_account($peer_uid) } : undef;
        if (defined($response)) {
            # Root-only fleet operations are handled above and never fall through to account operations.
        } elsif (ref($account) eq 'HASH' && $request->{operation} eq 'identity') {
            $response = { success => JSON::PP::true, username => $account->{name}, version => 1 };
        } elsif (ref($account) eq 'HASH' && defined($instance_manager)) {
            $response = eval {
                $instance_manager->dispatch(
                    $request->{operation}, $account, $request->{preset},
                    $request->{operation} eq 'instance.configure' ? {
                        maxclients => $request->{maxclients},
                        maxmemory_policy => $request->{maxmemory_policy},
                        memory_mib => $request->{memory_mib},
                        timeout => $request->{timeout},
                    } : undef,
                    $request->{operation} eq 'backup.restore' ? $request->{backup_id} : undef,
                    $request->{operation} eq 'metrics.history' ? $request->{range} : undef,
                    $request->{expected_backend},
                )
            };
            $response = { error => 'operation_failed', success => JSON::PP::false, version => 1 }
                if ref($response) ne 'HASH';
            _emit_operation_event($event_emitter, $request, $response, $instance_manager, $account);
            eval {
                $instance_manager->audit_account_operation(
                    $peer_uid, $account, $request->{operation}, $response,
                ) if eval { $instance_manager->can('audit_account_operation') };
            };
        } else {
            $response = { error => 'not_authorized', success => JSON::PP::false, version => 1 };
        }
    }

    return encode_response($response);
}

1;
