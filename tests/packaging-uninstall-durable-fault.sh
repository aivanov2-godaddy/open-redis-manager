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
group=all
selected_case=''
if [[ $# -ne 0 ]]; then
    [[ $# -eq 2 && ( "$1" == --group || "$1" == --case ) ]] || {
        printf 'Usage: %s [--group gates|legacy|interruptions|drift|absent-units|external|admission|terminal] [--case rollback-link-kill-after-link]\n' "$0" >&2
        exit 2
    }
    if [[ "$1" == --case ]]; then
        [[ "$2" == rollback-link-kill-after-link ]] || { printf 'Unknown fixture case: %s\n' "$2" >&2; exit 2; }
        selected_case="$2"
        group=drift
    else
        group="$2"
    fi
fi
case "$group" in
    all|gates|legacy|interruptions|drift|absent-units|external|admission|terminal) ;;
    *) printf 'Unknown fixture group: %s\n' "$group" >&2; exit 2 ;;
esac
run_group() { [[ "$group" == all || "$group" == "$1" ]]; }
checkpoint() { printf 'durable fixture checkpoint: %s\n' "$1"; }
repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
# The real job Store rejects every writable ancestor, including sticky /tmp.
[[ -d /root && ! -L /root && "$(stat -c '%u:%g:%a' -- /root)" =~ ^0:0:(700|755)$ ]] || {
    printf 'A private root-owned fixture parent is required.\n' >&2; exit 1;
}
fixture="$(mktemp -d /root/orm-fleet-uninstall-XXXXXXXX)"
chmod 0700 -- "$fixture"
cleanup_fixture() {
    [[ "$fixture" =~ ^/root/orm-fleet-uninstall-[A-Za-z0-9]{8}$ && -d "$fixture" \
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
    export TEST_FAIL_RELOAD=0 TEST_DRAIN=0 TEST_KILL_AFTER_TIMER_STOP=0 TEST_KILL_AFTER_PLUGIN=0 TEST_FAIL_JOURNAL_CLEAR=0 TEST_KILL_AFTER_RELOAD=0 TEST_KILL_AFTER_UNREGISTER=0 TEST_KILL_AFTER_UNREGISTER_STATE=0 TEST_KILL_AFTER_REINSTALL=0 TEST_DRIFT_PACKAGE_TARGET=0 TEST_DRIFT_AFTER_UNLINK=0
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
                if [[ -f "$unit_file" || ( "$key" == broker && -f "$TEST_ROOT/foreign-broker-unit" ) \
                    || ( "$key" == fleet && -f "$TEST_ROOT/foreign-fleet-unit" ) ]]; then
                    printf 'loaded\n'
                else
                    printf 'not-found\n'
                fi
                ;;
            FragmentPath)
                if [[ "$key" == broker && -f "$TEST_ROOT/foreign-broker-unit" ]]; then
                    printf '/usr/lib/systemd/system/orm-broker.service\n'
                elif [[ "$key" == fleet && -f "$TEST_ROOT/foreign-fleet-unit" ]]; then
                    printf '/usr/lib/systemd/system/orm-fleet-backup-step.timer\n'
                elif [[ -f "$unit_file" ]]; then
                    printf '%s\n' "$unit_file"
                else
                    printf '\n'
                fi
                ;;
            SourcePath|DropInPaths)
                if [[ "$key" == step && -e "$TEST_ROOT/step-override" ]]; then
                    printf '%s\n' "$TEST_ROOT/override.conf"
                else
                    printf '\n'
                fi
                ;;
            *) exit 2 ;;
        esac
        ;;
    list-units) exit 0 ;;
    list-unit-files)
        if [[ "$key" == broker && -f "$TEST_ROOT/foreign-broker-unit" ]]; then
            printf 'orm-broker.service enabled\n'
        fi
        exit 0
        ;;
    is-enabled)
        if [[ -n "$unit_file" && ! -f "$unit_file" \
            && ! ( "$key" == broker && -f "$TEST_ROOT/foreign-broker-unit" ) ]]; then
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
        if [[ "$key" == fleet && -f "$TEST_ROOT/drift-after-stop" ]]; then
            : >"$TEST_ROOT/foreign-fleet-unit"
        fi
        if [[ "$key" == fleet && "${TEST_DRIFT_PACKAGE_TARGET:-0}" == 1 ]]; then
            printf 'externally changed\n' >"$ORM_BROKER_UNIT"
        fi
        if [[ "$key" == fleet && "${TEST_KILL_AFTER_TIMER_STOP:-0}" == 1 ]]; then
            kill -KILL "$PPID"
        fi
        ;;
    start)
        if [[ "$key" == broker && -f "$TEST_ROOT/check-broker" ]]; then
            # Open independent descriptors as a systemd-spawned process would.
            install -d -m 0755 "$TEST_ROOT/run/orm"
            perl -I "$ORM_3RDPARTY/lib" -MOrm::Broker::Server -MIO::Socket::UNIX \
                -MSocket=SOCK_STREAM -MFcntl=:flock -e '
                my ($root, $life, $socket) = @ARGV;
                my @paths = ("$root/maintenance.lock", "$root/maintenance.json", 0, 0);
                my $lease = Orm::Broker::Server::_acquire_maintenance_admission(@paths, 1, $life);
                die "listener admission refused" unless defined $lease;
                die "requests admitted early" if defined Orm::Broker::Server::_acquire_maintenance_admission(@paths);
                unlink($socket) or die "stale fixture listener" if -S $socket;
                my $listener = IO::Socket::UNIX->new(Type => SOCK_STREAM, Local => $socket, Listen => 1)
                    or die "fixture bind: $!";
                chmod(0666, $socket) or die "fixture mode";
                close($lease) or die "listener close";
                for my $path ($life, $paths[0]) {
                    open(my $probe, "<", $path) or die "missing lock";
                    die "lost lifecycle or shared admission" if flock($probe, LOCK_EX | LOCK_NB);
                }
            ' "$ORM_UPDATE_STATE_ROOT" "$ORM_LIFECYCLE_LOCK" "$ORM_BROKER_SOCKET"
            printf 'verified broker bind\n' >>"$TEST_CALLS"
        fi
        printf 'active\n' >"$TEST_SYSTEMCTL_STATE.$key-active"
        ;;
    enable)
        if [[ "${2:-}" == --runtime ]]; then printf 'enabled-runtime\n' >"$TEST_SYSTEMCTL_STATE.$key-enabled"
        else printf 'enabled\n' >"$TEST_SYSTEMCTL_STATE.$key-enabled"; fi
        ;;
    disable)
        printf 'disabled\n' >"$TEST_SYSTEMCTL_STATE.$key-enabled"
        if [[ " $* " == *' --now '* ]]; then printf 'inactive\n' >"$TEST_SYSTEMCTL_STATE.$key-active"; fi
        ;;
    daemon-reload)
        if [[ "${TEST_KILL_AFTER_RELOAD:-0}" == 1 ]]; then kill -KILL "$PPID"; fi
        if [[ "${TEST_DRIFT_AFTER_UNLINK:-0}" == 1 && ! -e "$TEST_SYSTEMCTL_STATE.post-unlink-drift" ]]; then
            printf 'foreign replacement\n' >"$ORM_BROKER_UNIT"
            : >"$TEST_SYSTEMCTL_STATE.post-unlink-drift"
        fi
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
if [[ "${TEST_KILL_AFTER_REINSTALL:-0}" == 1 ]]; then kill -KILL "$PPID"; fi
SH
    cat >"$ORM_IS_REGISTERED" <<'SH'
