#!/usr/bin/env bash
set -Eeuo pipefail

[[ "$(id -u)" -eq 0 ]] || { printf 'Run this fixture as root.\n' >&2; exit 1; }
repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
fixture="$(mktemp -d "${TMPDIR:-/tmp}/orm-maintenance-coordinator.XXXXXXXX")"
chmod 0700 "$fixture"
root="$fixture/root"
mkdir -- "$root"
chmod 0700 "$root"
coordinator_pid=''
cleanup() {
    if [[ -n "$coordinator_pid" ]] && kill -0 "$coordinator_pid" 2>/dev/null; then
        kill -KILL "$coordinator_pid" 2>/dev/null || true
        wait "$coordinator_pid" 2>/dev/null || true
    fi
    if [[ -f "$root/timeout-pid" ]]; then
        timeout_pid="$(cat -- "$root/timeout-pid")"
        for _ in $(seq 1 200); do
            kill -0 "$timeout_pid" 2>/dev/null || break
            sleep 0.05
        done
    fi
    rm -rf -- "$fixture"
}
trap cleanup EXIT

state="$root/var/cpanel/orm/updates"
package="$root/usr/local/cpanel/3rdparty/orm"
install -d -o root -g root -m 0755 \
    "$root/var" "$root/var/cpanel" "$root/var/cpanel/orm" \
    "$root/usr" "$root/usr/local" "$root/usr/local/cpanel" \
    "$root/usr/local/cpanel/3rdparty" "$package" \
    "$package/bin" "$package/packaging" \
    "$root/etc" "$root/etc/orm" "$root/run" "$root/run/lock"
install -d -o root -g root -m 0700 "$state" "$state/jobs" "$state/staged"
install -d -o root -g root -m 0755 "$root/etc/orm/release-keys" "$root/run/orm"

cp -- "$repo_root/bin/orm-maintenance-journal.pl" "$package/bin/orm-maintenance-journal.pl"
cp -- "$repo_root/bin/orm-maintenance-recovery.pl" "$package/bin/orm-maintenance-recovery.pl"
chmod 0755 "$package/bin/orm-maintenance-journal.pl" "$package/bin/orm-maintenance-recovery.pl"

# Exercise the installed root-only wrapper with its expected singleton
# coordinator metadata. This catches guard comparisons that omit a stat field.
wrapper="$root/wrapper"
install -d -o root -g root -m 0755 "$wrapper/packaging" "$wrapper/bin"
install -d -o root -g root -m 0700 "$root/updates"
cp -- "$repo_root/packaging/maintain-release.sh" "$wrapper/packaging/maintain-release.sh"
cat >"$wrapper/packaging/lib.sh" <<'SH'
ORM_3RDPARTY="$ORM_MAINTENANCE_TEST_ROOT/wrapper"
ORM_PERL=/usr/bin/perl
ORM_UPDATE_STATE_ROOT="$ORM_MAINTENANCE_TEST_ROOT/updates"
orm_die() { printf 'ORM installer: %s\n' "$*" >&2; exit 1; }
orm_acquire_lifecycle_lock() { :; }
orm_no_unresolved_uninstall_timer_journal() {
    : >"$ORM_MAINTENANCE_TEST_ROOT/journal-guard-called"
    [[ -d "$ORM_UPDATE_STATE_ROOT" && ! -L "$ORM_UPDATE_STATE_ROOT" \
        && "$(stat -c '%u:%g:%a' -- "$ORM_UPDATE_STATE_ROOT")" == 0:0:700 ]] || return 1
    local entry
    for entry in "$ORM_UPDATE_STATE_ROOT"/uninstall-timer-journal* "$ORM_UPDATE_STATE_ROOT"/uninstall-transaction*; do
        [[ ! -e "$entry" && ! -L "$entry" ]] || return 1
    done
}
orm_prepare_maintenance_admission() { : >"$ORM_MAINTENANCE_TEST_ROOT/admission-called"; }
SH
cat >"$wrapper/bin/orm-maintenance-coordinator.pl" <<'PL'
print "coordinator reached\n";
PL
chmod 0755 "$wrapper/packaging/maintain-release.sh" "$wrapper/bin/orm-maintenance-coordinator.pl"
: >"$root/updates/uninstall-timer-journal"
if ORM_MAINTENANCE_TEST_ROOT="$root" bash "$wrapper/packaging/maintain-release.sh" \
    44444444444444444444444444444444 >"$root/journal-denial.log" 2>&1; then
    printf 'maintenance wrapper accepted an unresolved uninstall timer journal.\n' >&2
    exit 1
fi
[[ -f "$root/journal-guard-called" && ! -e "$root/admission-called" ]] \
    && grep -Fq 'unresolved uninstall timer journal' "$root/journal-denial.log" \
    && ! grep -Fq 'coordinator reached' "$root/journal-denial.log" \
    || { printf 'maintenance wrapper did not deny before admission and coordinator execution.\n' >&2; exit 1; }
rm -- "$root/updates/uninstall-timer-journal" "$root/journal-guard-called"
wrapper_output="$(ORM_MAINTENANCE_TEST_ROOT="$root" bash "$wrapper/packaging/maintain-release.sh" \
    44444444444444444444444444444444)"
[[ "$wrapper_output" == 'coordinator reached' && -f "$root/journal-guard-called" \
    && -f "$root/admission-called" ]]

cat >"$package/packaging/lib.sh" <<'SH'
orm_validate_install_manifest() { [[ -f "$1" ]]; }
orm_install_manifest_version() { awk -F'|' 'NR == 2 { print $2 }' "$1"; }
SH
chmod 0644 "$package/packaging/lib.sh"

