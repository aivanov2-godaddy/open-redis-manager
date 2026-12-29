#!/usr/bin/env bash
set -Eeuo pipefail

[[ "$(id -u)" -eq 0 ]] || { printf 'packaging upgrade tests must run as root.\n' >&2; exit 1; }
case "$#:${1:-}:${2:-}" in
    0::) scenario_group=all ;;
    2:--group:basic|2:--group:retire|2:--group:complete|2:--group:rolledback|2:--group:data|2:--group:lifecycle|2:--group:uninstall|2:--group:rollback|2:--group:recovery|2:--group:appconfig|2:--group:drift|2:--group:managed|2:--group:managed-faults)
        scenario_group="$2" ;;
    *) printf 'usage: %s [--group basic|retire|complete|rolledback|data|lifecycle|uninstall|rollback|recovery|appconfig|drift|managed|managed-faults]\n' "$0" >&2; exit 2 ;;
esac
upgrade_group() { [[ "$scenario_group" == all || "$scenario_group" == "$1" ]]; }


repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$repo_root/packaging/lib.sh"
BASE_PATH="$PATH"
BASE_TMPDIR=''
for candidate in "${TMPDIR:-/tmp}" /var/tmp /run /root; do
    [[ -d "$candidate" && -w "$candidate" && ! -L "$candidate" ]] || continue
    probe="$(mktemp "$candidate/.orm-exec-probe.XXXXXXXX")" || continue
    printf '#!/usr/bin/env bash\nexit 0\n' >"$probe"
    chmod 0700 "$probe"
    if "$probe" >/dev/null 2>&1; then BASE_TMPDIR="$candidate"; fi
    rm -f -- "$probe"
    [[ -n "$BASE_TMPDIR" ]] && break
