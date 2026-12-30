#!/usr/bin/env bash
set -Eeuo pipefail

# Full uninstall uses an isolated root-owned package tree. The runner sources
# the production library, remaps every writable path, and fails before a
# lifecycle command if any target escapes this fixture.
# Alpine disposable fixture dependency: apk add util-linux-misc (mountpoint).
[[ "$(id -u)" == 0 && "$(uname -s)" == Linux ]] || {
    printf 'Run this fixture as root on isolated Linux.\n' >&2
    exit 1
}
# With no arguments, run every case. A bounded group keeps the same assertions
# while allowing slow emulated Linux guests to report progress and finish.
group=all
if [[ $# -ne 0 ]]; then
    if [[ $# -ne 2 || "$1" != --group ]]; then
        printf 'Usage: %s [--group readiness|rollback|interruption|completion]\n' "$0" >&2
        exit 2
    fi
    group="$2"
fi
case "$group" in
    all|readiness|rollback|interruption|completion) ;;
    *) printf 'Unknown fixture group: %s\n' "$group" >&2; exit 2 ;;
esac
run_group() { [[ "$group" == all || "$group" == "$1" ]]; }
checkpoint() { printf 'fixture checkpoint: %s\n' "$1"; }
repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
fixture="$(mktemp -d /tmp/orm-fleet-uninstall-XXXXXXXX)"
chmod 0700 -- "$fixture"
cleanup_fixture() {
    [[ "$fixture" =~ ^/tmp/orm-fleet-uninstall-[A-Za-z0-9]{8}$ && -d "$fixture" \
        && ! -L "$fixture" && "$(stat -c '%u:%a' -- "$fixture")" == 0:700 ]] || return 1
    local mountpoint_status=0
    mountpoint -q -- "$fixture" || mountpoint_status=$?
    [[ "$mountpoint_status" == 32 ]] || return 1
    rm -rf -- "$fixture"
}
trap cleanup_fixture EXIT
command -v mountpoint >/dev/null 2>&1 && mountpoint -q -- /proc || {
    printf 'The util-linux mountpoint command is required.\n' >&2; exit 1;
}
mountpoint_status=0
mountpoint -q -- "$fixture" || mountpoint_status=$?
[[ "$mountpoint_status" == 32 ]] || {
    printf 'The mountpoint command lacks util-linux exit semantics.\n' >&2; exit 1;
}
source "$repo/packaging/lib.sh"

configure_case() {
    local name="$1" key source target mode
    export TEST_ROOT="$fixture/$name"
    export TEST_CALLS="$TEST_ROOT/calls"
    export TEST_SYSTEMCTL_STATE="$TEST_ROOT/systemctl"
    export TEST_PLUGIN_STATE="$TEST_ROOT/plugin"
    export TEST_FAIL_RELOAD=0 TEST_DRAIN=0 TEST_KILL_AFTER_TIMER_STOP=0 TEST_KILL_AFTER_PLUGIN=0 TEST_FAIL_RETIRE=0
    export TEST_FLEET_JOBS="$TEST_ROOT/var/cpanel/orm/fleet-backup-jobs"
    export TMPDIR="$TEST_ROOT/tmp"
    export ORM_CPANEL_ROOT="$TEST_ROOT/cpanel" ORM_CPanel_THEME=jupiter
    export ORM_INSTALL_PLUGIN="$TEST_ROOT/bin/install_plugin"
    export ORM_UNINSTALL_PLUGIN="$TEST_ROOT/bin/uninstall_plugin"
    export ORM_REGISTER_APPCONFIG="$TEST_ROOT/bin/register_appconfig"
    export ORM_UNREGISTER_APPCONFIG="$TEST_ROOT/bin/unregister_appconfig"
    export ORM_RESTART_CPANELD="$TEST_ROOT/bin/restartsrv_cpsrvd"
    export ORM_IS_REGISTERED="$TEST_ROOT/bin/is_registered_with_appconfig"
    export ORM_MANAGE_HOOKS="$TEST_ROOT/bin/manage_hooks"
    export ORM_ACCOUNT_CREATE_HOOK="$ORM_CPANEL_ROOT/3rdparty/bin/orm-account-create-hook.php"
    export ORM_ACCOUNT_REMOVE_HOOK="$ORM_CPANEL_ROOT/3rdparty/bin/orm-account-remove-hook.php"
    export ORM_CPanel_LIVE="$ORM_CPANEL_ROOT/base/frontend/jupiter/orm"
    export ORM_WHM_CGI="$ORM_CPANEL_ROOT/whostmgr/docroot/cgi"
    export ORM_WHM_ICONS="$ORM_CPANEL_ROOT/whostmgr/docroot/addon_plugins"
    export ORM_3RDPARTY="$ORM_CPANEL_ROOT/3rdparty/orm"
    export ORM_INSTALL_MANIFEST="$ORM_3RDPARTY/install-manifest"
    export ORM_APPCONFIG="$TEST_ROOT/var/cpanel/apps/open_redis_manager.conf"
    export ORM_UPDATE_STATE_ROOT="$TEST_ROOT/var/cpanel/orm/updates"
    export ORM_LIFECYCLE_LOCK="$TEST_ROOT/run/lock/orm-lifecycle.lock"
    export ORM_BROKER_SOCKET="$TEST_ROOT/run/orm/broker.sock"
    export ORM_SYSTEMCTL="$TEST_ROOT/bin/systemctl"
    export ORM_BROKER_BIN="$ORM_3RDPARTY/bin/orm-broker.pl"
    export ORM_BROKER_LIB="$ORM_3RDPARTY/lib/Orm/Broker"
    export ORM_BROKER_UNIT="$TEST_ROOT/etc/systemd/system/orm-broker.service"
    export ORM_INSTANCE_ROOT="$TEST_ROOT/etc/orm-instances"
    export ORM_INSTANCE_DATA="$TEST_ROOT/var/lib/orm-instances"
    export ORM_INSTANCE_UNIT="$TEST_ROOT/etc/systemd/system/orm-instance@.service"
    export ORM_INSTANCE_LAUNCHER="$ORM_3RDPARTY/bin/orm-instance-launcher"
    export ORM_METRICS_COLLECTOR="$ORM_3RDPARTY/bin/orm-metrics-collect.pl"
    export ORM_METRICS_SERVICE="$TEST_ROOT/etc/systemd/system/orm-metrics-collect@.service"
    export ORM_METRICS_TIMER="$TEST_ROOT/etc/systemd/system/orm-metrics-collect@.timer"
    export ORM_PROVIDER_EVENTS_CONFIG="$TEST_ROOT/etc/orm-provider-events.json"
    export ORM_PROVIDER_EVENTS_ROOT="$TEST_ROOT/var/lib/orm-events"
    export ORM_PROVIDER_EVENTS_OUTBOX="$ORM_PROVIDER_EVENTS_ROOT/outbox"
    export ORM_PROVIDER_EVENTS_SERVICE="$TEST_ROOT/etc/systemd/system/orm-provider-events.service"
    export ORM_PROVIDER_EVENTS_TIMER="$TEST_ROOT/etc/systemd/system/orm-provider-events.timer"
    export ORM_PODMAN_METRICS_SERVICE="$TEST_ROOT/etc/systemd/system/orm-podman-metrics.service"
    export ORM_PODMAN_METRICS_TIMER="$TEST_ROOT/etc/systemd/system/orm-podman-metrics.timer"
    export ORM_FLEET_BACKUP_STEP_SERVICE="$TEST_ROOT/etc/systemd/system/orm-fleet-backup-step.service"
    export ORM_FLEET_BACKUP_STEP_TIMER="$TEST_ROOT/etc/systemd/system/orm-fleet-backup-step.timer"
    export ORM_PODMAN_STATE_ROOT="$TEST_ROOT/var/lib/orm-podman"
    mkdir -p -- "$TEST_ROOT/bin" "$TMPDIR" "$TEST_ROOT/var/cpanel/apps" \
        "$TEST_ROOT/var/cpanel/orm" "$TEST_ROOT/run/lock" \
        "$TEST_ROOT/etc/systemd/system" "$TEST_ROOT/var/lib"
    chmod 0700 -- "$TEST_ROOT"
    install -d -o root -g root -m 0711 "$ORM_INSTANCE_ROOT" "$ORM_INSTANCE_DATA"
    printf 'fixture metadata\n' >"$ORM_INSTANCE_ROOT/fixture.json"
    printf 'fixture backup bytes\n' >"$ORM_INSTANCE_DATA/fixture.rdb"
    chmod 0600 "$ORM_INSTANCE_ROOT/fixture.json" "$ORM_INSTANCE_DATA/fixture.rdb"
    printf 'registered\n' >"$TEST_PLUGIN_STATE"
    printf '1\n' >"$TEST_ROOT/appconfig-registered"
    mkdir -p -- "$ORM_CPANEL_ROOT/base/frontend/jupiter/dynamicui"
    cat >"$TEST_ROOT/dynamicui-feature-baseline" <<'DYNAMICUI'
description=>$LANG{'Open Redis Manager'},feature=>open_redis_manager,file=>open_redis_manager,group=>orm_cache_control,height=>48,imgtype=>icon,itemdesc=>$LANG{'Open Redis Manager'},itemorder=>1,subtype=>img,type=>image,url=>orm/index.live.php,width=>48
DYNAMICUI
    cat >"$TEST_ROOT/dynamicui-group-baseline" <<'DYNAMICUI'
description=>$LANG{'Open Redis Manager'},file=>group_orm_cache_control,group=>orm_cache_control,groupdesc=>$LANG{'Open Redis Manager'},grouporder=>75,height=>32,imgtype=>icon,subtype=>img,type=>image,width=>32
DYNAMICUI
    cp -- "$TEST_ROOT/dynamicui-feature-baseline" "$ORM_CPANEL_ROOT/base/frontend/jupiter/dynamicui/dynamicui_open_redis_manager.conf"
    cp -- "$TEST_ROOT/dynamicui-group-baseline" "$ORM_CPANEL_ROOT/base/frontend/jupiter/dynamicui/dynamicui_group_orm_cache_control.conf"
    chmod 0644 -- "$ORM_CPANEL_ROOT/base/frontend/jupiter/dynamicui/"*.conf
    printf 'enabled\n' >"$TEST_SYSTEMCTL_STATE.fleet-enabled"
    printf 'active\n' >"$TEST_SYSTEMCTL_STATE.fleet-active"
    printf 'inactive\n' >"$TEST_SYSTEMCTL_STATE.step-active"
    for service in broker events podman; do
        printf 'disabled\n' >"$TEST_SYSTEMCTL_STATE.$service-enabled"
        printf 'inactive\n' >"$TEST_SYSTEMCTL_STATE.$service-active"
    done
    cat >"$ORM_SYSTEMCTL" <<'SH'
#!/usr/bin/env bash
set -Eeuo pipefail
printf '%s\n' "$*" >>"$TEST_CALLS"
unit="${*: -1}"
case "$unit" in
    orm-fleet-backup-step.timer) key=fleet; unit_file="$ORM_FLEET_BACKUP_STEP_TIMER" ;;
    orm-fleet-backup-step.service) key=step; unit_file="$ORM_FLEET_BACKUP_STEP_SERVICE" ;;
    orm-broker.service) key=broker; unit_file="$ORM_BROKER_UNIT" ;;
    orm-provider-events.timer) key=events; unit_file="$ORM_PROVIDER_EVENTS_TIMER" ;;
    orm-provider-events.service) key=events; unit_file="$ORM_PROVIDER_EVENTS_SERVICE" ;;
    orm-podman-metrics.timer) key=podman; unit_file="$ORM_PODMAN_METRICS_TIMER" ;;
    orm-podman-metrics.service) key=podman; unit_file="$ORM_PODMAN_METRICS_SERVICE" ;;
    *) key=none; unit_file= ;;