cat >"$package/packaging/preview-release.sh" <<'SH'
#!/usr/bin/env bash
set -Eeuo pipefail
cat -- "$ORM_MAINTENANCE_TEST_ROOT/preview.json"
SH
cat >"$package/packaging/apply-release.sh" <<'SH'
#!/usr/bin/env bash
set -Eeuo pipefail
root="$7"
manifest="$root/usr/local/cpanel/3rdparty/orm/install-manifest"
if [[ -z "${ORM_MAINTENANCE_JOB_ID:-}" ]]; then
    [[ "${ORM_LIFECYCLE_LOCK_HELD:-}" == 1 ]] || exit 70
    [[ "${ORM_LIFECYCLE_LOCK_FD:-}" =~ ^[0-9]{1,4}$ ]] || exit 71
    [[ "${ORM_LIFECYCLE_LOCK:-}" == "$root/run/lock/orm-lifecycle.lock" ]] || exit 72
    /usr/bin/flock -n "$ORM_LIFECYCLE_LOCK_FD" || exit 73
    printf '%s|%s|%s\n' "$ORM_LIFECYCLE_LOCK_HELD" "$ORM_LIFECYCLE_LOCK_FD" "$ORM_LIFECYCLE_LOCK" >"$root/nonmaintenance-lock-handoff"
    chmod 0600 "$root/nonmaintenance-lock-handoff"
    exit 0
fi
timer_digest="$("$root/systemctl" list-unit-files --type=timer --no-legend --no-pager 'orm-*' \
    | awk '{ print $1, $2 }' | sort | sha256sum | awk '{ print $1 }')"
if "$root/usr/local/cpanel/3rdparty/orm/bin/orm-maintenance-journal.pl" validate-apply \
    "$ORM_MAINTENANCE_JOB_ID" "$5" "$8" "$9" "${10}" \
    "$(printf '%064d' 0 | tr 0 d)" >/dev/null 2>&1; then
    exit 81
fi
"$root/usr/local/cpanel/3rdparty/orm/bin/orm-maintenance-journal.pl" validate-apply \
    "$ORM_MAINTENANCE_JOB_ID" "$5" "$8" "$9" "${10}" "$timer_digest"
: >"$root/apply-called"
if [[ -e "$root/pause-apply" ]]; then
    : >"$ORM_MAINTENANCE_STATE_ROOT/transaction.fixture"
    chmod 0600 "$ORM_MAINTENANCE_STATE_ROOT/transaction.fixture"
    : >"$root/apply-paused"
    coordinator="${ORM_MAINTENANCE_COORDINATOR_PID:-}"
    [[ "$coordinator" =~ ^[1-9][0-9]*$ ]] || exit 80
    while kill -0 "$coordinator" 2>/dev/null; do sleep 0.02; done
    rm -- "$root/apply-paused"
    exit 43
fi
if [[ -e "$ORM_MAINTENANCE_TEST_ROOT/apply.fail" ]]; then
    : >"$ORM_MAINTENANCE_STATE_ROOT/transaction.fixture"
    chmod 0600 "$ORM_MAINTENANCE_STATE_ROOT/transaction.fixture"
    exit 42
fi
printf 'orm-install-manifest-v3\nversion|2.0.0\n' >"$manifest"
chmod 0600 "$manifest"
SH
chmod 0755 "$package/packaging/preview-release.sh" "$package/packaging/apply-release.sh"

printf 'orm-install-manifest-v3\nversion|1.0.0\n' >"$package/install-manifest"
chmod 0600 "$package/install-manifest"
: >"$state/maintenance.lock"
chmod 0600 "$state/maintenance.lock"
: >"$root/run/lock/orm-lifecycle.lock"
chmod 0600 "$root/run/lock/orm-lifecycle.lock"
printf 'active\n' >"$root/timer-state"
printf 'active\n' >"$root/fleet-timer-state"
printf 'enabled\n' >"$root/fleet-enable-state"
printf 'inactive\n' >"$root/broker-state"

cat >"$root/check-start-fence.pl" <<'PL'
use strict;
use warnings;
use Fcntl qw(:DEFAULT :flock);
use Errno qw(EAGAIN EWOULDBLOCK);
use JSON::PP qw(decode_json);