done
[[ -n "$BASE_TMPDIR" ]] || { printf 'packaging tests require a writable executable temporary filesystem.\n' >&2; exit 1; }
fixture_parent_chain_safe() {
    local path="$1" owner mode
    [[ "$path" == /* && "$(realpath -e -- "$path")" == "$path" ]] || return 1
    while :; do
        [[ -d "$path" && ! -L "$path" ]] || return 1
        owner="$(stat -c '%u' -- "$path")" || return 1
        mode="$(stat -c '%a' -- "$path")" || return 1
        [[ "$owner" == 0 && "$mode" =~ ^[0-7]{3,4}$ ]] || return 1
        (( (8#$mode & 0022) == 0 )) || return 1
        [[ "$path" == / ]] && return 0
        path="$(dirname -- "$path")"
    done
}
FIXTURE_PARENT=''
for candidate in /root /run /var/lib; do
    fixture_parent_chain_safe "$candidate" && [[ -w "$candidate" && -x "$candidate" ]] || continue
    probe="$(mktemp "$candidate/orm-upgrade-probe-XXXXXXXX")" || continue
    printf '#!/usr/bin/env bash\nexit 0\n' >"$probe"
    chmod 0700 "$probe"
    if "$probe" >/dev/null 2>&1; then FIXTURE_PARENT="$candidate"; fi
    rm -f -- "$probe"
    [[ -n "$FIXTURE_PARENT" ]] && break
done
[[ -n "$FIXTURE_PARENT" ]] \
    || { printf 'packaging tests require a root-owned, non-world-writable executable fixture parent.\n' >&2; exit 1; }
fixture_root="$repo_root/tests/fixtures/orm-identity-v1-install"
managed_v1_root="$repo_root/packaging/legacy/managed-v1"
REAL_INSTALL="$(command -v install)"
REAL_CP="$(command -v cp)"
REAL_CAT="$(command -v cat)"
test_root=''
active_socket_pid=''
managed_fixture_expected="$(orm_legacy_managed_v1_file_map | awk -F'|' '{ print "files/" $1 }' | LC_ALL=C sort)"
managed_fixture_actual="$(tar -tzf "$managed_v1_root/fixtures.tar.gz" | LC_ALL=C sort)"
[[ "$managed_fixture_expected" == "$managed_fixture_actual" ]] \
    || { printf 'managed-v1 test fixture archive does not exactly match its 28-file map.\n' >&2; exit 1; }
cmp -s -- "$managed_v1_root/install.manifest" <(orm_legacy_managed_v1_expected_manifest) \
    || { printf 'managed-v1 install manifest does not match its immutable file map.\n' >&2; exit 1; }
cleanup_test_root() {
    local cleanup_status=$?
    restore_appconfig_candidate
    if [[ -n "$test_root" && -f "$test_root/socket.pid" ]]; then kill "$(cat "$test_root/socket.pid")" 2>/dev/null || true; fi
    if [[ -n "$test_root" && -f "$test_root/initial-socket.pid" ]]; then kill "$(cat "$test_root/initial-socket.pid")" 2>/dev/null || true; fi
    if [[ -n "$active_socket_pid" ]]; then kill "$active_socket_pid" 2>/dev/null || true; fi
    if [[ "${TEST_KEEP_FAILED_ROOT:-0}" == 1 && "$cleanup_status" -ne 0 && -n "$test_root" ]]; then
        printf 'packaging test artifacts retained at %s\n' "$test_root" >&2
        return 0
    fi
    if [[ -n "$test_root" ]]; then
        [[ "$(dirname -- "$test_root")" == "$FIXTURE_PARENT" \
            && "$(basename -- "$test_root")" =~ ^orm-upgrade-[a-z0-9_-]+-[A-Za-z0-9]{8}$ \
            && -d "$test_root" && ! -L "$test_root" \
            && "$(realpath -e -- "$test_root")" == "$test_root" \
            && "$(stat -c '%u:%a' -- "$test_root")" == '0:700' ]] \
            || { printf 'packaging test cleanup refused an unverified fixture root.\n' >&2; return 1; }
        rm -rf -- "$test_root"
    fi
}
trap cleanup_test_root EXIT

assert_fixture_targets_confined() {
    local path key source target mode resolved count=0
    [[ -n "${TEST_ROOT:-}" && -d "$TEST_ROOT" && ! -L "$TEST_ROOT" \
        && "$(realpath -e -- "$TEST_ROOT")" == "$TEST_ROOT" \
        && "$(stat -c '%u:%a' -- "$TEST_ROOT")" == '0:700' ]] \
        || { printf 'packaging test root is not a verified private root.\n' >&2; return 1; }
    while IFS='|' read -r key source target mode; do
        [[ -n "$key" && -n "$target" ]] || continue
        count=$((count + 1))
        resolved="$(realpath -m -- "$target")" || return 1
        [[ "$target" == "$TEST_ROOT/"* && "$resolved" == "$TEST_ROOT/"* ]] \
            || { printf 'packaging test target escapes the fixture: %s\n' "$key" >&2; return 1; }
    done < <(orm_package_file_map)
    [[ "$count" -gt 0 ]] || { printf 'packaging test package map is empty.\n' >&2; return 1; }
    for path in "$ORM_CPANEL_ROOT" "$ORM_INSTALL_MANIFEST" "$ORM_APPCONFIG" \
        "$ORM_UPDATE_STATE_ROOT" "$ORM_LIFECYCLE_LOCK" "$ORM_BROKER_SOCKET" \
        "$ORM_INSTANCE_ROOT" "$ORM_INSTANCE_DATA" "$ORM_PROVIDER_EVENTS_ROOT" \
        "$ORM_PROVIDER_EVENTS_OUTBOX" "$ORM_PODMAN_STATE_ROOT" \
        "$ORM_RESTART_CPANELD" "$ORM_SYSTEMCTL"; do
        resolved="$(realpath -m -- "$path")" || return 1
        [[ ( "$path" == "$TEST_ROOT" || "$path" == "$TEST_ROOT/"* ) \
            && ( "$resolved" == "$TEST_ROOT" || "$resolved" == "$TEST_ROOT/"* ) ]] \
            || { printf 'packaging test auxiliary path escapes the fixture.\n' >&2; return 1; }
    done
}

prepare_case() {
    local case_name="$1" initial_enabled="${2:-enabled}" initial_active="${3:-active}" baseline="${4:-identity}" key source target mode fixture_runner
    [[ "$case_name" =~ ^[a-z0-9_-]+$ && ${#case_name} -le 64 ]] \
        || { printf 'packaging test case name is invalid.\n' >&2; return 1; }
    fixture_parent_chain_safe "$FIXTURE_PARENT" \
        || { printf 'packaging fixture parent changed before case setup.\n' >&2; return 1; }
    test_root="$(mktemp -d "$FIXTURE_PARENT/orm-upgrade-${case_name}-XXXXXXXX")"
    trap cleanup_test_root EXIT
    active_socket_pid=''
    export TEST_ROOT="$test_root"
    export TEST_LOG="$test_root/lifecycle.log"
    export TEST_SOCKET="$test_root/run/orm/broker.sock"
    export TEST_CPANEL_MARKER="$test_root/cpanel-plugin-installed"
    export TEST_APPCONFIG_STATE="$test_root/appconfig-registered"
    export TEST_SYSTEMCTL_STATE="$test_root/systemctl-state"
    export TEST_REAL_INSTALL="$REAL_INSTALL"
    export TEST_REAL_CP="$REAL_CP"
    export TEST_REAL_CAT="$REAL_CAT"
    export TEST_PACKAGE_ROOT="$ORM_PACKAGE_ROOT"
    export TEST_CURRENT_FEATURE_SHA="$(sha256sum "$ORM_PACKAGE_ROOT/cpanel/icons/orm-cpanel-feature-v4.png" | awk '{print $1}')"
    export TEST_LEGACY_FEATURE_SHA="$(sha256sum "$ORM_PACKAGE_ROOT/legacy/identity-v1/cpanel/icons/orm-feature.svg" | awk '{print $1}')"
    export TEST_MANAGED_FEATURE_SHA="$(sha256sum "$managed_v1_root/cpanel/orm-feature.svg" | awk '{print $1}')"
    export TEST_UPGRADE_BASELINE="$baseline"
    export TEST_MANAGED_FIXTURE_ROOT="$test_root/managed-v1-fixture"
    export TEST_PODMAN_ROOT="$test_root/home/test-account/ea-podman.d/ea-redis62.test-account.01"
    export TMPDIR="$test_root/tmp"
    export PATH="$test_root/bin:$BASE_PATH"
    mkdir -p "$test_root/bin" "$test_root/cpanel/php" "$test_root/cpanel/scripts" \
        "$test_root/cpanel/bin" "$test_root/cpanel/base/frontend/jupiter/dynamicui" \
        "$test_root/var/cpanel/apps" "$test_root/var/cpanel/orm" "$test_root/run/orm" "$TMPDIR"
    chmod 0755 "$test_root/var" "$test_root/var/cpanel"
    chmod 0711 "$test_root/var/cpanel/orm"
    chmod 0755 "$test_root/run/orm"
    : >"$test_root/cpanel/php/WHM.php"
    : >"$test_root/cpanel/php/cpanel.php"
    printf '%s\n' "description=>\$LANG{'Open Redis Manager'},feature=>open_redis_manager,file=>open_redis_manager,group=>orm_cache_control,height=>48,imgtype=>icon,itemdesc=>\$LANG{'Open Redis Manager'},itemorder=>1,subtype=>img,type=>image,url=>orm/index.live.php,width=>48" \
        >"$test_root/cpanel/base/frontend/jupiter/dynamicui/dynamicui_open_redis_manager.conf"
    printf '%s\n' "description=>\$LANG{'Open Redis Manager'},file=>group_orm_cache_control,group=>orm_cache_control,groupdesc=>\$LANG{'Open Redis Manager'},grouporder=>75,height=>32,imgtype=>icon,subtype=>img,type=>image,width=>32" \
        >"$test_root/cpanel/base/frontend/jupiter/dynamicui/dynamicui_group_orm_cache_control.conf"
    chmod 0644 "$test_root/cpanel/base/frontend/jupiter/dynamicui/"*.conf
    cat >"$test_root/bin/install_plugin" <<'MOCK'
#!/usr/bin/env bash
[[ "$(umask)" == 0022 ]] || exit 70
printf 'install_plugin %s\n' "$*" >>"$TEST_LOG"
if tar -tzf "$1" | grep -Fxq orm-cpanel-feature-v4.png; then
    feature_sha="$(tar -xOzf "$1" orm-cpanel-feature-v4.png | sha256sum | awk '{print $1}')"
else
    feature_sha="$(tar -xOzf "$1" orm-feature.svg | sha256sum | awk '{print $1}')"
fi
if [[ "$feature_sha" == "$TEST_CURRENT_FEATURE_SHA" ]]; then
    plugin_state=current
elif [[ "$feature_sha" == "$TEST_MANAGED_FEATURE_SHA" ]]; then
    plugin_state=legacy-managed
elif [[ "$feature_sha" == "$TEST_LEGACY_FEATURE_SHA" ]]; then
    plugin_state=legacy
else
    exit 48
fi
if [[ "$plugin_state" == current && "${TEST_FAIL_CURRENT_PLUGIN_ONCE:-0}" == 1 && ! -e "$TEST_ROOT/plugin-failure-used" ]]; then
    : >"$TEST_ROOT/plugin-failure-used"
    exit 43
fi
dynamicui="$ORM_CPANEL_ROOT/base/frontend/jupiter/dynamicui"
mkdir -p -- "$dynamicui"
if [[ "${TEST_INSTALL_PLUGIN_CORRUPT_DYNAMICUI:-0}" == 1 ]]; then
    printf 'unexpected registration\n' >"$dynamicui/dynamicui_open_redis_manager.conf"
else
    printf '%s\n' "description=>\$LANG{'Open Redis Manager'},feature=>open_redis_manager,file=>open_redis_manager,group=>orm_cache_control,height=>48,imgtype=>icon,itemdesc=>\$LANG{'Open Redis Manager'},itemorder=>1,subtype=>img,type=>image,url=>orm/index.live.php,width=>48" \
        >"$dynamicui/dynamicui_open_redis_manager.conf"
    printf '%s\n' "description=>\$LANG{'Open Redis Manager'},file=>group_orm_cache_control,group=>orm_cache_control,groupdesc=>\$LANG{'Open Redis Manager'},grouporder=>75,height=>32,imgtype=>icon,subtype=>img,type=>image,width=>32" \
        >"$dynamicui/dynamicui_group_orm_cache_control.conf"
    chmod 0644 "$dynamicui/dynamicui_open_redis_manager.conf" "$dynamicui/dynamicui_group_orm_cache_control.conf"
fi
printf '%s\n' "$plugin_state" >"$TEST_CPANEL_MARKER"
MOCK
    cat >"$test_root/bin/uninstall_plugin" <<'MOCK'
#!/usr/bin/env bash
printf 'uninstall_plugin %s\n' "$*" >>"$TEST_LOG"
feature_sha="$(tar -xOzf "$1" orm-cpanel-feature-v4.png | sha256sum | awk '{print $1}')"
[[ "$feature_sha" == "$TEST_CURRENT_FEATURE_SHA" ]] || exit 49
dynamicui="$ORM_CPANEL_ROOT/base/frontend/jupiter/dynamicui"
[[ -d "$TEST_ROOT" && ! -L "$TEST_ROOT" \
    && "$(realpath -e -- "$TEST_ROOT")" == "$TEST_ROOT" \
    && "$dynamicui" == "$TEST_ROOT/"* && -d "$dynamicui" && ! -L "$dynamicui" \
    && "$(realpath -e -- "$dynamicui")" == "$dynamicui" ]] || exit 52
for registration in "$dynamicui/dynamicui_open_redis_manager.conf" \
    "$dynamicui/dynamicui_group_orm_cache_control.conf"; do
    [[ ! -L "$registration" && ( ! -e "$registration" || -f "$registration" ) ]] || exit 52
done
rm -f -- "$dynamicui/dynamicui_open_redis_manager.conf" \
    "$dynamicui/dynamicui_group_orm_cache_control.conf"
rm -f -- "$TEST_CPANEL_MARKER"
if [[ "${TEST_FAIL_UNINSTALL_PLUGIN_ONCE:-0}" == 1 && ! -e "$TEST_ROOT/uninstall-plugin-failure-used" ]]; then
    : >"$TEST_ROOT/uninstall-plugin-failure-used"
    exit 43
fi
MOCK
    cat >"$test_root/bin/register_appconfig" <<'MOCK'
#!/usr/bin/env bash
printf 'register_appconfig %s\n' "$*" >>"$TEST_LOG"
if [[ "${TEST_FAIL_REGISTER_ONCE:-0}" == 1 && ! -e "$TEST_ROOT/register-failure-used" ]]; then
    : >"$TEST_ROOT/register-failure-used"
    exit 63
fi
cp -- "$1" "$ORM_APPCONFIG"
printf '\nname=open_redis_manager\n' >>"$ORM_APPCONFIG"
chmod 0600 "$ORM_APPCONFIG"
printf '1\n' >"$TEST_APPCONFIG_STATE"
if [[ "${TEST_RECOVERY_INTERRUPT_AFTER_REGISTER:-0}" == 1 ]]; then kill -KILL "$PPID"; fi
MOCK
    cat >"$test_root/bin/unregister_appconfig" <<'MOCK'
#!/usr/bin/env bash
printf 'unregister_appconfig %s\n' "$*" >>"$TEST_LOG"
printf '0\n' >"$TEST_APPCONFIG_STATE"
rm -f -- "$ORM_APPCONFIG"
if [[ "${TEST_RECOVERY_INTERRUPT_AFTER_UNREGISTER:-0}" == 1 ]]; then kill -KILL "$PPID"; fi
if [[ "${TEST_FAIL_UNREGISTER_ONCE:-0}" == 1 && ! -e "$TEST_ROOT/unregister-failure-used" ]]; then
    : >"$TEST_ROOT/unregister-failure-used"
    exit 43
fi
MOCK
    cat >"$test_root/bin/is_registered_with_appconfig" <<'MOCK'
#!/usr/bin/env bash
[[ "${TEST_FAIL_REGISTRATION_CHECK:-0}" == 1 ]] && exit 47
cat "$TEST_APPCONFIG_STATE"
MOCK
    cat >"$test_root/bin/restartsrv_cpsrvd" <<'MOCK'
#!/usr/bin/env bash
printf 'restartsrv_cpsrvd %s\n' "$*" >>"$TEST_LOG"
if [[ "${TEST_FAIL_RESTART_ONCE:-0}" == 1 && ! -e "$TEST_ROOT/restart-failure-used" ]]; then
    : >"$TEST_ROOT/restart-failure-used"
    exit 53
fi
if [[ "${TEST_RECOVERY_INTERRUPT_AFTER_RESTART:-0}" == 1 ]]; then kill -KILL "$PPID"; fi
MOCK
    cat >"$test_root/bin/systemctl" <<'MOCK'
#!/usr/bin/env bash
set -e
enabled_file="$TEST_SYSTEMCTL_STATE.enabled"
active_file="$TEST_SYSTEMCTL_STATE.active"
fixed_unit_path() {
    case "$1" in
        orm-broker.service) printf '%s\n' "$ORM_BROKER_UNIT" ;;
        orm-provider-events.timer) printf '%s\n' "$ORM_PROVIDER_EVENTS_TIMER" ;;
        orm-provider-events.service) printf '%s\n' "$ORM_PROVIDER_EVENTS_SERVICE" ;;
        orm-podman-metrics.timer) printf '%s\n' "$ORM_PODMAN_METRICS_TIMER" ;;
        orm-podman-metrics.service) printf '%s\n' "$ORM_PODMAN_METRICS_SERVICE" ;;
        orm-fleet-backup-step.timer) printf '%s\n' "$ORM_FLEET_BACKUP_STEP_TIMER" ;;
        orm-fleet-backup-step.service) printf '%s\n' "$ORM_FLEET_BACKUP_STEP_SERVICE" ;;
        *) return 1 ;;
    esac
}
fixed_unit_enabled() {
    case "$1" in
        orm-broker.service) cat "$enabled_file" ;;
        orm-provider-events.timer) cat "$TEST_SYSTEMCTL_STATE.events-enabled" ;;
        orm-podman-metrics.timer) cat "$TEST_SYSTEMCTL_STATE.podman-enabled" ;;
        orm-fleet-backup-step.timer) cat "$TEST_SYSTEMCTL_STATE.fleet-enabled" ;;
        *.service) printf 'static\n' ;;
        *) return 1 ;;
    esac
}
fixed_unit_active() {
    case "$1" in
        orm-broker.service) cat "$active_file" ;;
        orm-provider-events.timer) cat "$TEST_SYSTEMCTL_STATE.events-active" ;;
        orm-provider-events.service) cat "$TEST_SYSTEMCTL_STATE.events-service-active" ;;
        orm-podman-metrics.timer) cat "$TEST_SYSTEMCTL_STATE.podman-active" ;;
        orm-podman-metrics.service) cat "$TEST_SYSTEMCTL_STATE.podman-service-active" ;;
        orm-fleet-backup-step.timer) cat "$TEST_SYSTEMCTL_STATE.fleet-active" ;;
        orm-fleet-backup-step.service) cat "$TEST_SYSTEMCTL_STATE.fleet-service-active" ;;
        *) return 1 ;;
    esac
}
case "${1:-}" in
    is-enabled)
        if unit_path="$(fixed_unit_path "${2:-}")"; then
            if [[ -f "$unit_path" ]]; then fixed_unit_enabled "$2"; else printf 'not-found\n'; fi
        else cat "$enabled_file"; fi
        ;;
    is-active)
        if unit_path="$(fixed_unit_path "${2:-}")"; then
            if [[ -f "$unit_path" ]]; then fixed_unit_active "$2"; else printf 'not-found\n'; fi
        else cat "$active_file"; fi
        ;;
    list-unit-files)
        unit="${@: -1}"
        if unit_path="$(fixed_unit_path "$unit")"; then
            if [[ -f "$unit_path" ]]; then
                printf '%s %s\n' "$unit" "$(fixed_unit_enabled "$unit")"
            fi
        elif [[ "$unit" == 'orm-*' ]]; then
            for unit in orm-provider-events.timer orm-podman-metrics.timer orm-fleet-backup-step.timer; do
                unit_path="$(fixed_unit_path "$unit")"
                [[ ! -f "$unit_path" ]] || printf '%s %s\n' "$unit" "$(fixed_unit_enabled "$unit")"
            done
        fi
        ;;
    list-jobs) : ;;
    list-units)
        if [[ "$*" == *'--all'* ]]; then :; else cat "$TEST_SYSTEMCTL_STATE.active-instance-units"; fi
        ;;
    enable)
        unit="${@: -1}"
        if [[ "$unit" == orm-provider-events.timer ]]; then
            if [[ "${2:-}" == --runtime ]]; then printf 'enabled-runtime\n' >"$TEST_SYSTEMCTL_STATE.events-enabled"
            else printf 'enabled\n' >"$TEST_SYSTEMCTL_STATE.events-enabled"; fi
            [[ "${2:-}" != --now ]] || printf 'active\n' >"$TEST_SYSTEMCTL_STATE.events-active"
        elif [[ "$unit" == orm-podman-metrics.timer ]]; then
            if [[ "${2:-}" == --runtime ]]; then printf 'enabled-runtime\n' >"$TEST_SYSTEMCTL_STATE.podman-enabled"
            else printf 'enabled\n' >"$TEST_SYSTEMCTL_STATE.podman-enabled"; fi
            [[ "${2:-}" != --now ]] || printf 'active\n' >"$TEST_SYSTEMCTL_STATE.podman-active"
        elif [[ "$unit" == orm-fleet-backup-step.timer ]]; then
            if [[ "${2:-}" == --runtime ]]; then printf 'enabled-runtime\n' >"$TEST_SYSTEMCTL_STATE.fleet-enabled"
            else printf 'enabled\n' >"$TEST_SYSTEMCTL_STATE.fleet-enabled"; fi
            [[ "${2:-}" != --now ]] || printf 'active\n' >"$TEST_SYSTEMCTL_STATE.fleet-active"
        else
            printf 'enabled\n' >"$enabled_file"
        fi
        ;;
    disable)
        unit="${@: -1}"
        if [[ "$unit" == orm-provider-events.timer ]]; then
            printf 'disabled\n' >"$TEST_SYSTEMCTL_STATE.events-enabled"
            [[ "${2:-}" != --now ]] || printf 'inactive\n' >"$TEST_SYSTEMCTL_STATE.events-active"
        elif [[ "$unit" == orm-podman-metrics.timer ]]; then
            printf 'disabled\n' >"$TEST_SYSTEMCTL_STATE.podman-enabled"
            [[ "${2:-}" != --now ]] || printf 'inactive\n' >"$TEST_SYSTEMCTL_STATE.podman-active"
        elif [[ "$unit" == orm-fleet-backup-step.timer ]]; then
            printf 'disabled\n' >"$TEST_SYSTEMCTL_STATE.fleet-enabled"
            [[ "${2:-}" != --now ]] || printf 'inactive\n' >"$TEST_SYSTEMCTL_STATE.fleet-active"
        else
            printf 'disabled\n' >"$enabled_file"
        fi
        if [[ "${2:-}" == --now && "${3:-}" != orm-provider-events.timer \
            && "${3:-}" != orm-podman-metrics.timer && "${3:-}" != orm-fleet-backup-step.timer ]]; then
            printf 'inactive\n' >"$active_file"
            if [[ -f "$TEST_ROOT/socket.pid" ]]; then kill "$(cat "$TEST_ROOT/socket.pid")" 2>/dev/null || true; rm -f -- "$TEST_ROOT/socket.pid"; fi
            if [[ -f "$TEST_ROOT/initial-socket.pid" ]]; then kill "$(cat "$TEST_ROOT/initial-socket.pid")" 2>/dev/null || true; rm -f -- "$TEST_ROOT/initial-socket.pid"; fi
            rm -f -- "$TEST_SOCKET"
        fi
        ;;
    show)
        [[ "${2:-}" == -p && "${4:-}" == --value ]] || exit 2
        unit="${5:-}"
        unit_path="$(fixed_unit_path "$unit")" || exit 2
        case "$3" in
            MainPID) printf '4242\n' ;;
            LoadState) if [[ -f "$unit_path" ]]; then printf 'loaded\n'; else printf 'not-found\n'; fi ;;
            FragmentPath) if [[ -f "$unit_path" ]]; then printf '%s\n' "$unit_path"; fi ;;
            SourcePath|DropInPaths) : ;;
            *) exit 2 ;;
        esac
        ;;
    daemon-reload)
        printf 'daemon-reload\n' >>"$TEST_LOG"
        if [[ "${TEST_FAIL_RELOAD_ONCE:-0}" == 1 && ! -e "$TEST_ROOT/reload-failure-used" ]]; then
            : >"$TEST_ROOT/reload-failure-used"
            exit 44
        fi
        ;;
    stop)
        printf 'stop\n' >>"$TEST_LOG"
        if [[ "${2:-}" == orm-provider-events.service ]]; then
            printf 'inactive\n' >"$TEST_SYSTEMCTL_STATE.events-service-active"
            exit 0
        fi
        if [[ "${2:-}" == orm-provider-events.timer ]]; then
            printf 'inactive\n' >"$TEST_SYSTEMCTL_STATE.events-active"
            exit 0
        fi
        if [[ "${2:-}" == orm-podman-metrics.service ]]; then
            printf 'inactive\n' >"$TEST_SYSTEMCTL_STATE.podman-service-active"
            exit 0
        fi
        if [[ "${2:-}" == orm-podman-metrics.timer ]]; then
            printf 'inactive\n' >"$TEST_SYSTEMCTL_STATE.podman-active"
            exit 0
        fi
        if [[ "${2:-}" == orm-fleet-backup-step.service ]]; then
            printf 'inactive\n' >"$TEST_SYSTEMCTL_STATE.fleet-service-active"
            exit 0
        fi
        if [[ "${2:-}" == orm-fleet-backup-step.timer ]]; then
            printf 'inactive\n' >"$TEST_SYSTEMCTL_STATE.fleet-active"
            exit 0
        fi
        [[ ! -e "$TEST_ROOT/busy-connection" ]] || exit 51
        printf 'inactive\n' >"$active_file"
        if [[ -f "$TEST_ROOT/socket.pid" ]]; then
            kill "$(cat "$TEST_ROOT/socket.pid")" 2>/dev/null || true
            rm -f -- "$TEST_ROOT/socket.pid"
        fi
        if [[ -f "$TEST_ROOT/initial-socket.pid" ]]; then
            kill "$(cat "$TEST_ROOT/initial-socket.pid")" 2>/dev/null || true
            rm -f -- "$TEST_ROOT/initial-socket.pid"
        fi
        rm -f -- "$TEST_SOCKET"
        ;;
    start)
        printf 'start\n' >>"$TEST_LOG"
        if [[ "${2:-}" == orm-provider-events.service ]]; then
            printf 'active\n' >"$TEST_SYSTEMCTL_STATE.events-service-active"
            exit 0
        fi
        if [[ "${2:-}" == orm-provider-events.timer ]]; then
            printf 'active\n' >"$TEST_SYSTEMCTL_STATE.events-active"
            exit 0
        fi
        if [[ "${2:-}" == orm-podman-metrics.service ]]; then
            printf 'active\n' >"$TEST_SYSTEMCTL_STATE.podman-service-active"
            exit 0
        fi
        if [[ "${2:-}" == orm-podman-metrics.timer ]]; then
            printf 'active\n' >"$TEST_SYSTEMCTL_STATE.podman-active"
            exit 0
        fi
        if [[ "${2:-}" == orm-fleet-backup-step.service ]]; then
            printf 'active\n' >"$TEST_SYSTEMCTL_STATE.fleet-service-active"
            exit 0
        fi
        if [[ "${2:-}" == orm-fleet-backup-step.timer ]]; then
            printf 'active\n' >"$TEST_SYSTEMCTL_STATE.fleet-active"
            exit 0
        fi
        if [[ "${TEST_FAIL_START_ONCE:-0}" == 1 && ! -e "$TEST_ROOT/start-failure-used" ]]; then
            : >"$TEST_ROOT/start-failure-used"
            printf 'failed\n' >"$active_file"
            exit 45
        fi
        printf 'active\n' >"$active_file"
        # systemd starts service processes through its manager; the mock must not leak the caller's lifecycle lock.
        if [[ "${ORM_LIFECYCLE_LOCK_FD:-}" =~ ^[0-9]+$ ]]; then
            exec {ORM_LIFECYCLE_LOCK_FD}>&-
        fi
        perl -MIO::Socket::UNIX -MSocket=SOCK_STREAM -e 'sleep 0.25; $s=IO::Socket::UNIX->new(Type=>SOCK_STREAM,Local=>$ARGV[0],Listen=>64) or die $!; chmod 0666,$ARGV[0] or die $!; $SIG{TERM}=sub { close $s; exit }; sleep 3600' "$TEST_SOCKET" >/dev/null 2>&1 </dev/null &
        printf '%s\n' "$!" >"$TEST_ROOT/socket.pid"
        ;;
    *) exit 2 ;;
esac
MOCK
    cat >"$test_root/bin/ss" <<'MOCK'
#!/usr/bin/env bash
if [[ "$*" == *'state established'* ]]; then
    printf 'u_str ESTAB 0 0 * 2917516 * 2913697 users:(("perl",pid=4242,fd=1),("perl",pid=4242,fd=2))\n'
    if [[ -e "$TEST_ROOT/busy-connection" ]]; then
        : >"$TEST_ROOT/busy-connection-observed"
        printf 'u_str ESTAB 0 0 %s users:(("perl",pid=4242,fd=4))\n' "$TEST_SOCKET"
    fi
    exit 0
fi
printf 'u_str LISTEN 0 64 %s users:(("perl",pid=4242,fd=3))\n' "$TEST_SOCKET"
MOCK
    cat >"$test_root/bin/install" <<'MOCK'
#!/usr/bin/env bash
if [[ "${TEST_INTERRUPT_FILE_INSTALL_ONCE:-0}" == 1 && "${1:-}" == -m && "${3:-}" == *Server.pm \
    && "${4:-}" == "$TEST_ROOT"/cpanel/3rdparty/orm/lib/Orm/Broker/.orm-upgrade.* \
    && ! -e "$TEST_ROOT/file-interruption-used" ]]; then
    : >"$TEST_ROOT/file-interruption-used"
    "$TEST_REAL_INSTALL" "$@" || exit
    kill -TERM "$PPID"
    exit 0
fi
if [[ "${TEST_FAIL_FILE_INSTALL_ONCE:-0}" == 1 && "${1:-}" == -m && "${3:-}" == *Server.pm \
    && "${4:-}" == "$TEST_ROOT"/cpanel/3rdparty/orm/lib/Orm/Broker/.orm-upgrade.* \
    && ! -e "$TEST_ROOT/file-failure-used" ]]; then
    : >"$TEST_ROOT/file-failure-used"
    exit 46
fi
exec "$TEST_REAL_INSTALL" "$@"
MOCK
    cat >"$test_root/bin/cp" <<'MOCK'
#!/usr/bin/env bash
if [[ "${TEST_FAIL_RESTORE_ONCE:-0}" == 1 \
    && "${3:-}" == "$TEST_ROOT"/var/cpanel/orm/updates/legacy-upgrade.*/backup/* \
    && "${4:-}" == *'.orm-rollback.'* && ! -e "$TEST_ROOT/restore-failure-used" ]]; then
    : >"$TEST_ROOT/restore-failure-used"
    exit 50
fi
exec "$TEST_REAL_CP" "$@"
MOCK
    cat >"$test_root/bin/cat" <<'MOCK'
#!/usr/bin/env bash
if [[ "${TEST_APP_CONFIG_CANDIDATE_VARIANT:-0}" == 1 && "$#" -eq 2 \
    && "$1" == -- && "$2" == "$TEST_PACKAGE_ROOT/whm/open_redis_manager.conf" ]]; then
    if [[ -e "$TEST_ROOT/appconfig-candidate-source-read" ]]; then
        "$TEST_REAL_CAT" "$@"
        printf '\n# test-only changed candidate\n'
        exit 0
    fi
    : >"$TEST_ROOT/appconfig-candidate-source-read"
fi
exec "$TEST_REAL_CAT" "$@"
MOCK
    chmod 0755 "$test_root/bin/"*
    printf '%s\n' "$initial_enabled" >"$TEST_SYSTEMCTL_STATE.enabled"
    printf '%s\n' "$initial_active" >"$TEST_SYSTEMCTL_STATE.active"
    export TEST_INITIAL_ENABLED="$initial_enabled" TEST_INITIAL_ACTIVE="$initial_active"
    printf 'legacy\n' >"$TEST_CPANEL_MARKER"
    printf '1\n' >"$TEST_APPCONFIG_STATE"
    cp -- "$ORM_PACKAGE_ROOT/whm/open_redis_manager.conf" "$test_root/var/cpanel/apps/open_redis_manager.conf"
    chmod 0600 "$test_root/var/cpanel/apps/open_redis_manager.conf"

    ORM_CPANEL_ROOT="$test_root/cpanel"
    ORM_MANAGE_HOOKS="$ORM_CPANEL_ROOT/bin/manage_hooks"
    ORM_ACCOUNT_CREATE_HOOK="$ORM_CPANEL_ROOT/3rdparty/bin/orm-account-create-hook.php"
    ORM_ACCOUNT_REMOVE_HOOK="$ORM_CPANEL_ROOT/3rdparty/bin/orm-account-remove-hook.php"
    TEST_HOOK_REGISTRY="$test_root/manage-hooks.state"
    ORM_INSTALL_PLUGIN="$test_root/bin/install_plugin"
    ORM_UNINSTALL_PLUGIN="$test_root/bin/uninstall_plugin"
    ORM_REGISTER_APPCONFIG="$test_root/bin/register_appconfig"
    ORM_UNREGISTER_APPCONFIG="$test_root/bin/unregister_appconfig"
    ORM_IS_REGISTERED="$test_root/bin/is_registered_with_appconfig"
    ORM_CPanel_LIVE="$ORM_CPANEL_ROOT/base/frontend/jupiter/orm"
    ORM_WHM_CGI="$ORM_CPANEL_ROOT/whostmgr/docroot/cgi"
    ORM_WHM_ICONS="$ORM_CPANEL_ROOT/whostmgr/docroot/addon_plugins"
    ORM_3RDPARTY="$ORM_CPANEL_ROOT/3rdparty/orm"
    ORM_INSTALL_MANIFEST="$ORM_3RDPARTY/install-manifest"
    ORM_APPCONFIG="$test_root/var/cpanel/apps/open_redis_manager.conf"
    ORM_UPDATE_STATE_ROOT="$test_root/var/cpanel/orm/updates"
    ORM_LIFECYCLE_LOCK="$test_root/run/lock/orm-lifecycle.lock"
    ORM_SYSTEMCTL="$test_root/bin/systemctl"
    ORM_BROKER_BIN="$ORM_3RDPARTY/bin/orm-broker.pl"
    ORM_BROKER_LIB="$ORM_3RDPARTY/lib/Orm/Broker"
    ORM_BROKER_UNIT="$test_root/etc/systemd/system/orm-broker.service"
    ORM_INSTANCE_ROOT="$test_root/etc/orm-instances"
    ORM_INSTANCE_DATA="$test_root/var/lib/orm-instances"
    mkdir -p -- "$test_root/var/lib"
    ORM_INSTANCE_UNIT="$test_root/etc/systemd/system/orm-instance@.service"
    ORM_INSTANCE_LAUNCHER="$ORM_3RDPARTY/bin/orm-instance-launcher"
    ORM_METRICS_COLLECTOR="$ORM_3RDPARTY/bin/orm-metrics-collect.pl"
    ORM_METRICS_SERVICE="$test_root/etc/systemd/system/orm-metrics-collect@.service"
    ORM_METRICS_TIMER="$test_root/etc/systemd/system/orm-metrics-collect@.timer"
    ORM_PROVIDER_EVENTS_CONFIG="$test_root/etc/orm-provider-events.json"
    ORM_PROVIDER_EVENTS_ROOT="$test_root/var/lib/orm-events"
    ORM_PROVIDER_EVENTS_OUTBOX="$ORM_PROVIDER_EVENTS_ROOT/outbox"
    ORM_PROVIDER_EVENTS_SERVICE="$test_root/etc/systemd/system/orm-provider-events.service"
    ORM_PROVIDER_EVENTS_TIMER="$test_root/etc/systemd/system/orm-provider-events.timer"
    ORM_PODMAN_METRICS_SERVICE="$test_root/etc/systemd/system/orm-podman-metrics.service"
    ORM_PODMAN_METRICS_TIMER="$test_root/etc/systemd/system/orm-podman-metrics.timer"
    ORM_FLEET_BACKUP_STEP_SERVICE="$test_root/etc/systemd/system/orm-fleet-backup-step.service"
    ORM_FLEET_BACKUP_STEP_TIMER="$test_root/etc/systemd/system/orm-fleet-backup-step.timer"
    ORM_PODMAN_STATE_ROOT="$test_root/var/lib/orm-podman"
    ORM_RESTART_CPANELD="$test_root/bin/restartsrv_cpsrvd"
    ORM_BROKER_SOCKET="$TEST_SOCKET"
    assert_fixture_targets_confined
    mkdir -p -- "$test_root/etc/systemd/system" "$test_root/var/lib"
    mkdir -p -- "$ORM_CPANEL_ROOT/base/frontend/jupiter/dynamicui"
    printf '%s\n' "description=>\$LANG{'Open Redis Manager'},feature=>open_redis_manager,file=>open_redis_manager,group=>orm_cache_control,height=>48,imgtype=>icon,itemdesc=>\$LANG{'Open Redis Manager'},itemorder=>1,subtype=>img,type=>image,url=>orm/index.live.php,width=>48" \
        >"$ORM_CPANEL_ROOT/base/frontend/jupiter/dynamicui/dynamicui_open_redis_manager.conf"
    printf '%s\n' "description=>\$LANG{'Open Redis Manager'},file=>group_orm_cache_control,group=>orm_cache_control,groupdesc=>\$LANG{'Open Redis Manager'},grouporder=>75,height=>32,imgtype=>icon,subtype=>img,type=>image,width=>32" \
        >"$ORM_CPANEL_ROOT/base/frontend/jupiter/dynamicui/dynamicui_group_orm_cache_control.conf"
    chmod 0644 "$ORM_CPANEL_ROOT/base/frontend/jupiter/dynamicui/dynamicui_open_redis_manager.conf" \
        "$ORM_CPANEL_ROOT/base/frontend/jupiter/dynamicui/dynamicui_group_orm_cache_control.conf"
    printf 'disabled\n' >"$TEST_SYSTEMCTL_STATE.events-enabled"
    printf 'inactive\n' >"$TEST_SYSTEMCTL_STATE.events-active"
    printf 'inactive\n' >"$TEST_SYSTEMCTL_STATE.events-service-active"
    printf 'disabled\n' >"$TEST_SYSTEMCTL_STATE.podman-enabled"
    printf 'inactive\n' >"$TEST_SYSTEMCTL_STATE.podman-active"
    printf 'inactive\n' >"$TEST_SYSTEMCTL_STATE.podman-service-active"
    printf 'disabled\n' >"$TEST_SYSTEMCTL_STATE.fleet-enabled"
    printf 'inactive\n' >"$TEST_SYSTEMCTL_STATE.fleet-active"
    printf 'inactive\n' >"$TEST_SYSTEMCTL_STATE.fleet-service-active"
    : >"$TEST_SYSTEMCTL_STATE.active-instance-units"
    cat >"$ORM_MANAGE_HOOKS" <<'MOCK'
#!/usr/bin/env bash
set -Eeuo pipefail
case "${1:-}" in
    list)
        printf 'Whostmgr:\n'
        if [[ -f "$TEST_HOOK_REGISTRY" ]]; then
            while IFS='|' read -r hook event stage escalate; do
                printf '   %s:\n      stage: %s\n      exectype: script\n' "$event" "$stage"
                printf '      escalateprivs: %s\n' "$escalate"
                printf '      hook: %s --run\n      --\n' "$hook"
            done <"$TEST_HOOK_REGISTRY"
        fi
        ;;
    add)
        [[ "$2" == script && " $* " == *' --category Whostmgr '* && " $* " == *' --stage post '* \
            && " $* " == *' --action=--run '* ]]
        if [[ "$3" == "$ORM_ACCOUNT_CREATE_HOOK" && " $* " == *' --event Accounts::Create '* ]]; then
            printf '%s|Accounts::Create|post|0\n' "$3" >>"$TEST_HOOK_REGISTRY"
        elif [[ "$3" == "$ORM_ACCOUNT_REMOVE_HOOK" && " $* " == *' --event Accounts::Remove '* \
            && " $* " != *' --escalateprivs '* ]]; then
            printf '%s|Accounts::Remove|post|0\n' "$3" >>"$TEST_HOOK_REGISTRY"
        else
            exit 65
        fi
        ;;
    delete)
        [[ "$2" == script ]]
        if [[ "$3" == "$ORM_ACCOUNT_CREATE_HOOK" && " $* " == *' --event Accounts::Create '* ]]; then
            event='Accounts::Create'
        elif [[ "$3" == "$ORM_ACCOUNT_REMOVE_HOOK" && " $* " == *' --event Accounts::Remove '* ]]; then
            event='Accounts::Remove'
        else
            exit 66
        fi
        temp="$TEST_HOOK_REGISTRY.tmp"
        awk -F'|' -v hook="$3" -v event="$event" '$1 != hook || $2 != event' "$TEST_HOOK_REGISTRY" >"$temp"
        if [[ -s "$temp" ]]; then mv -- "$temp" "$TEST_HOOK_REGISTRY"; else rm -f -- "$temp" "$TEST_HOOK_REGISTRY"; fi
        ;;
    *) exit 2 ;;
esac
MOCK
    chmod 0755 "$ORM_MANAGE_HOOKS"
    export ORM_CPANEL_ROOT ORM_MANAGE_HOOKS ORM_ACCOUNT_CREATE_HOOK ORM_ACCOUNT_REMOVE_HOOK TEST_HOOK_REGISTRY
    export ORM_INSTALL_PLUGIN ORM_UNINSTALL_PLUGIN ORM_REGISTER_APPCONFIG ORM_UNREGISTER_APPCONFIG
    export ORM_IS_REGISTERED ORM_CPanel_LIVE ORM_WHM_CGI ORM_WHM_ICONS ORM_3RDPARTY ORM_INSTALL_MANIFEST ORM_APPCONFIG
    export ORM_LIFECYCLE_LOCK ORM_SYSTEMCTL ORM_BROKER_BIN ORM_BROKER_LIB ORM_BROKER_UNIT ORM_INSTANCE_ROOT
    export ORM_INSTANCE_DATA ORM_INSTANCE_UNIT ORM_INSTANCE_LAUNCHER ORM_METRICS_COLLECTOR ORM_METRICS_SERVICE
    export ORM_METRICS_TIMER ORM_BROKER_SOCKET
    export ORM_PROVIDER_EVENTS_CONFIG ORM_PROVIDER_EVENTS_ROOT ORM_PROVIDER_EVENTS_OUTBOX
    export ORM_PROVIDER_EVENTS_SERVICE ORM_PROVIDER_EVENTS_TIMER
    export ORM_PODMAN_METRICS_SERVICE ORM_PODMAN_METRICS_TIMER
    export ORM_FLEET_BACKUP_STEP_SERVICE ORM_FLEET_BACKUP_STEP_TIMER
    export ORM_PODMAN_STATE_ROOT ORM_RESTART_CPANELD
    if [[ "$baseline" == managed ]]; then
        mkdir -p -- "$TEST_MANAGED_FIXTURE_ROOT"
        tar -xzf "$managed_v1_root/fixtures.tar.gz" -C "$TEST_MANAGED_FIXTURE_ROOT"
        while IFS='|' read -r key source target mode digest; do
            mkdir -p -- "$(dirname -- "$target")"
            install -m "$mode" "$TEST_MANAGED_FIXTURE_ROOT/files/$key" "$target"
        done < <(orm_legacy_managed_v1_file_map)
        install -m 0600 "$managed_v1_root/install.manifest" "$ORM_INSTALL_MANIFEST"
        printf 'legacy-managed\n' >"$TEST_CPANEL_MARKER"
        mkdir -m 0711 -- "$ORM_INSTANCE_ROOT" "$ORM_INSTANCE_DATA"
        mkdir -p -- "$ORM_INSTANCE_ROOT/accounts/test-account" "$ORM_INSTANCE_DATA/test-account/data" "$TEST_PODMAN_ROOT"
        printf 'instance metadata sentinel\n' >"$ORM_INSTANCE_ROOT/accounts/test-account/metadata.json"
        printf 'instance data sentinel\n' >"$ORM_INSTANCE_DATA/test-account/data/dump.rdb"
        printf 'cPanel Podman sentinel\n' >"$TEST_PODMAN_ROOT/container.json"
        chmod 0600 -- "$ORM_INSTANCE_ROOT/accounts/test-account/metadata.json" \
            "$ORM_INSTANCE_DATA/test-account/data/dump.rdb" "$TEST_PODMAN_ROOT/container.json"
        export TEST_INSTANCE_ROOT_ID="$(stat -c '%d:%i:%u:%a' "$ORM_INSTANCE_ROOT")"
        export TEST_INSTANCE_DATA_ID="$(stat -c '%d:%i:%u:%a' "$ORM_INSTANCE_DATA")"
        export TEST_INSTANCE_METADATA_SHA="$(sha256sum "$ORM_INSTANCE_ROOT/accounts/test-account/metadata.json" | awk '{print $1}')"
        export TEST_INSTANCE_DATA_SHA="$(sha256sum "$ORM_INSTANCE_DATA/test-account/data/dump.rdb" | awk '{print $1}')"
        export TEST_PODMAN_SENTINEL_SHA="$(sha256sum "$TEST_PODMAN_ROOT/container.json" | awk '{print $1}')"
    else
        while IFS='|' read -r key target mode; do
            mkdir -p -- "$(dirname -- "$target")"
            install -m "$mode" "$fixture_root/$key" "$target"
        done < <(orm_legacy_identity_v1_file_map)
    fi
    export TEST_APPCONFIG_INODE="$(stat -c '%i' "$ORM_APPCONFIG")"
    if [[ "$initial_active" == active ]]; then
        perl -MIO::Socket::UNIX -MSocket=SOCK_STREAM -e '$s=IO::Socket::UNIX->new(Type=>SOCK_STREAM,Local=>$ARGV[0],Listen=>64) or die $!; chmod 0666,$ARGV[0] or die $!; sleep 3600' "$TEST_SOCKET" >/dev/null 2>&1 </dev/null &
        active_socket_pid=$!
        printf '%s\n' "$active_socket_pid" >"$test_root/initial-socket.pid"
        for attempt in {1..50}; do [[ -S "$TEST_SOCKET" ]] && break; sleep 0.02; done
        [[ -S "$TEST_SOCKET" ]] || { printf 'test broker socket could not be created.\n' >&2; exit 1; }
    fi

    runner="$test_root/upgrade-test.sh"
    {
        printf '#!/usr/bin/env bash\nset -Eeuo pipefail\n'
        printf 'source %q\n' "$ORM_PACKAGE_ROOT/lib.sh"
        printf 'ORM_CPANEL_ROOT=%q\n' "$ORM_CPANEL_ROOT"
        printf 'ORM_MANAGE_HOOKS=%q\nORM_ACCOUNT_CREATE_HOOK=%q\nORM_ACCOUNT_REMOVE_HOOK=%q\nTEST_HOOK_REGISTRY=%q\n' \
            "$ORM_MANAGE_HOOKS" "$ORM_ACCOUNT_CREATE_HOOK" "$ORM_ACCOUNT_REMOVE_HOOK" "$TEST_HOOK_REGISTRY"
        printf 'ORM_INSTALL_PLUGIN=%q\nORM_UNINSTALL_PLUGIN=%q\n' "$ORM_INSTALL_PLUGIN" "$ORM_UNINSTALL_PLUGIN"
        printf 'ORM_REGISTER_APPCONFIG=%q\nORM_UNREGISTER_APPCONFIG=%q\nORM_IS_REGISTERED=%q\n' "$ORM_REGISTER_APPCONFIG" "$ORM_UNREGISTER_APPCONFIG" "$ORM_IS_REGISTERED"
        printf 'ORM_CPanel_LIVE=%q\nORM_WHM_CGI=%q\nORM_WHM_ICONS=%q\n' "$ORM_CPanel_LIVE" "$ORM_WHM_CGI" "$ORM_WHM_ICONS"
        printf 'ORM_3RDPARTY=%q\nORM_INSTALL_MANIFEST=%q\nORM_APPCONFIG=%q\nORM_UPDATE_STATE_ROOT=%q\n' \
            "$ORM_3RDPARTY" "$ORM_INSTALL_MANIFEST" "$ORM_APPCONFIG" "$ORM_UPDATE_STATE_ROOT"
        printf 'ORM_LIFECYCLE_LOCK=%q\nORM_SYSTEMCTL=%q\nORM_BROKER_BIN=%q\nORM_BROKER_LIB=%q\n' "$ORM_LIFECYCLE_LOCK" "$ORM_SYSTEMCTL" "$ORM_BROKER_BIN" "$ORM_BROKER_LIB"
        printf 'ORM_BROKER_UNIT=%q\nORM_INSTANCE_ROOT=%q\nORM_INSTANCE_DATA=%q\nORM_INSTANCE_UNIT=%q\n' "$ORM_BROKER_UNIT" "$ORM_INSTANCE_ROOT" "$ORM_INSTANCE_DATA" "$ORM_INSTANCE_UNIT"
        printf 'ORM_INSTANCE_LAUNCHER=%q\nORM_METRICS_COLLECTOR=%q\nORM_METRICS_SERVICE=%q\nORM_METRICS_TIMER=%q\n' "$ORM_INSTANCE_LAUNCHER" "$ORM_METRICS_COLLECTOR" "$ORM_METRICS_SERVICE" "$ORM_METRICS_TIMER"
        printf 'ORM_BROKER_SOCKET=%q\n' "$ORM_BROKER_SOCKET"
        printf 'ORM_PROVIDER_EVENTS_CONFIG=%q\nORM_PROVIDER_EVENTS_ROOT=%q\nORM_PROVIDER_EVENTS_OUTBOX=%q\n' \
            "$ORM_PROVIDER_EVENTS_CONFIG" "$ORM_PROVIDER_EVENTS_ROOT" "$ORM_PROVIDER_EVENTS_OUTBOX"
        printf 'ORM_PROVIDER_EVENTS_SERVICE=%q\nORM_PROVIDER_EVENTS_TIMER=%q\n' \
            "$ORM_PROVIDER_EVENTS_SERVICE" "$ORM_PROVIDER_EVENTS_TIMER"
        printf 'ORM_PODMAN_METRICS_SERVICE=%q\nORM_PODMAN_METRICS_TIMER=%q\n' \
            "$ORM_PODMAN_METRICS_SERVICE" "$ORM_PODMAN_METRICS_TIMER"
        printf 'ORM_FLEET_BACKUP_STEP_SERVICE=%q\nORM_FLEET_BACKUP_STEP_TIMER=%q\n' \
            "$ORM_FLEET_BACKUP_STEP_SERVICE" "$ORM_FLEET_BACKUP_STEP_TIMER"
        printf 'ORM_PODMAN_STATE_ROOT=%q\nORM_RESTART_CPANELD=%q\n' \
            "$ORM_PODMAN_STATE_ROOT" "$ORM_RESTART_CPANELD"
        declare -f assert_fixture_targets_confined
        printf 'assert_fixture_targets_confined\n'
        cat <<'RUNNER_FLEET_GUARDS'
# Packaging tests must never inspect the host's fleet job store. The product
# defaults remain in lib.sh; only these generated fixture runners override them.
if ! eval "$(declare -f orm_fleet_backup_uninstall_ready \
    | sed '1s/^orm_fleet_backup_uninstall_ready ()[[:space:]]*$/orm_fixture_original_fleet_backup_uninstall_ready ()/')" \
    || ! declare -F orm_fixture_original_fleet_backup_uninstall_ready >/dev/null; then
    printf 'packaging test could not alias fleet backup readiness.\n' >&2
    exit 1
fi

orm_fixture_fleet_backup_store() {
    [[ $# -eq 0 ]] || return 1
    assert_fixture_targets_confined || return 1
    local store="$TEST_ROOT/var/cpanel/orm/fleet-backup-jobs" resolved
    resolved="$(realpath -m -- "$store")" || return 1
    [[ "$store" == "$TEST_ROOT/"* && "$resolved" == "$TEST_ROOT/"* ]] || return 1
    printf '%s\n' "$store"
}

orm_fleet_backup_uninstall_ready() {
    [[ $# -le 1 ]] || return 1
    local store
    store="$(orm_fixture_fleet_backup_store)" || return 1
    [[ $# -eq 0 || "$1" == "$store" ]] || return 1
    orm_fixture_original_fleet_backup_uninstall_ready "$store"
}

orm_fleet_backup_package_mutation_ready() {
    [[ $# -eq 0 ]] || return 1
    local store
    store="$(orm_fixture_fleet_backup_store)" || return 1
    _orm_fleet_backup_package_mutation_ready_at "$store"
}

orm_uninstall_transaction_store_ready() {
    [[ $# -eq 0 ]] || return 1
    local store
    store="$(orm_fixture_fleet_backup_store)" || return 1
    [[ -f "$ORM_REPO_ROOT/src/Orm/Broker/FleetBackupJobStore.pm" \
        && ! -L "$ORM_REPO_ROOT/src/Orm/Broker/FleetBackupJobStore.pm" ]] || return 1
    "$ORM_PERL" -I "$ORM_REPO_ROOT/src" -MOrm::Broker::FleetBackupJobStore -e '
        my ($ready, $state) = Orm::Broker::FleetBackupJobStore->new(directory => $ARGV[0])->uninstall_readiness();
        exit(defined($ready) && $ready && ($state eq "ready" || $state eq "absent") ? 0 : 1);
    ' "$store"
}
RUNNER_FLEET_GUARDS
        printf '# ORM_SCRIPT_BODY\n'
        tail -n +4 "$repo_root/packaging/upgrade.sh"
    } >"$runner"
    chmod 0755 "$runner"
    install_runner="$test_root/install-test.sh"
    {
        sed '/^# ORM_SCRIPT_BODY$/,$d' "$runner"
        tail -n +4 "$repo_root/packaging/install.sh"
    } >"$install_runner"
    chmod 0755 "$install_runner"
    uninstall_runner="$test_root/uninstall-test.sh"
    {
        sed '/^# ORM_SCRIPT_BODY$/,$d' "$runner"
        tail -n +4 "$repo_root/packaging/uninstall.sh"
    } >"$uninstall_runner"
    chmod 0755 "$uninstall_runner"
    for fixture_runner in "$runner" "$install_runner" "$uninstall_runner"; do
        bash "$fixture_runner" --help >/dev/null \
            || { printf 'generated packaging test runner failed setup: %s\n' "$(basename -- "$fixture_runner")" >&2; return 1; }
    done
    [[ ! -s "$TEST_LOG" ]] \
        || { printf 'generated packaging runner setup invoked a mutating command.\n' >&2; return 1; }
}

prepare_candidate_appconfig_state() {
    local transaction_id="$1" workspace candidate
    workspace="$ORM_UPDATE_STATE_ROOT/$transaction_id"
    candidate="$workspace/candidate/whm_appconfig"
    "$REAL_CP" -- "$candidate" "$ORM_APPCONFIG"
    chmod 0600 "$ORM_APPCONFIG"
    printf '1\n' >"$TEST_APPCONFIG_STATE"
    [[ "$(sha256sum -- "$ORM_APPCONFIG" | awk '{print $1}')" != \
        "$(sha256sum -- "$workspace/backup/whm_appconfig" | awk '{print $1}')" ]] \
        || { printf 'candidate AppConfig fixture must differ from the preserved baseline.\n' >&2; exit 1; }
}

make_appconfig_candidate_distinct() {
    export TEST_APP_CONFIG_CANDIDATE_VARIANT=1
}

restore_appconfig_candidate() {
    unset TEST_APP_CONFIG_CANDIDATE_VARIANT
    [[ -z "${TEST_ROOT:-}" ]] || rm -f -- "$TEST_ROOT/appconfig-candidate-source-read"
}

upgrade_state_snapshot() {
    # The lock file and its parent timestamps may change while the retry acquires its lock.
    local lock_dir
    lock_dir="$(dirname -- "$ORM_LIFECYCLE_LOCK")"
    find "$TEST_ROOT" -xdev -path "$ORM_LIFECYCLE_LOCK" -prune -o \
        -printf '%y|%m|%U|%G|%s|%T@|%C@|%i|%p\n' \
        | awk -F'|' -v lock_dir="$lock_dir" '{ if ($NF == lock_dir) printf "%s|%s|%s|%s|%s|||%s|%s\n", $1, $2, $3, $4, $5, $8, $9; else print }' \
        | LC_ALL=C sort
    find "$TEST_ROOT" -xdev -path "$ORM_LIFECYCLE_LOCK" -prune -o -type f -print0 \
        | LC_ALL=C sort -z | xargs -0 -r sha256sum | LC_ALL=C sort
}

assert_upgrade_retry_is_noop() {
    local before after output
    before="$(upgrade_state_snapshot)"
    output="$(bash "$test_root/upgrade-test.sh")" || {
        printf 'a repeated upgrade failed after the current package had been verified.\n' >&2
        exit 1
    }
    [[ "$output" == *'already matches this package; no legacy upgrade was needed.'* ]] \
        || { printf 'a repeated upgrade did not report the verified no-op result.\n' >&2; exit 1; }
    after="$(upgrade_state_snapshot)"
    [[ "$before" == "$after" ]] \
        || { printf 'a repeated upgrade changed package, registration, service, or data state outside the lifecycle lock.\n' >&2; exit 1; }
}

run_upgrade_expect_success() {
    if ! bash "$test_root/upgrade-test.sh"; then
        printf 'expected the upgrade to succeed in %s.\n' "$test_root" >&2
        exit 1
    fi
    [[ "$(cat "$TEST_SYSTEMCTL_STATE.podman-enabled")" == enabled && "$(cat "$TEST_SYSTEMCTL_STATE.podman-active")" == active ]] \
        || { printf 'upgrade did not enable the EA Podman metrics timer.\n' >&2; exit 1; }
    [[ -f "$ORM_FLEET_BACKUP_STEP_TIMER" && -f "$ORM_FLEET_BACKUP_STEP_SERVICE" \
        && "$("$ORM_SYSTEMCTL" is-enabled orm-fleet-backup-step.timer)" == disabled \
        && "$("$ORM_SYSTEMCTL" is-active orm-fleet-backup-step.timer)" == inactive \
        && "$("$ORM_SYSTEMCTL" is-enabled orm-fleet-backup-step.service)" == static \
        && "$("$ORM_SYSTEMCTL" is-active orm-fleet-backup-step.service)" == inactive \
        && "$("$ORM_SYSTEMCTL" show -p FragmentPath --value orm-fleet-backup-step.timer)" == "$ORM_FLEET_BACKUP_STEP_TIMER" ]] \
        || { printf 'upgrade fixture did not expose a disabled, idle fleet timer and service.\n' >&2; exit 1; }
    assert_upgrade_retry_is_noop
}

prepare_empty_instance_roots() {
    mkdir -p -m 0711 "$ORM_INSTANCE_ROOT" "$ORM_INSTANCE_DATA"
}

assert_current_install_restored() {
    local expected_events_enabled="${EXPECTED_EVENTS_ENABLED:-enabled}"
    local expected_events_active="${EXPECTED_EVENTS_ACTIVE:-active}"
    local expected_podman_enabled="${EXPECTED_PODMAN_ENABLED:-enabled}"
    local expected_podman_active="${EXPECTED_PODMAN_ACTIVE:-active}"
    local expected_events_service_active="${EXPECTED_EVENTS_SERVICE_ACTIVE:-inactive}"
    local expected_podman_service_active="${EXPECTED_PODMAN_SERVICE_ACTIVE:-inactive}"
    orm_validate_install_manifest "$ORM_INSTALL_MANIFEST" \
        || { printf 'uninstall rollback did not restore the installed-file manifest.\n' >&2; exit 1; }
    [[ "$(cat "$TEST_APPCONFIG_STATE")" == 1 && -f "$ORM_APPCONFIG" ]] \
        || { printf 'uninstall rollback did not restore WHM AppConfig registration.\n' >&2; exit 1; }
    orm_appconfig_matches_package "$ORM_APPCONFIG" \
        || { printf 'uninstall rollback changed the WHM AppConfig content.\n' >&2; exit 1; }
    [[ "$(cat "$TEST_CPANEL_MARKER")" == current ]] \
        || { printf 'uninstall rollback did not restore the cPanel plugin.\n' >&2; exit 1; }
    [[ "$(cat "$TEST_SYSTEMCTL_STATE.enabled")" == enabled && "$(cat "$TEST_SYSTEMCTL_STATE.active")" == active && -S "$TEST_SOCKET" ]] \
        || { printf 'uninstall rollback did not restore broker state.\n' >&2; exit 1; }
    [[ "$(cat "$TEST_SYSTEMCTL_STATE.events-enabled")" == "$expected_events_enabled" \
        && "$(cat "$TEST_SYSTEMCTL_STATE.events-active")" == "$expected_events_active" \
        && "$(cat "$TEST_SYSTEMCTL_STATE.podman-enabled")" == "$expected_podman_enabled" \
        && "$(cat "$TEST_SYSTEMCTL_STATE.podman-active")" == "$expected_podman_active" ]] \
        || { printf 'uninstall rollback did not restore exact provider/Podman timer states.\n' >&2; exit 1; }
    [[ "$(cat "$TEST_SYSTEMCTL_STATE.events-service-active")" == "$expected_events_service_active" \
        && "$(cat "$TEST_SYSTEMCTL_STATE.podman-service-active")" == "$expected_podman_service_active" ]] \
        || { printf 'uninstall rollback did not restore package collector service states.\n' >&2; exit 1; }
    [[ "$(cat "$TEST_SYSTEMCTL_STATE.fleet-enabled")" == disabled \
        && "$(cat "$TEST_SYSTEMCTL_STATE.fleet-active")" == inactive \
        && "$(cat "$TEST_SYSTEMCTL_STATE.fleet-service-active")" == inactive ]] \
        || { printf 'uninstall rollback changed the idle fleet timer or service.\n' >&2; exit 1; }
    [[ -d "$ORM_INSTANCE_ROOT" && -d "$ORM_INSTANCE_DATA" \
        && -z "$(find "$ORM_INSTANCE_ROOT" "$ORM_INSTANCE_DATA" -mindepth 1 -print -quit)" ]] \
        || { printf 'uninstall rollback changed empty instance roots.\n' >&2; exit 1; }
    [[ -z "$(find "$TMPDIR" -mindepth 1 -print -quit)" ]] \
        || { printf 'uninstall rollback left transaction files behind.\n' >&2; exit 1; }
}

assert_legacy_restored() {
    local allow_unexpected="${1:-0}" allow_appconfig_replacement="${2:-0}" key target mode expected_files actual_files
    while IFS='|' read -r key target mode; do
        cmp -s -- "$fixture_root/$key" "$target" || { printf 'rollback did not restore %s.\n' "$key" >&2; exit 1; }
        [[ "$(stat -c '%a' -- "$target")" == "$mode" ]] || { printf 'rollback did not restore mode for %s.\n' "$key" >&2; exit 1; }
        [[ "$(stat -c '%u' -- "$target")" == 0 ]] || { printf 'rollback did not restore ownership for %s.\n' "$key" >&2; exit 1; }
    done < <(orm_legacy_identity_v1_file_map)
    expected_files="$(while IFS='|' read -r key target mode; do
        if [[ "$target" == "$ORM_3RDPARTY/"* ]]; then printf '%s\n' "$target"; fi
    done < <(orm_legacy_identity_v1_file_map) | sort)"
    actual_files="$(find "$ORM_3RDPARTY" \( -type f -o -type l \) -print | sort)"
    if [[ "$allow_unexpected" != 1 ]]; then
        [[ "$expected_files" == "$actual_files" ]] || { printf 'rollback left unexpected files in the ORM package tree.\n' >&2; exit 1; }
        [[ ! -e "$ORM_INSTANCE_ROOT" && ! -L "$ORM_INSTANCE_ROOT" \
            && ! -e "$ORM_INSTANCE_DATA" && ! -L "$ORM_INSTANCE_DATA" ]] \
            || { printf 'rollback left transaction-created instance roots behind.\n' >&2; exit 1; }
    fi
    [[ "$(cat "$TEST_SYSTEMCTL_STATE.enabled")" == "$EXPECTED_ENABLED" && "$(cat "$TEST_SYSTEMCTL_STATE.active")" == "$EXPECTED_ACTIVE" ]] \
        || { printf 'rollback did not restore broker service state.\n' >&2; exit 1; }
    [[ "$(cat "$TEST_CPANEL_MARKER")" == legacy && "$(cat "$TEST_APPCONFIG_STATE")" == 1 \
        && ! -e "$ORM_INSTALL_MANIFEST" ]] \
        || { printf 'rollback did not restore cPanel registration state.\n' >&2; exit 1; }
    orm_appconfig_matches_package "$ORM_APPCONFIG" \
        || { printf 'rollback changed the WHM AppConfig file.\n' >&2; exit 1; }
    if [[ "$allow_appconfig_replacement" != 1 ]]; then
        [[ "$(stat -c '%i' "$ORM_APPCONFIG")" == "$TEST_APPCONFIG_INODE" ]] \
            || { printf 'rollback replaced the registered WHM AppConfig file.\n' >&2; exit 1; }
    fi
    [[ -z "$(find "$TMPDIR" -mindepth 1 -print -quit)" ]] \
        || { printf 'rollback left a transaction temporary file behind.\n' >&2; exit 1; }
}

assert_managed_legacy_restored() {
    orm_validate_legacy_managed_v1 \
        || { printf 'rollback did not restore the exact managed-v1 file set and manifest.\n' >&2; exit 1; }
    [[ "$(cat "$TEST_SYSTEMCTL_STATE.enabled")" == "$TEST_INITIAL_ENABLED" \
        && "$(cat "$TEST_SYSTEMCTL_STATE.active")" == "$TEST_INITIAL_ACTIVE" ]] \
        || { printf 'managed-v1 rollback changed broker service state.\n' >&2; exit 1; }
    if [[ "$TEST_INITIAL_ACTIVE" == active ]]; then
        [[ -S "$TEST_SOCKET" ]] || { printf 'managed-v1 rollback did not restore the broker socket.\n' >&2; exit 1; }
    else
        [[ ! -e "$TEST_SOCKET" && ! -L "$TEST_SOCKET" ]] \
            || { printf 'managed-v1 rollback created an inactive broker socket.\n' >&2; exit 1; }
    fi
    [[ "$(cat "$TEST_CPANEL_MARKER")" == legacy-managed \
        && "$(cat "$TEST_APPCONFIG_STATE")" == 1 ]] \
        || { printf 'managed-v1 rollback did not restore the exact cPanel and WHM registration.\n' >&2; exit 1; }
    [[ "$(stat -c '%i' "$ORM_APPCONFIG")" == "$TEST_APPCONFIG_INODE" ]] \
        || { printf 'managed-v1 rollback replaced the unchanged WHM AppConfig file.\n' >&2; exit 1; }
    [[ "$(stat -c '%d:%i:%u:%a' "$ORM_INSTANCE_ROOT")" == "$TEST_INSTANCE_ROOT_ID" \
        && "$(stat -c '%d:%i:%u:%a' "$ORM_INSTANCE_DATA")" == "$TEST_INSTANCE_DATA_ID" ]] \
        || { printf 'managed-v1 rollback changed an existing instance root.\n' >&2; exit 1; }
    [[ "$(sha256sum "$ORM_INSTANCE_ROOT/accounts/test-account/metadata.json" | awk '{print $1}')" == "$TEST_INSTANCE_METADATA_SHA" \
        && "$(sha256sum "$ORM_INSTANCE_DATA/test-account/data/dump.rdb" | awk '{print $1}')" == "$TEST_INSTANCE_DATA_SHA" \
        && "$(sha256sum "$TEST_PODMAN_ROOT/container.json" | awk '{print $1}')" == "$TEST_PODMAN_SENTINEL_SHA" ]] \
        || { printf 'managed-v1 rollback changed instance or cPanel Podman data.\n' >&2; exit 1; }
    [[ -z "$(find "$TMPDIR" -mindepth 1 -print -quit)" ]] \
        || { printf 'managed-v1 rollback left transaction temporary files behind.\n' >&2; exit 1; }
}

managed_preflight_snapshot() {
    local path
    local -a roots=()
    for path in "$ORM_3RDPARTY" "$ORM_CPanel_LIVE" "$ORM_INSTANCE_ROOT" \
        "$ORM_INSTANCE_DATA" "$TEST_PODMAN_ROOT" "$TEST_ROOT/instance-root-saved"; do
        [[ -e "$path" || -L "$path" ]] && roots+=("$path")
    done
    {
        find "${roots[@]}" -print0
        printf '%s\0' "$ORM_INSTALL_MANIFEST" "$ORM_APPCONFIG" "$TEST_SOCKET" \
            "$TEST_CPANEL_MARKER" "$TEST_APPCONFIG_STATE" "$TEST_SYSTEMCTL_STATE.enabled" \
            "$TEST_SYSTEMCTL_STATE.active" "$TEST_SYSTEMCTL_STATE.events-enabled" \
            "$TEST_SYSTEMCTL_STATE.events-active" "$TEST_SYSTEMCTL_STATE.events-service-active" \
            "$TEST_SYSTEMCTL_STATE.podman-enabled" "$TEST_SYSTEMCTL_STATE.podman-active" \
            "$TEST_SYSTEMCTL_STATE.podman-service-active" "$TEST_SYSTEMCTL_STATE.active-instance-units" "$TEST_LOG"
    } | LC_ALL=C sort -zu | while IFS= read -r -d '' path; do
        if [[ ! -e "$path" && ! -L "$path" ]]; then
            printf 'missing|%s\n' "$path"
            continue
        fi
        stat -c 'meta|%F|%u:%g|%a|%d:%i|%n' -- "$path"
        if [[ -f "$path" && ! -L "$path" ]]; then
            sha256sum -- "$path"
        elif [[ -L "$path" ]]; then
            printf 'link|%s|%s\n' "$path" "$(readlink -- "$path")"
        fi
    done
}

expect_managed_preflight_refusal() {
    local before after
    before="$(managed_preflight_snapshot)"
    if bash "$test_root/upgrade-test.sh"; then
        printf 'expected managed-v1 preflight refusal in %s.\n' "$test_root" >&2
        exit 1
    fi
    after="$(managed_preflight_snapshot)"
    [[ "$before" == "$after" && ! -s "$TEST_LOG" ]] \
        || { printf 'managed-v1 preflight refusal changed protected state or ran a mutating command.\n' >&2; exit 1; }
}

expect_preflight_refusal() {
    if bash "$test_root/upgrade-test.sh"; then
        printf 'expected preflight refusal in %s.\n' "$test_root" >&2
        exit 1
    fi
    # Preflight refusal must leave even the unexpected object that triggered it untouched.
    assert_legacy_restored 1
    [[ -S "$TEST_SOCKET" ]] || { printf 'preflight refusal changed the active broker socket.\n' >&2; exit 1; }
    [[ ! -s "$TEST_LOG" ]] || { printf 'preflight refusal ran a mutating command.\n' >&2; exit 1; }
}

if upgrade_group basic; then
prepare_case success
EXPECTED_ENABLED=enabled
EXPECTED_ACTIVE=active
export EXPECTED_ENABLED EXPECTED_ACTIVE
run_upgrade_expect_success
orm_validate_install_manifest "$ORM_INSTALL_MANIFEST" || { printf 'new install manifest did not validate.\n' >&2; exit 1; }
[[ "$(orm_install_manifest_version "$ORM_INSTALL_MANIFEST")" == "$(cat "$ORM_VERSION_FILE")" ]] \
    || { printf 'successful identity bridge did not record the package version.\n' >&2; exit 1; }
[[ -S "$TEST_SOCKET" && -d "$ORM_INSTANCE_ROOT" && ! -L "$ORM_INSTANCE_ROOT" \
    && -d "$ORM_INSTANCE_DATA" && ! -L "$ORM_INSTANCE_DATA" \
    && "$(stat -c '%u:%a' "$ORM_INSTANCE_ROOT")" == 0:711 \
    && "$(stat -c '%u:%a' "$ORM_INSTANCE_DATA")" == 0:711 \
    && -z "$(find "$ORM_INSTANCE_ROOT" "$ORM_INSTANCE_DATA" -mindepth 1 -print -quit)" ]] \
    || { printf 'successful upgrade did not create only secure, empty instance roots or failed to restart the broker.\n' >&2; exit 1; }
[[ "$(cat "$TEST_SYSTEMCTL_STATE.enabled")" == enabled && "$(cat "$TEST_SYSTEMCTL_STATE.active")" == active ]] \
    || { printf 'successful upgrade changed broker enabled or active state.\n' >&2; exit 1; }
[[ "$(cat "$TEST_CPANEL_MARKER")" == current && "$(cat "$TEST_APPCONFIG_STATE")" == 1 ]] \
    || { printf 'successful upgrade did not preserve cPanel and WHM registration.\n' >&2; exit 1; }
[[ "$(stat -c '%i' "$ORM_APPCONFIG")" == "$TEST_APPCONFIG_INODE" ]] \
    || { printf 'successful upgrade replaced the registered WHM AppConfig file.\n' >&2; exit 1; }
! grep -Eq '^(register_appconfig|unregister_appconfig|restartsrv_cpsrvd) ' "$TEST_LOG" \
    || { printf 'unchanged AppConfig triggered registration utilities or a cpsrvd restart.\n' >&2; exit 1; }
! grep -q '^uninstall_plugin ' "$TEST_LOG" \
    || { printf 'successful upgrade removed the cPanel plugin registration before reinstalling it.\n' >&2; exit 1; }
[[ -z "$(find "$TMPDIR" -mindepth 1 -print -quit)" ]] \
    || { printf 'successful upgrade left a transaction temporary file behind.\n' >&2; exit 1; }

cp -- "$ORM_INSTALL_MANIFEST" "$TEST_ROOT/install-manifest-before-parent-check"
rm -f -- "$ORM_INSTALL_MANIFEST"
mv -- "$ORM_CPanel_LIVE" "$TEST_ROOT/cpanel-orm-redirect"
ln -s -- "$TEST_ROOT/cpanel-orm-redirect" "$ORM_CPanel_LIVE"
: >"$TEST_LOG"
if bash "$test_root/uninstall-test.sh"; then
    printf 'manifestless uninstall accepted a symlinked package parent.\n' >&2
    exit 1
fi
[[ -L "$ORM_CPanel_LIVE" && -f "$TEST_ROOT/cpanel-orm-redirect/index.live.php" \
    && "$(cat "$TEST_CPANEL_MARKER")" == current && "$(cat "$TEST_APPCONFIG_STATE")" == 1 \
    && "$(cat "$TEST_SYSTEMCTL_STATE.active")" == active && ! -s "$TEST_LOG" ]] \
    || { printf 'manifestless parent-path refusal changed installed package state.\n' >&2; exit 1; }
rm -f -- "$ORM_CPanel_LIVE"
mv -- "$TEST_ROOT/cpanel-orm-redirect" "$ORM_CPanel_LIVE"
mv -- "$TEST_ROOT/install-manifest-before-parent-check" "$ORM_INSTALL_MANIFEST"
orm_validate_install_manifest "$ORM_INSTALL_MANIFEST" \
    || { printf 'parent-path refusal did not leave the original manifest valid.\n' >&2; exit 1; }

prepare_empty_instance_roots
bash "$test_root/uninstall-test.sh"
[[ ! -e "$ORM_3RDPARTY" && ! -e "$ORM_BROKER_UNIT" && ! -e "$ORM_APPCONFIG" \
    && ! -e "$ORM_INSTANCE_ROOT" && ! -e "$ORM_INSTANCE_DATA" \
    && ! -e "$TEST_CPANEL_MARKER" && "$(cat "$TEST_APPCONFIG_STATE")" == 0 \
    && "$(cat "$TEST_SYSTEMCTL_STATE.enabled")" == disabled \
    && "$(cat "$TEST_SYSTEMCTL_STATE.active")" == inactive ]] \
    || { printf 'successful uninstall left ORM files, registration, instance roots, or broker service behind.\n' >&2; exit 1; }
[[ -z "$(find "$TMPDIR" -mindepth 1 -print -quit)" ]] \
    || { printf 'successful uninstall left transaction files behind.\n' >&2; exit 1; }
bash "$test_root/uninstall-test.sh"
[[ ! -e "$ORM_3RDPARTY" && ! -e "$ORM_BROKER_UNIT" && ! -e "$ORM_APPCONFIG" \
    && ! -e "$ORM_INSTANCE_ROOT" && ! -e "$ORM_INSTANCE_DATA" \
    && ! -e "$TEST_CPANEL_MARKER" && "$(cat "$TEST_APPCONFIG_STATE")" == 0 \
    && "$(cat "$TEST_SYSTEMCTL_STATE.enabled")" == disabled \
    && "$(cat "$TEST_SYSTEMCTL_STATE.active")" == inactive ]] \
    || { printf 'repeated uninstall changed service or registration state.\n' >&2; exit 1; }
[[ -z "$(find "$TMPDIR" -mindepth 1 -print -quit)" ]] \
    || { printf 'repeated uninstall left temporary files behind.\n' >&2; exit 1; }
cleanup_test_root
trap - EXIT

fi

if upgrade_group retire; then
printf 'Testing atomic retirement after completed upgrade.\n'
prepare_case success-retire-interrupted
EXPECTED_ENABLED=enabled
EXPECTED_ACTIVE=active
export EXPECTED_ENABLED EXPECTED_ACTIVE
export ORM_TEST_UPGRADE_RETIRE_INTERRUPT_AFTER_RENAME=1
export ORM_TEST_UPGRADE_RETIRE_INTERRUPT_TARGET_ROOT="$test_root"
if bash "$test_root/upgrade-test.sh"; then
    printf 'expected the simulated interruption after upgrade retirement rename.\n' >&2
    exit 1
fi
unset ORM_TEST_UPGRADE_RETIRE_INTERRUPT_AFTER_RENAME ORM_TEST_UPGRADE_RETIRE_INTERRUPT_TARGET_ROOT
tombstone="$(find "$ORM_UPDATE_STATE_ROOT" -mindepth 1 -maxdepth 1 -type d \
    -name '.cleanup-legacy-upgrade.*' -print -quit)"
[[ -n "$tombstone" \
    && -z "$(find "$ORM_UPDATE_STATE_ROOT" -mindepth 1 -maxdepth 1 -type d -name 'legacy-upgrade.*' -print -quit)" \
    && "$(cat "$TEST_CPANEL_MARKER")" == current \
    && "$(cat "$TEST_SYSTEMCTL_STATE.active")" == active ]] \
    || { printf 'interrupted completed-upgrade cleanup left a blocking transaction or incomplete package.\n' >&2; exit 1; }
orm_no_retained_update_transaction "$TEST_ROOT" \
    || { printf 'a hidden completed-upgrade cleanup tombstone blocked later package operations.\n' >&2; exit 1; }
orm_validate_install_manifest "$ORM_INSTALL_MANIFEST" \
    || { printf 'interrupted completed-upgrade cleanup left an invalid installed package.\n' >&2; exit 1; }
cleanup_output="$(bash "$test_root/upgrade-test.sh")" \
    || { printf 'the next upgrade invocation failed while cleaning a retired tombstone.\n' >&2; exit 1; }
[[ "$cleanup_output" == *'Removed 1 verified retired upgrade cleanup tombstone(s).'* \
    && "$cleanup_output" == *'already matches this package; no legacy upgrade was needed.'* \
    && ! -e "$tombstone" ]] \
    || { printf 'the next upgrade did not safely clean the tombstone before returning its no-op result.\n' >&2; exit 1; }
cleanup_test_root
trap - EXIT

fi

if upgrade_group complete; then
printf 'Testing recovery of the durable complete journal phase.\n'
prepare_case crash-after-complete-journal
EXPECTED_ENABLED=enabled
EXPECTED_ACTIVE=active
export EXPECTED_ENABLED EXPECTED_ACTIVE
export ORM_TEST_UPGRADE_INTERRUPT_PHASE=complete
export ORM_TEST_UPGRADE_INTERRUPT_TARGET_ROOT="$test_root"
if bash "$test_root/upgrade-test.sh"; then
    printf 'expected the simulated interruption after the complete journal was flushed.\n' >&2
    exit 1
fi
unset ORM_TEST_UPGRADE_INTERRUPT_PHASE ORM_TEST_UPGRADE_INTERRUPT_TARGET_ROOT
restore_appconfig_candidate
recovery_id="$(find "$ORM_UPDATE_STATE_ROOT" -mindepth 1 -maxdepth 1 -type d -name 'legacy-upgrade.*' -printf '%f\n' -quit)"
[[ -n "$recovery_id" ]] || { printf 'complete-phase interruption did not retain its transaction.\n' >&2; exit 1; }
: >"$TEST_LOG"
candidate_broker="$ORM_UPDATE_STATE_ROOT/$recovery_id/candidate/broker_bin"
broker_mode="$(awk -F'|' '$1 == "file" && $2 == "broker_bin" { print $7 }' "$ORM_UPDATE_STATE_ROOT/$recovery_id/journal")"
[[ -f "$candidate_broker" && "$broker_mode" =~ ^[0-7]{3,4}$ ]] \
    || { printf 'complete-phase recovery fixture lacks the broker candidate.\n' >&2; exit 1; }
printf 'complete-phase-tamper\n' >>"$ORM_BROKER_BIN"
if python3 "$repo_root/packaging/recover-legacy-upgrade.py" --preview "$recovery_id" --test-root "$test_root" >/dev/null 2>&1; then
    printf 'complete-phase preview accepted a modified package file.\n' >&2
    exit 1
fi
install -m "$broker_mode" "$candidate_broker" "$ORM_BROKER_BIN"
python3 "$repo_root/packaging/recover-legacy-upgrade.py" --preview "$recovery_id" --test-root "$test_root"
python3 "$repo_root/packaging/recover-legacy-upgrade.py" --confirm "$recovery_id" --test-root "$test_root"
orm_validate_install_manifest "$ORM_INSTALL_MANIFEST" \
    || { printf 'complete-phase recovery changed the installed manifest.\n' >&2; exit 1; }
[[ "$(cat "$TEST_APPCONFIG_STATE")" == 1 && "$(cat "$TEST_CPANEL_MARKER")" == current \
    && "$(cat "$TEST_SYSTEMCTL_STATE.active")" == active \
    && ! -e "$ORM_UPDATE_STATE_ROOT/$recovery_id" && ! -s "$TEST_LOG" ]] \
    || { printf 'complete-phase recovery did not validate and retire without package or service mutations.\n' >&2; exit 1; }
cleanup_test_root
trap - EXIT

fi

if upgrade_group rolledback; then
printf 'Testing recovery of the durable rolled-back journal phase.\n'
prepare_case crash-after-rolled-back-journal
EXPECTED_ENABLED=enabled
EXPECTED_ACTIVE=active
export EXPECTED_ENABLED EXPECTED_ACTIVE
export TEST_FAIL_CURRENT_PLUGIN_ONCE=1
export ORM_TEST_UPGRADE_INTERRUPT_PHASE=rolled_back
export ORM_TEST_UPGRADE_INTERRUPT_TARGET_ROOT="$test_root"
if bash "$test_root/upgrade-test.sh"; then
    printf 'expected the simulated interruption after the rolled-back journal was flushed.\n' >&2
    exit 1
fi
unset TEST_FAIL_CURRENT_PLUGIN_ONCE ORM_TEST_UPGRADE_INTERRUPT_PHASE ORM_TEST_UPGRADE_INTERRUPT_TARGET_ROOT
recovery_id="$(find "$ORM_UPDATE_STATE_ROOT" -mindepth 1 -maxdepth 1 -type d -name 'legacy-upgrade.*' -printf '%f\n' -quit)"
[[ -n "$recovery_id" ]] || { printf 'rolled-back-phase interruption did not retain its transaction.\n' >&2; exit 1; }
python3 "$repo_root/packaging/recover-legacy-upgrade.py" --preview "$recovery_id" --test-root "$test_root"
python3 "$repo_root/packaging/recover-legacy-upgrade.py" --confirm "$recovery_id" --test-root "$test_root"
assert_legacy_restored
[[ ! -e "$ORM_UPDATE_STATE_ROOT/$recovery_id" ]] \
    || { printf 'rolled-back-phase recovery left its retained transaction behind.\n' >&2; exit 1; }
cleanup_test_root
trap - EXIT

fi

if upgrade_group data; then
prepare_case uninstall-preserve-populated disabled inactive managed
run_upgrade_expect_success
metadata_path="$ORM_INSTANCE_ROOT/accounts/test-account/metadata.json"
data_path="$ORM_INSTANCE_DATA/test-account/data/dump.rdb"
podman_path="$TEST_PODMAN_ROOT/container.json"
hook_recovery_path="$test_root/var/lib/orm-hook-recovery/fixture.json"
mkdir -p "$(dirname -- "$hook_recovery_path")"
chmod 0700 "$(dirname -- "$hook_recovery_path")"
printf 'pending-hook-recovery-fixture\n' >"$hook_recovery_path"
chmod 0600 "$hook_recovery_path"
hook_recovery_identity="$(stat -c '%d:%i:%u:%a' "$hook_recovery_path")"
hook_recovery_sha="$(sha256sum "$hook_recovery_path" | awk '{print $1}')"
metadata_identity="$(stat -c '%d:%i:%u:%a' "$metadata_path")"
data_identity="$(stat -c '%d:%i:%u:%a' "$data_path")"
podman_identity="$(stat -c '%d:%i:%u:%a' "$podman_path")"
metadata_sha="$(sha256sum "$metadata_path" | awk '{print $1}')"
data_sha="$(sha256sum "$data_path" | awk '{print $1}')"
podman_sha="$(sha256sum "$podman_path" | awk '{print $1}')"
assert_instance_data_preserved() {
    [[ -d "$ORM_INSTANCE_ROOT" && ! -L "$ORM_INSTANCE_ROOT" \
        && -d "$ORM_INSTANCE_DATA" && ! -L "$ORM_INSTANCE_DATA" \
        && "$(stat -c '%d:%i:%u:%a' "$ORM_INSTANCE_ROOT")" == "$TEST_INSTANCE_ROOT_ID" \
        && "$(stat -c '%d:%i:%u:%a' "$ORM_INSTANCE_DATA")" == "$TEST_INSTANCE_DATA_ID" \
        && "$(stat -c '%d:%i:%u:%a' "$metadata_path")" == "$metadata_identity" \
        && "$(stat -c '%d:%i:%u:%a' "$data_path")" == "$data_identity" \
        && "$(stat -c '%d:%i:%u:%a' "$podman_path")" == "$podman_identity" \
        && "$(stat -c '%d:%i:%u:%a' "$hook_recovery_path")" == "$hook_recovery_identity" \
        && "$(sha256sum "$metadata_path" | awk '{print $1}')" == "$metadata_sha" \
        && "$(sha256sum "$data_path" | awk '{print $1}')" == "$data_sha" \
        && "$(sha256sum "$podman_path" | awk '{print $1}')" == "$podman_sha" \
        && "$(sha256sum "$hook_recovery_path" | awk '{print $1}')" == "$hook_recovery_sha" ]]
}
[[ "$(sha256sum "$metadata_path" | awk '{print $1}')" == "$TEST_INSTANCE_METADATA_SHA" \
    && "$(sha256sum "$data_path" | awk '{print $1}')" == "$TEST_INSTANCE_DATA_SHA" \
    && "$podman_sha" == "$TEST_PODMAN_SENTINEL_SHA" ]] \
    || { printf 'managed-v1 fixture data changed before the uninstall case.\n' >&2; exit 1; }
bash "$test_root/uninstall-test.sh"
assert_instance_data_preserved \
    || { printf 'successful uninstall changed or removed instance metadata or data.\n' >&2; exit 1; }
[[ ! -e "$ORM_3RDPARTY" && ! -e "$ORM_BROKER_UNIT" && ! -e "$ORM_APPCONFIG" \
    && ! -e "$ORM_INSTALL_MANIFEST" && ! -e "$TEST_CPANEL_MARKER" \
    && ! -e "$TEST_HOOK_REGISTRY" && "$(cat "$TEST_APPCONFIG_STATE")" == 0 \
    && "$(cat "$TEST_SYSTEMCTL_STATE.enabled")" == disabled \
    && "$(cat "$TEST_SYSTEMCTL_STATE.active")" == inactive \
    && "$(cat "$TEST_SYSTEMCTL_STATE.events-enabled")" == disabled \
    && "$(cat "$TEST_SYSTEMCTL_STATE.events-active")" == inactive \
    && "$(cat "$TEST_SYSTEMCTL_STATE.events-service-active")" == inactive \
    && "$(cat "$TEST_SYSTEMCTL_STATE.podman-enabled")" == disabled \
    && "$(cat "$TEST_SYSTEMCTL_STATE.podman-active")" == inactive \
    && "$(cat "$TEST_SYSTEMCTL_STATE.podman-service-active")" == inactive ]] \
    || { printf 'successful populated-data uninstall left ORM package state behind.\n' >&2; exit 1; }
[[ -z "$(find "$TMPDIR" -mindepth 1 -print -quit)" ]] \
    || { printf 'populated-data uninstall left transaction files behind.\n' >&2; exit 1; }
bash "$test_root/uninstall-test.sh"
assert_instance_data_preserved \
    || { printf 'repeated uninstall changed or removed preserved instance data.\n' >&2; exit 1; }
[[ ! -e "$ORM_3RDPARTY" && ! -e "$ORM_BROKER_UNIT" && ! -e "$ORM_APPCONFIG" \
    && ! -e "$ORM_INSTALL_MANIFEST" && ! -e "$TEST_CPANEL_MARKER" \
    && ! -e "$TEST_HOOK_REGISTRY" && "$(cat "$TEST_APPCONFIG_STATE")" == 0 \
    && "$(cat "$TEST_SYSTEMCTL_STATE.enabled")" == disabled \
    && "$(cat "$TEST_SYSTEMCTL_STATE.active")" == inactive \
    && "$(cat "$TEST_SYSTEMCTL_STATE.events-enabled")" == disabled \
    && "$(cat "$TEST_SYSTEMCTL_STATE.events-active")" == inactive \
    && "$(cat "$TEST_SYSTEMCTL_STATE.events-service-active")" == inactive \
    && "$(cat "$TEST_SYSTEMCTL_STATE.podman-enabled")" == disabled \
    && "$(cat "$TEST_SYSTEMCTL_STATE.podman-active")" == inactive \
    && "$(cat "$TEST_SYSTEMCTL_STATE.podman-service-active")" == inactive ]] \
    || { printf 'repeated populated-data uninstall changed removed package state.\n' >&2; exit 1; }
if TEST_FAIL_REGISTER_ONCE=1 bash "$install_runner" \
    >"$TEST_ROOT/install-reuse-failure.log" 2>&1; then
    printf 'install unexpectedly succeeded after injected registration failure with preserved data roots.\n' >&2
    exit 1
fi
assert_instance_data_preserved \
    || { printf 'failed reinstall changed or removed preserved instance data.\n' >&2; exit 1; }
[[ ! -e "$ORM_3RDPARTY" && ! -e "$ORM_BROKER_UNIT" && ! -e "$ORM_APPCONFIG" \
    && ! -e "$ORM_INSTALL_MANIFEST" && ! -e "$TEST_CPANEL_MARKER" \
    && ! -e "$TEST_HOOK_REGISTRY" && "$(cat "$TEST_APPCONFIG_STATE")" == 0 \
    && "$(cat "$TEST_SYSTEMCTL_STATE.enabled")" == disabled \
    && "$(cat "$TEST_SYSTEMCTL_STATE.active")" == inactive \
    && "$(cat "$TEST_SYSTEMCTL_STATE.events-enabled")" == disabled \
    && "$(cat "$TEST_SYSTEMCTL_STATE.events-active")" == inactive \
    && "$(cat "$TEST_SYSTEMCTL_STATE.events-service-active")" == inactive \
    && "$(cat "$TEST_SYSTEMCTL_STATE.podman-enabled")" == disabled \
    && "$(cat "$TEST_SYSTEMCTL_STATE.podman-active")" == inactive \
    && "$(cat "$TEST_SYSTEMCTL_STATE.podman-service-active")" == inactive ]] \
    || { printf 'failed reinstall left partial ORM package state behind.\n' >&2; exit 1; }
install_output="$(bash "$install_runner")"
[[ "$install_output" == *'Open Redis Manager installed.'* ]] \
    || { printf 'fresh install did not reattach to the preserved instance roots.\n' >&2; exit 1; }
orm_installation_matches_current_package \
    || { printf 'reinstall did not produce a verifiable current package.\n' >&2; exit 1; }
assert_instance_data_preserved \
    || { printf 'reinstall changed or removed preserved instance data.\n' >&2; exit 1; }
install_output="$(bash "$install_runner")"
[[ "$install_output" == *'already matches this package'* ]] \
    || { printf 'repeated install did not take its verified no-op path.\n' >&2; exit 1; }
assert_instance_data_preserved \
    || { printf 'repeated install changed or removed preserved instance data.\n' >&2; exit 1; }
bash "$test_root/uninstall-test.sh"
assert_instance_data_preserved \
    || { printf 'uninstall after reinstall changed or removed preserved instance data.\n' >&2; exit 1; }
[[ ! -e "$ORM_3RDPARTY" && ! -e "$ORM_BROKER_UNIT" && ! -e "$ORM_APPCONFIG" \
    && ! -e "$ORM_INSTALL_MANIFEST" && ! -e "$TEST_CPANEL_MARKER" \
    && ! -e "$TEST_HOOK_REGISTRY" && "$(cat "$TEST_APPCONFIG_STATE")" == 0 \
    && "$(cat "$TEST_SYSTEMCTL_STATE.enabled")" == disabled \
    && "$(cat "$TEST_SYSTEMCTL_STATE.active")" == inactive \
    && "$(cat "$TEST_SYSTEMCTL_STATE.events-enabled")" == disabled \
    && "$(cat "$TEST_SYSTEMCTL_STATE.events-active")" == inactive \
    && "$(cat "$TEST_SYSTEMCTL_STATE.events-service-active")" == inactive \
    && "$(cat "$TEST_SYSTEMCTL_STATE.podman-enabled")" == disabled \
    && "$(cat "$TEST_SYSTEMCTL_STATE.podman-active")" == inactive \
    && "$(cat "$TEST_SYSTEMCTL_STATE.podman-service-active")" == inactive ]] \
    || { printf 'uninstall after reinstall left ORM package state behind.\n' >&2; exit 1; }
cleanup_test_root
trap - EXIT

fi

if upgrade_group lifecycle; then
prepare_case active-instance-unit
run_upgrade_expect_success
prepare_empty_instance_roots
printf 'orm-instance@orphan.service loaded active running Test instance\n' \
    >"$TEST_SYSTEMCTL_STATE.active-instance-units"
: >"$TEST_LOG"
before="$(managed_preflight_snapshot)"
if bash "$test_root/uninstall-test.sh"; then
    printf 'uninstall accepted an active ORM instance unit with empty metadata roots.\n' >&2
    exit 1
fi
after="$(managed_preflight_snapshot)"
[[ "$before" == "$after" && ! -s "$TEST_LOG" ]] \
    || { printf 'active-instance refusal changed package, data, registration, or service state.\n' >&2; exit 1; }
cleanup_test_root
trap - EXIT

prepare_case uninstall-unregistered-appconfig
run_upgrade_expect_success
prepare_empty_instance_roots
printf '0\n' >"$TEST_APPCONFIG_STATE"
: >"$TEST_LOG"
if bash "$test_root/uninstall-test.sh"; then
    printf 'expected uninstall refusal for an unregistered but present AppConfig file.\n' >&2
    exit 1
fi
[[ -f "$ORM_APPCONFIG" && -S "$TEST_SOCKET" && -e "$TEST_CPANEL_MARKER" \
    && "$(cat "$TEST_SYSTEMCTL_STATE.active")" == active && ! -s "$TEST_LOG" ]] \
    || { printf 'uninstall preflight changed an ambiguous AppConfig installation.\n' >&2; exit 1; }
cleanup_test_root
trap - EXIT

fi

if upgrade_group uninstall; then
for failure in uninstall-plugin unregister-appconfig; do
    prepare_case "uninstall-rollback-$failure"
    run_upgrade_expect_success
    prepare_empty_instance_roots
    case "$failure" in
        uninstall-plugin)
            export TEST_FAIL_UNINSTALL_PLUGIN_ONCE=1
            printf 'enabled\n' >"$TEST_SYSTEMCTL_STATE.events-enabled"
            printf 'inactive\n' >"$TEST_SYSTEMCTL_STATE.events-active"
            printf 'active\n' >"$TEST_SYSTEMCTL_STATE.events-service-active"
            EXPECTED_EVENTS_ENABLED=enabled
            EXPECTED_EVENTS_ACTIVE=inactive
            EXPECTED_EVENTS_SERVICE_ACTIVE=active
            ;;
        unregister-appconfig)
            export TEST_FAIL_UNREGISTER_ONCE=1
            printf 'disabled\n' >"$TEST_SYSTEMCTL_STATE.podman-enabled"
            printf 'active\n' >"$TEST_SYSTEMCTL_STATE.podman-active"
            printf 'active\n' >"$TEST_SYSTEMCTL_STATE.podman-service-active"
            EXPECTED_PODMAN_ENABLED=disabled
            EXPECTED_PODMAN_ACTIVE=active
            EXPECTED_PODMAN_SERVICE_ACTIVE=active
            ;;
    esac
    if bash "$test_root/uninstall-test.sh"; then
        printf 'expected injected uninstall failure at %s.\n' "$failure" >&2
        exit 1
    fi
    assert_current_install_restored
    cleanup_test_root
    trap - EXIT
    unset TEST_FAIL_UNINSTALL_PLUGIN_ONCE TEST_FAIL_UNREGISTER_ONCE
    unset EXPECTED_EVENTS_ENABLED EXPECTED_EVENTS_ACTIVE EXPECTED_EVENTS_SERVICE_ACTIVE
    unset EXPECTED_PODMAN_ENABLED EXPECTED_PODMAN_ACTIVE EXPECTED_PODMAN_SERVICE_ACTIVE
done

prepare_case draining
touch "$TEST_ROOT/busy-connection"
(
    for attempt in {1..200}; do
        if [[ -e "$TEST_ROOT/busy-connection-observed" ]]; then
            sleep 0.25
            rm -f -- "$TEST_ROOT/busy-connection"
            exit 0
        fi
        sleep 0.05
    done
    exit 1
) &
busy_cleanup_pid=$!
run_upgrade_expect_success
wait "$busy_cleanup_pid" || { printf 'the drain test did not expose an in-flight connection before its timeout.\n' >&2; exit 1; }
[[ -e "$TEST_ROOT/busy-connection-observed" ]] \
    || { printf 'the drain test never exposed an in-flight connection to the upgrader.\n' >&2; exit 1; }
[[ "$(cat "$TEST_SYSTEMCTL_STATE.active")" == active ]] \
    || { printf 'the broker did not return to its active state after draining.\n' >&2; exit 1; }
cleanup_test_root
trap - EXIT

fi

if upgrade_group rollback; then
prepare_case plugin-rollback
export TEST_FAIL_CURRENT_PLUGIN_ONCE=1
if bash "$test_root/upgrade-test.sh"; then
    printf 'expected an injected cPanel registration failure.\n' >&2
    exit 1
fi
assert_legacy_restored
cleanup_test_root
trap - EXIT
unset TEST_FAIL_CURRENT_PLUGIN_ONCE

prepare_case start-rollback
export TEST_FAIL_START_ONCE=1
if bash "$test_root/upgrade-test.sh"; then
    printf 'expected an injected broker-start failure.\n' >&2
    exit 1
fi
assert_legacy_restored
cleanup_test_root
trap - EXIT
unset TEST_FAIL_START_ONCE

prepare_case reload-rollback
export TEST_FAIL_RELOAD_ONCE=1
if bash "$test_root/upgrade-test.sh"; then
    printf 'expected an injected systemd reload failure.\n' >&2
    exit 1
fi
assert_legacy_restored
cleanup_test_root
trap - EXIT
unset TEST_FAIL_RELOAD_ONCE

for state in 'disabled active' 'enabled inactive' 'disabled inactive'; do
    read -r initial_enabled initial_active <<<"$state"
    prepare_case "state-${initial_enabled}-${initial_active}" "$initial_enabled" "$initial_active"
    run_upgrade_expect_success
    [[ "$(cat "$TEST_SYSTEMCTL_STATE.enabled")" == "$initial_enabled" \
        && "$(cat "$TEST_SYSTEMCTL_STATE.active")" == "$initial_active" ]] \
        || { printf 'upgrade changed broker state (%s, %s).\n' "$initial_enabled" "$initial_active" >&2; exit 1; }
    if [[ "$initial_active" == active ]]; then [[ -S "$TEST_SOCKET" ]] || exit 1; else [[ ! -e "$TEST_SOCKET" ]] || exit 1; fi
    cleanup_test_root
    trap - EXIT
done

prepare_case file-rollback
EXPECTED_ENABLED=enabled
EXPECTED_ACTIVE=active
export EXPECTED_ENABLED EXPECTED_ACTIVE
export TEST_FAIL_FILE_INSTALL_ONCE=1
if bash "$test_root/upgrade-test.sh"; then
    printf 'expected an injected package-file install failure.\n' >&2
    exit 1
fi
assert_legacy_restored
cleanup_test_root
trap - EXIT
unset TEST_FAIL_FILE_INSTALL_ONCE

prepare_case disabled-active-rollback disabled active
EXPECTED_ENABLED=disabled
EXPECTED_ACTIVE=active
export EXPECTED_ENABLED EXPECTED_ACTIVE
export TEST_FAIL_START_ONCE=1
if bash "$test_root/upgrade-test.sh"; then
    printf 'expected the disabled-active rollback case to fail at broker start.\n' >&2
    exit 1
fi
assert_legacy_restored
cleanup_test_root
trap - EXIT
unset TEST_FAIL_START_ONCE

prepare_case enabled-inactive-rollback enabled inactive
EXPECTED_ENABLED=enabled
EXPECTED_ACTIVE=inactive
export EXPECTED_ENABLED EXPECTED_ACTIVE
export TEST_FAIL_CURRENT_PLUGIN_ONCE=1
if bash "$test_root/upgrade-test.sh"; then
    printf 'expected the enabled-inactive rollback case to fail during cPanel registration.\n' >&2
    exit 1
fi
assert_legacy_restored
cleanup_test_root
trap - EXIT
unset TEST_FAIL_CURRENT_PLUGIN_ONCE

prepare_case rollback-restoration-failure
EXPECTED_ENABLED=enabled
EXPECTED_ACTIVE=active
export EXPECTED_ENABLED EXPECTED_ACTIVE
export TEST_FAIL_FILE_INSTALL_ONCE=1
export TEST_FAIL_RESTORE_ONCE=1
if bash "$test_root/upgrade-test.sh"; then
    printf 'expected the injected rollback-restoration failure.\n' >&2
    exit 1
fi
[[ -e "$TEST_ROOT/restore-failure-used" && "$(cat "$TEST_SYSTEMCTL_STATE.active")" == inactive \
    && "$(cat "$TEST_CPANEL_MARKER")" == legacy && ! -S "$TEST_SOCKET" ]] \
    || { printf 'rollback-restoration failure did not leave the broker stopped.\n' >&2; exit 1; }
recovery_backup="$(find "$ORM_UPDATE_STATE_ROOT" -mindepth 1 -maxdepth 1 -type d -name 'legacy-upgrade.*' -print -quit)"
[[ -n "$recovery_backup" && -f "$recovery_backup/journal" \
    && -f "$recovery_backup/backup/broker_server" ]] \
    || { printf 'incomplete rollback did not retain its recovery files.\n' >&2; exit 1; }
if grep -Fxq 'start' "$TEST_LOG"; then
    printf 'broker restarted despite an incomplete rollback.\n' >&2
    exit 1
fi
cleanup_test_root
trap - EXIT
unset TEST_FAIL_FILE_INSTALL_ONCE TEST_FAIL_RESTORE_ONCE

fi

if upgrade_group recovery; then
printf 'Testing crash recovery after cPanel candidate registration.\n'
prepare_case crash-after-cpanel-candidate
EXPECTED_ENABLED=enabled
EXPECTED_ACTIVE=active
export EXPECTED_ENABLED EXPECTED_ACTIVE
export ORM_TEST_UPGRADE_INTERRUPT_PHASE=cpanel_candidate_installed
export ORM_TEST_UPGRADE_INTERRUPT_TARGET_ROOT="$test_root"
if bash "$test_root/upgrade-test.sh"; then
    printf 'expected the simulated hard interruption after cPanel registration.\n' >&2
    exit 1
fi
unset ORM_TEST_UPGRADE_INTERRUPT_PHASE ORM_TEST_UPGRADE_INTERRUPT_TARGET_ROOT
recovery_id="$(find "$ORM_UPDATE_STATE_ROOT" -mindepth 1 -maxdepth 1 -type d -name 'legacy-upgrade.*' -printf '%f\n' -quit)"
[[ -n "$recovery_id" ]] || { printf 'crash did not retain a recovery transaction.\n' >&2; exit 1; }
dynamicui_link="$ORM_CPANEL_ROOT/base/frontend/jupiter/dynamicui/dynamicui_open_redis_manager.conf"
dynamicui_good="$test_root/dynamicui-registration-known-good"
cp -- "$dynamicui_link" "$dynamicui_good"
printf 'unknown registration\n' >"$dynamicui_link"
: >"$TEST_LOG"
if python3 "$repo_root/packaging/recover-legacy-upgrade.py" --preview "$recovery_id" --test-root "$test_root"; then
    printf 'recovery preview accepted an unknown Jupiter registration.\n' >&2
    exit 1
fi
[[ "$(cat "$dynamicui_link")" == 'unknown registration' && ! -s "$TEST_LOG" ]] \
    || { printf 'unknown Jupiter registration was changed or caused a recovery mutation.\n' >&2; exit 1; }
cp -- "$dynamicui_good" "$dynamicui_link"
printf ',url=>orm/unexpected.live.php' >>"$dynamicui_link"
if python3 "$repo_root/packaging/recover-legacy-upgrade.py" --preview "$recovery_id" --test-root "$test_root"; then
    printf 'recovery preview accepted a duplicate/conflicting Jupiter launcher directive.\n' >&2
    exit 1
fi
cp -- "$dynamicui_good" "$dynamicui_link"
recovery_before="$(upgrade_state_snapshot)"
python3 "$repo_root/packaging/recover-legacy-upgrade.py" --preview "$recovery_id" --test-root "$test_root"
recovery_after="$(upgrade_state_snapshot)"
[[ "$recovery_before" == "$recovery_after" ]] \
    || { printf 'recovery preview changed files or runtime state.\n' >&2; exit 1; }
export ORM_TEST_UPGRADE_RETIRE_INTERRUPT_AFTER_RENAME=1
if python3 "$repo_root/packaging/recover-legacy-upgrade.py" --confirm "$recovery_id" --test-root "$test_root"; then
    printf 'expected recovery interruption after atomic transaction retirement.\n' >&2
    exit 1
fi
unset ORM_TEST_UPGRADE_RETIRE_INTERRUPT_AFTER_RENAME
assert_legacy_restored
[[ ! -e "$ORM_UPDATE_STATE_ROOT/$recovery_id" ]] \
    || { printf 'confirmed recovery left its retained transaction behind.\n' >&2; exit 1; }
[[ -n "$(find "$ORM_UPDATE_STATE_ROOT" -mindepth 1 -maxdepth 1 -type d \
    -name '.cleanup-legacy-upgrade.*' -print -quit)" ]] \
    || { printf 'recovery interruption did not leave its non-blocking cleanup tombstone.\n' >&2; exit 1; }
recovery_tombstone="$(find "$ORM_UPDATE_STATE_ROOT" -mindepth 1 -maxdepth 1 -type d \
    -name '.cleanup-legacy-upgrade.*' -print -quit)"
orm_no_retained_update_transaction "$TEST_ROOT" \
    || { printf 'a hidden recovery cleanup tombstone blocked later package operations.\n' >&2; exit 1; }
python3 "$repo_root/packaging/recover-legacy-upgrade.py" --cleanup-tombstones --test-root "$test_root"
[[ ! -e "$recovery_tombstone" ]] \
    || { printf 'the recovery utility did not remove a verified retired cleanup tombstone.\n' >&2; exit 1; }
! grep -Eq '^(register_appconfig|unregister_appconfig|restartsrv_cpsrvd) ' "$TEST_LOG" \
    || { printf 'unchanged AppConfig recovery ran registration utilities or restarted cpsrvd.\n' >&2; exit 1; }
cleanup_test_root
trap - EXIT

fi

if upgrade_group appconfig; then
for recovery_interrupt in after-unregister after-register after-restart; do
    printf 'Testing AppConfig recovery interruption: %s.\n' "$recovery_interrupt"
    prepare_case "crash-appconfig-$recovery_interrupt"
    make_appconfig_candidate_distinct
    EXPECTED_ENABLED=enabled
    EXPECTED_ACTIVE=active
    export EXPECTED_ENABLED EXPECTED_ACTIVE
    export ORM_TEST_UPGRADE_INTERRUPT_PHASE=cpanel_candidate_installed
    export ORM_TEST_UPGRADE_INTERRUPT_TARGET_ROOT="$test_root"
    if bash "$test_root/upgrade-test.sh"; then
        printf 'expected the simulated hard interruption after cPanel registration.\n' >&2
        exit 1
    fi
    restore_appconfig_candidate
    unset ORM_TEST_UPGRADE_INTERRUPT_PHASE ORM_TEST_UPGRADE_INTERRUPT_TARGET_ROOT
    recovery_id="$(find "$ORM_UPDATE_STATE_ROOT" -mindepth 1 -maxdepth 1 -type d -name 'legacy-upgrade.*' -printf '%f\n' -quit)"
    [[ -n "$recovery_id" ]] || { printf 'crash did not retain an AppConfig recovery transaction.\n' >&2; exit 1; }
    prepare_candidate_appconfig_state "$recovery_id"
    case "$recovery_interrupt" in
        after-unregister) export TEST_RECOVERY_INTERRUPT_AFTER_UNREGISTER=1 ;;
        after-register) export TEST_RECOVERY_INTERRUPT_AFTER_REGISTER=1 ;;
        after-restart) export TEST_RECOVERY_INTERRUPT_AFTER_RESTART=1 ;;
    esac
    if python3 "$repo_root/packaging/recover-legacy-upgrade.py" --confirm "$recovery_id" --test-root "$test_root"; then
        printf 'expected the injected recovery interruption at %s.\n' "$recovery_interrupt" >&2
        exit 1
    fi
    unset TEST_RECOVERY_INTERRUPT_AFTER_UNREGISTER TEST_RECOVERY_INTERRUPT_AFTER_REGISTER TEST_RECOVERY_INTERRUPT_AFTER_RESTART
    python3 "$repo_root/packaging/recover-legacy-upgrade.py" --preview "$recovery_id" --test-root "$test_root"
    python3 "$repo_root/packaging/recover-legacy-upgrade.py" --confirm "$recovery_id" --test-root "$test_root"
    assert_legacy_restored 0 1
    [[ ! -e "$ORM_UPDATE_STATE_ROOT/$recovery_id" ]] \
        || { printf 'AppConfig recovery left its retained transaction behind.\n' >&2; exit 1; }
    cleanup_test_root
    trap - EXIT
done

for recovery_failure in unregister register restart; do
    printf 'Testing retry after AppConfig utility failure: %s.\n' "$recovery_failure"
    prepare_case "crash-appconfig-failure-$recovery_failure"
    make_appconfig_candidate_distinct
    EXPECTED_ENABLED=enabled
    EXPECTED_ACTIVE=active
    export EXPECTED_ENABLED EXPECTED_ACTIVE
    export ORM_TEST_UPGRADE_INTERRUPT_PHASE=cpanel_candidate_installed
    export ORM_TEST_UPGRADE_INTERRUPT_TARGET_ROOT="$test_root"
    if bash "$test_root/upgrade-test.sh"; then
        printf 'expected the simulated hard interruption before AppConfig recovery.\n' >&2
        exit 1
    fi
    restore_appconfig_candidate
    unset ORM_TEST_UPGRADE_INTERRUPT_PHASE ORM_TEST_UPGRADE_INTERRUPT_TARGET_ROOT
    recovery_id="$(find "$ORM_UPDATE_STATE_ROOT" -mindepth 1 -maxdepth 1 -type d -name 'legacy-upgrade.*' -printf '%f\n' -quit)"
    [[ -n "$recovery_id" ]] || { printf 'crash did not retain an AppConfig utility-failure transaction.\n' >&2; exit 1; }
    prepare_candidate_appconfig_state "$recovery_id"
    case "$recovery_failure" in
        unregister) export TEST_FAIL_UNREGISTER_ONCE=1 ;;
        register) export TEST_FAIL_REGISTER_ONCE=1 ;;
        restart) export TEST_FAIL_RESTART_ONCE=1 ;;
    esac
    : >"$TEST_LOG"
    if python3 "$repo_root/packaging/recover-legacy-upgrade.py" --confirm "$recovery_id" --test-root "$test_root"; then
        printf 'expected injected AppConfig utility failure: %s.\n' "$recovery_failure" >&2
        exit 1
    fi
    unset TEST_FAIL_UNREGISTER_ONCE TEST_FAIL_REGISTER_ONCE TEST_FAIL_RESTART_ONCE
    [[ -f "$ORM_UPDATE_STATE_ROOT/$recovery_id/journal" \
        && "$(cat "$TEST_SYSTEMCTL_STATE.active")" == inactive ]] \
        || { printf 'failed AppConfig utility did not retain recovery state with the broker stopped.\n' >&2; exit 1; }
    if grep -Fxq 'start' "$TEST_LOG"; then
        printf 'broker started despite an AppConfig utility failure.\n' >&2
        exit 1
    fi
    python3 "$repo_root/packaging/recover-legacy-upgrade.py" --preview "$recovery_id" --test-root "$test_root"
    python3 "$repo_root/packaging/recover-legacy-upgrade.py" --confirm "$recovery_id" --test-root "$test_root"
    assert_legacy_restored 0 1
    [[ ! -e "$ORM_UPDATE_STATE_ROOT/$recovery_id" ]] \
        || { printf 'successful AppConfig utility retry left its transaction behind.\n' >&2; exit 1; }
    cleanup_test_root
    trap - EXIT
done

printf 'Testing cPanel registration postcondition failure remains recoverable.\n'
prepare_case crash-cpanel-postcondition
EXPECTED_ENABLED=enabled
EXPECTED_ACTIVE=active
export EXPECTED_ENABLED EXPECTED_ACTIVE
export ORM_TEST_UPGRADE_INTERRUPT_PHASE=cpanel_candidate_installed
export ORM_TEST_UPGRADE_INTERRUPT_TARGET_ROOT="$test_root"
if bash "$test_root/upgrade-test.sh"; then
    printf 'expected the simulated hard interruption before recovery.\n' >&2
    exit 1
fi
unset ORM_TEST_UPGRADE_INTERRUPT_PHASE ORM_TEST_UPGRADE_INTERRUPT_TARGET_ROOT
recovery_id="$(find "$ORM_UPDATE_STATE_ROOT" -mindepth 1 -maxdepth 1 -type d -name 'legacy-upgrade.*' -printf '%f\n' -quit)"
export TEST_INSTALL_PLUGIN_CORRUPT_DYNAMICUI=1
if python3 "$repo_root/packaging/recover-legacy-upgrade.py" --confirm "$recovery_id" --test-root "$test_root"; then
    printf 'recovery accepted a broken Jupiter registration after install_plugin.\n' >&2
    exit 1
fi
unset TEST_INSTALL_PLUGIN_CORRUPT_DYNAMICUI
[[ -f "$ORM_UPDATE_STATE_ROOT/$recovery_id/journal" && "$(cat "$TEST_SYSTEMCTL_STATE.active")" == inactive ]] \
    || { printf 'failed Jupiter postcondition did not retain recovery material with the broker stopped.\n' >&2; exit 1; }
if python3 "$repo_root/packaging/recover-legacy-upgrade.py" --preview "$recovery_id" --test-root "$test_root" >/dev/null 2>&1; then
    printf 'recovery preview accepted the deliberately corrupted Jupiter registration.\n' >&2
    exit 1
fi
printf '%s\n' "description=>\$LANG{'Open Redis Manager'},feature=>open_redis_manager,file=>open_redis_manager,group=>orm_cache_control,height=>48,imgtype=>icon,itemdesc=>\$LANG{'Open Redis Manager'},itemorder=>1,subtype=>img,type=>image,url=>orm/index.live.php,width=>48" >"$ORM_CPANEL_ROOT/base/frontend/jupiter/dynamicui/dynamicui_open_redis_manager.conf"
chmod 0644 "$ORM_CPANEL_ROOT/base/frontend/jupiter/dynamicui/dynamicui_open_redis_manager.conf"
python3 "$repo_root/packaging/recover-legacy-upgrade.py" --preview "$recovery_id" --test-root "$test_root" >/dev/null
python3 "$repo_root/packaging/recover-legacy-upgrade.py" --confirm "$recovery_id" --test-root "$test_root"
assert_legacy_restored
cleanup_test_root
trap - EXIT

fi

if upgrade_group drift; then
printf 'Testing exact runtime-enabled timer recovery.\n'
prepare_case crash-runtime-enabled
EXPECTED_ENABLED=enabled
EXPECTED_ACTIVE=active
export EXPECTED_ENABLED EXPECTED_ACTIVE
printf 'enabled-runtime\n' >"$TEST_SYSTEMCTL_STATE.events-enabled"
printf 'enabled-runtime\n' >"$TEST_SYSTEMCTL_STATE.podman-enabled"
export ORM_TEST_UPGRADE_INTERRUPT_PHASE=cpanel_candidate_installed
export ORM_TEST_UPGRADE_INTERRUPT_TARGET_ROOT="$test_root"
if bash "$test_root/upgrade-test.sh"; then
    printf 'expected the simulated hard interruption before recovery.\n' >&2
    exit 1
fi
unset ORM_TEST_UPGRADE_INTERRUPT_PHASE ORM_TEST_UPGRADE_INTERRUPT_TARGET_ROOT
recovery_id="$(find "$ORM_UPDATE_STATE_ROOT" -mindepth 1 -maxdepth 1 -type d -name 'legacy-upgrade.*' -printf '%f\n' -quit)"
printf 'enabled\n' >"$TEST_SYSTEMCTL_STATE.events-enabled"
printf 'enabled\n' >"$TEST_SYSTEMCTL_STATE.podman-enabled"
python3 "$repo_root/packaging/recover-legacy-upgrade.py" --confirm "$recovery_id" --test-root "$test_root"
[[ "$(cat "$TEST_SYSTEMCTL_STATE.events-enabled")" == enabled-runtime \
    && "$(cat "$TEST_SYSTEMCTL_STATE.podman-enabled")" == enabled-runtime ]] \
    || { printf 'recovery did not restore enabled-runtime timer states exactly.\n' >&2; exit 1; }
cleanup_test_root
trap - EXIT

prepare_case tampered
EXPECTED_ENABLED=enabled
EXPECTED_ACTIVE=active
export EXPECTED_ENABLED EXPECTED_ACTIVE
printf 'tampered\n' >>"$ORM_3RDPARTY/bin/orm-broker.pl"
if bash "$test_root/upgrade-test.sh"; then
    printf 'expected a tampered legacy file to be rejected.\n' >&2
    exit 1
fi
[[ "$(cat "$TEST_SYSTEMCTL_STATE.active")" == active && -S "$TEST_SOCKET" \
    && -e "$TEST_CPANEL_MARKER" && ! -s "$TEST_LOG" && ! -e "$ORM_INSTALL_MANIFEST" ]] \
    || { printf 'tampered installation was mutated before rejection.\n' >&2; exit 1; }
cleanup_test_root
trap - EXIT

prepare_case unmanifested
EXPECTED_ENABLED=enabled
EXPECTED_ACTIVE=active
export EXPECTED_ENABLED EXPECTED_ACTIVE
printf 'unowned\n' >"$ORM_3RDPARTY/unexpected-file"
expect_preflight_refusal
cleanup_test_root
trap - EXIT

prepare_case existing-instance-root
EXPECTED_ENABLED=enabled
EXPECTED_ACTIVE=active
export EXPECTED_ENABLED EXPECTED_ACTIVE
mkdir -m 0711 "$ORM_INSTANCE_ROOT"
expect_preflight_refusal
cleanup_test_root
trap - EXIT

prepare_case unsafe-symlink
EXPECTED_ENABLED=enabled
EXPECTED_ACTIVE=active
export EXPECTED_ENABLED EXPECTED_ACTIVE
rm -f -- "$ORM_3RDPARTY/bin/orm-broker.pl"
ln -s "$fixture_root/broker_bin" "$ORM_3RDPARTY/bin/orm-broker.pl"
if bash "$test_root/upgrade-test.sh"; then
    printf 'expected a symlinked legacy file to be rejected.\n' >&2
    exit 1
fi
[[ -L "$ORM_3RDPARTY/bin/orm-broker.pl" && -S "$TEST_SOCKET" && -e "$TEST_CPANEL_MARKER" && ! -s "$TEST_LOG" ]] \
    || { printf 'symlinked installation was mutated before rejection.\n' >&2; exit 1; }
cleanup_test_root
trap - EXIT

prepare_case current-replay-drift enabled active
run_upgrade_expect_success
printf 'tampered current package file\n' >>"$ORM_3RDPARTY/bin/orm-broker.pl"
before="$(upgrade_state_snapshot)"
if output="$(bash "$test_root/upgrade-test.sh" 2>&1)"; then
    printf 'a repeated upgrade accepted a modified current package.\n' >&2
    exit 1
fi
after="$(upgrade_state_snapshot)"
[[ "$before" == "$after" ]] \
    || { printf 'a refused repeated upgrade changed the modified installation state outside the lifecycle lock.\n' >&2; exit 1; }
cleanup_test_root
trap - EXIT

for drift in extra-thirdparty-file extra-thirdparty-directory extra-cpanel-file unsafe-thirdparty-parent; do
    prepare_case "current-replay-$drift" enabled active
    run_upgrade_expect_success
    case "$drift" in
        extra-thirdparty-file) printf 'unmanaged\n' >"$ORM_3RDPARTY/unexpected-file" ;;
        extra-thirdparty-directory) mkdir -p -- "$ORM_3RDPARTY/unexpected/empty" ;;
        extra-cpanel-file) printf 'unmanaged\n' >"$ORM_CPanel_LIVE/unexpected.php" ;;
        unsafe-thirdparty-parent) chmod 0777 -- "$ORM_3RDPARTY/bin" ;;
    esac
    before="$(upgrade_state_snapshot)"
    if output="$(bash "$test_root/upgrade-test.sh" 2>&1)"; then
        printf 'a repeated upgrade accepted current-install directory drift (%s).\n' "$drift" >&2
        exit 1
    fi
    after="$(upgrade_state_snapshot)"
    [[ "$before" == "$after" ]] \
        || { printf 'a refused repeated upgrade changed the drifted installation state (%s).\n' "$drift" >&2; exit 1; }
    cleanup_test_root
    trap - EXIT
done

prepare_case registration-error
EXPECTED_ENABLED=enabled
EXPECTED_ACTIVE=active
export EXPECTED_ENABLED EXPECTED_ACTIVE
export TEST_FAIL_REGISTRATION_CHECK=1
expect_preflight_refusal
cleanup_test_root
trap - EXIT
unset TEST_FAIL_REGISTRATION_CHECK

fi

if upgrade_group managed; then
prepare_case managed-success enabled active managed
run_upgrade_expect_success
orm_validate_install_manifest "$ORM_INSTALL_MANIFEST" \
    || { printf 'managed-v1 upgrade did not create a valid current manifest.\n' >&2; exit 1; }
[[ "$(cat "$TEST_CPANEL_MARKER")" == current && "$(cat "$TEST_APPCONFIG_STATE")" == 1 \
    && "$(stat -c '%i' "$ORM_APPCONFIG")" == "$TEST_APPCONFIG_INODE" \
    && "$(sha256sum "$ORM_APPCONFIG" | awk '{print $1}')" == "$(sha256sum "$TEST_MANAGED_FIXTURE_ROOT/files/whm_appconfig" | awk '{print $1}')" ]] \
    || { printf 'managed-v1 upgrade changed WHM or cPanel registration unexpectedly.\n' >&2; exit 1; }
[[ "$(cat "$TEST_SYSTEMCTL_STATE.enabled")" == enabled \
    && "$(cat "$TEST_SYSTEMCTL_STATE.active")" == active && -S "$TEST_SOCKET" ]] \
    || { printf 'managed-v1 upgrade failed to preserve enabled broker state.\n' >&2; exit 1; }
[[ "$(stat -c '%d:%i:%u:%a' "$ORM_INSTANCE_ROOT")" == "$TEST_INSTANCE_ROOT_ID" \
    && "$(stat -c '%d:%i:%u:%a' "$ORM_INSTANCE_DATA")" == "$TEST_INSTANCE_DATA_ID" \
    && "$(sha256sum "$ORM_INSTANCE_ROOT/accounts/test-account/metadata.json" | awk '{print $1}')" == "$TEST_INSTANCE_METADATA_SHA" \
    && "$(sha256sum "$ORM_INSTANCE_DATA/test-account/data/dump.rdb" | awk '{print $1}')" == "$TEST_INSTANCE_DATA_SHA" \
    && "$(sha256sum "$TEST_PODMAN_ROOT/container.json" | awk '{print $1}')" == "$TEST_PODMAN_SENTINEL_SHA" ]] \
    || { printf 'managed-v1 upgrade changed existing instance or cPanel Podman data.\n' >&2; exit 1; }
[[ -z "$(find "$TMPDIR" -mindepth 1 -print -quit)" ]] \
    || { printf 'managed-v1 upgrade left transaction temporary files behind.\n' >&2; exit 1; }
cleanup_test_root
trap - EXIT

prepare_case managed-inactive disabled inactive managed
run_upgrade_expect_success
[[ "$(cat "$TEST_SYSTEMCTL_STATE.enabled")" == disabled \
    && "$(cat "$TEST_SYSTEMCTL_STATE.active")" == inactive \
    && ! -e "$TEST_SOCKET" && ! -L "$TEST_SOCKET" \
    && "$(stat -c '%d:%i:%u:%a' "$ORM_INSTANCE_ROOT")" == "$TEST_INSTANCE_ROOT_ID" \
    && "$(stat -c '%d:%i:%u:%a' "$ORM_INSTANCE_DATA")" == "$TEST_INSTANCE_DATA_ID" \
    && "$(sha256sum "$TEST_PODMAN_ROOT/container.json" | awk '{print $1}')" == "$TEST_PODMAN_SENTINEL_SHA" ]] \
    || { printf 'managed-v1 upgrade changed inactive broker or existing data state.\n' >&2; exit 1; }
cleanup_test_root
trap - EXIT

fi

if upgrade_group managed-faults; then
for failure in plugin file reload start; do
    printf 'Testing managed-v1 rollback after %s failure.\n' "$failure"
    prepare_case "managed-rollback-$failure" enabled active managed
    case "$failure" in
        plugin) export TEST_FAIL_CURRENT_PLUGIN_ONCE=1 ;;
        file) export TEST_FAIL_FILE_INSTALL_ONCE=1 ;;
        reload) export TEST_FAIL_RELOAD_ONCE=1 ;;
        start) export TEST_FAIL_START_ONCE=1 ;;
    esac
    if bash "$test_root/upgrade-test.sh"; then
        printf 'expected managed-v1 injected upgrade failure at %s.\n' "$failure" >&2
        exit 1
    fi
    assert_managed_legacy_restored
    cleanup_test_root
    trap - EXIT
    unset TEST_FAIL_CURRENT_PLUGIN_ONCE TEST_FAIL_FILE_INSTALL_ONCE TEST_FAIL_RELOAD_ONCE TEST_FAIL_START_ONCE
done

printf 'Testing managed-v1 rollback after TERM during file installation.\n'
prepare_case managed-rollback-interrupted enabled active managed
export TEST_INTERRUPT_FILE_INSTALL_ONCE=1
if bash "$test_root/upgrade-test.sh"; then
    printf 'expected managed-v1 upgrade to stop after the injected TERM signal.\n' >&2
    exit 1
fi
[[ -e "$TEST_ROOT/file-interruption-used" ]] \
    || { printf 'the managed-v1 interruption signal was not injected.\n' >&2; exit 1; }
assert_managed_legacy_restored
cleanup_test_root
trap - EXIT
unset TEST_INTERRUPT_FILE_INSTALL_ONCE

for drift in manifest target extra-file empty-directory appconfig appconfig-mode cpanel-entry instance-mode instance-symlink; do
    prepare_case "managed-drift-$drift" disabled inactive managed
    case "$drift" in
        manifest) printf 'tampered\n' >>"$ORM_INSTALL_MANIFEST" ;;
        target) printf 'tampered\n' >>"$ORM_3RDPARTY/bin/orm-broker.pl" ;;
        extra-file) printf 'unowned\n' >"$ORM_3RDPARTY/unexpected-file" ;;
        empty-directory) mkdir -p -- "$ORM_3RDPARTY/unexpected/empty" ;;
        appconfig) printf 'tampered\n' >>"$ORM_APPCONFIG" ;;
        appconfig-mode) chmod 0644 -- "$ORM_APPCONFIG" ;;
        cpanel-entry) printf 'extra\n' >"$ORM_CPanel_LIVE/unexpected.php" ;;
        instance-mode) chmod 0700 -- "$ORM_INSTANCE_ROOT" ;;
        instance-symlink)
            mv -- "$ORM_INSTANCE_ROOT" "$TEST_ROOT/instance-root-saved"
            ln -s -- "$TEST_ROOT/instance-root-saved" "$ORM_INSTANCE_ROOT"
            ;;
    esac
    expect_managed_preflight_refusal
    cleanup_test_root
    trap - EXIT
done

fi

printf 'Packaging upgrade integrity, idempotent retry, and rollback tests passed.\n'