#!/usr/bin/env bash
cat -- "$TEST_ROOT/appconfig-registered"
SH
    cat >"$ORM_UNREGISTER_APPCONFIG" <<'SH'
#!/usr/bin/env bash
printf 'registration-write\n' >>"$TEST_CALLS"
set -Eeuo pipefail
[[ "$1" == open_redis_manager ]]
printf '0\n' >"$TEST_ROOT/appconfig-registered"
    if [[ "${TEST_KILL_AFTER_UNREGISTER_STATE:-0}" == 1 ]]; then
        kill -KILL "$PPID"
        exit 0
    fi
    rm -- "$ORM_APPCONFIG"
if [[ "${TEST_KILL_AFTER_UNREGISTER:-0}" == 1 ]]; then kill -KILL "$PPID"; fi
SH
    cat >"$ORM_REGISTER_APPCONFIG" <<'SH'
#!/usr/bin/env bash
printf 'registration-write\n' >>"$TEST_CALLS"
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
[[ "$1" == list ]] || printf 'registration-write\n' >>"$TEST_CALLS"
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
    write_runner "$TEST_ROOT/run-timer.sh" recover-uninstall-timer.sh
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
eval "$(declare -f orm_uninstall_timer_journal_clear | sed '1s/orm_uninstall_timer_journal_clear/orm_uninstall_timer_journal_clear_real/')"
orm_uninstall_timer_journal_clear() {
    [[ "${TEST_FAIL_JOURNAL_CLEAR:-0}" != 1 ]] || return 1
    orm_uninstall_timer_journal_clear_real
}
orm_fleet_backup_uninstall_ready() {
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
eval "$(declare -f orm_uninstall_transaction_begin | sed '1s/orm_uninstall_transaction_begin/orm_uninstall_transaction_begin_real/')"
orm_uninstall_transaction_begin() {
    orm_uninstall_transaction_begin_real "$@" || return 1
    if [[ "${TEST_KILL_AFTER_PREPARED:-0}" == 1 ]]; then kill -KILL "$BASHPID"; fi
}
eval "$(declare -f orm_uninstall_transaction_retire | sed '1s/orm_uninstall_transaction_retire/orm_uninstall_transaction_retire_real/')"
orm_uninstall_transaction_retire() {
    if [[ "${TEST_KILL_BEFORE_RETIRE:-0}" == 1 ]]; then kill -KILL "$BASHPID"; fi
    orm_uninstall_transaction_retire_real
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


# A timer-only journal cannot supersede a newer uninstall or restore a
# substituted systemd unit. Run only the remapped script in this fixture.
if run_group legacy; then
    checkpoint 'start legacy timer recovery'
    configure_case legacy
    job_state complete
    before_digest="$(digest_tree)"
    journal="$(orm_uninstall_timer_journal_file)"
    orm_uninstall_timer_journal_write timer-stopped enabled-runtime active \
        "$(sha256sum "$ORM_INSTALL_MANIFEST" | cut -d' ' -f1)" \
        "$(sha256sum "$ORM_FLEET_BACKUP_STEP_TIMER" | cut -d' ' -f1)"
    cp -- "$journal" "$TEST_ROOT/expected-journal"
    printf 'disabled\n' >"$TEST_SYSTEMCTL_STATE.fleet-enabled"
    printf 'inactive\n' >"$TEST_SYSTEMCTL_STATE.fleet-active"

    refuse_legacy() {
        local expected="$1"
        : >"$TEST_CALLS"
        if bash "$TEST_ROOT/run-timer.sh" >"$TEST_ROOT/out" 2>&1; then
            printf 'Unexpected legacy recovery success.\n' >&2
            exit 1
        fi
        grep -Fq "$expected" "$TEST_ROOT/out" || { cat "$TEST_ROOT/out" >&2; exit 1; }
        cmp -- "$journal" "$TEST_ROOT/expected-journal"
        if grep -Eq '^(start|enable|disable|daemon-reload)( |$)' "$TEST_CALLS"; then
            printf 'Unsafe legacy timer restoration.\n' >&2; exit 1
        fi
        if [[ ! -f "$TEST_ROOT/drift-after-stop" ]] && grep -q '^stop ' "$TEST_CALLS"; then
            printf 'Timer was stopped before admission.\n' >&2; exit 1
        fi
        assert_preserved
    }

    workspace="$(orm_uninstall_transaction_path)"
    mkdir -m 0700 -- "$workspace"
    refuse_legacy 'another uninstall artifact'
    rmdir -- "$workspace"
    ln -s -- missing "$workspace"
    refuse_legacy 'another uninstall artifact'
    unlink -- "$workspace"
    : >"$TEST_ROOT/foreign-fleet-unit"
    refuse_legacy 'origin is unsafe'
    unlink -- "$TEST_ROOT/foreign-fleet-unit"
    : >"$TEST_ROOT/step-override"
    refuse_legacy 'origin is unsafe'
    unlink -- "$TEST_ROOT/step-override"

    # Replace the loaded timer after a safe stop. No enable or start may follow.
    : >"$TEST_ROOT/drift-after-stop"
    refuse_legacy 'origin is unsafe'
    grep -Fxq 'stop orm-fleet-backup-step.timer' "$TEST_CALLS"
    unlink -- "$TEST_ROOT/drift-after-stop"
    unlink -- "$TEST_ROOT/foreign-fleet-unit"
    bash "$TEST_ROOT/run-timer.sh" >"$TEST_ROOT/out" 2>&1 || { cat "$TEST_ROOT/out" >&2; exit 1; }
    [[ ! -e "$journal" && "$(cat "$TEST_SYSTEMCTL_STATE.fleet-enabled")" == enabled-runtime \
        && "$(cat "$TEST_SYSTEMCTL_STATE.fleet-active")" == active ]]
    assert_preserved
    checkpoint 'passed legacy timer recovery'
fi

# A crash while copying snapshots can leave the workspace before `journal`
# exists. The directory alone must block the full lifecycle, without changing
# any package file or registration.
if run_group gates; then
checkpoint 'start incomplete-snapshot'
configure_case incomplete-snapshot
job_state complete
before_digest="$(digest_tree)"
original_map="$(orm_uninstall_transaction_map)"
relocated_map="$(ORM_REPO_ROOT="$TEST_ROOT/reextracted"; \
    ORM_PACKAGE_ROOT="$TEST_ROOT/reextracted/packaging"; \
    orm_uninstall_transaction_map)"
[[ "$original_map" == "$relocated_map" ]] || {
    printf 'The durable source map depends on extraction location.\n' >&2; exit 1;
}
install -d -o root -g root -m 0700 -- "$ORM_UPDATE_STATE_ROOT/uninstall-transaction"
if orm_no_unresolved_uninstall_timer_journal; then
    printf 'Incomplete snapshot workspace passed the lifecycle gate.\n' >&2; exit 1
fi
for lifecycle in install.sh upgrade.sh apply-release.sh recover-release.sh \
    maintain-release.sh recover-maintenance.sh uninstall.sh; do
    grep -Fq 'orm_no_unresolved_uninstall_timer_journal' "$repo/packaging/$lifecycle" || {
        printf 'Missing uninstall transaction gate in %s.\n' "$lifecycle" >&2; exit 1;
    }
done
if bash "$TEST_ROOT/run-uninstaller.sh" >"$TEST_ROOT/out" 2>&1; then
    printf 'Uninstall crossed an incomplete snapshot workspace.\n' >&2; exit 1
fi
grep -q 'unresolved uninstall timer journal' "$TEST_ROOT/out"
[[ -f "$TEST_PLUGIN_STATE" && -f "$ORM_INSTALL_MANIFEST" ]]
[[ "$(cat "$TEST_SYSTEMCTL_STATE.fleet-active")" == active ]]
! grep -q '^uninstall-plugin$' "$TEST_CALLS" 2>/dev/null
assert_preserved
checkpoint 'passed incomplete-snapshot'

# A successful uninstall must retire its durable marker so a new install can
# cross the ordinary lifecycle gate. A crash after terminal verification must
# be recoverable without restoring the removed package.
checkpoint 'start completed-retirement'
configure_case completed-retirement
job_state complete
before_digest="$(digest_tree)"
bash "$TEST_ROOT/run-uninstaller.sh" >"$TEST_ROOT/out" 2>&1 || {
    cat "$TEST_ROOT/out" >&2; exit 1;
}
[[ ! -e "$ORM_UPDATE_STATE_ROOT/uninstall-transaction" ]]
orm_no_unresolved_uninstall_timer_journal
assert_preserved
checkpoint 'passed completed-retirement'

checkpoint 'start killed-after-removal-verified'
configure_case killed-after-removal-verified
job_state complete
before_digest="$(digest_tree)"
TEST_KILL_BEFORE_RETIRE=1 bash "$TEST_ROOT/run-uninstaller.sh" >"$TEST_ROOT/out" 2>&1 && {
    printf 'Uninstall survived terminal retirement death.\n' >&2; exit 1;
}
grep -q '^phase|removal-verified$' "$ORM_UPDATE_STATE_ROOT/uninstall-transaction/journal"
[[ ! -e "$ORM_INSTALL_MANIFEST" ]]
if orm_no_unresolved_uninstall_timer_journal; then
    printf 'Terminal workspace failed to block reinstall.\n' >&2; exit 1
fi
exec {terminal_admission_fd}<>"$ORM_UPDATE_STATE_ROOT/maintenance.lock"
flock -s "$terminal_admission_fd"
if bash "$TEST_ROOT/run-recovery.sh" --confirm >"$TEST_ROOT/blocked-out" 2>&1; then
    printf 'Terminal retirement crossed occupied broker admission.\n' >&2; exit 1
fi
exec {terminal_admission_fd}>&-
grep -q 'exclusive broker admission' "$TEST_ROOT/blocked-out"
grep -q '^phase|removal-verified$' "$ORM_UPDATE_STATE_ROOT/uninstall-transaction/journal"
bash "$TEST_ROOT/run-recovery.sh" --confirm >"$TEST_ROOT/recovery-out" 2>&1 || {
    cat "$TEST_ROOT/recovery-out" >&2; exit 1;
}
[[ ! -e "$ORM_UPDATE_STATE_ROOT/uninstall-transaction" ]]
[[ ! -e "$ORM_INSTALL_MANIFEST" ]]
orm_no_unresolved_uninstall_timer_journal
assert_preserved
checkpoint 'passed killed-after-removal-verified'

# The rename preceding tombstone deletion is terminal. A partial hidden
# tombstone must not block reinstall, and explicit cleanup removes only it.
checkpoint 'start tombstone-cleanup'
install -d -o root -g root -m 0700 -- \
    "$ORM_UPDATE_STATE_ROOT/.uninstall-transaction-retired-12345"
printf 'residue\n' >"$ORM_UPDATE_STATE_ROOT/.uninstall-transaction-retired-12345/partial"
chmod 0600 -- "$ORM_UPDATE_STATE_ROOT/.uninstall-transaction-retired-12345/partial"
orm_no_unresolved_uninstall_timer_journal
bash "$TEST_ROOT/run-recovery.sh" --cleanup-retired >"$TEST_ROOT/cleanup-out" 2>&1 && {
    printf 'Unknown tombstone entry was deleted.\n' >&2; exit 1
}
[[ -f "$ORM_UPDATE_STATE_ROOT/.uninstall-transaction-retired-12345/partial" ]]
rm -- "$ORM_UPDATE_STATE_ROOT/.uninstall-transaction-retired-12345/partial"
printf 'known residue\n' >"$ORM_UPDATE_STATE_ROOT/.uninstall-transaction-retired-12345/journal"
chmod 0600 -- "$ORM_UPDATE_STATE_ROOT/.uninstall-transaction-retired-12345/journal"
real_mountpoint="$(command -v mountpoint)"
cat >"$TEST_ROOT/bin/mountpoint" <<'SH'
#!/usr/bin/env bash
if [[ "${3:-}" == "${TEST_FAKE_MOUNTED:-}" ]]; then exit 0; fi
exec "$TEST_REAL_MOUNTPOINT" "$@"
SH
chmod 0755 -- "$TEST_ROOT/bin/mountpoint"
if TEST_REAL_MOUNTPOINT="$real_mountpoint" \
    TEST_FAKE_MOUNTED="$ORM_UPDATE_STATE_ROOT/.uninstall-transaction-retired-12345" \
    PATH="$TEST_ROOT/bin:$PATH" \
    bash "$TEST_ROOT/run-recovery.sh" --cleanup-retired >"$TEST_ROOT/cleanup-out" 2>&1; then
    printf 'Mounted tombstone was deleted.\n' >&2; exit 1
fi
[[ -f "$ORM_UPDATE_STATE_ROOT/.uninstall-transaction-retired-12345/journal" ]]
bash "$TEST_ROOT/run-recovery.sh" --cleanup-retired >"$TEST_ROOT/cleanup-out" 2>&1 || {
    cat "$TEST_ROOT/cleanup-out" >&2; exit 1;
}
[[ ! -e "$ORM_UPDATE_STATE_ROOT/.uninstall-transaction-retired-12345" ]]
assert_preserved
checkpoint 'passed tombstone-cleanup'
fi

assert_restored() {
    [[ -f "$TEST_PLUGIN_STATE" && -f "$ORM_INSTALL_MANIFEST" ]]
    orm_validate_install_manifest "$ORM_INSTALL_MANIFEST"
    [[ "$(cat "$TEST_SYSTEMCTL_STATE.fleet-enabled")" == enabled ]]
    [[ "$(cat "$TEST_SYSTEMCTL_STATE.fleet-active")" == active ]]
    [[ "$(cat "$TEST_ROOT/appconfig-registered")" == 1 ]]
    [[ -f "$ORM_APPCONFIG" ]]
    [[ -f "$ORM_CPANEL_ROOT/base/frontend/jupiter/dynamicui/dynamicui_open_redis_manager.conf" ]]
    [[ -f "$ORM_CPANEL_ROOT/base/frontend/jupiter/dynamicui/dynamicui_group_orm_cache_control.conf" ]]
    [[ ! -e "$ORM_UPDATE_STATE_ROOT/uninstall-transaction" ]]
    assert_preserved
}

assert_admission() {
    "$ORM_PERL" -I "$repo/src" -MOrm::Broker::Server -e '
        my ($root, $expected) = @ARGV;
        my $lease = Orm::Broker::Server::_acquire_maintenance_admission(
            "$root/maintenance.lock", "$root/maintenance.json", 0, 0);
        die "unexpected worker admission" unless defined($lease) == $expected;
    ' "$ORM_UPDATE_STATE_ROOT" "$1"
}

assert_unmutated() {
    if grep -Eq '^(stop|start|disable|enable|daemon-reload|registration-write|install-plugin|uninstall-plugin|restart-cpsrvd)( |$)' "$TEST_CALLS"; then
        printf 'Verification replay mutated a registration or service.\n' >&2; exit 1
    fi
    [[ -f "$TEST_PLUGIN_STATE" && -f "$ORM_INSTALL_MANIFEST" ]]
    [[ "$(cat "$TEST_ROOT/appconfig-registered")" == 1 ]]
    [[ "$(package_identity)" == "$original_identity" ]]
    assert_preserved
}

package_identity() {
    stat -c '%d:%i:%z' -- "$ORM_INSTALL_MANIFEST" "$ORM_APPCONFIG" "$ORM_BROKER_UNIT" \
        "$ORM_FLEET_BACKUP_STEP_TIMER" "$TEST_PLUGIN_STATE"
}

if run_group terminal; then
checkpoint 'start terminal-retry'
configure_case terminal-retry
job_state complete
before_digest="$(digest_tree)"
original_identity="$(package_identity)"
journal="$ORM_UPDATE_STATE_ROOT/uninstall-transaction/journal"
status=0
TEST_KILL_AFTER_PREPARED=1 bash "$TEST_ROOT/run-uninstaller.sh" >"$TEST_ROOT/out" 2>&1 || status=$?
[[ "$status" == 137 ]] || { cat "$TEST_ROOT/out" >&2; exit 1; }
grep -Fxq 'phase|prepared' "$journal"
assert_unmutated
assert_admission 0
checkpoint 'passed prepared crash'

status=0
TEST_KILL_BEFORE_RETIRE=1 bash "$TEST_ROOT/run-recovery.sh" --confirm >"$TEST_ROOT/recovery-out" 2>&1 || status=$?
[[ "$status" == 137 ]] || { cat "$TEST_ROOT/recovery-out" >&2; exit 1; }
grep -Fxq 'phase|restored-verified' "$journal"
assert_unmutated
assert_admission 0
checkpoint 'passed restored-verified crash'

# Do not replay a verified installation over a later administrator change.
printf 'inactive\n' >"$TEST_SYSTEMCTL_STATE.fleet-active"
if bash "$TEST_ROOT/run-recovery.sh" --confirm >"$TEST_ROOT/drift-out" 2>&1; then
    printf 'Recovery discarded a transaction after timer drift.\n' >&2; exit 1
fi
grep -q 'differs from its required baseline' "$TEST_ROOT/drift-out"
grep -Fxq 'phase|restored-verified' "$journal"
[[ "$(cat "$TEST_SYSTEMCTL_STATE.fleet-active")" == inactive ]]
assert_unmutated
assert_admission 0
checkpoint 'passed terminal drift refusal'

# A one-shot refused by the journal can legitimately end in failed.
printf 'failed\n' >"$TEST_SYSTEMCTL_STATE.step-active"
printf 'active\n' >"$TEST_SYSTEMCTL_STATE.fleet-active"
bash "$TEST_ROOT/run-recovery.sh" --confirm >"$TEST_ROOT/retry-out" 2>&1 || {
    cat "$TEST_ROOT/retry-out" >&2; exit 1;
}
assert_unmutated
assert_restored
assert_admission 1
checkpoint 'passed terminal-retry'
fi

if run_group interruptions; then
for fault in plugin reload unregister unregister-residue reinstall; do
    checkpoint "start killed-$fault"
    configure_case "killed-$fault"
    job_state complete
    before_digest="$(digest_tree)"
    case "$fault" in
        plugin) TEST_KILL_AFTER_PLUGIN=1 ;;
        reload) TEST_KILL_AFTER_RELOAD=1 ;;
        unregister) TEST_KILL_AFTER_UNREGISTER=1 ;;
        unregister-residue) TEST_KILL_AFTER_UNREGISTER_STATE=1 ;;
        reinstall) TEST_KILL_AFTER_PLUGIN=1; TEST_KILL_AFTER_REINSTALL=1 ;;
    esac
    export TEST_KILL_AFTER_PLUGIN TEST_KILL_AFTER_RELOAD TEST_KILL_AFTER_UNREGISTER TEST_KILL_AFTER_UNREGISTER_STATE TEST_KILL_AFTER_REINSTALL
    if bash "$TEST_ROOT/run-uninstaller.sh" >"$TEST_ROOT/out" 2>&1; then
        printf 'Uninstall survived injected %s death.\n' "$fault" >&2; exit 1
    fi
    export TEST_KILL_AFTER_PLUGIN=0 TEST_KILL_AFTER_RELOAD=0 TEST_KILL_AFTER_UNREGISTER=0 TEST_KILL_AFTER_UNREGISTER_STATE=0
    [[ -f "$ORM_UPDATE_STATE_ROOT/uninstall-transaction/journal" ]]
    grep -q '^phase|mutation-intent$' "$ORM_UPDATE_STATE_ROOT/uninstall-transaction/journal"
    if bash "$TEST_ROOT/run-uninstaller.sh" >"$TEST_ROOT/blocked-out" 2>&1; then
        printf 'Retained transaction failed to block uninstall.\n' >&2; exit 1
    fi
    grep -q 'unresolved uninstall timer journal' "$TEST_ROOT/blocked-out"
    if [[ "$fault" == reinstall ]]; then
        if TEST_KILL_AFTER_REINSTALL=1 bash "$TEST_ROOT/run-recovery.sh" --confirm >"$TEST_ROOT/recovery-out" 2>&1; then
            printf 'Recovery survived injected cPanel reinstallation death.\n' >&2; exit 1
        fi
        [[ -f "$ORM_UPDATE_STATE_ROOT/uninstall-transaction/journal" ]]
        export TEST_KILL_AFTER_REINSTALL=0
    fi
    bash "$TEST_ROOT/run-recovery.sh" --confirm >"$TEST_ROOT/recovery-out" 2>&1 || {
        cat "$TEST_ROOT/recovery-out" >&2; exit 1;
    }
    assert_restored
    checkpoint "passed killed-$fault"