my $root = $ENV{ORM_MAINTENANCE_TEST_ROOT} // die "fixture root is missing\n";
my $state = "$root/var/cpanel/orm/updates";
sub read_record {
    my ($path, $schema) = @_;
    my @st = lstat($path);
    @st && -f _ && $st[4] == 0 && $st[5] == 0 && $st[3] == 1 && ($st[2] & 07777) == 0600
        or die "unsafe startup-fence record\n";
    open my $fh, '<:raw', $path or die "cannot read startup-fence record\n";
    my $value = eval { decode_json(do { local $/; <$fh> }) };
    close($fh) or die "cannot close startup-fence record\n";
    ref($value) eq 'HASH' && ($value->{schema} // '') eq $schema
        or die "invalid startup-fence record\n";
    return $value;
}
sub start_ticks {
    my ($pid) = @_;
    open my $fh, '<', "/proc/$pid/stat" or die "coordinator is not live\n";
    my $line = <$fh>;
    close($fh) or die "cannot close coordinator stat\n";
    $line =~ /\A[0-9]+ \(.*\) (.*)\z/s or die "invalid coordinator stat\n";
    my @fields = split /\s+/, $1;
    $fields[19] =~ /\A[1-9][0-9]*\z/ or die "invalid coordinator start time\n";
    return $fields[19];
}
my $marker = read_record("$state/maintenance.json", 'orm-maintenance-marker-v1');
my $journal = read_record("$state/maintenance.journal.json", 'orm-maintenance-journal-v1');
($marker->{phase} // '') eq 'broker_starting'
    && ($journal->{phase} // '') eq 'broker_starting'
    && ($marker->{job_id} // '') =~ /\A[a-f0-9]{32}\z/
    && $journal->{job_id} eq $marker->{job_id}
    && $marker->{coordinator_pid} =~ /\A[1-9][0-9]*\z/
    && start_ticks($marker->{coordinator_pid}) eq $marker->{coordinator_start_ticks}
    && $journal->{coordinator_start_ticks} eq $marker->{coordinator_start_ticks}
    && $journal->{lifecycle_fd} eq $marker->{lifecycle_fd}
    && $journal->{admission_fd} eq $marker->{admission_fd}
    or die "startup marker and journal do not identify the live coordinator phase\n";
for my $pair (
    ["$root/run/lock/orm-lifecycle.lock", $marker->{lifecycle_fd}],
    ["$state/maintenance.lock", $marker->{admission_fd}],
) {
    my ($path, $fd) = @{$pair};
    my @path = lstat($path);
    my @open = stat("/proc/$marker->{coordinator_pid}/fd/$fd");
    @path && @open && $path[4] == 0 && $open[4] == 0 && $path[5] == 0 && $open[5] == 0
        && $path[3] == 1 && $open[3] == 1 && ($path[2] & 07777) == 0600
        && ($open[2] & 07777) == 0600 && $path[0] == $open[0] && $path[1] == $open[1]
        or die "startup fence descriptor does not match its protected path\n";
}
sysopen(my $lifecycle, "$root/run/lock/orm-lifecycle.lock", O_RDONLY) or die "cannot inspect lifecycle lock\n";
my $life_shared = flock($lifecycle, LOCK_SH | LOCK_NB);
my $life_error = 0 + $!;
close($lifecycle);
(!$life_shared && ($life_error == EWOULDBLOCK || $life_error == EAGAIN))
    or die "startup fence lost the lifecycle lock\n";
sysopen(my $admission, "$state/maintenance.lock", O_RDONLY) or die "cannot inspect admission lock\n";
flock($admission, LOCK_SH | LOCK_NB) or die "startup did not receive the released admission lock\n";
close($admission) or die "cannot close admission lock probe\n";
open my $event, '>>', "$root/start-fence.calls" or die "cannot record startup fence\n";
print {$event} "broker_starting $marker->{job_id}\n";
close($event) or die "cannot close startup fence record\n";
PL

cat >"$root/start-broker-fixture.pl" <<'PL'
use strict;
use warnings;
use Socket qw(PF_UNIX SOCK_STREAM sockaddr_un);
use Fcntl qw(:mode);
use JSON::PP qw(encode_json);
my $root = shift @ARGV // die "fixture root is missing\n";
my $socket = "$root/run/orm/broker.sock";
my $identity_path = "$root/broker-identity.json";
socket(my $listener, PF_UNIX, SOCK_STREAM, 0) or die "cannot create fixture broker socket\n";
bind($listener, sockaddr_un($socket)) or die "cannot bind fixture broker socket\n";
chmod(0666, $socket) or die "cannot set fixture broker socket mode\n";
my @st = lstat($socket);
@st && S_ISSOCK($st[2]) && $st[4] == 0 && ($st[2] & 0777) == 0666
    or die "fixture broker socket metadata is invalid\n";
my $record = {
    schema => 'orm-broker-maintenance-fixture-v1', broker_pid => '4242',
    broker_start_ticks => '7', broker_netns => 'net:[4026531993]',
    socket_dev => "$st[0]", socket_ino => "$st[1]", socket_mode => '0:666',
};
open my $out, '>:raw', $identity_path or die "cannot write fixture broker identity\n";
print {$out} JSON::PP->new->canonical->encode($record), "\n";
close($out) or die "cannot close fixture broker identity\n";
chmod(0600, $identity_path) or die "cannot secure fixture broker identity\n";
PL
chmod 0700 "$root/check-start-fence.pl" "$root/start-broker-fixture.pl"

cat >"$root/systemctl" <<'SH'
#!/usr/bin/env bash
set -Eeuo pipefail
root="$ORM_MAINTENANCE_TEST_ROOT"
args=" $* "
printf '%s\n' "$*" >>"$root/systemctl.calls"
case "$1" in
    list-jobs)
        if [[ -e "$root/system-job-pending" ]]; then
            printf '1 orm-provider-events.service start running\n'
        fi
        exit 0
        ;;
    list-unit-files)
        printf 'orm-provider-events.timer enabled\n'
        printf 'orm-fleet-backup-step.timer %s\n' "$(cat -- "$root/fleet-enable-state")"
        printf 'orm-metrics-collect@.timer static -\n'
        printf 'orm-metrics-collect@fixture.timer disabled\n'
        ;;
    list-units)
        if [[ "$args" == *"--type=timer "* ]]; then
            state="$(cat -- "$root/timer-state")"
            if [[ "$state" == active ]]; then
                printf 'orm-provider-events.timer loaded active waiting ORM provider events\n'
            else
                printf 'orm-provider-events.timer loaded inactive dead ORM provider events\n'
            fi
            fleet_state="$(cat -- "$root/fleet-timer-state")"
            printf 'orm-fleet-backup-step.timer loaded %s waiting ORM fleet backup\n' "$fleet_state"
        elif [[ "$args" == *"--type=service,timer "* ]]; then
            if [[ -f "$root/recovery-fleet-step" ]]; then
                read -r inject_at activity substate <"$root/recovery-fleet-step"
                phase="$(/usr/bin/perl -MJSON::PP -e 'local $/; print decode_json(<>)->{phase}' \
                    "$root/var/cpanel/orm/updates/maintenance.journal.json")"
                if [[ "$phase" == "$inject_at" || "$inject_at" == always ]]; then
                    printf 'orm-fleet-backup-step.service loaded %s %s ORM fleet step\n' "$activity" "$substate"
                    if [[ -f "$root/duplicate-fleet-step" ]]; then
                        printf 'orm-fleet-backup-step.service loaded inactive dead ORM duplicate\n'
                    fi
                    : >"$root/observed-fleet-step"
                fi
            fi
            broker="$(cat -- "$root/broker-state")"
            if [[ "$broker" == active ]]; then
                printf 'orm-broker.service loaded active running ORM broker\n'
            else
                printf 'orm-broker.service loaded inactive dead ORM broker\n'
            fi
            state="$(cat -- "$root/timer-state")"
            if [[ "$state" == active ]]; then
                printf 'orm-provider-events.timer loaded active waiting ORM provider events\n'
            else
                printf 'orm-provider-events.timer loaded inactive dead ORM provider events\n'
            fi
            fleet_state="$(cat -- "$root/fleet-timer-state")"
            printf 'orm-fleet-backup-step.timer loaded %s waiting ORM fleet backup\n' "$fleet_state"
        elif [[ "$args" == *"orm-release-apply-"* ]]; then
            if [[ -f "$root/active-apply-unit" ]]; then
                unit="$(cat -- "$root/active-apply-unit")"
                printf '%s loaded active running ORM update fixture\n' "$unit"
            elif [[ -f "$root/inactive-apply-unit" ]]; then
                unit="$(cat -- "$root/inactive-apply-unit")"
                printf '%s loaded inactive dead ORM update fixture\n' "$unit"
            fi
        elif [[ "$args" == *"--type=service "* ]]; then
            if [[ -e "$root/pause-at-timers-stopped" && -f "$root/var/cpanel/orm/updates/maintenance.journal.json" ]]; then
                phase="$(/usr/bin/perl -MJSON::PP -e 'local $/; print decode_json(<>)->{phase}' \
                    "$root/var/cpanel/orm/updates/maintenance.journal.json")"
                if [[ "$phase" == timers_stopped ]]; then
                    : >"$root/oneshot-paused"
                    printf '%s\n' "$PPID" >"$root/timeout-pid"
                    coordinator="$(/usr/bin/perl -MJSON::PP -e 'local $/; print decode_json(<>)->{coordinator_pid}' \
                        "$root/var/cpanel/orm/updates/maintenance.journal.json")"
                    while kill -0 "$coordinator" 2>/dev/null; do sleep 0.02; done
                    rm -- "$root/oneshot-paused"
                    : >"$root/oneshot-pause-exited"
                    exit 75
                fi
            fi
            if [[ -e "$root/oneshot-started" ]]; then
                polls="$(cat -- "$root/oneshot-polls")"
                polls=$((polls + 1))
                printf '%s\n' "$polls" >"$root/oneshot-polls"
                if (( polls < 2 )); then
                    printf 'orm-provider-events.service loaded active running ORM provider events\n'
                else
                    rm -- "$root/oneshot-started"
                    : >"$root/oneshot-drained"
                    printf 'orm-provider-events.service loaded inactive dead ORM provider events\n'
                fi
            else
                printf 'orm-provider-events.service loaded inactive dead ORM provider events\n'
            fi
            if [[ -e "$root/fleet-oneshot-started" ]]; then
                polls="$(cat -- "$root/fleet-oneshot-polls")"
                polls=$((polls + 1))
                printf '%s\n' "$polls" >"$root/fleet-oneshot-polls"
                if (( polls < 2 )); then
                    printf 'orm-fleet-backup-step.service loaded active running ORM fleet backup\n'
                else
                    rm -- "$root/fleet-oneshot-started"
                    : >"$root/fleet-oneshot-drained"
                    printf 'orm-fleet-backup-step.service loaded inactive dead ORM fleet backup\n'
                fi
            else
                printf 'orm-fleet-backup-step.service loaded inactive dead ORM fleet backup\n'
            fi
        else
            exit 2
        fi
        ;;
    is-enabled)
        [[ "${2:-}" == orm-broker.service ]] || exit 2
        printf 'enabled\n'
        ;;
    is-active)
        case "${2:-}" in
            orm-broker.service)
                broker="$(cat -- "$root/broker-state")"
                if [[ "$broker" == active ]]; then printf 'active\n'; else printf 'inactive\n'; exit 3; fi
                ;;
            orm-provider-events.timer)
                state="$(cat -- "$root/timer-state")"
                if [[ "$state" == active ]]; then printf 'active\n'; else printf 'inactive\n'; exit 3; fi
                ;;
            orm-fleet-backup-step.timer)
                state="$(cat -- "$root/fleet-timer-state")"
                if [[ "$state" == active ]]; then printf 'active\n'; else printf 'inactive\n'; exit 3; fi
                ;;
            *) exit 2 ;;
        esac
        ;;
    stop|start)
        if [[ "${2:-}" == orm-fleet-backup-step.timer ]]; then
            printf '%s\n' "$([[ "$1" == start ]] && printf active || printf inactive)" >"$root/fleet-timer-state"
            if [[ "$1" == stop && -e "$root/delayed-one-shot" ]]; then
                : >"$root/fleet-oneshot-started"
                printf '0\n' >"$root/fleet-oneshot-polls"
            fi
            exit 0
        fi
        if [[ "${2:-}" == orm-provider-events.timer ]]; then
            printf '%s\n' "$([[ "$1" == start ]] && printf active || printf inactive)" >"$root/timer-state"
            if [[ "$1" == stop && -e "$root/delayed-one-shot" ]]; then
                : >"$root/oneshot-started"
                printf '0\n' >"$root/oneshot-polls"
            fi
            if [[ "$1" == stop && -e "$root/delayed-job-after-stop" ]]; then
                : >"$root/system-job-pending"
            fi
            exit 0
        fi
        if [[ "${2:-}" == orm-broker.service ]]; then
            if [[ "$1" == stop ]]; then
                [[ "$(cat -- "$root/broker-state")" == active ]] || exit 2
                rm -- "$root/run/orm/broker.sock"
                printf 'inactive\n' >"$root/broker-state"
                exit 0
            fi
            [[ "$(cat -- "$root/broker-state")" == inactive ]] || exit 2
            /usr/bin/perl "$root/check-start-fence.pl"
            /usr/bin/perl "$root/start-broker-fixture.pl" "$root"
            printf 'active\n' >"$root/broker-state"
            exit 0
        fi
        exit 2
        ;;
    *) exit 2 ;;
