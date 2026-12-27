package Orm::Broker::FleetBackupPreflightWorker;
use strict;
use warnings;
use Digest::SHA qw(sha256_hex);
use Fcntl qw(:mode);
use File::Spec;
use JSON::PP ();

my $MAX_UNIT = 16;
my @MANIFEST_FIELDS = qw(version backend uid gid config data socket preset provisioned_defaults settings);

sub new {
    my ($class, %args) = @_;
    return bless {
        store => $args{store}, resolver => $args{resolver}, manager => $args{manager},
        provider_policy => $args{provider_policy},
        instance_root => $args{instance_root} // '/etc/orm-instances',
        unit_size => $args{unit_size} // 4,
    }, $class;
}

sub _row {
    my ($name, $classification, $reason, $values) = @_;
    $values //= {};
    return {
        name => $name, classification => $classification, reason => $reason,
        map { $_ => $values->{$_} }
            qw(uid gid dev ino backend manifest_sha256 retention effective_retention),
    };
}

sub _manifest_digest {
    my ($manifest) = @_;
    return undef if ref($manifest) ne 'HASH';
    my %fields = map { $_ => $manifest->{$_} }
        grep { exists($manifest->{$_}) } @MANIFEST_FIELDS;
    return sha256_hex(JSON::PP->new->canonical(1)->encode(\%fields));
}