done
fi

if run_group drift; then
if [[ -z "$selected_case" ]]; then
checkpoint 'start target-drift-during-drain'
configure_case target-drift-during-drain
job_state complete
before_digest="$(digest_tree)"
if TEST_DRIFT_PACKAGE_TARGET=1 bash "$TEST_ROOT/run-uninstaller.sh" >"$TEST_ROOT/out" 2>&1; then
    printf 'Uninstall crossed an externally changed package target.\n' >&2; exit 1
fi
grep -q 'installed package target changed during uninstall' "$TEST_ROOT/out"
[[ "$(cat "$ORM_BROKER_UNIT")" == 'externally changed' ]]
[[ -f "$ORM_UPDATE_STATE_ROOT/uninstall-transaction/journal" ]]
if bash "$TEST_ROOT/run-recovery.sh" --confirm >"$TEST_ROOT/recovery-out" 2>&1; then
    printf 'Recovery overwrote an externally changed package target.\n' >&2; exit 1
fi
[[ "$(cat "$ORM_BROKER_UNIT")" == 'externally changed' ]]
assert_preserved
checkpoint 'passed target-drift-during-drain'

checkpoint 'start target-recreated-before-rollback'
configure_case target-recreated-before-rollback
job_state complete
before_digest="$(digest_tree)"
if TEST_DRIFT_AFTER_UNLINK=1 TEST_FAIL_RELOAD=1 \
    bash "$TEST_ROOT/run-uninstaller.sh" >"$TEST_ROOT/out" 2>&1; then
    printf 'Uninstall ignored a failed reload after foreign target creation.\n' >&2; exit 1