esac
case "$1" in
    show)
        case "${3:-}" in
            LoadState)
                if [[ -f "$unit_file" ]]; then printf 'loaded\n'
                else printf 'not-found\n'; fi
                ;;
            FragmentPath)
                if [[ -f "$unit_file" ]]; then printf '%s\n' "$unit_file"
                else printf '\n'; fi
                ;;
            SourcePath|DropInPaths) printf '\n' ;;
            *) exit 2 ;;
        esac
        ;;
    list-units|list-unit-files) exit 0 ;;
    is-enabled)
        if [[ -n "$unit_file" && ! -f "$unit_file" ]]; then
            printf 'not-found\n'
        elif [[ -f "$TEST_SYSTEMCTL_STATE.$key-enabled" ]]; then
            cat -- "$TEST_SYSTEMCTL_STATE.$key-enabled"
        else
            printf 'not-found\n'
        fi
        ;;
    is-active)
        if [[ "$key" == step && "$TEST_DRAIN" == 1 ]]; then
            polls="$(cat -- "$TEST_SYSTEMCTL_STATE.polls")"
            polls=$((polls + 1))
            printf '%s\n' "$polls" >"$TEST_SYSTEMCTL_STATE.polls"
            if [[ "$polls" -ge 2 ]]; then printf 'inactive\n' >"$TEST_SYSTEMCTL_STATE.step-active"; fi
        fi
        cat -- "$TEST_SYSTEMCTL_STATE.$key-active"
        ;;
    stop)
        printf 'inactive\n' >"$TEST_SYSTEMCTL_STATE.$key-active"
        if [[ "$key" == fleet && "${TEST_KILL_AFTER_TIMER_STOP:-0}" == 1 ]]; then
            kill -KILL "$PPID"
        fi
        ;;
    start) printf 'active\n' >"$TEST_SYSTEMCTL_STATE.$key-active" ;;
    enable)
        if [[ "${2:-}" == --runtime ]]; then printf 'enabled-runtime\n' >"$TEST_SYSTEMCTL_STATE.$key-enabled"
        else printf 'enabled\n' >"$TEST_SYSTEMCTL_STATE.$key-enabled"; fi
        ;;
    disable)
        printf 'disabled\n' >"$TEST_SYSTEMCTL_STATE.$key-enabled"
        if [[ " $* " == *' --now '* ]]; then printf 'inactive\n' >"$TEST_SYSTEMCTL_STATE.$key-active"; fi
        ;;
    daemon-reload)
        if [[ "$TEST_FAIL_RELOAD" == 1 && ! -e "$TEST_SYSTEMCTL_STATE.failed-once" ]]; then
            : >"$TEST_SYSTEMCTL_STATE.failed-once"
            exit 73
        fi
        ;;
    *) exit 2 ;;
