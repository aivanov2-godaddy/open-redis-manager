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
        evidence_probe => $args{evidence_probe} // sub { Orm::Broker::AutoBackendEvidence->new()->collect() },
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
        next if !$matches;
        return {
            backend => $backend, reason => 'reviewed_host_package_pair', row_id => $row->{id}, status => 'ready',
            server_binary => $entry->{server_binary}, client_binary => $entry->{client_binary},
        };
    }
    return _result('unsupported', 'package_pair_not_reviewed');
}

sub _result {
    my ($status, $reason) = @_;
    return { status => $status, reason => $reason };
}

package Orm::Broker::AutoBackendEvidence;
use strict;
use warnings;
use Fcntl qw(:mode);
use POSIX ();

my %PATHS = (
    redis => [
        [qw(/usr/bin/redis-server /usr/sbin/redis-server /usr/local/bin/redis-server /usr/local/sbin/redis-server)],
        [qw(/usr/bin/redis-cli /usr/sbin/redis-cli /usr/local/bin/redis-cli /usr/local/sbin/redis-cli)],
    ],
    valkey => [
        [qw(/usr/bin/valkey-server /usr/sbin/valkey-server /usr/local/bin/valkey-server /usr/local/sbin/valkey-server)],
        [qw(/usr/bin/valkey-cli /usr/sbin/valkey-cli /usr/local/bin/valkey-cli /usr/local/sbin/valkey-cli)],
    ],
);

# Read-only evidence for a future reviewed matrix. Only RPM-owned binaries
# are supported by this collector. No evidence is supplied by a request.
sub new {
    my ($class, %args) = @_;
    return bless {
        file_check => $args{file_check} // \&_file_state,
        command => $args{command} // \&_command,
        host => $args{host} // \&_host,
        now => $args{now} // sub { time() },
    }, $class;
}

sub collect {
    my ($self) = @_;
    my $host = eval { $self->{host}->() };
    return undef if ref($host) ne 'HASH';
    my %backends;
    for my $backend (qw(redis valkey)) {
        my @found;
        for my $role (qw(server cli)) {
            my @existing;
            for my $path ($self->binary_candidates($backend, $role)) {
                my $state = eval { $self->{file_check}->($path) } // 'unsafe';
                return undef if $state ne 'absent' && $state ne 'executable';
                push @existing, $path if $state eq 'executable';
            }
            return undef if @existing > 1;
            push @found, $existing[0];
        }
        my ($server, $client) = @found;
        if (!defined($server) && !defined($client)) {
            $backends{$backend} = { state => 'absent' };
            next;
        }
        if (!defined($server) || !defined($client)) {
            $backends{$backend} = { state => 'partial' };
            $backends{$backend}->{server_binary} = $server if defined($server);
            $backends{$backend}->{client_binary} = $client if defined($client);
            next;
        }
        my $server_output = eval { $self->{command}->($server, '--version') };
        my $client_output = eval { $self->{command}->($client, '--version') };
        my $server_name = $backend eq 'redis' ? 'Redis' : 'Valkey';
        my ($server_version) = defined($server_output)
            ? $server_output =~ /\A\Q$server_name\E server v=([0-9]+\.[0-9]+\.[0-9]+)(?:\s|\z)/i : ();
        my ($client_version) = defined($client_output)
            ? $client_output =~ /\A\Q$backend\E-cli ([0-9]+\.[0-9]+\.[0-9]+)(?:\s|\z)/i : ();
        return undef if !defined($server_version) || !defined($client_version)
            || $server_version ne $client_version;
        my @packages;
        for my $path ($server, $client) {
            my $output = eval { $self->{command}->('/usr/bin/rpm', '-qf', '--qf',
                "%{NAME}\n%{VERSION}-%{RELEASE}\n", '--', $path) };
            return undef if !defined($output)
                || $output !~ /\A([A-Za-z0-9._+~-]{1,128})\n([A-Za-z0-9._+~-]{1,128})\n\z/;
            push @packages, "$1\n$2";
        }
        return undef if $packages[0] ne $packages[1];
        my ($package, $package_version) = split(/\n/, $packages[0]);
        $backends{$backend} = {
            state => 'present', server_binary => $server, client_binary => $client,
            server_version => $server_version, client_version => $client_version,
            package_manager => 'rpm', package_name => $package,
            package_version => $package_version, package_state => 'installed',
        };
    }
    return { %{$host}, observed_at => $self->{now}->(), backends => \%backends };
}

