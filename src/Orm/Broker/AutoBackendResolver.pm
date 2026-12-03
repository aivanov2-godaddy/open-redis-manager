package Orm::Broker::AutoBackendResolver;
use strict;
use warnings;

# No host/package combination is production-supported yet. A row must be
# reviewed and validated on a disposable host before it is added here.
my @SUPPORTED_ROWS = ();

sub new {
    my ($class, %args) = @_;
    return bless {
        rows => $args{rows} // \@SUPPORTED_ROWS,
        evidence_probe => $args{evidence_probe},
        now => $args{now} // sub { time() },
    }, $class;
}

# Called by the root broker only inside the new-instance provisioning lock.
# Evidence must be gathered afresh by a trusted probe, never from a browser or
# a cached WHM discovery response. The production matrix remains empty until
# live package provenance and version checks have been validated.
sub resolve {
    my ($self) = @_;
    my $rows = $self->{rows};
    return _result('unsupported', 'no_reviewed_host_row')
        if ref($rows) ne 'ARRAY' || !@{$rows};
    my $probe = $self->{evidence_probe};
    return _result('unknown', 'discovery_unavailable') if ref($probe) ne 'CODE';
    my $evidence = eval { $probe->() };
    return _result('unknown', 'discovery_unavailable') if ref($evidence) ne 'HASH';

    my $now = eval { $self->{now}->() };
    my $observed = $evidence->{observed_at};
    return _result('unknown', 'stale_discovery')
        if !defined($now) || ref($now) || $now !~ /\A[0-9]{1,12}\z/
        || !defined($observed) || ref($observed) || $observed !~ /\A[0-9]{1,12}\z/
        || $observed > $now || $now - $observed > 5;
    for my $field (qw(os_id os_major arch)) {
        return _result('unknown', 'host_identity_unavailable')
            if !defined($evidence->{$field}) || ref($evidence->{$field})
            || $evidence->{$field} !~ /\A[a-z0-9._-]{1,40}\z/;
    }
    my @host_rows = grep {
        ref($_) eq 'HASH'
            && ($_->{os_id} // '') eq $evidence->{os_id}
            && ($_->{os_major} // '') eq $evidence->{os_major}
            && ($_->{arch} // '') eq $evidence->{arch}
    } @{$rows};
    return _result('unsupported', 'host_not_reviewed') if !@host_rows;

    my $backends = $evidence->{backends};
    return _result('unknown', 'discovery_incomplete') if ref($backends) ne 'HASH';
    my @present;
    my @partial;
    for my $backend (qw(redis valkey)) {
        my $entry = $backends->{$backend};
        return _result('unknown', 'discovery_incomplete') if ref($entry) ne 'HASH';
        my $state = $entry->{state} // '';
        return _result('unknown', 'discovery_incomplete') if ref($state);
        if ($state eq 'absent') {
            return _result('unknown', 'discovery_incomplete')
                if exists($entry->{server_binary}) || exists($entry->{client_binary});
            next;
        }
        if ($state eq 'partial') {
            my $server = defined($entry->{server_binary}) && !ref($entry->{server_binary});
            my $client = defined($entry->{client_binary}) && !ref($entry->{client_binary});
            return _result('unknown', 'discovery_incomplete') if $server == $client;
            push @partial, $backend;
            next;
        }
        return _result('unknown', 'discovery_incomplete') if $state ne 'present';
        push @present, $backend;
    }
    return _result('ambiguous', 'multiple_backends_present') if @present > 1;
    return _result('incomplete', 'partial_backend_install') if @partial;
    return _result('missing', 'no_backend_installed') if !@present;

    my $backend = $present[0];
    my $entry = $backends->{$backend};
    for my $field (qw(server_binary client_binary server_version client_version package_manager package_name package_version package_state)) {
        return _result('unknown', 'package_evidence_unavailable')
            if !defined($entry->{$field}) || ref($entry->{$field})
            || $entry->{$field} !~ /\A[a-zA-Z0-9._+\/-]{1,128}\z/;
    }
    return _result('unknown', 'package_evidence_unavailable') if $entry->{package_state} ne 'installed';
    for my $row (@host_rows) {
        next if ($row->{backend} // '') ne $backend;
        next if !defined($row->{id}) || ref($row->{id})
            || $row->{id} !~ /\A[a-z0-9._-]{1,40}\z/;
        my $matches = 1;
        for my $field (qw(server_binary client_binary server_version client_version package_manager package_name package_version package_state)) {
            $matches = 0 if !defined($row->{$field}) || $row->{$field} ne $entry->{$field};
        }
        return { backend => $backend, reason => 'reviewed_host_package_pair', row_id => $row->{id}, status => 'ready' }
            if $matches;
    }
    return _result('unsupported', 'package_pair_not_reviewed');
}

sub _result {
    my ($status, $reason) = @_;
    return { status => $status, reason => $reason };
}

1;
