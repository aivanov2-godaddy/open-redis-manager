package Orm::Broker::AccountResolver;
use strict;
use warnings;
use Fcntl qw(O_RDONLY O_NOFOLLOW :mode);
use File::Spec;

my $MAX_ACCOUNT_FILE_BYTES = 1_048_576;

sub new {
    my ($class, %args) = @_;
    return bless {
        account_root => $args{account_root} // '/var/cpanel/users',
        expected_owner_uid => defined($args{expected_owner_uid}) ? $args{expected_owner_uid} : 0,
        lookup => $args{lookup} // sub {
            my @entry = getpwuid($_[0]);
            return undef if !@entry || !defined($entry[0]) || !defined($entry[2]);
            return { name => $entry[0], uid => $entry[2], gid => $entry[3] };
        },
        lookup_name => $args{lookup_name} // sub {
            my @entry = getpwnam($_[0]);
            return undef if !@entry || !defined($entry[0]) || !defined($entry[2]);
            return { name => $entry[0], uid => $entry[2], gid => $entry[3] };
        },
        lookup_gid => $args{lookup_gid} // sub {
            my @entry = getgrgid($_[0]);
            return undef if !@entry || !defined($entry[0]) || !defined($entry[2]);
            return { name => $entry[0], gid => $entry[2] };
        },
    }, $class;
}

sub resolve_uid {
    my ($self, $uid) = @_;
    my $account = $self->resolve_account($uid);
    return defined($account) ? $account->{name} : undef;
}

sub resolve_account {
    my ($self, $uid) = @_;
    return undef if !defined($uid) || ref($uid) || $uid !~ /\A[0-9]+\z/ || $uid == 0;

    my $entry = eval { $self->{lookup}->($uid) };
    return undef if ref($entry) ne 'HASH';
    return undef if !defined($entry->{uid}) || $entry->{uid} != $uid;
    return undef if !defined($entry->{gid}) || $entry->{gid} !~ /\A[0-9]+\z/;
    my $username = $entry->{name};
    return undef if !defined($username) || $username !~ /\A[a-zA-Z0-9_-]{1,16}\z/;

    my @root_stat = lstat($self->{account_root});
    return undef if !@root_stat || !S_ISDIR($root_stat[2]);
    return undef if $root_stat[4] != $self->{expected_owner_uid};
    return undef if ($root_stat[2] & 0022) != 0;

    my $account_file = File::Spec->catfile($self->{account_root}, $username);
    my $flags = O_RDONLY | O_NOFOLLOW;
    return undef if !sysopen(my $handle, $account_file, $flags);

    my @file_stat = stat($handle);
    if (!@file_stat || !S_ISREG($file_stat[2])
        || $file_stat[4] != $self->{expected_owner_uid}
        || $file_stat[3] != 1
        || ($file_stat[2] & 0022) != 0
        || $file_stat[7] > $MAX_ACCOUNT_FILE_BYTES) {
        close($handle);
        return undef;
    }

    my $content = '';
    my $read = read($handle, $content, $MAX_ACCOUNT_FILE_BYTES + 1);
    my $closed = close($handle);
    return undef if !defined($read) || !$closed || length($content) > $MAX_ACCOUNT_FILE_BYTES;
    my @plans = $content =~ /^PLAN=([^\r\n]*)\r?$/mg;
    my @owners = $content =~ /^OWNER=([^\r\n]*)\r?$/mg;
    return undef if @plans > 1 || @owners > 1;
    my $plan = @plans ? $plans[0] : 'default';
    my $owner = @owners ? $owners[0] : 'root';
    return undef if $plan !~ /\A[a-zA-Z0-9_.-]{1,64}\z/
        || $owner !~ /\A[a-zA-Z0-9_-]{1,16}\z/;
    return { name => $username, uid => 0 + $uid, gid => 0 + $entry->{gid}, plan => $plan, owner => $owner };
}

sub resolve_name {
    my ($self, $username) = @_;
    return undef if !defined($username) || ref($username) || $username !~ /\A[a-zA-Z0-9_-]{1,16}\z/;
    my $entry = eval { $self->{lookup_name}->($username) };
    return undef if ref($entry) ne 'HASH' || !defined($entry->{name}) || $entry->{name} ne $username
        || !defined($entry->{uid}) || ref($entry->{uid}) || $entry->{uid} !~ /\A[1-9][0-9]*\z/
        || !defined($entry->{gid}) || ref($entry->{gid}) || $entry->{gid} !~ /\A[0-9]+\z/;
    my $account = $self->resolve_account($entry->{uid});
    return undef if ref($account) ne 'HASH' || $account->{name} ne $username || $account->{gid} != $entry->{gid};
    return $account;
}

sub identity_available {
    my ($self, $username, $uid) = @_;
    return undef if !defined($username) || ref($username) || $username !~ /\A[a-zA-Z0-9_-]{1,16}\z/
        || !defined($uid) || ref($uid) || $uid !~ /\A[1-9][0-9]*\z/;

    my $name_used = $self->username_in_use($username);
    return undef if !defined($name_used);
    return 0 if $name_used;
    my $uid_used = $self->uid_in_use($uid);
    return defined($uid_used) && !$uid_used ? 1 : defined($uid_used) ? 0 : undef;
}

sub username_in_use {
    my ($self, $username) = @_;
    return undef if !defined($username) || ref($username) || $username !~ /\A[a-zA-Z0-9_-]{1,16}\z/;
    my ($entry, $failed);
    eval { $entry = $self->{lookup_name}->($username); 1 } or $failed = 1;
    return undef if $failed || (defined($entry) && ref($entry) ne 'HASH');
    return ref($entry) eq 'HASH' ? 1 : 0;
}

sub uid_in_use {
    my ($self, $uid) = @_;
    return undef if !defined($uid) || ref($uid) || $uid !~ /\A[1-9][0-9]*\z/;
    my ($entry, $failed);
    eval { $entry = $self->{lookup}->($uid); 1 } or $failed = 1;
    return undef if $failed || (defined($entry) && ref($entry) ne 'HASH');
    return ref($entry) eq 'HASH' ? 1 : 0;
}

sub gid_in_use {
    my ($self, $gid) = @_;
    return undef if !defined($gid) || ref($gid) || $gid !~ /\A[0-9]+\z/;
    my ($entry, $failed);
    eval { $entry = $self->{lookup_gid}->($gid); 1 } or $failed = 1;
    return undef if $failed || (defined($entry) && ref($entry) ne 'HASH');
    return 0 if !defined($entry);
    return undef if !defined($entry->{gid}) || ref($entry->{gid}) || $entry->{gid} !~ /\A[0-9]+\z/
        || $entry->{gid} != $gid;
    return 1;
}

1;