# A deliberately path-free operator view. This is diagnostic only and never
# substitutes for the fresh resolution under the provisioning lock.
sub public_status {
    my ($self) = @_;
    my $evidence = $self->collect();
    my $resolution = Orm::Broker::AutoBackendResolver->new(
        evidence_probe => sub { $evidence },
    )->resolve();
    my %backends;
    for my $backend (qw(redis valkey)) {
        my $entry = ref($evidence) eq 'HASH' ? $evidence->{backends}->{$backend} : undef;
        my $state = ref($entry) eq 'HASH' ? $entry->{state} : 'unknown';
        $state = 'unknown' if !defined($state) || $state !~ /\A(?:absent|partial|present)\z/;
        my $version = $state eq 'present' ? $entry->{server_version} : undef;
        $version = undef if defined($version) && $version !~ /\A[0-9]{1,6}\.[0-9]{1,6}\.[0-9]{1,6}\z/;
        $backends{$backend} = { state => $state, version => $version };
    }
    return { schema => 'orm-auto-backend-status-v1', resolution => $resolution->{status},
        backends => \%backends };
}

# The collector, explicit provisioning and native runtime share the same
# fixed search order. Return a copy so callers cannot change the path list.
sub binary_candidates {
    my ($class, $backend, $role) = @_;
    return () if !defined($backend) || ref($backend) || !exists($PATHS{$backend})
        || !defined($role) || ref($role) || $role !~ /\A(?:server|cli)\z/;
    return @{$PATHS{$backend}->[$role eq 'server' ? 0 : 1]};
}

# Executing callers never accept injected candidates or a readiness probe.
# Recheck the file and every ancestor under the invoking user's credentials.
sub runtime_executable {
    my ($class, $backend, $role) = @_;
    for my $candidate ($class->binary_candidates($backend, $role)) {
        return $candidate if $class->trusted_executable($candidate);
    }
    return undef;
}

# File metadata alone does not establish the host, version, or RPM evidence
# needed for automatic selection.
sub trusted_executable {
    my ($class, $path) = @_;
    return _file_state($path) eq 'executable' && -x $path;
}

sub _file_state {
    my ($path) = @_;
    my $directory = $path;
    while ($directory =~ s{/[^/]+\z}{}) {
        $directory = '/' if $directory eq '';
        my @dir = lstat($directory);
        next if !@dir && $!{ENOENT} && $directory ne '/';
        return 'unsafe' if !@dir || !S_ISDIR($dir[2]) || $dir[4] != 0 || ($dir[2] & 0022);
        last if $directory eq '/';
    }
    my @stat = lstat($path);
    return 'absent' if !@stat && $!{ENOENT};
    return 'unsafe' if !@stat || !S_ISREG($stat[2]) || $stat[4] != 0
        || ($stat[2] & 0022) || !($stat[2] & 0111);
    return 'executable';
}

sub _command {
    my (@argv) = @_;
    return undef if _file_state('/usr/bin/timeout') ne 'executable'
        || _file_state($argv[0]) ne 'executable';
    local %ENV = (PATH => '/usr/bin:/bin', HOME => '/', LANG => 'C', LC_ALL => 'C');
    return undef if !open(my $pipe, '-|', '/usr/bin/timeout', '--signal=KILL', '2s', @argv);
    my $output = '';
    my $read = read($pipe, $output, 4097);
    my $closed = close($pipe);
    return undef if !defined($read) || $read > 4096 || !$closed;
    return $output;
}

sub _host {
    return undef if $^O ne 'linux';
    my $path = '/usr/lib/os-release';
    my @stat = lstat($path);
    return undef if !@stat || !S_ISREG($stat[2]) || $stat[4] != 0 || ($stat[2] & 0022) || $stat[7] > 16384;
    for my $dir (qw(/ /usr /usr/lib)) {
        my @dir = lstat($dir);
        return undef if !@dir || !S_ISDIR($dir[2]) || $dir[4] != 0 || ($dir[2] & 0022);
    }
    return undef if !open(my $file, '<', $path);
    my @opened = stat($file);
    my $bytes = '';
    my $read = read($file, $bytes, 16385);
    close($file);
    return undef if !@opened || $opened[0] != $stat[0] || $opened[1] != $stat[1]
        || !defined($read) || $read > 16384;
    my %fields;
    for my $line (split(/\n/, $bytes)) {
        next if $line !~ /\A(ID|VERSION_ID)=(?:"([a-z0-9._-]+)"|([a-z0-9._-]+))\z/;
        return undef if exists($fields{$1});
        $fields{$1} = defined($2) ? $2 : $3;
    }
    return undef if !defined($fields{ID}) || !defined($fields{VERSION_ID})
        || $fields{VERSION_ID} !~ /\A([0-9]{1,3})(?:\.[0-9]+)*\z/;
    my $major = $1;
    my @uname = POSIX::uname();
    return undef if !defined($uname[4]) || $uname[4] !~ /\A[a-z0-9._-]{1,40}\z/;
    return { os_id => $fields{ID}, os_major => $major, arch => $uname[4] };
}

1;