fi
grep -q 'rollback found unknown package or registration bytes' "$TEST_ROOT/out"
[[ "$(cat "$ORM_BROKER_UNIT")" == 'foreign replacement' ]]
[[ -f "$ORM_UPDATE_STATE_ROOT/uninstall-transaction/journal" ]]
! grep -q '^install-plugin$' "$TEST_CALLS"
if bash "$TEST_ROOT/run-recovery.sh" --confirm >"$TEST_ROOT/recovery-out" 2>&1; then
    printf 'Recovery overwrote a foreign replacement.\n' >&2; exit 1
fi
[[ "$(cat "$ORM_BROKER_UNIT")" == 'foreign replacement' ]]
assert_preserved
checkpoint 'passed target-recreated-before-rollback'
fi

for swap_kind in directory symlink kill-after-link; do
    [[ -z "$selected_case" || "$selected_case" == "rollback-link-$swap_kind" ]] || continue
    checkpoint "start rollback-link-$swap_kind"
    configure_case "rollback-link-$swap_kind"
    job_state complete
    before_digest="$(digest_tree)"
    real_ln="$(command -v ln)"
    cat >"$TEST_ROOT/bin/ln" <<'SH'
#!/usr/bin/env bash
set -Eeuo pipefail
target="${@: -1}"
if [[ "$target" == "$TEST_SWAP_TARGET" && ! -e "$TEST_SWAP_MARKER" ]]; then
    [[ "${1:-}" == -T ]] || { printf 'Rollback link omitted -T.\n' >&2; exit 72; }
    case "$TEST_SWAP_KIND" in
        directory)
            mkdir -- "$target"
            ;;
        symlink)
            "$TEST_REAL_LN" -s -- "$TEST_SWAP_ROOT" "$target"
            ;;
        kill-after-link)
            "$TEST_REAL_LN" "$@"
            : >"$TEST_SWAP_MARKER"
            kill -KILL "$PPID"
            exit 0
            ;;
        *) exit 72 ;;
    esac
    : >"$TEST_SWAP_MARKER"