esac
SH
chmod 0755 "$root/systemctl"

artifact_digest="$(printf '%064d' 0 | tr '0' 'a')"
job_one="11111111111111111111111111111111"
job_two="22222222222222222222222222222222"
job_active="33333333333333333333333333333333"
job_pending="55555555555555555555555555555555"
job_crash="66666666666666666666666666666666"
preview_digest="$(ORM_MAINTENANCE_TEST_ROOT="$root" /usr/bin/perl -MJSON::PP -MDigest::SHA=sha256_hex -e '
    my $plan = {
        installedVersion => "1.0.0",
        candidateVersion => "2.0.0",
        release => { artifactSha256 => $ARGV[0] },
        summary => { map { $_ => 0 } qw(add adopt normalize replace unchanged move conflict retire) },
        fileActions => [{ key => "broker_handler", action => "replace",
            target => "/usr/local/cpanel/3rdparty/orm/bin/orm-broker.pl" }],
    };
    my $preview = {
        schema => "orm-update-preview-v2", verified => JSON::PP::true,
        signatureVerified => JSON::PP::true, mutationsApplied => JSON::PP::false,
        targetComparison => "test-fixture", attestationStatus => "verified",
        %{$plan},
    };
    my $json = JSON::PP->new->canonical->utf8;
    open my $out, ">:raw", "$ENV{ORM_MAINTENANCE_TEST_ROOT}/preview.json" or die $!;
    print {$out} $json->encode($preview);
    close $out or die $!;
    print sha256_hex($json->encode($plan));
