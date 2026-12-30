package Orm::Broker::Server;
use strict;
use warnings;
use Errno qw(EAGAIN EWOULDBLOCK EINTR ENOENT);
use Fcntl qw(FD_CLOEXEC F_GETFD F_GETFL F_SETFD F_SETFL O_NONBLOCK O_RDONLY O_NOFOLLOW :flock :mode);
use Cwd qw(realpath);
use File::Basename qw(dirname);
use IO::Select;
use IO::Socket::UNIX;
use JSON::PP ();
use POSIX qw(WNOHANG);
use Socket qw(SOCK_STREAM);
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
use Orm::Broker::AccountResolver;
use Orm::Broker::Handler;
use Orm::Broker::PeerCredentials;
use Orm::Broker::InstanceManager;
use Orm::Broker::FleetInventory;
use Orm::Broker::MaintenanceWorker;
use Orm::Broker::MaintenanceDenialAudit;
use Orm::Broker::FleetBackupJobStore;
use Orm::Broker::ProviderPolicy;
use Orm::Broker::ProviderEventConfig;
use Orm::Broker::ProviderEventQueue;
use Orm::Broker::ProviderEventEmitter;
use Orm::Broker::Protocol qw(max_frame_bytes encode_response);

my $MAX_CLIENTS = 64;
my $CLIENT_TIMEOUT_SECONDS = 5;
my $IDENTITY_RATE_LIMIT_PER_SECOND = 16;
my $MUTATION_RATE_LIMIT_PER_SECOND = 2;
my $PERSISTENCE_REPLY_LIMIT = 1024;
my $PERSISTENCE_DEADLINE_SECONDS = 12;
my $MAX_PERSISTENCE_WORKERS = 4;
my @persistence_reap_pids;
my $MAINTENANCE_REQUEST_DEADLINE_SECONDS = 12;