fi
exec "$TEST_REAL_LN" "$@"
SH
    chmod 0755 -- "$TEST_ROOT/bin/ln"
    mkdir -- "$TEST_ROOT/foreign-directory"
    printf 'untouched\n' >"$TEST_ROOT/foreign-directory/sentinel"
    if TEST_SWAP_KIND="$swap_kind" TEST_SWAP_TARGET="$ORM_BROKER_UNIT" \
        TEST_SWAP_ROOT="$TEST_ROOT/foreign-directory" TEST_SWAP_MARKER="$TEST_ROOT/swap-injected" \
        TEST_REAL_LN="$real_ln" PATH="$TEST_ROOT/bin:$PATH" TEST_FAIL_RELOAD=1 \
        bash "$TEST_ROOT/run-uninstaller.sh" >"$TEST_ROOT/out" 2>&1; then
        printf 'Rollback survived injected %s target race.\n' "$swap_kind" >&2; exit 1
    fi
    checkpoint "uninstaller returned rollback-link-$swap_kind"
    [[ -f "$TEST_ROOT/swap-injected" \
        && -f "$ORM_UPDATE_STATE_ROOT/uninstall-transaction/journal" ]]
    checkpoint "marker and journal verified rollback-link-$swap_kind"
    [[ "$(cat "$TEST_ROOT/foreign-directory/sentinel")" == untouched ]]
    [[ "$(find "$TEST_ROOT/foreign-directory" -mindepth 1 -maxdepth 1 -type f -printf '%f\n')" == sentinel ]]
    if [[ "$swap_kind" == directory ]]; then
        [[ -d "$ORM_BROKER_UNIT" && ! -L "$ORM_BROKER_UNIT" \
            && -z "$(find "$ORM_BROKER_UNIT" -mindepth 1 -print -quit)" ]]
    elif [[ "$swap_kind" == symlink ]]; then
        [[ -L "$ORM_BROKER_UNIT" && "$(readlink -- "$ORM_BROKER_UNIT")" == "$TEST_ROOT/foreign-directory" ]]
    else
        [[ -f "$ORM_BROKER_UNIT" && ! -L "$ORM_BROKER_UNIT" \
            && "$(stat -c '%h' -- "$ORM_BROKER_UNIT")" == 2 ]]
        checkpoint 'hardlink verified rollback-link-kill-after-link'
        checkpoint 'starting recovery rollback-link-kill-after-link'
        if bash "$TEST_ROOT/run-recovery.sh" --confirm >"$TEST_ROOT/recovery-out" 2>&1; then
            printf 'Recovery accepted an interrupted rollback hardlink.\n' >&2; exit 1
        fi
        checkpoint 'recovery refused rollback-link-kill-after-link'
        [[ -f "$ORM_UPDATE_STATE_ROOT/uninstall-transaction/journal" ]]
    fi
    assert_preserved
    checkpoint "passed rollback-link-$swap_kind"