' "$artifact_digest")"
chmod 0600 "$root/preview.json"

write_job() {
    local id="$1"
    ORM_MAINTENANCE_TEST_ROOT="$root" /usr/bin/perl -MJSON::PP -e '
        my ($path, $id, $artifact, $plan) = @ARGV;
        my $record = {
            schema => "orm-update-job-v2", id => $id, state => "running",
            installedVersion => "1.0.0", candidateVersion => "2.0.0",
            artifactSha256 => $artifact, previewPlanSha256 => $plan,
        };
        open my $out, ">:raw", $path or die $!;
        print {$out} JSON::PP->new->canonical->utf8->encode($record), "\n";
        close $out or die $!;
    ' "$state/jobs/$id.json" "$id" "$artifact_digest" "$preview_digest"
    chmod 0600 "$state/jobs/$id.json"
}

exec {lifecycle_fd}<>"$root/run/lock/orm-lifecycle.lock"
flock -x "$lifecycle_fd"
export ORM_LIFECYCLE_LOCK="$root/run/lock/orm-lifecycle.lock"
export ORM_LIFECYCLE_LOCK_HELD=1
export ORM_LIFECYCLE_LOCK_FD="$lifecycle_fd"
export ORM_MAINTENANCE_TESTING=1
export ORM_MAINTENANCE_TEST_ROOT="$root"
export ORM_MAINTENANCE_TEST_SYSTEMCTL="$root/systemctl"

run_coordinator() {
    /usr/bin/perl "$repo_root/bin/orm-maintenance-coordinator.pl" "$1" --fixture
}
run_recovery() {
    /usr/bin/perl "$package/bin/orm-maintenance-recovery.pl" "$1" --fixture
}
run_verify() {
    local expected_artifact="$artifact_digest"
    if [[ "$#" -ge 2 ]]; then
        expected_artifact="$2"
    fi
    /usr/bin/perl "$package/bin/orm-maintenance-recovery.pl" --verify-complete \
        "$1" 1.0.0 2.0.0 "$expected_artifact" "$preview_digest" --fixture
}
read_journal_phase() {
    ORM_MAINTENANCE_STATE_ROOT="$state" /usr/bin/perl "$package/bin/orm-maintenance-journal.pl" show \
        | /usr/bin/perl -MJSON::PP -e 'local $/; my $v=decode_json(<>); print $v->{phase}'
}

: >"$root/delayed-one-shot"
write_job "$job_one"
run_coordinator "$job_one"
[[ "$(read_journal_phase)" == complete ]]
[[ ! -e "$state/maintenance.json" ]]
[[ "$(cat -- "$root/timer-state")" == active ]]
[[ "$(cat -- "$root/fleet-timer-state")" == active ]]
[[ -e "$root/oneshot-drained" && "$(cat -- "$root/oneshot-polls")" -ge 2 ]]
[[ -e "$root/fleet-oneshot-drained" && "$(cat -- "$root/fleet-oneshot-polls")" -ge 2 ]]
rm -- "$root/delayed-one-shot" "$root/oneshot-drained" "$root/oneshot-polls"
rm -- "$root/fleet-oneshot-drained" "$root/fleet-oneshot-polls"
[[ "$(grep -c '^stop orm-provider-events.timer$' "$root/systemctl.calls")" == 1 ]]
[[ "$(grep -c '^start orm-provider-events.timer$' "$root/systemctl.calls")" == 1 ]]
[[ "$(grep -c '^stop orm-fleet-backup-step.timer$' "$root/systemctl.calls")" == 1 ]]
[[ "$(grep -c '^start orm-fleet-backup-step.timer$' "$root/systemctl.calls")" == 1 ]]
! grep -Eq '^(stop|start) orm-broker\.service$' "$root/systemctl.calls"

# Status verification must accept only a matching, complete maintenance result.
flock -u "$lifecycle_fd"
[[ "$(run_verify "$job_one")" == success ]]
if run_verify "$job_one" "$(printf '%064d' 0 | tr '0' 'c')" 1>/dev/null 2>&1; then
    printf 'A mismatched release digest must not verify.\n' >&2
    exit 1