esac
SH
    cat >"$ORM_UNINSTALL_PLUGIN" <<'SH'
#!/usr/bin/env bash
set -Eeuo pipefail
[[ "$2" == --theme=jupiter ]]
rm -- "$TEST_PLUGIN_STATE"
rm -f -- "$ORM_CPANEL_ROOT/base/frontend/jupiter/dynamicui/dynamicui_open_redis_manager.conf" \
    "$ORM_CPANEL_ROOT/base/frontend/jupiter/dynamicui/dynamicui_group_orm_cache_control.conf"
printf 'uninstall-plugin\n' >>"$TEST_CALLS"
if [[ "${TEST_KILL_AFTER_PLUGIN:-0}" == 1 ]]; then kill -KILL "$PPID"; fi
SH
    cat >"$ORM_INSTALL_PLUGIN" <<'SH'
#!/usr/bin/env bash
set -Eeuo pipefail
[[ "$2" == --theme && "$3" == jupiter ]]
printf 'registered\n' >"$TEST_PLUGIN_STATE"
cp -- "$TEST_ROOT/dynamicui-feature-baseline" "$ORM_CPANEL_ROOT/base/frontend/jupiter/dynamicui/dynamicui_open_redis_manager.conf"
cp -- "$TEST_ROOT/dynamicui-group-baseline" "$ORM_CPANEL_ROOT/base/frontend/jupiter/dynamicui/dynamicui_group_orm_cache_control.conf"
chmod 0644 -- "$ORM_CPANEL_ROOT/base/frontend/jupiter/dynamicui/"*.conf
printf 'install-plugin\n' >>"$TEST_CALLS"
SH
    cat >"$ORM_IS_REGISTERED" <<'SH'