done
if [[ -z "$selected_case" ]]; then
    checkpoint 'start recovery-target-race'
    configure_case recovery-target-race
    job_state complete
    before_digest="$(digest_tree)"
    TEST_KILL_AFTER_RELOAD=1 bash "$TEST_ROOT/run-uninstaller.sh" >"$TEST_ROOT/out" 2>&1 || true
    [[ -f "$ORM_UPDATE_STATE_ROOT/uninstall-transaction/journal" && ! -e "$ORM_BROKER_UNIT" ]]
    real_ln="$(command -v ln)"
    cat >"$TEST_ROOT/bin/ln" <<'SH'
#!/usr/bin/env bash
if [[ "${1:-}" == -T && "${2:-}" == -- && "${4:-}" == "$TEST_RACE_TARGET" ]]; then
    printf 'foreign target\n' >"$TEST_RACE_TARGET"
    : >"$TEST_RACE_MARKER"
fi
exec "$TEST_REAL_LN" "$@"
SH
    chmod 0755 -- "$TEST_ROOT/bin/ln"
    if TEST_REAL_LN="$real_ln" TEST_RACE_TARGET="$ORM_BROKER_UNIT" \
        TEST_RACE_MARKER="$TEST_ROOT/race-injected" PATH="$TEST_ROOT/bin:$PATH" \
        bash "$TEST_ROOT/run-recovery.sh" --confirm >"$TEST_ROOT/recovery-out" 2>&1; then
        printf 'Recovery replaced a concurrently created target.\n' >&2; exit 1
    fi
    [[ -f "$TEST_ROOT/race-injected" && "$(cat "$ORM_BROKER_UNIT")" == 'foreign target' ]]
    [[ -f "$ORM_UPDATE_STATE_ROOT/uninstall-transaction/journal" ]]
    assert_preserved
    checkpoint 'passed recovery-target-race'