fi
cp -- "$state/maintenance.journal.json" "$root/maintenance.journal.saved"
/usr/bin/perl -MJSON::PP -e '
    my $path = shift;
    open my $in, "<:raw", $path or die $!;
    my $journal = decode_json(do { local $/; <$in> });
    close $in or die $!;
    $journal->{updater_outcome} = "none";
    open my $out, ">:raw", $path or die $!;
    print {$out} JSON::PP->new->canonical->utf8->encode($journal), "\n";
    close $out or die $!;
' "$state/maintenance.journal.json"
chmod 0600 "$state/maintenance.journal.json"
if run_verify "$job_one" 1>/dev/null 2>&1; then
    printf 'A completed journal without a terminal updater outcome must not verify.\n' >&2
    exit 1
fi
mv -- "$root/maintenance.journal.saved" "$state/maintenance.journal.json"
chmod 0600 "$state/maintenance.journal.json"
printf 'orm-release-apply-%s.service\n' "$job_one" >"$root/active-apply-unit"
if run_verify "$job_one" 1>/dev/null 2>&1; then
    printf 'An active apply unit must not verify.\n' >&2
    exit 1
fi
rm -- "$root/active-apply-unit"
printf 'orm-release-apply-%s.service\n' "$job_one" >"$root/inactive-apply-unit"
[[ "$(run_verify "$job_one")" == success ]]
rm -- "$root/inactive-apply-unit"
: >"$state/transaction.fixture"
chmod 0600 "$state/transaction.fixture"
if run_verify "$job_one" 1>/dev/null 2>&1; then
    printf 'A retained transaction workspace must not verify.\n' >&2
    exit 1
fi
rm -- "$state/transaction.fixture"
: >"$state/maintenance.json"
chmod 0600 "$state/maintenance.json"
if run_verify "$job_one" 1>/dev/null 2>&1; then
    printf 'A retained maintenance marker must not verify.\n' >&2
    exit 1
fi
rm -- "$state/maintenance.json"
flock -x "$lifecycle_fd"

# Exercise active-broker maintenance and the broker_starting admission fence.
/usr/bin/perl "$root/start-broker-fixture.pl" "$root"
printf 'active\n' >"$root/broker-state"
printf 'orm-install-manifest-v3\nversion|1.0.0\n' >"$package/install-manifest"
chmod 0600 "$package/install-manifest"
write_job "$job_active"
run_coordinator "$job_active"
[[ "$(read_journal_phase)" == complete ]]
[[ ! -e "$state/maintenance.json" ]]
[[ "$(cat -- "$root/broker-state")" == active ]]
[[ -S "$root/run/orm/broker.sock" ]]
[[ "$(grep -c '^stop orm-broker.service$' "$root/systemctl.calls")" == 1 ]]
[[ "$(grep -c '^start orm-broker.service$' "$root/systemctl.calls")" == 1 ]]
[[ "$(grep -c '^broker_starting ' "$root/start-fence.calls")" == 1 ]]

# Force an ambiguous apply with a retained transaction. Recovery must leave the
# admission marker in place until the explicit transaction issue is resolved.
printf 'orm-install-manifest-v3\nversion|1.0.0\n' >"$package/install-manifest"
chmod 0600 "$package/install-manifest"
write_job "$job_two"
: >"$root/apply.fail"
if run_coordinator "$job_two"; then
    printf 'Expected the ambiguous apply to require explicit recovery.\n' >&2
    exit 1
fi
[[ "$(read_journal_phase)" == recovery_required ]]
[[ -f "$state/maintenance.json" ]]
[[ "$(cat -- "$root/timer-state")" == inactive ]]

if run_recovery "$job_two"; then
    printf 'Recovery must refuse while a signed-update transaction is retained.\n' >&2
    exit 1
fi
[[ -f "$state/maintenance.json" ]]
[[ "$(read_journal_phase)" == recovery_required ]]

# A retained file transaction can use only the separately fenced recovery
# admission. The marker remains while both locks and exact release identity
# are checked; a stale plan or timer inventory must fail closed.
(
    source "$repo_root/packaging/lib.sh"
    ORM_LIFECYCLE_LOCK="$root/run/lock/orm-lifecycle.lock"
    ORM_LIFECYCLE_LOCK_HELD=1
    ORM_LIFECYCLE_LOCK_FD="$lifecycle_fd"
    export ORM_MAINTENANCE_STATE_ROOT="$state"
    ORM_SYSTEMCTL="$root/systemctl"
    ORM_PERL=/usr/bin/perl
    orm_acquire_retained_recovery_admission "$state"
    timer_digest="$(orm_fleet_timer_enablement_digest)"
    journal_tool="$package/bin/orm-maintenance-journal.pl"
    if "$journal_tool" validate-retained-recovery "$job_two" 1.0.0 2.0.0 \
        "$artifact_digest" "$(printf '%064d' 0 | tr 0 d)" "$timer_digest" \
        "$BASHPID" "$lifecycle_fd" "$ORM_RETAINED_RECOVERY_ADMISSION_FD" >/dev/null 2>&1; then
        printf 'Retained recovery accepted a changed preview plan.\n' >&2; exit 1
    fi
    if "$journal_tool" validate-retained-recovery "$job_two" 1.0.0 2.0.0 \
        "$artifact_digest" "$preview_digest" "$(printf '%064d' 0 | tr 0 d)" \
        "$BASHPID" "$lifecycle_fd" "$ORM_RETAINED_RECOVERY_ADMISSION_FD" >/dev/null 2>&1; then
        printf 'Retained recovery accepted changed timer enablement.\n' >&2; exit 1
    fi
    "$journal_tool" validate-retained-recovery "$job_two" 1.0.0 2.0.0 \
        "$artifact_digest" "$preview_digest" "$timer_digest" \
        "$BASHPID" "$lifecycle_fd" "$ORM_RETAINED_RECOVERY_ADMISSION_FD" >/dev/null
)
cp -p -- "$state/maintenance.json" "$root/marker.backup"
rm -- "$state/maintenance.json"
if (
    source "$repo_root/packaging/lib.sh"
    ORM_LIFECYCLE_LOCK="$root/run/lock/orm-lifecycle.lock"
    ORM_LIFECYCLE_LOCK_HELD=1
    ORM_LIFECYCLE_LOCK_FD="$lifecycle_fd"
    orm_acquire_retained_recovery_admission "$state"
); then
    printf 'Retained recovery accepted a missing maintenance marker.\n' >&2; exit 1