#!/usr/bin/env bash
cat -- "$TEST_ROOT/appconfig-registered"
SH
    cat >"$ORM_UNREGISTER_APPCONFIG" <<'SH'
#!/usr/bin/env bash
set -Eeuo pipefail
[[ "$1" == open_redis_manager ]]
rm -- "$ORM_APPCONFIG"
printf '0\n' >"$TEST_ROOT/appconfig-registered"
SH
    cat >"$ORM_REGISTER_APPCONFIG" <<'SH'
#!/usr/bin/env bash
set -Eeuo pipefail
if [[ "$1" != "$ORM_APPCONFIG" ]]; then
    { cat -- "$1"; printf '\nname=open_redis_manager\n'; } >"$ORM_APPCONFIG"
    chmod 0600 -- "$ORM_APPCONFIG"
fi
printf '1\n' >"$TEST_ROOT/appconfig-registered"
SH
    cat >"$ORM_RESTART_CPANELD" <<'SH'
#!/usr/bin/env bash
[[ "$1" == --restart ]]
printf 'restart-cpsrvd\n' >>"$TEST_CALLS"
SH
    cat >"$ORM_MANAGE_HOOKS" <<'SH'
#!/usr/bin/env bash
[[ "$1" == list ]] && printf 'Whostmgr:\n'
SH
    chmod 0755 "$TEST_ROOT/bin/"*
    while IFS='|' read -r key source target mode; do
        [[ "$target" == "$TEST_ROOT/"* ]] || { printf 'Fixture target escaped: %s\n' "$target" >&2; exit 1; }
        if [[ "$key" == whm_appconfig ]]; then
            mkdir -p -- "$(dirname -- "$target")"
            { cat -- "$source"; printf '\nname=open_redis_manager\n'; } >"$target"
            chmod 0600 -- "$target"
        else
            install -D -o root -g root -m "$mode" "$source" "$target"
        fi
    done < <(orm_package_file_map)
    orm_write_install_manifest "$ORM_INSTALL_MANIFEST"
    write_runner "$TEST_ROOT/run-uninstaller.sh" uninstall.sh
    write_runner "$TEST_ROOT/run-recovery.sh" recover-uninstall.sh
}