fi
fi

if run_group absent-units; then
checkpoint 'start no-fleet-unit-loaded'
configure_case no-fleet-unit-loaded
job_state complete
before_digest="$(digest_tree)"
rm -f -- "$ORM_FLEET_BACKUP_STEP_TIMER" "$ORM_FLEET_BACKUP_STEP_SERVICE" "$ORM_INSTALL_MANIFEST"
if bash "$TEST_ROOT/run-uninstaller.sh" >"$TEST_ROOT/out" 2>&1; then
    printf 'Uninstall accepted a loaded baseline-absent timer.\n' >&2; exit 1
fi
grep -q 'without its package file is loaded or unsafe' "$TEST_ROOT/out"
[[ ! -e "$ORM_UPDATE_STATE_ROOT/uninstall-transaction" && -f "$TEST_PLUGIN_STATE" ]]
assert_preserved
checkpoint 'passed no-fleet-unit-loaded'

checkpoint 'start broker-unit-foreign'
configure_case broker-unit-foreign
job_state complete
before_digest="$(digest_tree)"
rm -- "$ORM_BROKER_UNIT"
rm -- "$ORM_INSTALL_MANIFEST"
: >"$TEST_ROOT/foreign-broker-unit"
printf 'enabled\n' >"$TEST_SYSTEMCTL_STATE.broker-enabled"
printf 'active\n' >"$TEST_SYSTEMCTL_STATE.broker-active"
if bash "$TEST_ROOT/run-uninstaller.sh" >"$TEST_ROOT/out" 2>&1; then
    printf 'Uninstall stopped a broker without its package unit.\n' >&2; exit 1
fi
grep -q 'without its package file is loaded or unsafe: orm-broker.service' "$TEST_ROOT/out"
[[ ! -e "$ORM_UPDATE_STATE_ROOT/uninstall-transaction" && -f "$TEST_PLUGIN_STATE" ]]
! grep -q '^disable --now orm-broker.service$' "$TEST_CALLS"
assert_preserved
checkpoint 'passed broker-unit-foreign'

checkpoint 'start no-fleet-timer'
configure_case no-fleet-timer
job_state complete
before_digest="$(digest_tree)"
rm -f -- "$ORM_FLEET_BACKUP_STEP_TIMER" "$ORM_FLEET_BACKUP_STEP_SERVICE" "$ORM_INSTALL_MANIFEST"
printf 'not-found\n' >"$TEST_SYSTEMCTL_STATE.fleet-enabled"
printf 'inactive\n' >"$TEST_SYSTEMCTL_STATE.fleet-active"
TEST_KILL_AFTER_PLUGIN=1 bash "$TEST_ROOT/run-uninstaller.sh" >"$TEST_ROOT/out" 2>&1 && {
    printf 'No-fleet uninstall survived injected death.\n' >&2; exit 1;
}
[[ -f "$ORM_UPDATE_STATE_ROOT/uninstall-transaction/journal" ]]
[[ ! -e "$ORM_UPDATE_STATE_ROOT/uninstall-transaction/files/fleet_backup_step_timer" ]]
bash "$TEST_ROOT/run-recovery.sh" --confirm >"$TEST_ROOT/recovery-out" 2>&1 || {
    cat "$TEST_ROOT/recovery-out" >&2; exit 1;
}
[[ ! -e "$ORM_FLEET_BACKUP_STEP_TIMER" && ! -e "$ORM_FLEET_BACKUP_STEP_SERVICE" ]]
[[ ! -e "$ORM_INSTALL_MANIFEST" && ! -e "$ORM_UPDATE_STATE_ROOT/uninstall-transaction" ]]
[[ "$(cat "$TEST_SYSTEMCTL_STATE.fleet-enabled")" == not-found \
    && "$(cat "$TEST_SYSTEMCTL_STATE.fleet-active")" == inactive ]]