sub run {
    my ($class, %args) = @_;
    my $socket_path = $args{socket_path} // '/run/orm/broker.sock';
    my $account_root = $args{account_root} // '/var/cpanel/users';
    my $maintenance_lock_path = $args{maintenance_lock_path} // '/var/cpanel/orm/updates/maintenance.lock';
    my $maintenance_marker_path = $args{maintenance_marker_path} // '/var/cpanel/orm/updates/maintenance.json';
    my $lifecycle_lock_path = $args{lifecycle_lock_path} // '/run/lock/orm-lifecycle.lock';
    die "ORM broker requires Linux\n" if $^O ne 'linux';
    die "ORM broker must run as root\n" if $> != 0;
    die "ORM broker socket path must be absolute\n" if $socket_path !~ m{\A/};
    die "ORM broker account root must be absolute\n" if $account_root !~ m{\A/};

    my $runtime_dir = $socket_path;
    $runtime_dir =~ s{/[^/]+\z}{};
    my @directory_stat = lstat($runtime_dir);
    die "ORM broker runtime directory is not trusted\n"
        if !@directory_stat || !S_ISDIR($directory_stat[2])
        || $directory_stat[4] != 0 || ($directory_stat[2] & 0022) != 0;
    die "ORM broker socket path already exists\n" if lstat($socket_path);

    my $resolver = Orm::Broker::AccountResolver->new(account_root => $account_root);
    my $event_config = Orm::Broker::ProviderEventConfig->new();
    my $event_queue = Orm::Broker::ProviderEventQueue->new();
    my $event_emitter = Orm::Broker::ProviderEventEmitter->new(
        config_store => $event_config,
        queue => $event_queue,
    );
    my $provider_policy = Orm::Broker::ProviderPolicy->new(event_emitter => $event_emitter);
    my $instance_manager = Orm::Broker::InstanceManager->new(
        resolver => $resolver,
        provider_policy => $provider_policy,
        quota_lock_path => "$runtime_dir/reseller-quota.lock",
    );
    my $fleet_inventory = Orm::Broker::FleetInventory->new(
        resolver => $resolver,
        instance_manager => $instance_manager,
        provider_policy => $provider_policy,
    );
    my $fleet_backup_job_store = Orm::Broker::FleetBackupJobStore->new();
    # Hold shared admission from before bind through listener validation. This
    # fences systemd restarts across the socket creation window.
    my $server = _with_maintenance_admission(
        $maintenance_lock_path, $maintenance_marker_path, 0, 0,
        sub {
            my $old_umask = umask(0111);
            my $listener = IO::Socket::UNIX->new(
                Type => SOCK_STREAM,
                Local => $socket_path,
                Listen => $MAX_CLIENTS,
            );
            umask($old_umask);
            die "ORM broker could not create its socket\n" if !$listener;
            chmod(0666, $socket_path) or die "ORM broker could not set socket permissions\n";
            chown(0, 0, $socket_path) or die "ORM broker could not set socket ownership\n";

            my @socket_stat = lstat($socket_path);
            die "ORM broker socket failed ownership validation\n"
                if !@socket_stat || !S_ISSOCK($socket_stat[2])
                || $socket_stat[4] != 0 || ($socket_stat[2] & 0777) != 0666;

            my $listener_flags = fcntl($listener, F_GETFL, 0);
            die "ORM broker could not configure its listener\n" if !defined($listener_flags)
                || !fcntl($listener, F_SETFL, $listener_flags | O_NONBLOCK);
            return $listener;
        }, 1, $lifecycle_lock_path
    );
    die "ORM broker startup is blocked by maintenance or unsafe admission state\n"
        if !defined($server);

    my $selector = IO::Select->new($server);
    my %clients;
    my %persistence_jobs;
    my %rates;
    my $last_rate_prune = clock_gettime(CLOCK_MONOTONIC);
    my ($maintenance_worker, $maintenance_pending, $maintenance_state);
    my $denial_budget = Orm::Broker::MaintenanceDenialAudit->new();
    # Spawn before serving any client. A failed or dead audit worker never
    # changes a rejection response; retries run only on an idle event-loop
    # tick after cooldown, never in the denied request path.
    my $denial_worker = Orm::Broker::MaintenanceDenialAudit->spawn(sub {
        return _acquire_maintenance_admission(
            $maintenance_lock_path, $maintenance_marker_path, 0, 0
        );
    });
    my $denial_pending;
    my $denial_next_spawn = clock_gettime(CLOCK_MONOTONIC) + 60;

    while (1) {
        _reap_persistence_children();
        my $now = clock_gettime(CLOCK_MONOTONIC);
        _progress_persistence_jobs($selector, \%clients, \%persistence_jobs, $now);
        if ($denial_pending && $now >= $denial_pending->{deadline}) {
            $selector->remove($denial_worker->{socket}) if defined($denial_worker->{socket});
            $denial_worker->stop();
            $denial_pending = undef;
            $denial_budget->cooldown($now);
            $denial_next_spawn = $now + 60;
        }
        if ($denial_worker && !$denial_pending && $denial_worker->reap()) {
            $denial_worker = undef;
            $denial_budget->cooldown($now);
            $denial_next_spawn = $now + 60;
        }
        if (!$denial_worker && !$denial_pending && !$maintenance_pending
            && $now >= $denial_next_spawn) {
            # The worker proves all inherited FDs closed before its gate is
            # released, including clients held open across this idle tick.
            $denial_worker = Orm::Broker::MaintenanceDenialAudit->spawn(sub {
                return _acquire_maintenance_admission(
                    $maintenance_lock_path, $maintenance_marker_path, 0, 0
                );
            });
            $denial_next_spawn = clock_gettime(CLOCK_MONOTONIC) + 60;
        }
        if ($maintenance_pending && $now >= $maintenance_pending->{deadline}) {
            $selector->remove($maintenance_worker->{socket}) if defined($maintenance_worker->{socket});
            $maintenance_worker->stop();
            _maintenance_failed($selector, \%clients, $maintenance_pending);
            $maintenance_pending = undef;
            $maintenance_state = undef;
        }
        if ($maintenance_worker && !$maintenance_pending && $maintenance_worker->reap()) {
            $maintenance_worker = undef;
            $maintenance_state = undef;
        }
        if ($denial_worker && !$denial_pending && !$maintenance_pending
            && $denial_budget->root_pending($now)) {
            _queue_maintenance_denial_audit($selector, $denial_budget,
                $denial_worker, \$denial_pending, \$denial_next_spawn,
                0, 'R', $now);
        }
        for my $fd (keys %clients) {
            next if $maintenance_pending && $fd == $maintenance_pending->{fd};
            if (!$clients{$fd}->{persistence_pending}
                && $now - $clients{$fd}->{accepted_at} > $CLIENT_TIMEOUT_SECONDS) {
                _close_client($selector, \%clients, $fd);
            }
        }

        my @readable = $selector->can_read(0.1);
        for my $ready (@readable) {
            next if !defined(fileno($ready));
            if ($denial_pending && defined($denial_worker->{socket})
                && fileno($ready) == fileno($denial_worker->{socket})) {
                my ($status, $reply) = $denial_worker->read_reply();
                next if $status eq 'pending';
                $selector->remove($denial_worker->{socket});
                if ($status ne 'ready' || $reply !~ /\A[AF]\n\z/
                    || clock_gettime(CLOCK_MONOTONIC) >= $denial_pending->{deadline}
                    || !$denial_worker->acknowledge_reply()) {
                    $denial_worker->stop();
                    $denial_budget->cooldown(clock_gettime(CLOCK_MONOTONIC));
                    $denial_next_spawn = clock_gettime(CLOCK_MONOTONIC) + 60;
                }
                $denial_pending = undef;
                next;
            }
            if ($maintenance_pending && defined($maintenance_worker->{socket})
                && fileno($ready) == fileno($maintenance_worker->{socket})) {
                my ($status, $reply) = $maintenance_worker->read_reply();
                next if $status eq 'pending';
                my $validated = $status eq 'ready' && clock_gettime(CLOCK_MONOTONIC) < $maintenance_pending->{deadline}
                    ? Orm::Broker::MaintenanceWorker->validate_reply(
                        $reply, $maintenance_pending->{request}, $maintenance_state)
                    : undef;
                $selector->remove($maintenance_worker->{socket});
                if (!$validated) {
                    $maintenance_worker->stop();
                    _maintenance_failed($selector, \%clients, $maintenance_pending);
                    $maintenance_state = undef;
                } else {
                    $maintenance_state = $validated->{state};
                    _write_and_close_encoded($selector, \%clients,
                        $maintenance_pending->{fd}, $validated->{raw});
                    # The child retains shared update admission until the
                    # parent has handled the client reply. A failed ACK
                    # retires its private cursor and releases the lock by
                    # killing the confirmed worker group.
                    if ($validated->{retire} || !$maintenance_worker->acknowledge_reply()) {
                        $maintenance_worker->stop();
                        $maintenance_state = undef;
                    }
                }
                $maintenance_pending = undef;
                next;
            }
            if (fileno($ready) == fileno($server)) {
                my $client = $server->accept();
                next if !$client;
                if (scalar(keys %clients) >= $MAX_CLIENTS) {
                    close($client);
                    next;
                }

                my $uid = Orm::Broker::PeerCredentials->uid_from_socket($client);
                if (!defined($uid)) {
                    close($client);
                    next;
                }
                my $flags = fcntl($client, F_GETFL, 0);
                if (!defined($flags) || !fcntl($client, F_SETFL, $flags | O_NONBLOCK)) {
                    close($client);
                    next;
                }

                my $fd = fileno($client);
                $clients{$fd} = {
                    socket => $client,
                    uid => $uid,
                    buffer => '',
                    accepted_at => $now,
                };
                $selector->add($client);
                next;
            }

            my $fd = fileno($ready);
            if (exists($persistence_jobs{$fd})) {
                my $job = $persistence_jobs{$fd};
                my $reply_state = _read_persistence_job($job);
                if ($reply_state eq 'eof') {
                    # EOF can precede _exit(0). Keep the request pending until
                    # the nonblocking reap proves the worker's exit status.
                    $selector->remove($job->{reader});
                } elsif ($reply_state eq 'error') {
                    _finish_persistence_job($selector, \%clients, \%persistence_jobs, $fd, undef);
                }
                next;
            }
            next if !exists($clients{$fd});
            my $chunk = '';
            my $read_bytes = sysread($ready, $chunk, max_frame_bytes() + 1);
            if (!defined($read_bytes)) {
                next if $! == EAGAIN || $! == EWOULDBLOCK || $! == EINTR;
                _close_client($selector, \%clients, $fd);
                next;
            }
            if ($read_bytes == 0) {
                my $frame = $clients{$fd}->{buffer};
                my $request = Orm::Broker::Protocol::parse_request($frame);
                if (!$request) {
                    _write_and_close($selector, \%clients, $fd, {
                        error => 'invalid_request', success => JSON::PP::false, version => 1,
                    });
                    next;
                }
                # Other handlers may block in NSS or systemd. While a page is
                # pending, serve only bounded rejection frames so the parent's
                # monotonic worker deadline remains authoritative.
                if ($maintenance_pending) {
                    _write_and_close($selector, \%clients, $fd, {
                        error => 'operation_in_progress', success => JSON::PP::false, version => 1,
                    });
                    next;
                }
                my $peer_uid = $clients{$fd}->{uid};
                my $maintenance_request = $request->{operation}
                    =~ /\Afleet\.maintenance\.(?:start|next|cancel)\z/;
                my $persistence_request = $request->{operation} eq 'fleet.persistence.status';
                my $root_maintenance = $peer_uid == 0 && $maintenance_request;
                my $maintenance_deadline = $root_maintenance
                    ? clock_gettime(CLOCK_MONOTONIC) + $MAINTENANCE_REQUEST_DEADLINE_SECONDS
                    : undef;
                # Fleet pages and persistence reads acquire admission in their
                # bounded children. Denied maintenance audits use a private child.
                # Other operations keep the existing parent-side fence.
                my $child_admission = $maintenance_request || $persistence_request;
                my $admission_lock = $child_admission ? undef : _acquire_maintenance_admission(
                    $maintenance_lock_path, $maintenance_marker_path, 0, 0
                );
                if (!$child_admission && !defined($admission_lock)) {
                    _close_client($selector, \%clients, $fd);
                    next;
                }
                my $limit = $request->{operation} eq 'identity'
                    ? $IDENTITY_RATE_LIMIT_PER_SECOND
                    : $request->{operation} eq 'fleet.list' || $request->{operation} eq 'fleet.search' || $request->{operation} eq 'fleet.backup.plan' || $request->{operation} eq 'fleet.backup.job.status' || $request->{operation} eq 'fleet.backup.job.history' || $request->{operation} eq 'fleet.backup.job.capabilities' || $request->{operation} eq 'fleet.summary' || $request->{operation} eq 'fleet.summary.v2' || $request->{operation} eq 'fleet.summary.v3' || $request->{operation} eq 'fleet.history'
                        || $request->{operation} =~ /\Afleet\.maintenance\.(?:start|next|cancel)\z/
                        || $request->{operation} eq 'fleet.diagnostics' || $request->{operation} eq 'fleet.support_export'
                        || $request->{operation} eq 'fleet.transport.status'
                        || $request->{operation} eq 'fleet.persistence.status'
                        || $request->{operation} eq 'fleet.settings.preview'
                        || $request->{operation} eq 'fleet.migration.preflight'
                        || $request->{operation} eq 'fleet.recovery.scan'
                        || $request->{operation} eq 'provider.resellers' ? 1
                    : ($request->{operation} eq 'instance.status' || $request->{operation} eq 'instance.metrics'
                        || $request->{operation} eq 'provider.cache.install.allowed'
                        || $request->{operation} eq 'metrics.history') ? 4
                    : ($request->{operation} eq 'instance.auth.rotate' || $request->{operation} eq 'instance.auth.disable'
                        || $request->{operation} eq 'backup.create' || $request->{operation} eq 'backup.restore'
                        || $request->{operation} eq 'fleet.control'
                        || $request->{operation} eq 'fleet.settings.apply'
                        || $request->{operation} eq 'fleet.backup.create'
                        || $request->{operation} eq 'fleet.backup.restore'
                        || $request->{operation} eq 'fleet.backup.job.submit'
                        || $request->{operation} =~ /\Afleet\.backup\.batch\./
                        || $request->{operation} eq 'fleet.auto_provision'
                        || $request->{operation} eq 'fleet.account_removed'
                        || $request->{operation} eq 'fleet.migrate'
                        || $request->{operation} eq 'fleet.auth.rotate'
                        || $request->{operation} eq 'fleet.recovery.repair') ? 1
                    : $MUTATION_RATE_LIMIT_PER_SECOND;
                my $rate_window = ($request->{operation} eq 'instance.auth.rotate' || $request->{operation} eq 'instance.auth.disable'
                    || $request->{operation} eq 'fleet.auto_provision'
                    || $request->{operation} eq 'fleet.account_removed') ? 60
                    : $request->{operation} eq 'fleet.diagnostics' || $request->{operation} eq 'fleet.command'
                        || $request->{operation} eq 'fleet.transport.status'
                        || $request->{operation} eq 'fleet.persistence.status'
                        || $request->{operation} eq 'fleet.settings.preview'
                        || $request->{operation} eq 'fleet.settings.apply'
                        || $request->{operation} eq 'fleet.migration.preflight' ? 5
                    : $request->{operation} eq 'fleet.support_export' ? 10
                    : ($request->{operation} eq 'fleet.maintenance.start' || $request->{operation} eq 'fleet.backup.job.submit') ? 5
                    : $request->{operation} eq 'fleet.recovery.scan' ? 15
                    : ($request->{operation} eq 'fleet.migrate' || $request->{operation} eq 'fleet.auth.rotate'
                    || $request->{operation} eq 'fleet.recovery.repair') ? 60 : 1;
                my $root_read = _root_operation_allowed($request->{operation});
                my $rate_bucket = _rate_bucket_for($request, $rate_window);
                if (!_rate_allowed(\%rates, $peer_uid, $now, $limit, $root_read, $rate_window, $rate_bucket)) {
                    if ($maintenance_request) {
                        _write_and_close($selector, \%clients, $fd, {
                            error => 'rate_limited', success => JSON::PP::false, version => 1,
                        });
                        _queue_maintenance_denial_audit($selector, $denial_budget,
                            $denial_worker, \$denial_pending, \$denial_next_spawn,
                            $peer_uid, 'R', clock_gettime(CLOCK_MONOTONIC));
                        next;
                    }
                    if ($request->{operation} eq 'fleet.diagnostics') {
                        my $action = 'diagnostics.' . $request->{command_class};
                        eval { $fleet_inventory->audit_rate_limited($peer_uid, $request->{username}, $action) }
                            if defined($fleet_inventory) && eval { $fleet_inventory->can('audit_rate_limited') };
                    } elsif ($request->{operation} eq 'fleet.support_export') {
                        eval { $fleet_inventory->audit_rate_limited($peer_uid, $request->{username}, 'diagnostics.export') }
                            if defined($fleet_inventory) && eval { $fleet_inventory->can('audit_rate_limited') };
                    } elsif ($request->{operation} eq 'fleet.settings.apply') {
                        eval { $fleet_inventory->audit_rate_limited($peer_uid, $request->{username}, 'instance.configure') }
                            if defined($fleet_inventory) && eval { $fleet_inventory->can('audit_rate_limited') };
                    } elsif ($request->{operation} eq 'fleet.command') {
                        eval { $fleet_inventory->audit_rate_limited($peer_uid, $request->{username}, 'cli.execute') }
                            if defined($fleet_inventory) && eval { $fleet_inventory->can('audit_rate_limited') };
                    } elsif ($request->{operation} eq 'fleet.recovery.scan'
                        || $request->{operation} eq 'fleet.recovery.repair') {
                        my $action = $request->{operation} eq 'fleet.recovery.scan'
                            ? 'recovery.scan'
                            : $request->{repair} eq 'config_rebuild' ? 'recovery.config_rebuild'
                            : $request->{repair} eq 'config_reset' ? 'recovery.config_reset'
                            : $request->{repair} eq 'ownership_fix' ? 'recovery.ownership_fix' : 'recovery.start';
                        eval { $fleet_inventory->audit_rate_limited($peer_uid, $request->{username}, $action) }
                            if defined($fleet_inventory) && eval { $fleet_inventory->can('audit_rate_limited') };
                    } elsif ($request->{operation} eq 'fleet.auth.rotate') {
                        eval { $fleet_inventory->audit_rate_limited($peer_uid, $request->{username}, 'auth.rotate') }
                            if defined($fleet_inventory) && eval { $fleet_inventory->can('audit_rate_limited') };
                    } elsif ($request->{operation} eq 'fleet.migration.preflight') {
                        eval { $fleet_inventory->audit_rate_limited($peer_uid, $request->{username}, 'migration.preflight') }
                            if defined($fleet_inventory) && eval { $fleet_inventory->can('audit_rate_limited') };
                    }
                    _write_and_close($selector, \%clients, $fd, {
                        error => 'rate_limited', success => JSON::PP::false, version => 1,
                    });
                    close($admission_lock) if defined($admission_lock);
                    next;
                }
                if ($maintenance_request && !$root_maintenance) {
                    _write_and_close($selector, \%clients, $fd, {
                        error => 'not_authorized', success => JSON::PP::false, version => 1,
                    });
                    _queue_maintenance_denial_audit($selector, $denial_budget,
                        $denial_worker, \$denial_pending, \$denial_next_spawn,
                        $peer_uid, 'D', clock_gettime(CLOCK_MONOTONIC));
                    next;
                }
                if ($root_maintenance) {
                    if (clock_gettime(CLOCK_MONOTONIC) >= $maintenance_deadline) {
                        _write_and_close($selector, \%clients, $fd, {
                            error => 'operation_failed', success => JSON::PP::false, version => 1,
                        });
                        next;
                    }
                    if (!$maintenance_worker) {
                        $maintenance_worker = Orm::Broker::MaintenanceWorker->spawn(sub {
                            my $worker_resolver = Orm::Broker::AccountResolver->new(account_root => $account_root);
                            my $worker_policy = Orm::Broker::ProviderPolicy->new();
                            my $worker_manager = Orm::Broker::InstanceManager->new(
                                resolver => $worker_resolver, provider_policy => $worker_policy,
                                quota_lock_path => "$runtime_dir/reseller-quota.lock",
                            );
                            return Orm::Broker::FleetInventory->new(
                                resolver => $worker_resolver, instance_manager => $worker_manager,
                                provider_policy => $worker_policy,
                            );
                        }, sub {
                            return _acquire_maintenance_admission(
                                $maintenance_lock_path, $maintenance_marker_path, 0, 0
                            );
                        });
                    }
                    if (!$maintenance_worker || $maintenance_worker->{dead}
                        || clock_gettime(CLOCK_MONOTONIC) >= $maintenance_deadline
                        || !$maintenance_worker->send_request($frame)) {
                        $maintenance_worker->stop() if $maintenance_worker;
                        _write_and_close($selector, \%clients, $fd, {
                            error => 'operation_failed', success => JSON::PP::false, version => 1,
                        });
                        $maintenance_state = undef;
                        next;
                    }
                    $selector->remove($clients{$fd}->{socket});
                    $selector->add($maintenance_worker->{socket});
                    $maintenance_pending = {
                        fd => $fd, request => $request, deadline => $maintenance_deadline,
                    };
                    next;
                }
                if ($persistence_request) {
                    # Preserve the fixed denial after the normal account rate
                    # check. Only a verified root peer may start a worker.
                    if ($peer_uid != 0) {
                        _write_and_close($selector, \%clients, $fd, {
                            error => 'not_authorized', success => JSON::PP::false, version => 1,
                        });
                        next;
                    }
                    my $job = scalar(keys %persistence_jobs) < $MAX_PERSISTENCE_WORKERS
                        ? _start_persistence_job($request->{username}, $fd, sub {
                            return _acquire_maintenance_admission(
                                $maintenance_lock_path, $maintenance_marker_path, 0, 0
                            );
                        }, sub {
                            return Orm::Broker::Handler->handle_frame(
                                $frame, $peer_uid, $resolver, $instance_manager, $fleet_inventory,
                                $event_config, $event_queue, $event_emitter
                            );
                        }) : undef;
                    if (defined($job)) {
                        $clients{$fd}->{persistence_pending} = 1;
                        $selector->remove($ready);
                        my $worker_fd = fileno($job->{reader});
                        $persistence_jobs{$worker_fd} = $job;
                        $selector->add($job->{reader});
                        next;
                    }
                    _write_and_close($selector, \%clients, $fd, {
                        error => 'operation_failed', success => JSON::PP::false, version => 1,
                    });
                    next;
                }
                my $response = Orm::Broker::Handler->handle_frame(
                    $frame, $peer_uid, $resolver, $instance_manager, $fleet_inventory,
                    $event_config, $event_queue, $event_emitter, $fleet_backup_job_store
                );
                close($admission_lock);
                _write_and_close_encoded($selector, \%clients, $fd, $response);
                next;
            }

            $clients{$fd}->{buffer} .= $chunk;
            if (length($clients{$fd}->{buffer}) > max_frame_bytes()) {
                _write_and_close($selector, \%clients, $fd, {
                    error => 'invalid_request', success => JSON::PP::false, version => 1,
                });
                next;
            }
            if (index($clients{$fd}->{buffer}, "\n") >= 0) {
                my $newline = index($clients{$fd}->{buffer}, "\n");
                if ($newline != length($clients{$fd}->{buffer}) - 1) {
                    _write_and_close($selector, \%clients, $fd, {
                        error => 'invalid_request', success => JSON::PP::false, version => 1,
                    });
                    next;
                }
            }
        }

        if ($now - $last_rate_prune > 60) {
            for my $uid (keys %rates) {
                delete $rates{$uid} if $now - $rates{$uid}->{started_at} > 60;
            }
            $last_rate_prune = $now;
        }
    }
}