fi
mv -- "$root/marker.backup" "$state/maintenance.json"

rm -- "$state/transaction.fixture"
run_recovery "$job_two"
[[ "$(read_journal_phase)" == complete ]]
[[ ! -e "$state/maintenance.json" ]]
[[ "$(cat -- "$root/timer-state")" == active ]]
[[ "$(cat -- "$package/install-manifest" | sed -n '2s/^version|//p')" == 1.0.0 ]]
[[ "$(cat -- "$root/broker-state")" == active ]]
[[ -S "$root/run/orm/broker.sock" ]]
[[ "$(grep -c '^stop orm-broker.service$' "$root/systemctl.calls")" == 2 ]]
[[ "$(grep -c '^start orm-broker.service$' "$root/systemctl.calls")" == 2 ]]
[[ "$(grep -c '^broker_starting ' "$root/start-fence.calls")" == 2 ]]
flock -u "$lifecycle_fd"
[[ "$(run_verify "$job_two")" == rolled_back ]]
flock -x "$lifecycle_fd"

# A systemd job that appears after timer shutdown must block apply and recovery
# until systemd reports that the job has settled.
rm -f -- "$root/apply-called"
: >"$root/delayed-job-after-stop"
write_job "$job_pending"
if run_coordinator "$job_pending"; then
    printf 'A pending ORM systemd job must block maintenance apply.\n' >&2
    exit 1
fi
[[ "$(read_journal_phase)" == recovery_required ]]
[[ -f "$state/maintenance.json" && -e "$root/system-job-pending" ]]
[[ "$(cat -- "$root/timer-state")" == inactive ]]
[[ "$(cat -- "$root/broker-state")" == active ]]
[[ ! -e "$root/apply-called" ]]
if run_recovery "$job_pending"; then
    printf 'Recovery must wait while an ORM systemd job remains pending.\n' >&2
    exit 1
fi
[[ "$(read_journal_phase)" == recovery_required && -f "$state/maintenance.json" ]]
rm -- "$root/system-job-pending" "$root/delayed-job-after-stop"
# A manual step can already be running without a pending systemd job. Check
# both the initial snapshot and a start racing the admission reopen boundary.
for sample in 'restore_intent active running' 'restore_intent failed failed' \
    'restore_intent inactive running' 'restore_intent inactive dead' 'admission_reopen_intent active running'; do
    printf '%s\n' "$sample" >"$root/recovery-fleet-step"
    if [[ "$sample" == 'restore_intent inactive dead' ]]; then : >"$root/duplicate-fleet-step"; fi
    if run_recovery "$job_pending" 2>"$root/recovery-fleet.err"; then
        printf 'Recovery reopened admission with a busy or ambiguous fleet step.\n' >&2
        exit 1
    fi
    grep -Fq 'fleet backup activity prevent' "$root/recovery-fleet.err"
    [[ -e "$root/observed-fleet-step" && "$(read_journal_phase)" == recovery_required ]]
    [[ -f "$state/maintenance.json" && ! -e "$root/apply-called" ]]
    [[ "$(cat -- "$root/fleet-timer-state")" == inactive && "$(cat -- "$root/timer-state")" == inactive ]]
    rm -- "$root/observed-fleet-step" "$root/recovery-fleet.err"
    if [[ -e "$root/duplicate-fleet-step" ]]; then rm -- "$root/duplicate-fleet-step"; fi
done
printf 'always inactive dead\n' >"$root/recovery-fleet-step"
run_recovery "$job_pending"
[[ "$(read_journal_phase)" == complete ]]
[[ ! -e "$state/maintenance.json" ]]
[[ "$(cat -- "$root/timer-state")" == active ]]
[[ "$(cat -- "$root/broker-state")" == active ]]
[[ -S "$root/run/orm/broker.sock" ]]
flock -u "$lifecycle_fd"
# A legitimate activation after timer restoration cannot invalidate the
# already reconciled release, or keep status verification stuck forever.
[[ -e "$root/observed-fleet-step" && "$(cat -- "$root/fleet-timer-state")" == active ]]
rm -- "$root/observed-fleet-step"
printf 'always active running\n' >"$root/recovery-fleet-step"
[[ "$(run_verify "$job_pending")" == rolled_back ]]
[[ -e "$root/observed-fleet-step" ]]
rm -- "$root/recovery-fleet-step" "$root/observed-fleet-step"
flock -x "$lifecycle_fd"

# Kill the coordinator at the durable timers_stopped phase. The admission
# marker and old package remain; recovery must restore the original state
# without starting an apply transaction.
rm -f -- "$root/apply-called"
: >"$root/pause-at-timers-stopped"
write_job "$job_crash"
/usr/bin/perl "$repo_root/bin/orm-maintenance-coordinator.pl" "$job_crash" --fixture \
    >"$root/crash-coordinator.out" 2>"$root/crash-coordinator.err" &