write_runner() {
    local runner="$1" source_script="$2" variable
    {
        printf '#!/usr/bin/env bash\nset -Eeuo pipefail\n'
        printf 'source %q\n' "$repo/packaging/lib.sh"
        for variable in TEST_ROOT TEST_CALLS TEST_SYSTEMCTL_STATE TEST_PLUGIN_STATE \
            TEST_FLEET_JOBS TMPDIR ORM_CPANEL_ROOT ORM_CPanel_THEME ORM_INSTALL_PLUGIN ORM_UNINSTALL_PLUGIN \
            ORM_REGISTER_APPCONFIG ORM_UNREGISTER_APPCONFIG ORM_RESTART_CPANELD ORM_IS_REGISTERED ORM_MANAGE_HOOKS \
            ORM_ACCOUNT_CREATE_HOOK ORM_ACCOUNT_REMOVE_HOOK ORM_CPanel_LIVE ORM_WHM_CGI ORM_WHM_ICONS \
            ORM_3RDPARTY ORM_INSTALL_MANIFEST ORM_APPCONFIG ORM_UPDATE_STATE_ROOT ORM_LIFECYCLE_LOCK \
            ORM_BROKER_SOCKET ORM_SYSTEMCTL ORM_BROKER_BIN ORM_BROKER_LIB ORM_BROKER_UNIT \
            ORM_INSTANCE_ROOT ORM_INSTANCE_DATA ORM_INSTANCE_UNIT ORM_INSTANCE_LAUNCHER \
            ORM_METRICS_COLLECTOR ORM_METRICS_SERVICE ORM_METRICS_TIMER ORM_PROVIDER_EVENTS_CONFIG \
            ORM_PROVIDER_EVENTS_ROOT ORM_PROVIDER_EVENTS_OUTBOX ORM_PROVIDER_EVENTS_SERVICE \
            ORM_PROVIDER_EVENTS_TIMER ORM_PODMAN_METRICS_SERVICE ORM_PODMAN_METRICS_TIMER \
            ORM_FLEET_BACKUP_STEP_SERVICE ORM_FLEET_BACKUP_STEP_TIMER ORM_PODMAN_STATE_ROOT; do
            printf 'export %s=%q\n' "$variable" "${!variable}"
        done
        cat <<'SH'
orm_require_root_and_platform() {
    [[ "$(id -u)" == 0 && "$(uname -s)" == Linux ]]
    local key source target mode path
    for path in "$ORM_INSTALL_PLUGIN" "$ORM_UNINSTALL_PLUGIN" "$ORM_RESTART_CPANELD" "$ORM_SYSTEMCTL" \
        "$ORM_MANAGE_HOOKS" "$ORM_LIFECYCLE_LOCK" "$ORM_APPCONFIG" \
        "$ORM_INSTALL_MANIFEST" "$ORM_INSTANCE_ROOT" "$ORM_INSTANCE_DATA" \
        "$ORM_FLEET_BACKUP_STEP_TIMER" "$ORM_FLEET_BACKUP_STEP_SERVICE" \
        "$ORM_PODMAN_STATE_ROOT" "$TEST_FLEET_JOBS"; do
        [[ "$path" == "$TEST_ROOT/"* ]] || orm_die 'fixture path escaped its private root.'
    done
    while IFS='|' read -r key source target mode; do
        [[ "$target" == "$TEST_ROOT/"* ]] || orm_die 'package target escaped its private root.'
    done < <(orm_package_file_map)
}
eval "$(declare -f orm_no_retained_update_transaction | sed '1s/orm_no_retained_update_transaction/orm_no_retained_update_transaction_real/')"
orm_no_retained_update_transaction() { orm_no_retained_update_transaction_real "$TEST_ROOT"; }
eval "$(declare -f orm_uninstall_transaction_retire | sed '1s/orm_uninstall_transaction_retire/orm_uninstall_transaction_retire_real/')"
orm_uninstall_transaction_retire() {
    [[ "${TEST_FAIL_RETIRE:-0}" != 1 ]] || return 1
    orm_uninstall_transaction_retire_real
}
orm_fleet_backup_uninstall_ready() {
    # Publish a job immediately after the first successful Store inspection.
    if [[ "${TEST_LATE_SUBMIT:-0}" == 1 && ! -e "$TEST_ROOT/submitted" ]]; then
        : >"$TEST_ROOT/submitted"
        "$ORM_PERL" -I "$ORM_3RDPARTY/lib" -MOrm::Broker::FleetBackupJobStore -e '
            my ($job, $status) = Orm::Broker::FleetBackupJobStore->new(directory => $ARGV[0])->create_job();
            die $status unless $status eq "valid";
        ' "$TEST_FLEET_JOBS"
        return 0
    fi
    "$ORM_PERL" -I "$ORM_3RDPARTY/lib" -MOrm::Broker::FleetBackupJobStore -e '
        my ($ready, $state) = Orm::Broker::FleetBackupJobStore->new(directory => $ARGV[0])->uninstall_readiness();
        exit(defined($ready) && $ready && ($state eq "ready" || $state eq "absent") ? 0 : 1);
    ' "$TEST_FLEET_JOBS"
}
orm_uninstall_transaction_store_ready() {
    "$ORM_PERL" -I "$ORM_REPO_ROOT/src" -MOrm::Broker::FleetBackupJobStore -e '
        my ($ready, $state) = Orm::Broker::FleetBackupJobStore->new(directory => $ARGV[0])->uninstall_readiness();
        exit(defined($ready) && $ready && ($state eq "ready" || $state eq "absent") ? 0 : 1);
    ' "$TEST_FLEET_JOBS"
}
SH
        tail -n +4 "$repo/packaging/$source_script"
    } >"$runner"
    chmod 0700 -- "$runner"
}