# Match the package lifecycle's unresolved transaction prefixes, including
# incomplete snapshots and dangling links. Hidden retired workspaces are final.
sub _uninstall_pending {
    my ($directory) = @_;
    opendir(my $entries, $directory) or return 1;
    local $! = 0;
    while (defined(my $name = readdir($entries))) {
        if ($name =~ /\Auninstall-(?:transaction|timer-journal)/) {
            closedir($entries);
            return 1;
        }
    }
    my $failed = 0 + $!;
    return !closedir($entries) || $failed;
}

sub _acquire_maintenance_admission {
    my ($lock_path, $marker_path, $expected_uid, $expected_gid, $allow_startup, $lifecycle_lock_path) = @_;
    $expected_uid = 0 if !defined($expected_uid);
    $expected_gid = 0 if !defined($expected_gid);
    return undef if !defined($lock_path) || !defined($marker_path)
        || $lock_path !~ m{\A/} || $marker_path !~ m{\A/}
        || $lock_path =~ m{//|(?:\A|/)\.\.?(/|\z)}
        || $marker_path =~ m{//|(?:\A|/)\.\.?(/|\z)}
        || dirname($lock_path) ne dirname($marker_path);

    my $directory = dirname($lock_path);
    my @directory_stat = lstat($directory);
    my $directory_real = realpath($directory);
    return undef if !@directory_stat || !S_ISDIR($directory_stat[2])
        || $directory_stat[4] != $expected_uid || $directory_stat[5] != $expected_gid
        || ($directory_stat[2] & 07777) != 0700
        || !defined($directory_real) || $directory_real ne $directory;

    sysopen(my $lock, $lock_path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or return undef;
    my @opened = stat($lock);
    my @path = lstat($lock_path);
    if (!@opened || !@path || !S_ISREG($opened[2]) || !S_ISREG($path[2])
        || $opened[0] != $path[0] || $opened[1] != $path[1]
        || $opened[4] != $expected_uid || $opened[5] != $expected_gid
        || $path[4] != $expected_uid || $path[5] != $expected_gid
        || $opened[3] != 1 || $path[3] != 1
        || ($opened[2] & 07777) != 0600 || ($path[2] & 07777) != 0600
        || !flock($lock, LOCK_SH | LOCK_NB)) {
        close($lock);
        return undef;
    }

    # Recovery can bind a listener before final verification. Requests and
    # one-shot workers must stay fenced even if the uninstaller dies.
    if (!$allow_startup && _uninstall_pending($directory)) {
        close($lock);
        return undef;
    }
    my @marker = lstat($marker_path);
    if (@marker) {
        if (!$allow_startup || !_maintenance_startup_authorized(
            $lock_path, $marker_path, $lifecycle_lock_path // '/run/lock/orm-lifecycle.lock',
            $expected_uid, $expected_gid
        )) {
            close($lock);
            return undef;
        }
    } elsif (!$!{ENOENT}) {
        close($lock);
        return undef;
    }
    return $lock;
}

sub _with_maintenance_admission {
    my ($lock_path, $marker_path, $expected_uid, $expected_gid, $action, $allow_startup, $lifecycle_lock_path) = @_;
    return undef if ref($action) ne 'CODE';
    my $lock = _acquire_maintenance_admission(
        $lock_path, $marker_path, $expected_uid, $expected_gid, $allow_startup, $lifecycle_lock_path
    );
    return undef if !defined($lock);

    my ($result, $succeeded);
    my $error;
    {
        local $@;
        $succeeded = eval {
            $result = $action->();
            1;
        };
        $error = $@;
    }
    my $closed = close($lock);
    die $error if !$succeeded;
    die "ORM broker could not release its maintenance admission lock\n" if !$closed;
    return $result;
}

sub _private_json_record {
    my ($path, $expected_uid, $expected_gid, $mode, $limit, $schema) = @_;
    sysopen(my $file, $path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or return;
    my @opened = stat($file);
    my @named = lstat($path);
    if (!@opened || !@named || !S_ISREG($opened[2]) || !S_ISREG($named[2])
        || $opened[0] != $named[0] || $opened[1] != $named[1]
        || $opened[4] != $expected_uid || $opened[5] != $expected_gid
        || $named[4] != $expected_uid || $named[5] != $expected_gid
        || $opened[3] != 1 || $named[3] != 1
        || ($opened[2] & 07777) != $mode || ($named[2] & 07777) != $mode
        || $opened[7] > $limit) {
        close($file);
        return;
    }
    my $content = '';
    while (1) {
        my $n = sysread($file, my $chunk, 2048);
        if (!defined($n)) { close($file); return }
        last if $n == 0;
        $content .= $chunk;
        if (length($content) > $limit) { close($file); return }
    }
    close($file) or return;
    my $value = eval { JSON::PP::decode_json($content) };
    return if $@ || ref($value) ne 'HASH' || ($value->{schema} // '') ne $schema;
    return $value;
}

sub _proc_start_ticks {
    my ($pid) = @_;
    return if !defined($pid) || $pid !~ /\A[1-9][0-9]{0,9}\z/;
    open my $stat, '<', "/proc/$pid/stat" or return;
    my $line = <$stat>;
    close($stat);
    return if !defined($line) || $line !~ /\A[0-9]+ \(.*\) (.*)\z/s;
    my @fields = split /\s+/, $1;
    return if @fields < 20 || $fields[19] !~ /\A[1-9][0-9]{0,20}\z/;
    return $fields[19];
}

sub _maintenance_startup_authorized {
    my ($lock_path, $marker_path, $lifecycle_path, $expected_uid, $expected_gid) = @_;
    return 0 if !defined($lifecycle_path) || $lifecycle_path !~ m{\A/}
        || $lifecycle_path =~ m{//|(?:\A|/)\.\.?(/|\z)};
    my $directory = dirname($marker_path);
    my $marker = _private_json_record($marker_path, $expected_uid, $expected_gid, 0600, 4096,
        'orm-maintenance-marker-v1');
    my $journal = _private_json_record("$directory/maintenance.journal.json", $expected_uid,
        $expected_gid, 0600, 65536, 'orm-maintenance-journal-v1');
    my $coordinator_start_ticks = defined($marker) ? _proc_start_ticks($marker->{coordinator_pid}) : undef;
    return 0 if !defined($marker) || !defined($journal)
        || ($marker->{phase} // '') ne 'broker_starting'
        || ($journal->{phase} // '') ne 'broker_starting'
        || ($marker->{job_id} // '') !~ /\A[a-f0-9]{32}\z/
        || ($journal->{job_id} // '') ne $marker->{job_id}
        || ($marker->{candidate_version} // '') ne ($journal->{candidate_version} // '')
        || ($marker->{artifact_sha256} // '') ne ($journal->{artifact_sha256} // '')
        || ($marker->{preview_plan_sha256} // '') ne ($journal->{preview_plan_sha256} // '')
        || ($marker->{coordinator_pid} // '') !~ /\A[1-9][0-9]{0,9}\z/
        || ($marker->{coordinator_start_ticks} // '') !~ /\A[1-9][0-9]{0,20}\z/
        || ($marker->{lifecycle_fd} // '') !~ /\A[0-9]{1,4}\z/
        || ($marker->{admission_fd} // '') !~ /\A[0-9]{1,4}\z/
        || ($journal->{coordinator_pid} // '') ne $marker->{coordinator_pid}
        || ($journal->{coordinator_start_ticks} // '') ne $marker->{coordinator_start_ticks}
        || ($journal->{lifecycle_fd} // '') ne $marker->{lifecycle_fd}
        || ($journal->{admission_fd} // '') ne $marker->{admission_fd}
        || !defined($coordinator_start_ticks)
        || $coordinator_start_ticks ne $marker->{coordinator_start_ticks};

    my @life_path = lstat($lifecycle_path);
    my @life_fd = stat("/proc/$marker->{coordinator_pid}/fd/$marker->{lifecycle_fd}");
    return 0 if !@life_path || !@life_fd || !S_ISREG($life_path[2]) || !S_ISREG($life_fd[2])
        || $life_path[4] != $expected_uid || $life_path[5] != $expected_gid
        || $life_path[3] != 1 || ($life_path[2] & 07777) != 0600
        || $life_fd[4] != $expected_uid || $life_fd[5] != $expected_gid
        || $life_fd[3] != 1 || ($life_fd[2] & 07777) != 0600
        || $life_path[0] != $life_fd[0] || $life_path[1] != $life_fd[1];

    my @admission_path = lstat($lock_path);
    my @admission_fd = stat("/proc/$marker->{coordinator_pid}/fd/$marker->{admission_fd}");
    return 0 if !@admission_path || !@admission_fd || !S_ISREG($admission_path[2])
        || !S_ISREG($admission_fd[2]) || $admission_path[4] != $expected_uid
        || $admission_path[5] != $expected_gid || $admission_path[3] != 1
        || ($admission_path[2] & 07777) != 0600 || $admission_path[7] != 0
        || $admission_fd[4] != $expected_uid || $admission_fd[5] != $expected_gid
        || $admission_fd[3] != 1 || ($admission_fd[2] & 07777) != 0600
        || $admission_path[0] != $admission_fd[0] || $admission_path[1] != $admission_fd[1];

    sysopen(my $probe, $lifecycle_path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or return 0;
    my $shared = flock($probe, LOCK_SH | LOCK_NB);
    my $lock_error = 0 + $!;
    close($probe);
    return 0 if $shared || ($lock_error != EWOULDBLOCK && $lock_error != EAGAIN);
    return 1;
}

sub _root_operation_allowed {
    my ($operation) = @_;
    return 0 if !defined($operation) || ref($operation);
    return $operation =~ /\A(?:fleet\.list|fleet\.search|fleet\.summary(?:\.v[23])?|fleet\.history|fleet\.maintenance\.(?:start|next|cancel)|fleet\.auto_provision|fleet\.account_removed|fleet\.diagnostics|fleet\.support_export|fleet\.transport\.status|fleet\.persistence\.status|fleet\.settings\.(?:preview|apply)|fleet\.command|fleet\.migration\.preflight|fleet\.recovery\.(?:scan|repair)|fleet\.control|fleet\.backup\.(?:plan|create|restore|job\.(?:submit|status|history|capabilities))|fleet\.backup\.batch\.(?:create|restore)|fleet\.migrate|fleet\.auth\.rotate|provider\.resellers)\z/ ? 1 : 0;
}

sub _rate_allowed {
    my ($rates, $uid, $now, $limit, $allow_root, $window_seconds, $bucket) = @_;
    $window_seconds = 1 if !defined($window_seconds) || $window_seconds < 1;
    return 0 if !defined($uid) || ($uid == 0 && !$allow_root);
    $bucket = $window_seconds if !defined($bucket);
    my $rate_key = $uid . ':' . $bucket;
    my $window = $rates->{$rate_key};
    if (!$window || $now - $window->{started_at} >= $window_seconds) {
        $rates->{$rate_key} = { started_at => $now, count => 1 };
        return 1;
    }
    return 0 if $window->{count} >= $limit;
    $window->{count}++;
    return 1;
}

sub _queue_maintenance_denial_audit {
    my ($selector, $budget, $worker, $pending, $next_spawn, $uid, $kind, $now) = @_;
    $budget->reserve_root($now) if $uid == 0 && $kind eq 'R';
    my $queued = $uid == 0
        ? $budget->queue_root($worker, $now, $$pending)
        : $budget->queue($worker, $uid, $kind, $now, $$pending);
    if ($queued == 1) {
        if ($selector->add($worker->{socket})) {
            $$pending = { deadline => clock_gettime(CLOCK_MONOTONIC)
                + $MAINTENANCE_REQUEST_DEADLINE_SECONDS };
            return;
        }
        $queued = -1;
    }
    if ($queued < 0 && $worker) {
        $worker->stop();
        $budget->cooldown($now);
        $$next_spawn = $now + 60;
    }
}

sub _rate_bucket_for {
    my ($request, $fallback_bucket) = @_;
    return $fallback_bucket if ref($request) ne 'HASH';

    my $operation = $request->{operation} // '';
    my $username = $request->{username} // '';
    return 'fleet.control' if $operation eq 'fleet.control';
    return $operation . ':' . $username if $operation =~ /\Afleet\.settings\.(?:preview|apply)\z/;
    return 'fleet.auto_provision:' . $username if $operation eq 'fleet.auto_provision';
    return 'fleet.account_removed:' . $username if $operation eq 'fleet.account_removed';
    return 'fleet.list' if $operation eq 'fleet.list';
    return 'fleet.list' if $operation eq 'fleet.search';
    return 'fleet.backup.plan' if $operation eq 'fleet.backup.plan';
    return 'fleet.transport.status:' . $username if $operation eq 'fleet.transport.status';
    return 'fleet.persistence.status:' . $username if $operation eq 'fleet.persistence.status';
    return 'fleet.backup.job.submit' if $operation eq 'fleet.backup.job.submit';
    return 'fleet.backup.job.status' if $operation eq 'fleet.backup.job.status';
    return 'fleet.backup.job.history' if $operation eq 'fleet.backup.job.history';
    return 'fleet.backup.job.capabilities' if $operation eq 'fleet.backup.job.capabilities';
    return 'fleet.summary' if $operation eq 'fleet.summary' || $operation eq 'fleet.summary.v2' || $operation eq 'fleet.summary.v3';
    return 'fleet.history' if $operation eq 'fleet.history';
    return 'fleet.maintenance' if $operation =~ /\Afleet\.maintenance\.(?:start|next|cancel)\z/;
    return 'fleet.backup.batch' if $operation =~ /\Afleet\.backup\.batch\./;
    return 'provider.resellers' if $operation eq 'provider.resellers';
    return 'provider.exposure' if $operation eq 'provider.exposure';
    return 'provider.cache.install.allowed' if $operation eq 'provider.cache.install.allowed';
    return 'provider.branding' if $operation eq 'provider.branding';
    return 'instance.status:' . $username if $operation eq 'instance.status';
    return 'instance.auth.change:' . $username
        if $operation eq 'instance.auth.rotate' || $operation eq 'instance.auth.disable';
    return 'backup.lifecycle:' . $username
        if $operation eq 'backup.create' || $operation eq 'backup.restore';
    return 'account.operation:' . $operation . ':' . $username
        if $operation =~ /\A(?:instance\.|backup\.|metrics\.history\z)/;
    return 'fleet.diagnostics:' . $username if $operation eq 'fleet.diagnostics';
    return 'fleet.support_export:' . $username if $operation eq 'fleet.support_export';
    return 'fleet.command:' . $username if $operation eq 'fleet.command';
    return 'fleet.migration.preflight:' . $username if $operation eq 'fleet.migration.preflight';
    return 'fleet.recovery.scan:' . $username if $operation eq 'fleet.recovery.scan';
    return 'fleet.recovery.repair:' . $username if $operation eq 'fleet.recovery.repair';
    return 'fleet.backup:' . $username if $operation =~ /\Afleet\.backup\./;
    return 'fleet.migrate:' . $username if $operation eq 'fleet.migrate';
    return 'fleet.auth.rotate:' . $username if $operation eq 'fleet.auth.rotate';
    return $fallback_bucket;
}

# Admission and observation can block in filesystem, NSS, systemd or Redis CLI.
# Its worker owns a new process group; the broker only monitors a small pipe and
# keeps accepting unrelated clients. No request parameter controls the deadline.
sub _start_persistence_job {
    my ($username, $client_fd, $admit, $callback, $deadline_seconds) = @_;
    $deadline_seconds = $PERSISTENCE_DEADLINE_SECONDS if !defined($deadline_seconds);
    return undef if $^O ne 'linux' || !defined($username)
        || $username !~ /\A[a-zA-Z0-9_-]{1,16}\z/
        || !defined($client_fd) || ref($callback) ne 'CODE'
        || ref($admit) ne 'CODE' || @persistence_reap_pids >= 8
        || ref($deadline_seconds) || $deadline_seconds <= 0
        || $deadline_seconds > $PERSISTENCE_DEADLINE_SECONDS;
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + $deadline_seconds;
    pipe(my $reader, my $writer) or return undef;
    my ($gate_reader, $gate_writer);
    if (!pipe($gate_reader, $gate_writer)) {
        close($reader);
        close($writer);
        return undef;
    }
    for my $handle ($reader, $writer, $gate_reader, $gate_writer) {
        my $fd_flags = fcntl($handle, F_GETFD, 0);
        if (!defined($fd_flags) || !fcntl($handle, F_SETFD, $fd_flags | FD_CLOEXEC)) {
            close($reader);
            close($writer);
            close($gate_reader);
            close($gate_writer);
            return undef;
        }
    }
    my $flags = fcntl($reader, F_GETFL, 0);
    if (!defined($flags) || !fcntl($reader, F_SETFL, $flags | O_NONBLOCK)) {
        close($reader);
        close($writer);
        close($gate_reader);
        close($gate_writer);
        return undef;
    }
    my $pid = fork();
    if (!defined($pid)) {
        close($reader);
        close($writer);
        close($gate_reader);
        close($gate_writer);
        return undef;
    }
    if ($pid == 0) {
        close($reader);
        close($gate_writer);
        POSIX::setpgid(0, 0) == 0 or POSIX::_exit(1);
        POSIX::_exit(1) if !_close_persistence_inherited_fds(
            fileno($writer), fileno($gate_reader)
        );
        local $SIG{PIPE} = 'IGNORE';
        # The parent must confirm our process group before any callback can
        # spawn a CLI descendant. A failed confirmation only kills this idle
        # child, so it cannot leave work behind.
        my $release = '';
        my $read;
        do { $read = sysread($gate_reader, $release, 1) }
            while !defined($read) && $! == EINTR;
        POSIX::_exit(1) if !defined($read) || $read != 1 || $release ne 'G';
        # Acquire only after inherited descriptors are closed and the parent
        # has a safe process-group target. Refusal preserves the broker's
        # maintenance fence: close without sending an application frame.
        my $lease = eval { $admit->() };
        if (!defined($lease)) {
            syswrite($writer, 'D');
            POSIX::_exit(0);
        }
        my $lease_flags = fcntl($lease, F_GETFD, 0);
        POSIX::_exit(1) if !defined($lease_flags)
            || !fcntl($lease, F_SETFD, $lease_flags | FD_CLOEXEC);
        POSIX::_exit(1) if (syswrite($writer, 'R') // 0) != 1;
        my $reply = eval { $callback->() };
        POSIX::_exit(1) if !defined($reply) || ref($reply)
            || length($reply) > $PERSISTENCE_REPLY_LIMIT;
        while (length($reply)) {
            my $sent = syswrite($writer, $reply);
            next if !defined($sent) && $! == EINTR;
            POSIX::_exit(1) if !defined($sent) || $sent == 0;
            substr($reply, 0, $sent, '');
        }
        close($writer);
        # Keep the shared lease until the parent has validated the entire
        # reply. The existing gate is private and is also closed on timeout.
        my $ack = '';
        do { $read = sysread($gate_reader, $ack, 1) }
            while !defined($read) && $! == EINTR;
        POSIX::_exit(1) if !defined($read) || $read != 1 || $ack ne 'A';
        POSIX::_exit(0);
    }
    close($writer);
    close($gate_reader);
    # Confirm the child's own group before the event loop can lose time on
    # unrelated requests. A late readiness byte must not allow a CLI child to
    # survive timeout in the parent.
    my $group_confirmed = eval { POSIX::setpgid($pid, $pid) == 0 }
        || (eval { getpgrp($pid) } // -1) == $pid;
    if (!$group_confirmed) {
        kill('KILL', $pid);
        close($reader);
        close($gate_writer);
        my $waited = waitpid($pid, WNOHANG);
        push @persistence_reap_pids, $pid
            if $waited == 0 || ($waited == -1 && $! == EINTR);
        return undef;
    }
    my $released;
    {
        local $SIG{PIPE} = 'IGNORE';
        $released = syswrite($gate_writer, 'G');
    }
    if (!defined($released) || $released != 1) {
        close($gate_writer);
        kill('KILL', -$pid);
        kill('KILL', $pid);
        close($reader);
        my $waited = waitpid($pid, WNOHANG);
        push @persistence_reap_pids, $pid
            if $waited == 0 || ($waited == -1 && $! == EINTR);
        return undef;
    }
    return {
        reader => $reader, pid => $pid, client_fd => $client_fd,
        gate => $gate_writer, username => $username, deadline => $deadline,
        group_confirmed => 1, ready => 0, buffer => '',
    };
}

sub _close_persistence_inherited_fds {
    my %keep = map { $_ => 1 } @_;
    opendir(my $directory, '/proc/self/fd') or return 0;
    my $directory_fd = fileno($directory);
    my @fds = grep {
        /\A[0-9]+\z/ && $_ > 2 && !$keep{$_} && $_ != $directory_fd
    } readdir($directory);
    closedir($directory) or return 0;
    POSIX::close($_) for @fds;
    return 1;
}

sub _read_persistence_job {
    my ($job) = @_;
    my $piece = '';
    my $got = sysread($job->{reader}, $piece, 2048);
    return 'pending' if !defined($got)
        && ($! == EAGAIN || $! == EWOULDBLOCK || $! == EINTR);
    return 'error' if !defined($got);
    if ($got == 0) {
        $job->{eof} = 1;
        return $job->{ready} ? 'eof' : 'error';
    }
    $job->{buffer} .= $piece;
    if (!$job->{ready} && length($job->{buffer})) {
        if ($job->{buffer} eq 'D') {
            $job->{denied} = 1;
            return 'error';
        }
        return 'error' if substr($job->{buffer}, 0, 1, '') ne 'R';
        $job->{ready} = 1;
    }
    return 'error' if length($job->{buffer}) > $PERSISTENCE_REPLY_LIMIT
        || scalar(() = $job->{buffer} =~ /\n/g) > 1;
    return 'pending';
}

sub _progress_persistence_jobs {
    my ($selector, $clients, $jobs, $now) = @_;
    for my $worker_fd (keys %{$jobs}) {
        my $job = $jobs->{$worker_fd};
        if ($now >= $job->{deadline}) {
            _finish_persistence_job($selector, $clients, $jobs, $worker_fd, undef);
            next;
        }
        if ($job->{eof} && !defined($job->{reply})) {
            $job->{reply} = _validate_persistence_reply($job->{buffer}, $job->{username});
            local $SIG{PIPE} = 'IGNORE';
            if (!defined($job->{reply}) || (syswrite($job->{gate}, 'A') // 0) != 1) {
                _finish_persistence_job($selector, $clients, $jobs, $worker_fd, undef);
                next;
            }
            $job->{ack_at} = clock_gettime(CLOCK_MONOTONIC);
        }
        if ($job->{eof} && $now - $job->{ack_at} >= 0.05) {
            # Keep the leader unreaped until its group has been cleared: a CLI
            # descendant must not outlive an otherwise complete observation.
            # A brief grace lets the worker _exit(0) after receiving its ACK.
            kill('KILL', -$job->{pid}) if $job->{group_confirmed};
            my $waited = waitpid($job->{pid}, WNOHANG);
            if ($waited == $job->{pid}) {
                $job->{reaped} = 1;
                my $reply = $? == 0 && clock_gettime(CLOCK_MONOTONIC) < $job->{deadline}
                    ? $job->{reply} : undef;
                _finish_persistence_job($selector, $clients, $jobs, $worker_fd, $reply);
                next;
            }
            if ($waited == -1 && $! != EINTR) {
                _finish_persistence_job($selector, $clients, $jobs, $worker_fd, undef);
                next;
            }
        }
    }
}

sub _finish_persistence_job {
    my ($selector, $clients, $jobs, $worker_fd, $reply) = @_;
    my $job = delete($jobs->{$worker_fd});
    return if !defined($job);
    $selector->remove($job->{reader});
    close($job->{reader});
    close($job->{gate});
    my $pid = $job->{pid};
    # Keep the leader's PID reserved until its whole group is signalled. A
    # failed worker may already have exited while a forked CLI still holds the
    # group and pipe; reaping the leader first would lose that safe target.
    kill('KILL', -$pid) if !$job->{reaped} && $job->{group_confirmed};
    my $waited = $job->{reaped} ? $pid : waitpid($pid, WNOHANG);
    if ($waited == 0 || ($waited == -1 && $! == EINTR)) {
        kill('KILL', $pid);
        $waited = waitpid($pid, WNOHANG);
        push @persistence_reap_pids, $pid
            if $waited == 0 || ($waited == -1 && $! == EINTR);
    }
    if ($job->{denied}) {
        _close_client($selector, $clients, $job->{client_fd});
        return;
    }
    $reply //= encode_response({
        error => 'operation_failed', success => JSON::PP::false, version => 1,
    });
    _write_and_close_encoded($selector, $clients, $job->{client_fd}, $reply);
}

sub _reap_persistence_children {
    my @pending;
    for my $pid (@persistence_reap_pids) {
        my $waited = waitpid($pid, WNOHANG);
        push @pending, $pid if $waited == 0 || ($waited == -1 && $! == EINTR);
    }
    @persistence_reap_pids = @pending;
}

# The broker validates the child's public shape before forwarding its reply.
# A malformed response can never relay a raw config value, socket or secret.
sub _validate_persistence_reply {
    my ($raw, $username) = @_;
    return undef if !defined($raw) || ref($raw) || length($raw) > $PERSISTENCE_REPLY_LIMIT
        || $raw !~ /\n\z/ || scalar(() = $raw =~ /\n/g) != 1;
    my $value = eval { JSON::PP->new->utf8->decode(substr($raw, 0, -1)) };
    return undef if ref($value) ne 'HASH' || !JSON::PP::is_bool($value->{success})
        || !defined($value->{version}) || ref($value->{version}) || $value->{version} ne '1'
        || (encode_response($value) // '') ne $raw;
    my $keys = join(',', sort keys %{$value});
    if (!$value->{success}) {
        my %errors = map { $_ => 1 } qw(account_unavailable instance_unavailable
            invalid_request not_configured operation_failed operation_in_progress);
        return undef if $keys ne 'error,success,version'
            || !defined($value->{error}) || ref($value->{error}) || !$errors{$value->{error}};
        return $raw;
    }
    if (exists($value->{policy_max_databases}) || exists($value->{policy_mode})) {
        return undef if !defined($value->{policy_max_databases}) || ref($value->{policy_max_databases})
            || $value->{policy_max_databases} !~ /\A(?:[1-9]|1[0-6])\z/
            || !defined($value->{policy_mode}) || ref($value->{policy_mode})
            || $value->{policy_mode} !~ /\A(?:report-only|warn|enforce)\z/;
        $keys = join(',', sort grep { $_ ne 'policy_max_databases' && $_ ne 'policy_mode' } keys %{$value});
    }
    if (exists($value->{highest_populated_database})) {
        my $highest = $value->{highest_populated_database};
        return undef if !defined($highest) || ref($highest)
            || JSON::PP->new->encode([$highest]) !~ /\A\[(?:-1|[0-9]|1[0-5])\]\z/
            || !defined($value->{saved_databases}) || ref($value->{saved_databases})
            || $highest >= $value->{saved_databases}
            || ($value->{live_databases} // '') ne 'matched' || ($value->{service_state} // '') ne 'running';
        $keys = join(',', sort grep { $_ ne 'policy_max_databases' && $_ ne 'policy_mode'
            && $_ ne 'highest_populated_database' } keys %{$value});
    }
    return undef if $keys ne 'backend,live_aof,live_databases,live_scheduled_rdb,sampled_at,saved_databases,service_state,success,username,version'
        || !defined($value->{username}) || ref($value->{username})
        || $value->{username} ne $username
        || ($value->{backend} // '') !~ /\A(?:redis|valkey)\z/
        || ($value->{service_state} // '') !~ /\A(?:running|stopped|failed)\z/
        || !defined($value->{saved_databases}) || ref($value->{saved_databases})
        || $value->{saved_databases} !~ /\A(?:[1-9]|1[0-6])\z/
        || !defined($value->{sampled_at}) || ref($value->{sampled_at})
        || $value->{sampled_at} !~ /\A[1-9][0-9]{0,10}\z/
        || $value->{sampled_at} < time - 60 || $value->{sampled_at} > time + 5;
    my $unknown = 0;
    for my $field (qw(live_databases live_scheduled_rdb live_aof)) {
        return undef if !defined($value->{$field}) || ref($value->{$field})
            || $value->{$field} !~ /\A(?:matched|changed|unknown)\z/;
        $unknown++ if $value->{$field} eq 'unknown';
    }
    return undef if $unknown && $unknown != 3;
    return undef if $value->{service_state} ne 'running' && !$unknown;
    return $raw;
}

sub _write_and_close {
    my ($selector, $clients, $fd, $response) = @_;
    _write_and_close_encoded($selector, $clients, $fd, encode_response($response));
}

sub _write_and_close_encoded {
    my ($selector, $clients, $fd, $response) = @_;
    if (defined($response) && exists($clients->{$fd})) {
        local $SIG{PIPE} = 'IGNORE';
        my $socket = $clients->{$fd}->{socket};
        my $written = syswrite($socket, $response);
        if (defined($written) && $written < length($response)) {
            my $offset = $written;
            while ($offset < length($response)) {
                my $remaining = substr($response, $offset);
                my $count = syswrite($socket, $remaining);
                last if !defined($count) || $count == 0;
                $offset += $count;
            }
        }
    }
    _close_client($selector, $clients, $fd);
}

sub _maintenance_failed {
    my ($selector, $clients, $pending) = @_;
    _write_and_close($selector, $clients, $pending->{fd}, {
        error => 'operation_failed', success => JSON::PP::false, version => 1,
    });
}

sub _close_client {
    my ($selector, $clients, $fd) = @_;
    return if !exists($clients->{$fd});
    my $socket = delete($clients->{$fd})->{socket};
    $selector->remove($socket);
    close($socket);
}

1;