! grep -q '^stop orm-fleet-backup-step.timer$' "$TEST_CALLS"
[[ -f "$TEST_PLUGIN_STATE" && -f "$ORM_APPCONFIG" ]]
assert_preserved
checkpoint 'passed no-fleet-timer'
fi

if run_group external; then
checkpoint 'start present-file-foreign-unit'
configure_case present-file-foreign-unit
job_state complete
before_digest="$(digest_tree)"
: >"$TEST_ROOT/foreign-broker-unit"
if bash "$TEST_ROOT/run-uninstaller.sh" >"$TEST_ROOT/out" 2>&1; then
    printf 'Uninstall stopped a foreign broker despite its ORM target file.\n' >&2; exit 1
fi
grep -q 'loaded from an unknown systemd source' "$TEST_ROOT/out"
[[ ! -e "$ORM_UPDATE_STATE_ROOT/uninstall-transaction" && -f "$TEST_PLUGIN_STATE" ]]
! grep -q '^stop orm-fleet-backup-step.timer$' "$TEST_CALLS"
! grep -q '^disable --now orm-broker.service$' "$TEST_CALLS"
assert_preserved
checkpoint 'passed present-file-foreign-unit'

checkpoint 'start unknown-external'
configure_case unknown-external
job_state complete
before_digest="$(digest_tree)"
TEST_KILL_AFTER_PLUGIN=1 bash "$TEST_ROOT/run-uninstaller.sh" >"$TEST_ROOT/out" 2>&1 || true
printf 'unknown feature\n' >"$ORM_CPANEL_ROOT/base/frontend/jupiter/dynamicui/dynamicui_open_redis_manager.conf"
if bash "$TEST_ROOT/run-recovery.sh" --confirm >"$TEST_ROOT/recovery-out" 2>&1; then
    printf 'Recovery accepted unknown cPanel registration.\n' >&2; exit 1
fi
grep -q 'cPanel Jupiter registration state is unknown' "$TEST_ROOT/recovery-out"
[[ -f "$ORM_UPDATE_STATE_ROOT/uninstall-transaction/journal" ]]
[[ ! -e "$TEST_PLUGIN_STATE" ]]
assert_preserved
checkpoint 'passed unknown-external'

checkpoint 'start foreign-unit-after-unlink'
configure_case foreign-unit-after-unlink
job_state complete
before_digest="$(digest_tree)"
TEST_KILL_AFTER_RELOAD=1 bash "$TEST_ROOT/run-uninstaller.sh" >"$TEST_ROOT/out" 2>&1 || true
[[ -f "$ORM_UPDATE_STATE_ROOT/uninstall-transaction/journal" && ! -e "$ORM_BROKER_UNIT" ]]
: >"$TEST_ROOT/foreign-broker-unit"
printf 'active\n' >"$TEST_SYSTEMCTL_STATE.broker-active"
if bash "$TEST_ROOT/run-recovery.sh" --confirm >"$TEST_ROOT/recovery-out" 2>&1; then
    printf 'Recovery stopped a foreign same-name broker unit.\n' >&2; exit 1
fi
grep -q 'loaded from an unknown systemd source' "$TEST_ROOT/recovery-out"
[[ -f "$ORM_UPDATE_STATE_ROOT/uninstall-transaction/journal" && ! -e "$ORM_BROKER_UNIT" ]]
! grep -q '^stop orm-broker.service$' "$TEST_CALLS"
assert_preserved
checkpoint 'passed foreign-unit-after-unlink'
fi

if run_group admission; then
checkpoint 'start occupied-admission'
configure_case occupied-admission
job_state complete
before_digest="$(digest_tree)"
TEST_KILL_AFTER_PLUGIN=1 bash "$TEST_ROOT/run-uninstaller.sh" >"$TEST_ROOT/out" 2>&1 || true
exec {held_admission_fd}<>"$ORM_UPDATE_STATE_ROOT/maintenance.lock"
flock -s "$held_admission_fd"
if bash "$TEST_ROOT/run-recovery.sh" --confirm >"$TEST_ROOT/recovery-out" 2>&1; then
    printf 'Recovery crossed occupied admission.\n' >&2; exit 1
fi
exec {held_admission_fd}>&-
grep -q 'exclusive broker admission' "$TEST_ROOT/recovery-out"
[[ -f "$ORM_UPDATE_STATE_ROOT/uninstall-transaction/journal" ]]
assert_preserved
checkpoint 'passed occupied-admission'

checkpoint 'start active-broker'
configure_case active-broker
job_state complete
before_digest="$(digest_tree)"
: >"$TEST_ROOT/check-broker"
printf 'active\n' >"$TEST_SYSTEMCTL_STATE.broker-active"
if TEST_FAIL_RELOAD=1 bash "$TEST_ROOT/run-uninstaller.sh" >"$TEST_ROOT/out" 2>&1; then
    printf 'Uninstall ignored injected reload failure.\n' >&2; exit 1
fi
[[ -f "$ORM_UPDATE_STATE_ROOT/uninstall-transaction/journal" ]]
[[ "$(grep -c '^verified broker bind$' "$TEST_CALLS")" == 1 ]] || { cat "$TEST_ROOT/out" >&2; exit 1; }
assert_preserved
bash "$TEST_ROOT/run-recovery.sh" --confirm >"$TEST_ROOT/recovery-out" 2>&1 || {
    cat "$TEST_ROOT/recovery-out" >&2; exit 1;
}
[[ "$(grep -c '^verified broker bind$' "$TEST_CALLS")" == 2 ]]
[[ "$(cat "$TEST_SYSTEMCTL_STATE.broker-active")" == active ]]
assert_restored
checkpoint 'passed active-broker'
fi

printf 'Durable uninstall fixture group %s passed.\n' "$group"