job_state() {
    local state="$1"
    TEST_FLEET_JOBS="$TEST_FLEET_JOBS" "$ORM_PERL" -I "$repo/src" -MOrm::Broker::FleetBackupJobStore -e '
        my $store = Orm::Broker::FleetBackupJobStore->new(directory => $ENV{TEST_FLEET_JOBS});
        my ($job, $created) = $store->create_job(); die $created if $created ne "valid";
        if ($ARGV[0] eq "unknown") {
            my (undef, $result) = $store->mark_inventory_unknown($job->{id}, 0);
            die $result if $result ne "valid";
        } elsif ($ARGV[0] eq "complete") {
            die "names" if ($store->seal_names($job->{id}, [], 0))[1] ne "valid";
            die "inventory" if ($store->seal_inventory($job->{id}, []))[1] ne "valid";
            my (undef, $result) = $store->with_worker_lock(sub {
                my ($worker) = @_;
                return $store->finish_job($job->{id}, $worker);
            });
            die $result if $result ne "valid";
        }
    ' "$state"
}

digest_tree() {
    (cd -- "$TEST_ROOT" && find etc/orm-instances var/lib/orm-instances var/cpanel/orm/fleet-backup-jobs \
        -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum | cut -d' ' -f1)
}

assert_preserved() {
    [[ "$(digest_tree)" == "$before_digest" ]] || { printf 'Fixture data changed.\n' >&2; exit 1; }
}

if run_group readiness; then
for state in queued unknown unsafe; do
    checkpoint "start blocked-$state"
    configure_case "blocked-$state"
    job_state "${state/unsafe/queued}"
    if [[ "$state" == unsafe ]]; then chmod 0644 -- "$TEST_FLEET_JOBS/index.json"; fi
    before_digest="$(digest_tree)"
    if bash "$TEST_ROOT/run-uninstaller.sh" >"$TEST_ROOT/out" 2>&1; then
        printf 'Uninstall accepted %s fleet job state.\n' "$state" >&2; exit 1
    fi
    [[ -f "$TEST_PLUGIN_STATE" && -f "$ORM_INSTALL_MANIFEST" ]]
    ! grep -q '^uninstall-plugin$' "$TEST_CALLS" 2>/dev/null
    ! grep -q '^stop orm-fleet-backup-step.timer$' "$TEST_CALLS" 2>/dev/null
    assert_preserved
    checkpoint "passed blocked-$state"
done

checkpoint 'start admission-occupied'
configure_case admission-occupied
job_state complete
before_digest="$(digest_tree)"
orm_prepare_maintenance_admission "$ORM_UPDATE_STATE_ROOT"
exec {held_admission_fd}<>"$ORM_UPDATE_STATE_ROOT/maintenance.lock"
flock -s "$held_admission_fd"
if bash "$TEST_ROOT/run-uninstaller.sh" >"$TEST_ROOT/out" 2>&1; then
    printf 'Uninstall crossed an occupied worker-admission fence.\n' >&2; exit 1
fi
exec {held_admission_fd}>&-
grep -q 'could not hold exclusive broker-maintenance admission' "$TEST_ROOT/out"
[[ -f "$TEST_PLUGIN_STATE" && -f "$ORM_INSTALL_MANIFEST" ]]
[[ "$(cat "$TEST_SYSTEMCTL_STATE.fleet-enabled")" == enabled ]]
[[ "$(cat "$TEST_SYSTEMCTL_STATE.fleet-active")" == active ]]
! grep -q '^uninstall-plugin$' "$TEST_CALLS" 2>/dev/null
! grep -q '^stop orm-broker.service$' "$TEST_CALLS" 2>/dev/null
assert_preserved
[[ ! -e "$ORM_UPDATE_STATE_ROOT/uninstall-transaction" ]]
checkpoint 'passed admission-occupied'

