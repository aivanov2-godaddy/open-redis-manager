package Orm::Broker::FleetBackupNameWorker;
use strict;
use warnings;
use Fcntl qw(:mode);
use JSON::PP ();

my $MAX_ENTRIES = 10_000;

sub new {
    my ($class, %args) = @_;
    return bless {
        store => $args{store},
        instance_root => $args{instance_root} // '/etc/orm-instances',
        entry_cap => $args{entry_cap} // $MAX_ENTRIES,
        read_entry => $args{read_entry},
    }, $class;
}

sub _inventory_names {
    my ($self) = @_;
    my $root = $self->{instance_root};
    return (undef, undef, 'unsafe') if $> != 0 || !defined($root) || ref($root)
        || $root !~ m{\A/[A-Za-z0-9/_-]+\z} || $root =~ m{//|/\z}
        || !defined($self->{entry_cap}) || ref($self->{entry_cap})
        || $self->{entry_cap} !~ /\A[1-9][0-9]{0,4}\z/
        || $self->{entry_cap} > $MAX_ENTRIES;
    my $current = '';
    for my $part (grep { length($_) } split m{/}, $root) {
        $current .= '/' . $part;
        my @st = lstat($current);
        return (undef, undef, 'unsafe') if !@st || !S_ISDIR($st[2])
            || $st[4] != 0 || ($st[2] & 0022);
    }
    my @before = lstat($root);
    opendir(my $dir, $root) or return (undef, undef, 'unsafe');
    my @entries;
    my $reader = ref($self->{read_entry}) eq 'CODE'
        ? $self->{read_entry} : sub { readdir($_[0]) };
    $! = 0;
    while (defined(my $name = $reader->($dir))) {
        next if $name eq '.' || $name eq '..';
        push @entries, $name;
        if (@entries > $self->{entry_cap}) {
            closedir($dir);
            return (undef, undef, 'capacity');
        }
    }
    my $read_error = 0 + $!;
    my $closed = closedir($dir);
    my @after = lstat($root);
    return (undef, undef, 'unsafe') if $read_error || !$closed || !@after
        || $before[0] != $after[0] || $before[1] != $after[1]
        || $before[4] != $after[4] || $before[2] != $after[2];
    my (@names, $malformed);
    $malformed = 0;
    my %seen;
    for my $name (@entries) {
        return (undef, undef, 'unsafe') if !defined($name) || ref($name) || $seen{$name}++;
        if ($name =~ /\A[a-zA-Z0-9_-]{1,16}\z/) {
            push @names, $name;
        } elsif ($name ne '.orm-reseller-quota.lock') {
            ++$malformed;
        }
    }
    return ([sort @names], $malformed, 'valid');
}

sub run {
    my ($self) = @_;
    return { success => JSON::PP::false, outcome => 'unavailable' }
        if $> != 0 || !defined($self->{store});
    my ($job, $state) = $self->{store}->read_active();
    return { success => JSON::PP::false, outcome => 'unavailable' }
        if $state ne 'valid' || ref($job) ne 'HASH';
    return { success => JSON::PP::false, outcome => 'not_queued' }
        if $job->{state} ne 'queued';
    my ($names, $malformed, $enumeration) = $self->_inventory_names();
    if ($enumeration ne 'valid') {
        my ($terminal, $terminal_state) = $self->{store}->mark_inventory_unknown(
            $job->{id}, $enumeration eq 'capacity' ? 1 : 0,
        );
        return { success => JSON::PP::false,
            outcome => $terminal_state eq 'valid' ? 'inventory_unknown' : 'unavailable',
            cap_exceeded => $terminal_state eq 'valid' && $enumeration eq 'capacity'
                ? JSON::PP::true : JSON::PP::false };
    }
    my ($sealed, $sealed_state) = $self->{store}->seal_names($job->{id}, $names, $malformed);
    if ($sealed_state eq 'capacity') {
        my (undef, $terminal_state) = $self->{store}->mark_inventory_unknown($job->{id}, 1);
        return { success => JSON::PP::false,
            outcome => $terminal_state eq 'valid' ? 'inventory_unknown' : 'unavailable',
            cap_exceeded => $terminal_state eq 'valid' ? JSON::PP::true : JSON::PP::false };
    }
    return { success => JSON::PP::false, outcome => 'unavailable' }
        if $sealed_state ne 'valid' || ref($sealed) ne 'HASH';
    return { success => JSON::PP::true, outcome => 'names_sealed',
        discovered => 0 + $sealed->{counts}{discovered},
        malformed => 0 + $sealed->{counts}{malformed} };
}

1;