sub _trusted_root {
    my ($self) = @_;
    my $root = $self->{instance_root};
    return 0 if !defined($root) || ref($root) || $root !~ m{\A/[A-Za-z0-9/_-]+\z}
        || $root =~ m{//|/\z};
    my $current = '';
    for my $part (grep { length($_) } split m{/}, $root) {
        $current .= '/' . $part;
        my @st = lstat($current);
        return 0 if !@st || !S_ISDIR($st[2]) || $st[4] != 0 || ($st[2] & 0022);
    }
    return 1;
}

sub _classify {
    my ($self, $name) = @_;
    my $path = File::Spec->catdir($self->{instance_root}, $name);
    my @before = lstat($path);
    return _row($name, 'skipped', 'missing') if !@before && $!{ENOENT};
    return _row($name, 'unknown', 'metadata_unsafe') if !@before
        || !S_ISDIR($before[2]) || $before[4] != 0 || ($before[2] & 0027);
    my $account = eval { $self->{resolver}->resolve_name($name) };
    return _row($name, 'unknown', 'identity_changed') if ref($account) ne 'HASH'
        || ($account->{name} // '') ne $name
        || ($account->{uid} // '') !~ /\A[1-9][0-9]{0,9}\z/
        || ($account->{gid} // '') !~ /\A[1-9][0-9]{0,9}\z/
        || $account->{uid} > 4_294_967_295 || $account->{gid} > 4_294_967_295
        || $before[5] != $account->{gid};
    my $manifest = eval { $self->{manager}->_read_manifest($account) };
    return _row($name, 'unknown', 'invalid_manifest') if ref($manifest) ne 'HASH';
    return _row($name, 'skipped', 'podman') if ($manifest->{backend} // '') eq 'podman';
    return _row($name, 'unknown', 'invalid_manifest')
        if ($manifest->{backend} // '') !~ /\A(?:redis|valkey)\z/;
    my $digest = eval { _manifest_digest($manifest) };
    return _row($name, 'unknown', 'invalid_manifest')
        if !defined($digest) || $digest !~ /\A[a-f0-9]{64}\z/;
    my $status = eval { $self->{manager}->status($account) };
    return _row($name, 'unknown', 'probe_unavailable')
        if ref($status) ne 'HASH' || !$status->{success}
        || !defined($status->{state}) || ref($status->{state});
    return _row($name, 'skipped', 'stopped')
        if $status->{state} =~ /\A(?:stopped|failed|starting|stopping)\z/;
    return _row($name, 'unknown', 'probe_unavailable') if $status->{state} ne 'running';
    my $policy = eval { $self->{provider_policy}->effective_for($account) };
    return _row($name, 'unknown', 'policy_unavailable')
        if ref($policy) ne 'HASH' || ($policy->{backup_retention} // '') !~ /\A[23]\z/
        || ($policy->{mode} // '') !~ /\A(?:report-only|warn|enforce)\z/
        || !JSON::PP::is_bool($policy->{enabled});
    my $retention = eval { $manifest->{version} && $manifest->{version} >= 3
        ? $manifest->{provisioned_defaults}->{backup_retention}
        : $policy->{backup_retention} };
    my $effective = $policy->{mode} eq 'enforce' ? $retention : 3;
    return _row($name, 'unknown', 'policy_unavailable')
        if !defined($effective) || ref($effective) || $effective !~ /\A[1-3]\z/;
    my $now = eval { $self->{resolver}->resolve_name($name) };
    my $manifest_now = eval { $self->{manager}->_read_manifest($account) };
    my @after = lstat($path);
    return _row($name, 'unknown', 'identity_changed')
        if ref($now) ne 'HASH' || ($now->{name} // '') ne $name
        || ($now->{uid} // '') ne $account->{uid}
        || ($now->{gid} // '') ne $account->{gid};
    return _row($name, 'unknown', 'metadata_unsafe') if !@after
        || $after[0] != $before[0] || $after[1] != $before[1]
        || $after[2] != $before[2] || $after[4] != $before[4] || $after[5] != $before[5];
    my $digest_now = eval { _manifest_digest($manifest_now) };
    return _row($name, 'unknown', 'invalid_manifest')
        if ref($manifest_now) ne 'HASH'
        || !defined($digest_now) || $digest_now ne $digest;
    return _row($name, 'eligible', 'none', {
        uid => 0 + $account->{uid}, gid => 0 + $account->{gid},
        dev => "$before[0]", ino => "$before[1]", backend => $manifest->{backend},
        manifest_sha256 => $digest, retention => 0 + $policy->{backup_retention},
        effective_retention => 0 + $effective,
    });
}

sub run {
    my ($self) = @_;
    return { success => JSON::PP::false, outcome => 'unavailable' }
        if $> != 0 || !$self->_trusted_root()
        || !defined($self->{store}) || !defined($self->{resolver})
        || !defined($self->{manager}) || !defined($self->{provider_policy})
        || !defined($self->{unit_size}) || ref($self->{unit_size})
        || $self->{unit_size} !~ /\A[1-9][0-9]?\z/
        || $self->{unit_size} > $MAX_UNIT;
    my ($job, $state) = $self->{store}->read_active();
    return { success => JSON::PP::false, outcome => 'unavailable' }
        if $state ne 'valid' || ref($job) ne 'HASH';
    return { success => JSON::PP::false, outcome => 'not_inventory' }
        if $job->{state} ne 'inventory';
    my ($seals, $seal_state) = $self->{store}->read_seals($job->{id});
    return { success => JSON::PP::false, outcome => 'unavailable' }
        if $seal_state ne 'valid' || ref($seals) ne 'HASH'
        || ref($seals->{names}) ne 'ARRAY';
    my $names = $seals->{names};
    my $progress = $seals->{progress} // [];
    return { success => JSON::PP::false, outcome => 'unavailable' }
        if ref($progress) ne 'ARRAY' || @$progress > @$names;
    my $cursor = scalar(@$progress);
    if ($cursor < @$names) {
        my $end = $cursor + $self->{unit_size};
        $end = scalar(@$names) if $end > @$names;
        my @unit = map { $self->_classify($names->[$_]) } $cursor .. $end - 1;
        my ($saved, $saved_state) = $self->{store}->append_preflight_rows($job->{id}, \@unit);
        if ($saved_state eq 'capacity') {
            my (undef, $terminal) = $self->{store}->mark_inventory_unknown($job->{id}, 1);
            return { success => JSON::PP::false,
                outcome => $terminal eq 'valid' ? 'inventory_unknown' : 'unavailable',
                cap_exceeded => $terminal eq 'valid' ? JSON::PP::true : JSON::PP::false };
        }
        return { success => JSON::PP::false, outcome => 'unavailable' }
            if $saved_state ne 'valid' || ref($saved) ne 'HASH';
        $cursor = $saved->{cursor};
        return { success => JSON::PP::true, outcome => 'preflight_progress',
            cursor => $cursor, total => scalar(@$names) } if $cursor < @$names;
    }
    my ($final, $final_state) = $self->{store}->read_seals($job->{id});
    my $complete = ref($final) eq 'HASH' ? ($final->{progress} // []) : undef;
    return { success => JSON::PP::false, outcome => 'unavailable' }
        if $final_state ne 'valid' || ref($final) ne 'HASH'
        || ref($complete) ne 'ARRAY'
        || @{$complete} != @{$final->{names}};
    my ($ready, $ready_state) = $self->{store}->seal_inventory($job->{id}, $complete);
    if ($ready_state eq 'capacity') {
        my (undef, $terminal) = $self->{store}->mark_inventory_unknown($job->{id}, 1);
        return { success => JSON::PP::false,
            outcome => $terminal eq 'valid' ? 'inventory_unknown' : 'unavailable',
            cap_exceeded => $terminal eq 'valid' ? JSON::PP::true : JSON::PP::false };
    }
    return { success => JSON::PP::false, outcome => 'unavailable' }
        if $ready_state ne 'valid' || ref($ready) ne 'HASH';
    return { success => JSON::PP::true, outcome => 'inventory_sealed',
        discovered => 0 + $ready->{counts}{discovered},
        eligible => 0 + $ready->{counts}{eligible},
        skipped => 0 + $ready->{counts}{skipped},
        unknown => 0 + $ready->{counts}{unknown} };
}

1;