checkpoint 'start late-submit'
configure_case late-submit
job_state complete
if TEST_LATE_SUBMIT=1 bash "$TEST_ROOT/run-uninstaller.sh" >"$TEST_ROOT/out" 2>&1; then
    printf 'Uninstall crossed a new fleet job.\n' >&2; exit 1
fi
grep -q 'changed before the snapshot' "$TEST_ROOT/out"
[[ -e "$TEST_ROOT/submitted" && ! -e "$ORM_UPDATE_STATE_ROOT/uninstall-transaction" ]]
[[ -f "$TEST_PLUGIN_STATE" && -f "$ORM_INSTALL_MANIFEST" ]]
! grep -q '^stop orm-fleet-backup-step.timer$' "$TEST_CALLS" 2>/dev/null
"$ORM_PERL" -I "$repo/src" -MOrm::Broker::Server -e '
    my $root = shift;
    my $lease = Orm::Broker::Server::_acquire_maintenance_admission(
        "$root/maintenance.lock", "$root/maintenance.json", 0, 0);
    die "worker blocked after rejected uninstall" unless defined $lease;
' "$ORM_UPDATE_STATE_ROOT"
checkpoint 'passed late-submit'
fi

if run_group rollback; then
for timer in enabled enabled-runtime disabled; do
    checkpoint "start rollback-$timer"
    configure_case "rollback-$timer"
    job_state complete
    before_digest="$(digest_tree)"
    before_manifest="$(sha256sum "$ORM_INSTALL_MANIFEST" | cut -d' ' -f1)"
    printf '%s\n' "$timer" >"$TEST_SYSTEMCTL_STATE.fleet-enabled"
    printf 'active\n' >"$TEST_SYSTEMCTL_STATE.step-active"
    printf '0\n' >"$TEST_SYSTEMCTL_STATE.polls"
    TEST_DRAIN=1 TEST_FAIL_RELOAD=1 bash "$TEST_ROOT/run-uninstaller.sh" >"$TEST_ROOT/out" 2>&1 && {
        printf 'Injected reload failure was ignored.\n' >&2; exit 1;
    }
    [[ "$(cat "$TEST_SYSTEMCTL_STATE.fleet-enabled")" == "$timer" ]]
    [[ "$(cat "$TEST_SYSTEMCTL_STATE.fleet-active")" == active ]]
    [[ "$(cat "$TEST_SYSTEMCTL_STATE.polls")" -ge 3 ]] || {
        printf 'The fleet step was not rechecked under exclusive admission.\n' >&2; exit 1;
    }
    [[ -f "$TEST_PLUGIN_STATE" && -f "$ORM_INSTALL_MANIFEST" ]]
    grep -q '^uninstall-plugin$' "$TEST_CALLS"
    grep -q '^install-plugin$' "$TEST_CALLS"
    orm_validate_install_manifest "$ORM_INSTALL_MANIFEST"
    [[ "$(sha256sum "$ORM_INSTALL_MANIFEST" | cut -d' ' -f1)" == "$before_manifest" ]]
    assert_preserved
    checkpoint "passed rollback-$timer"
done
fi

# SIGKILL after systemd changed the timer skips the EXIT rollback. The durable
# transaction must stop package operations and permit explicit recovery.
if run_group interruption; then
for timer in enabled enabled-runtime disabled; do
    checkpoint "start killed-stop-$timer"
    configure_case "killed-stop-$timer"
    job_state complete
    printf '%s\n' "$timer" >"$TEST_SYSTEMCTL_STATE.fleet-enabled"
    TEST_KILL_AFTER_TIMER_STOP=1 bash "$TEST_ROOT/run-uninstaller.sh" >"$TEST_ROOT/out" 2>&1 && {
        printf 'Injected timer-stop death was ignored.\n' >&2; exit 1;
    }
    [[ -f "$ORM_UPDATE_STATE_ROOT/uninstall-transaction/journal" ]]
    [[ "$(stat -c '%u:%g:%a:%h' "$ORM_UPDATE_STATE_ROOT/uninstall-transaction/journal")" == 0:0:600:1 ]]
    [[ "$(cat "$TEST_SYSTEMCTL_STATE.fleet-active")" == inactive ]]
    [[ -f "$TEST_PLUGIN_STATE" && -f "$ORM_INSTALL_MANIFEST" ]]
    if bash "$TEST_ROOT/run-uninstaller.sh" >"$TEST_ROOT/blocked-out" 2>&1; then
        printf 'Retained uninstall transaction did not block uninstall.\n' >&2; exit 1
    fi
    grep -q 'unresolved uninstall timer journal' "$TEST_ROOT/blocked-out"
    bash "$TEST_ROOT/run-recovery.sh" --confirm >"$TEST_ROOT/recovery-out" 2>&1
    [[ "$(cat "$TEST_SYSTEMCTL_STATE.fleet-enabled")" == "$timer" ]]
    [[ "$(cat "$TEST_SYSTEMCTL_STATE.fleet-active")" == active ]]
    [[ ! -e "$ORM_UPDATE_STATE_ROOT/uninstall-transaction" ]]
    checkpoint "passed killed-stop-$timer"