coordinator_pid=$!
for _ in $(seq 1 200); do
    if [[ -e "$root/oneshot-paused" ]]; then break; fi
    if ! kill -0 "$coordinator_pid" 2>/dev/null; then
        cat -- "$root/crash-coordinator.err" >&2
        printf 'Coordinator exited before the interruption point.\n' >&2
        exit 1
    fi
    sleep 0.05
done
[[ -e "$root/oneshot-paused" && "$(read_journal_phase)" == timers_stopped ]]
kill -KILL "$coordinator_pid"
set +e
wait "$coordinator_pid"
coordinator_status=$?
set -e
[[ "$coordinator_status" == 137 ]]
coordinator_pid=''
for _ in $(seq 1 200); do
    [[ -e "$root/oneshot-pause-exited" ]] && break
    sleep 0.05
done
[[ -e "$root/oneshot-pause-exited" ]]
timeout_pid="$(cat -- "$root/timeout-pid")"
for _ in $(seq 1 200); do
    kill -0 "$timeout_pid" 2>/dev/null || break
    sleep 0.05
done
! kill -0 "$timeout_pid" 2>/dev/null
rm -- "$root/pause-at-timers-stopped"
[[ "$(read_journal_phase)" == timers_stopped ]]
[[ -f "$state/maintenance.json" ]]
[[ "$(cat -- "$root/timer-state")" == inactive ]]
[[ "$(cat -- "$root/broker-state")" == active ]]
[[ -S "$root/run/orm/broker.sock" ]]
[[ ! -e "$root/apply-called" ]]
run_recovery "$job_crash"
[[ "$(read_journal_phase)" == complete ]]
[[ ! -e "$state/maintenance.json" ]]
[[ "$(cat -- "$root/timer-state")" == active ]]
[[ "$(cat -- "$root/broker-state")" == active ]]
[[ -S "$root/run/orm/broker.sock" ]]
flock -u "$lifecycle_fd"
[[ "$(run_verify "$job_crash")" == rolled_back ]]

# An enabled fleet timer sends even a display-only release through the
# journaled maintenance path so the timer is stopped and drained.
rm -f -- "$root/apply.fail"
job_ui_enabled="77777777777777777777777777777777"
job_ui_masked="88888888888888888888888888888888"
job_nonmaintenance="44444444444444444444444444444444"
preview_digest="$(ORM_MAINTENANCE_TEST_ROOT="$root" /usr/bin/perl -MJSON::PP -MDigest::SHA=sha256_hex -e '
    my $plan = {
        installedVersion => "1.0.0",
        candidateVersion => "2.0.0",
        release => { artifactSha256 => $ARGV[0] },
        summary => { map { $_ => 0 } qw(add adopt normalize replace unchanged move conflict retire) },
        fileActions => [{ key => "whm_cgi", action => "unchanged",
            target => "/usr/local/cpanel/whostmgr/docroot/cgi/addon_open_redis_manager.php" }],
    };
    $plan->{summary}->{unchanged} = 1;
    my $preview = {
        schema => "orm-update-preview-v2", verified => JSON::PP::true,
        signatureVerified => JSON::PP::true, mutationsApplied => JSON::PP::false,
        targetComparison => "test-fixture", attestationStatus => "verified",
        %{$plan},
    };
    my $json = JSON::PP->new->canonical->utf8;
    open my $out, ">:raw", "$ENV{ORM_MAINTENANCE_TEST_ROOT}/preview.json" or die $!;
    print {$out} $json->encode($preview);
    close $out or die $!;
    print sha256_hex($json->encode($plan));
' "$artifact_digest")"
chmod 0600 "$root/preview.json"
printf 'orm-install-manifest-v3\nversion|1.0.0\n' >"$package/install-manifest"
chmod 0600 "$package/install-manifest"
printf 'masked\n' >"$root/fleet-enable-state"
write_job "$job_ui_masked"
flock -x "$lifecycle_fd"
rm -f -- "$root/apply-called" "$root/nonmaintenance-lock-handoff"
if run_coordinator "$job_ui_masked"; then
    printf 'An unverifiable fleet timer enablement must block release routing.\n' >&2
    exit 1
fi
[[ ! -e "$state/maintenance.json" && ! -e "$root/apply-called" ]]
[[ "$(cat -- "$root/fleet-timer-state")" == active ]]
printf 'inactive\n' >"$root/fleet-timer-state"
if run_coordinator "$job_ui_masked"; then
    printf 'A masked inactive fleet timer must block release routing.\n' >&2
    exit 1
fi
[[ ! -e "$state/maintenance.json" && ! -e "$root/apply-called" ]]
printf 'active\n' >"$root/fleet-timer-state"
printf 'enabled\n' >"$root/fleet-enable-state"
write_job "$job_ui_enabled"
run_coordinator "$job_ui_enabled"
[[ "$(read_journal_phase)" == complete ]]
[[ ! -e "$state/maintenance.json" && ! -e "$root/nonmaintenance-lock-handoff" ]]
[[ "$(cat -- "$root/fleet-timer-state")" == active ]]

# With the fleet timer disabled and inactive, the display-only release can
# still use the validated direct lifecycle-lock handoff.
printf 'disabled\n' >"$root/fleet-enable-state"
printf 'inactive\n' >"$root/fleet-timer-state"
printf 'orm-install-manifest-v3\nversion|1.0.0\n' >"$package/install-manifest"
chmod 0600 "$package/install-manifest"
write_job "$job_nonmaintenance"
run_coordinator "$job_nonmaintenance"
[[ -f "$root/nonmaintenance-lock-handoff" ]]
[[ "$(cat -- "$root/nonmaintenance-lock-handoff")" == "1|$lifecycle_fd|$ORM_LIFECYCLE_LOCK" ]]
[[ ! -e "$state/maintenance.json" ]]
[[ "$(read_journal_phase)" == complete ]]
flock -u "$lifecycle_fd"
printf 'ORM maintenance coordinator, active-broker fence, and recovery fixtures passed.\n'