done

checkpoint 'start killed-package-mutation'
configure_case killed-package-mutation
job_state complete
TEST_KILL_AFTER_PLUGIN=1 bash "$TEST_ROOT/run-uninstaller.sh" >"$TEST_ROOT/out" 2>&1 && {
    printf 'Injected package-mutation death was ignored.\n' >&2; exit 1;
}
[[ -f "$ORM_UPDATE_STATE_ROOT/uninstall-transaction/journal" ]]
grep -q '^phase|mutation-intent$' "$ORM_UPDATE_STATE_ROOT/uninstall-transaction/journal"
bash "$TEST_ROOT/run-recovery.sh" --confirm >"$TEST_ROOT/recovery-out" 2>&1 || {
    cat "$TEST_ROOT/recovery-out" >&2; exit 1;
}
[[ -f "$TEST_PLUGIN_STATE" && -f "$ORM_INSTALL_MANIFEST" \
    && ! -e "$ORM_UPDATE_STATE_ROOT/uninstall-transaction" ]]
checkpoint 'passed killed-package-mutation'
fi

if run_group completion; then
checkpoint 'start terminal-retire-failure'
configure_case terminal-retire-failure
job_state complete
if TEST_FAIL_RETIRE=1 bash "$TEST_ROOT/run-uninstaller.sh" >"$TEST_ROOT/out" 2>&1; then
    printf 'Injected terminal retirement failure was ignored.\n' >&2; exit 1
fi
grep -q 'administrator review is required' "$TEST_ROOT/out"
[[ -f "$ORM_UPDATE_STATE_ROOT/uninstall-transaction/journal" ]]
grep -q '^phase|removal-verified$' "$ORM_UPDATE_STATE_ROOT/uninstall-transaction/journal"
[[ -f "$ORM_UPDATE_STATE_ROOT/uninstall-transaction/files/broker_unit" ]]
bash "$TEST_ROOT/run-recovery.sh" --confirm >"$TEST_ROOT/recovery-out" 2>&1 || {
    cat "$TEST_ROOT/recovery-out" >&2; exit 1;
}
[[ ! -e "$ORM_UPDATE_STATE_ROOT/uninstall-transaction" && ! -e "$ORM_INSTALL_MANIFEST" ]]
checkpoint 'passed terminal-retire-failure'

checkpoint 'start success'
configure_case success
job_state complete
before_digest="$(digest_tree)"
printf 'active\n' >"$TEST_SYSTEMCTL_STATE.step-active"
printf '0\n' >"$TEST_SYSTEMCTL_STATE.polls"
TEST_DRAIN=1 bash "$TEST_ROOT/run-uninstaller.sh" >"$TEST_ROOT/out" 2>&1
[[ ! -e "$TEST_PLUGIN_STATE" && ! -e "$ORM_INSTALL_MANIFEST" ]]
[[ "$(cat "$TEST_SYSTEMCTL_STATE.fleet-active")" == inactive ]]
[[ "$(cat "$TEST_SYSTEMCTL_STATE.fleet-enabled")" == disabled ]]
[[ "$(cat "$TEST_SYSTEMCTL_STATE.polls")" -ge 3 ]] || {
    printf 'The fleet step was not rechecked under exclusive admission.\n' >&2; exit 1;
}
while IFS='|' read -r key source target mode; do
    [[ ! -e "$target" && ! -L "$target" ]] || { printf 'Uninstall retained %s.\n' "$key" >&2; exit 1; }
done < <(orm_package_file_map)
[[ ! -e "$ORM_UPDATE_STATE_ROOT/uninstall-transaction" ]]
orm_no_unresolved_uninstall_timer_journal
assert_preserved
checkpoint 'passed success'
fi
if [[ "$group" == all ]]; then
    printf 'Fleet uninstall guard, drain, rollback, and data-preservation fixture passed.\n'
else
    printf 'Fleet uninstall fault fixture group %s passed.\n' "$group"
fi
