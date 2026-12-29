#!/usr/bin/env bash
set -Eeuo pipefail

[[ "$(id -u)" -eq 0 ]] || { printf 'release apply tests must run as root.\n' >&2; exit 1; }
case "$#:${1:-}:${2:-}" in
    0::) scenario_group=all ;;
    2:--group:compatibility|2:--group:normal|2:--group:signals|2:--group:recovery|2:--group:appconfig)
        scenario_group="$2" ;;
    *) printf 'usage: %s [--group compatibility|normal|signals|recovery|appconfig]\n' "$0" >&2; exit 2 ;;
esac
repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$repo_root/packaging/lib.sh"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/orm-release-apply-test.XXXXXXXX")"
chmod 0700 "$test_root"
ORM_LIFECYCLE_LOCK="$test_root/run/lock/orm-lifecycle.lock"
export ORM_LIFECYCLE_LOCK
helper_root="$(mktemp -d "${HOME:-/root}/.orm-release-apply-helpers.XXXXXXXX")"
chmod 0700 "$helper_root"
checkpoint='test initialization'
apply_pid=''
isolated_group_uncertain=0
mark_checkpoint() {
    checkpoint="$1"
    printf 'release apply fixture [%s] checkpoint: %s\n' "$scenario_group" "$checkpoint" >&2
}
remove_owned_fixture() {
    local path="$1" parent="$2" prefix="$3" resolved_parent resolved_path leaf suffix mounts mount_target
    [[ -d "$path" && ! -L "$path" && "$(stat -c '%u:%a' -- "$path")" == 0:700 ]] || return 1
    resolved_parent="$(realpath -e -- "$parent")" || return 1
    resolved_path="$(realpath -e -- "$path")" || return 1
    leaf="${resolved_path##*/}"
    suffix="${leaf#"$prefix"}"
    [[ "${resolved_path%/*}" == "$resolved_parent" && "$leaf" == "$prefix"* \
        && "$suffix" =~ ^[[:alnum:]]{8}$ ]] || return 1
    mounts="$(findmnt -rn -o TARGET)" || return 1
    while IFS= read -r mount_target; do
        [[ "$mount_target" != "$resolved_path" && "$mount_target" != "$resolved_path/"* ]] || return 1
    done <<<"$mounts"
    rm -rf --one-file-system -- "$path"
}
group_has_live_processes() {
    local group="$1" stat_file stat_line stat_rest state parent group_id rest pid
    for stat_file in /proc/[0-9]*/stat; do
        [[ -r "$stat_file" ]] || continue
        IFS= read -r stat_line <"$stat_file" || continue
        stat_rest="${stat_line##*) }"
        read -r state parent group_id rest <<<"$stat_rest"
        pid="${stat_file%/stat}"
        pid="${pid##*/}"
        [[ "$group_id" != "$group" || "$pid" == "$$" || "$pid" == "$PPID" \
            || "$state" == Z || "$state" == X ]] || return 0
    done
    return 1
}
drain_isolated_apply() {
    local group="$apply_pid" attempt actual_group
    [[ -n "$group" ]] || return 0
    actual_group="$(ps -o pgid= -p "$group" | tr -d '[:space:]')"
    if [[ -n "$actual_group" && "$actual_group" != "$group" ]]; then return 1; fi
    if [[ -n "$actual_group" ]]; then kill -TERM -- "-$group" 2>/dev/null || true; fi
    for ((attempt = 0; attempt < 300; attempt += 1)); do
        group_has_live_processes "$group" || { wait "$group" 2>/dev/null || true; apply_pid=''; return 0; }
        sleep 0.1
    done
    kill -KILL -- "-$group" 2>/dev/null || true
    for ((attempt = 0; attempt < 50; attempt += 1)); do
        group_has_live_processes "$group" || { wait "$group" 2>/dev/null || true; apply_pid=''; return 0; }
        sleep 0.1
    done
    return 1
}
on_term() {
    printf 'release apply fixture [%s] terminated at checkpoint: %s\n' "$scenario_group" "$checkpoint" >&2
    exit 143
}
cleanup_test() {
    local status=$?
    local fixture_group attempt cleanup_ok=1
    trap - EXIT
    trap '' TERM
    if [[ "$status" -ne 0 ]]; then printf 'release apply fixture failed during: %s\n' "$checkpoint" >&2; fi
    if ! drain_isolated_apply; then
        printf 'retained release apply fixtures because the isolated updater did not drain.\n' >&2
        exit 1
    fi
    if [[ "$isolated_group_uncertain" -ne 0 ]]; then
        printf 'retained release apply fixtures because an isolated descendant was not reaped.\n' >&2
        exit 1
    fi
    fixture_group="$(ps -o pgid= -p "$$" | tr -d '[:space:]')"
    [[ "$fixture_group" =~ ^[1-9][0-9]*$ ]] || {
        printf 'retained release apply fixtures because the process group was not verified.\n' >&2
        exit 1
    }
    for ((attempt = 0; attempt < 600; attempt += 1)); do
        group_has_live_processes "$fixture_group" || break
        sleep 0.1
    done
    if group_has_live_processes "$fixture_group"; then
        printf 'retained release apply fixtures because update descendants did not drain.\n' >&2
        exit 1
    fi
    remove_owned_fixture "$test_root" "${TMPDIR:-/tmp}" orm-release-apply-test. \
        || { printf 'retained release apply fixture because its cleanup boundary was not verified.\n' >&2; cleanup_ok=0; }
    remove_owned_fixture "$helper_root" "${HOME:-/root}" .orm-release-apply-helpers. \
        || { printf 'retained release apply helper because its cleanup boundary was not verified.\n' >&2; cleanup_ok=0; }
    [[ "$cleanup_ok" -eq 1 ]] || exit 1
}
trap cleanup_test EXIT
trap on_term TERM
key_dir="$test_root/trusted-keys"
private_key="$test_root/private.pem"
metadata="$test_root/release.metadata"
signature="$test_root/release.sig"
release_version='0.2.0'
installed_version='0.1.0-dev'
artifact="$test_root/orm-${release_version}.tar.gz"
release_root="$test_root/orm-$release_version"
target_root="$test_root/targets"
manifest="$target_root/usr/local/cpanel/3rdparty/orm/install-manifest"

mkdir -m 0700 "$key_dir"
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out "$private_key" >/dev/null 2>&1
openssl pkey -in "$private_key" -pubout -out "$key_dir/test-release.pem"
chmod 0600 "$private_key"
chmod 0644 "$key_dir/test-release.pem"

mkdir -p "$release_root"
printf '%s\n' "$release_version" >"$release_root/VERSION"
while IFS= read -r relative; do
    [[ "$relative" == VERSION ]] && continue
    mkdir -p "$release_root/$(dirname -- "$relative")"
    cp -- "$repo_root/$relative" "$release_root/$relative"
    chmod 0644 "$release_root/$relative"
done <"$repo_root/packaging/release-required-files.txt"
while IFS= read -r directory; do chmod 0755 "$directory"; done < <(find "$release_root" -type d -print)
chmod 0644 "$release_root/VERSION"
tar -czf "$artifact" -C "$test_root" "orm-$release_version"
future_expiry="$(date -u -d '+30 days' '+%Y-%m-%dT%H:%M:%SZ')"
artifact_size="$(stat -c '%s' "$artifact")"
artifact_digest="$(sha256sum "$artifact" | awk '{print $1}')"
source_commit='0000000000000000000000000000000000000001'
{
    printf 'orm-release-metadata-v2\n'
    printf 'product|orm\nkey_id|test-release\nversion|%s\nchannel|stable\nsource_commit|%s\nstate_migrations|none\n' \
        "$release_version" "$source_commit"
    printf 'artifact|orm-%s.tar.gz\nartifact_size|%s\nartifact_sha256|%s\n' "$release_version" "$artifact_size" "$artifact_digest"
    printf 'min_from_version|%s\nmax_from_version|%s\n' "$installed_version" "$installed_version"
    printf 'created_at|%s\nexpires_at|%s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$future_expiry"
} >"$metadata"
chmod 0600 "$metadata"
openssl dgst -sha256 -sign "$private_key" -out "$signature" "$metadata"
chmod 0600 "$signature"

fixture_target_is_confined() {
    local root="$1" target="$2" resolved_root resolved_target
    [[ "$target" == /* && "$target" != *//* && "$target" != */../* \
        && "$target" != */.. && "$target" != */./* && "$target" != */. ]] || return 1
    resolved_root="$(realpath -m -- "$root")" || return 1
    resolved_target="$(realpath -m -- "$root$target")" || return 1
    [[ "$resolved_target" == "$resolved_root/"* ]]
}

fixture_source_is_confined() {
    local source="$1" resolved_release resolved_source
    [[ -n "$source" && "$source" != /* ]] || return 1
    resolved_release="$(realpath -e -- "$release_root")" || return 1
    resolved_source="$(realpath -e -- "$release_root/$source")" || return 1
    [[ "$resolved_source" == "$resolved_release/"* ]]
}

fixture_install_map_is_confined() {
    local root="$1" key source target mode count=0
    while IFS='|' read -r key source target mode; do
        [[ "$key" =~ ^[a-z_]+$ && "$mode" =~ ^(600|644|755)$ \
            && "$source" != /* ]] || return 1
        fixture_target_is_confined "$root" "$target" || return 1
        fixture_source_is_confined "$source" || return 1
        ((count += 1))
    done <"$repo_root/packaging/release-install-map.txt"
    ((count > 0))
}

if fixture_target_is_confined "$target_root" '/../../orm-escape' \
    || fixture_target_is_confined "$target_root" 'relative/path' \
    || fixture_target_is_confined "$target_root" '/other/../orm-escape'; then
    printf 'release apply fixture accepted an out-of-root map path.\n' >&2
    exit 1
fi

prepare_installation() {
    local root="$1" target_manifest="$2" omit_manifest_key="${3:-}" key source target mode installed_file digest
    [[ -d "$test_root" && ! -L "$test_root" \
        && "$(stat -c '%u:%a' -- "$test_root")" == 0:700 \
        && ! -L "$root" \
        && "$(realpath -m -- "$root")" == "$(realpath -e -- "$test_root")/targets" \
        && "$target_manifest" == "$root/usr/local/cpanel/3rdparty/orm/install-manifest" ]] || {
        printf 'release apply fixture target is outside its verified disposable root.\n' >&2
        exit 1
    }
    fixture_install_map_is_confined "$root" || {
        printf 'release apply fixture map escapes its disposable root.\n' >&2
        exit 1
    }
    rm -rf -- "$root"
    mkdir -m 0700 "$root"
    mkdir -p "$(dirname -- "$target_manifest")"
    printf 'orm-install-manifest-v3\nversion|%s\n' "$installed_version" >"$target_manifest"
    while IFS='|' read -r key source target mode; do
        fixture_target_is_confined "$root" "$target" \
            && fixture_source_is_confined "$source" || {
            printf 'release apply fixture map changed outside its disposable roots.\n' >&2
            exit 1
        }
        installed_file="$root$target"
        mkdir -p "$(dirname -- "$installed_file")"
        case "$key" in
            cpanel_entry|whm_cgi) printf 'old %s revision\n' "$key" >"$installed_file" ;;
            release_version) printf '%s\n' "$installed_version" >"$installed_file" ;;
            whm_appconfig)
                cat -- "$release_root/$source" >"$installed_file"
                printf '\nname=open_redis_manager\n' >>"$installed_file"
                ;;
            *) cp -- "$release_root/$source" "$installed_file" ;;
        esac
        chmod "$mode" "$installed_file"
        digest="$(sha256sum -- "$installed_file" | awk '{print $1}')"
        [[ "$key" == "$omit_manifest_key" ]] || printf '%s|%s|%s|%s\n' "$key" "$mode" "$digest" "$target" >>"$target_manifest"
    done <"$repo_root/packaging/release-install-map.txt"
    chmod 0600 "$target_manifest"
    mkdir -p "$root/etc/orm-instances" "$root/var/lib/orm-instances/ormfixture" "$root/var/cpanel/orm"
    printf 'account-state-fixture\n' >"$root/etc/orm-instances/ormfixture.json"
    printf 'redis-rdb-fixture\n' >"$root/var/lib/orm-instances/ormfixture/dump.rdb"
    printf 'podman\n' >"$root/var/cpanel/orm/provider-backend-policy"
    setup_appconfig_mocks "$root"
}

setup_appconfig_mocks() {
    local root="$1" mock_dir="$1/.orm-test"
    mkdir -p -m 0700 "$mock_dir"
    : >"$mock_dir/registered"
    chmod 0600 "$mock_dir/registered"
    cat >"$mock_dir/is_registered_appconfig" <<'SH'
#!/usr/bin/env bash
mock_dir="${ORM_TEST_TARGET_ROOT:?}/.orm-test"
if [[ -e "$mock_dir/registration-indeterminate-once" ]]; then
    rm -f -- "$mock_dir/registration-indeterminate-once"
    printf 'unknown\n'
elif [[ ! -f "$mock_dir/registered" && -e "$mock_dir/registration-indeterminate-after-unregister-once" ]]; then
    rm -f -- "$mock_dir/registration-indeterminate-after-unregister-once"
    printf 'unknown\n'
elif [[ -f "$mock_dir/registered" ]]; then
    if [[ -e "$mock_dir/mutate-after-registration-once" ]]; then
        rm -f -- "$mock_dir/mutate-after-registration-once"
        printf '1\n'
        printf 'concurrent_target_change=1\n' >>"$ORM_TEST_TARGET_ROOT/var/cpanel/apps/open_redis_manager.conf"
    else
        printf '1\n'
    fi
else printf '0\n'; fi
SH
    cat >"$mock_dir/unregister_appconfig" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
mock_dir="${ORM_TEST_TARGET_ROOT:?}/.orm-test"
target="$ORM_TEST_TARGET_ROOT/var/cpanel/apps/open_redis_manager.conf"
if [[ -e "$mock_dir/fail-unregister-once" ]]; then rm -f "$mock_dir/fail-unregister-once"; exit 71; fi
[[ -f "$mock_dir/registered" && -f "$target" && ! -L "$target" ]]
rm -f -- "$target" "$mock_dir/registered"
if [[ -e "$mock_dir/fail-unregister-after-once" ]]; then rm -f "$mock_dir/fail-unregister-after-once"; exit 71; fi
if [[ -e "$mock_dir/kill-after-unregister-once" ]]; then
    rm -f -- "$mock_dir/kill-after-unregister-once"
    kill -KILL "$PPID"
    exit 99
fi
SH
    cat >"$mock_dir/register_appconfig" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
mock_dir="${ORM_TEST_TARGET_ROOT:?}/.orm-test"
target="$ORM_TEST_TARGET_ROOT/var/cpanel/apps/open_redis_manager.conf"
source="${1:?}"
if [[ -e "$mock_dir/fail-register-once" ]]; then rm -f "$mock_dir/fail-register-once"; exit 72; fi
[[ "$(basename -- "$source")" == open_redis_manager.conf \
    && -f "$source" && ! -L "$source" && ! -e "$target" && ! -L "$target" ]]
cat -- "$source" >"$target"
printf '\nname=open_redis_manager\n' >>"$target"
chown root:root "$target"
chmod 0600 "$target"
: >"$mock_dir/registered"
chmod 0600 "$mock_dir/registered"
if [[ -e "$mock_dir/fail-register-after-once" ]]; then rm -f "$mock_dir/fail-register-after-once"; exit 72; fi
if [[ -e "$mock_dir/kill-after-register-once" ]]; then
    rm -f -- "$mock_dir/kill-after-register-once"
    kill -KILL "$PPID"
    exit 99
fi
SH
    cat >"$mock_dir/restartsrv_cpsrvd" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
mock_dir="${ORM_TEST_TARGET_ROOT:?}/.orm-test"
if [[ -e "$mock_dir/fail-restart-once" ]]; then rm -f "$mock_dir/fail-restart-once"; exit 73; fi
[[ "${1:-}" == --restart && -f "$mock_dir/registered" \
    && -f "$ORM_TEST_TARGET_ROOT/var/cpanel/apps/open_redis_manager.conf" ]]
if [[ -n "${ORM_TEST_REQUIRE_SECOND_RESTART_RESTORED_TARGET:-}" ]]; then
    restart_count=0
    [[ ! -f "$mock_dir/restart-count" ]] || restart_count="$(cat "$mock_dir/restart-count")"
    ((restart_count += 1))
    printf '%s\n' "$restart_count" >"$mock_dir/restart-count"
    if [[ "$restart_count" == 2 ]]; then
        [[ -f "$ORM_TEST_REQUIRE_SECOND_RESTART_RESTORED_TARGET" \
            && "$(cat "$ORM_TEST_REQUIRE_SECOND_RESTART_RESTORED_TARGET")" == \
                "${ORM_TEST_REQUIRE_SECOND_RESTART_RESTORED_CONTENT:-}" ]]
    fi
fi
if [[ -n "${ORM_TEST_REQUIRE_RESTORED_TARGET:-}" ]]; then
    [[ -f "$ORM_TEST_REQUIRE_RESTORED_TARGET" \
        && "$(cat "$ORM_TEST_REQUIRE_RESTORED_TARGET")" == \
            "${ORM_TEST_REQUIRE_RESTORED_CONTENT:-}" ]]
fi
if [[ -e "$mock_dir/fail-restart-after-once" ]]; then rm -f "$mock_dir/fail-restart-after-once"; exit 73; fi
SH
    chmod 0755 "$mock_dir/is_registered_appconfig" "$mock_dir/unregister_appconfig" \
        "$mock_dir/register_appconfig" "$mock_dir/restartsrv_cpsrvd"
}

setup_hook_registration_mock() {
    local root="$1" mock_dir="$1/.orm-test" hook_cli="$1/usr/local/cpanel/bin/manage_hooks"
    mkdir -p -- "$(dirname -- "$hook_cli")"
    printf '%s|Accounts::Create|post|0\n' \
        "$root/usr/local/cpanel/3rdparty/bin/orm-account-create-hook.php" >"$mock_dir/hooks"
    cat >"$root/usr/local/cpanel/bin/is_registered_with_appconfig" <<'SH'
#!/usr/bin/env bash
set -Eeuo pipefail
exec "$BASH" "${ORM_TEST_TARGET_ROOT:?}/.orm-test/is_registered_appconfig" "$@"
SH
    cat >"$mock_dir/deny-systemctl" <<'SH'
#!/usr/bin/env bash
printf 'unexpected systemctl call in post-update installer fixture.\n' >&2
exit 90
SH
    cat >"$hook_cli" <<'SH'
#!/usr/bin/env bash
set -Eeuo pipefail
mock_dir="${ORM_TEST_TARGET_ROOT:?}/.orm-test"
case "${1:-}" in
    list)
        printf 'Whostmgr:\n'
        while IFS='|' read -r hook event stage escalate; do
            printf '   %s:\n      stage: %s\n      exectype: script\n' "$event" "$stage"
            printf '      escalateprivs: %s\n      hook: %s --run\n      --\n' "$escalate" "$hook"
        done <"$mock_dir/hooks"
        ;;
    add)
        [[ "$2" == script && "$3" == "$ORM_TEST_TARGET_ROOT/usr/local/cpanel/3rdparty/bin/orm-account-remove-hook.php" ]]
        [[ " $* " == *' --manual '* && " $* " == *' --category Whostmgr '* \
            && " $* " == *' --event Accounts::Remove '* && " $* " == *' --stage post '* \
            && " $* " == *' --action=--run '* && " $* " != *' --escalateprivs '* ]]
        printf '%s|Accounts::Remove|post|0\n' "$3" >>"$mock_dir/hooks"
        printf 'add|Accounts::Remove\n' >>"$mock_dir/hook-actions"
        ;;
    *) exit 2 ;;
esac
SH
    chmod 0755 "$hook_cli" "$root/usr/local/cpanel/bin/is_registered_with_appconfig" \
        "$mock_dir/deny-systemctl"
}

require_expected_removal_hook_row() {
    local key="$1" actual_row
    case "$key" in
        account_remove_hook)
            hook_source='src/Orm/Cpanel/AccountRemoveHook.php'
            hook_target='/usr/local/cpanel/3rdparty/orm/src/Orm/Cpanel/AccountRemoveHook.php'
            hook_mode=644
            ;;
        account_remove_hook_bin)
            hook_source='bin/orm-account-remove-hook.php'
            hook_target='/usr/local/cpanel/3rdparty/bin/orm-account-remove-hook.php'
            hook_mode=755
            ;;
        *) return 1 ;;
    esac
    actual_row="$(awk -F'|' -v key="$key" '$1 == key { print $0 }' \
        "$repo_root/packaging/release-install-map.txt")" || return 1
    [[ "$actual_row" == "$key|$hook_source|$hook_target|$hook_mode" ]] \
        && fixture_target_is_confined "$target_root" "$hook_target"
}

write_post_update_installer_runner() {
    local runner="$test_root/post-update-installer.sh"
    {
        printf '#!/usr/bin/env bash\nset -Eeuo pipefail\n'
        printf 'source %q\n' "$release_root/packaging/lib.sh"
        printf 'export ORM_TEST_TARGET_ROOT=%q\nTEST_FIXTURE_ROOT=%q\n' "$target_root" "$test_root"
        cat <<'SH'
for path_var in ORM_CPANEL_ROOT ORM_INSTALL_PLUGIN ORM_UNINSTALL_PLUGIN \
    ORM_REGISTER_APPCONFIG ORM_UNREGISTER_APPCONFIG ORM_IS_REGISTERED ORM_RESTART_CPANELD \
    ORM_MANAGE_HOOKS ORM_ACCOUNT_CREATE_HOOK ORM_ACCOUNT_REMOVE_HOOK ORM_CPanel_LIVE \
    ORM_WHM_CGI ORM_WHM_ICONS ORM_3RDPARTY ORM_INSTALL_MANIFEST ORM_APPCONFIG \
    ORM_BROKER_SOCKET ORM_BROKER_BIN ORM_BROKER_LIB ORM_BROKER_UNIT \
    ORM_INSTANCE_ROOT ORM_INSTANCE_DATA ORM_INSTANCE_UNIT ORM_INSTANCE_LAUNCHER \
    ORM_METRICS_COLLECTOR ORM_METRICS_SERVICE ORM_METRICS_TIMER \
    ORM_PROVIDER_EVENTS_CONFIG ORM_PROVIDER_EVENTS_ROOT ORM_PROVIDER_EVENTS_OUTBOX \
    ORM_PROVIDER_EVENTS_SERVICE ORM_PROVIDER_EVENTS_TIMER \
    ORM_PODMAN_METRICS_SERVICE ORM_PODMAN_METRICS_TIMER \
    ORM_FLEET_BACKUP_STEP_SERVICE ORM_FLEET_BACKUP_STEP_TIMER; do
    printf -v "$path_var" '%s%s' "$ORM_TEST_TARGET_ROOT" "${!path_var}"
    export "$path_var"
done
ORM_LIFECYCLE_LOCK="$ORM_TEST_TARGET_ROOT/run/lock/orm-lifecycle.lock"
ORM_UPDATE_STATE_ROOT="$ORM_TEST_TARGET_ROOT/var/cpanel/orm/updates"
ORM_SYSTEMCTL="$ORM_TEST_TARGET_ROOT/.orm-test/deny-systemctl"
export ORM_LIFECYCLE_LOCK ORM_UPDATE_STATE_ROOT ORM_SYSTEMCTL
orm_require_root_and_platform() {
    [[ "$(id -u)" -eq 0 && "$ORM_TEST_TARGET_ROOT" == "$TEST_FIXTURE_ROOT/targets" \
        && -d "$ORM_TEST_TARGET_ROOT" && ! -L "$ORM_TEST_TARGET_ROOT" \
        && "$(stat -c '%u:%a' -- "$TEST_FIXTURE_ROOT")" == 0:700 \
        && "$(stat -c '%u' -- "$ORM_TEST_TARGET_ROOT")" == 0 \
        && "$ORM_SYSTEMCTL" == "$ORM_TEST_TARGET_ROOT/.orm-test/deny-systemctl" \
        && -x "$ORM_SYSTEMCTL" ]] || return 1
    local key source target mode
    while IFS='|' read -r key source target mode; do
        [[ "$target" == "$ORM_TEST_TARGET_ROOT/"* ]] || return 1
    done < <(orm_package_file_map)
}
# The production helper defaults to the real /var/cpanel tree; bind it to the
# disposable root for this installer execution and its lock-driven re-exec.
eval "$(declare -f orm_no_retained_update_transaction \
    | sed '1s/^orm_no_retained_update_transaction/orm_no_retained_update_transaction_fixture_impl/')"
orm_no_retained_update_transaction() {
    orm_no_retained_update_transaction_fixture_impl "$ORM_TEST_TARGET_ROOT"
}
# The signed updater records logical cPanel targets even when its fixture mode
# writes below the disposable root. The installer maps those same targets to
# physical fixture paths, so validate a checked, translated copy only.
eval "$(declare -f orm_validate_install_manifest \
    | sed '1s/^orm_validate_install_manifest/orm_validate_install_manifest_fixture_impl/')"
orm_validate_install_manifest() {
    local original="$1" validation_mode="${2:-strict}" translated key source physical mode
    local header version_line recorded_mode digest logical extra status=0
    local -A expected_targets=()
    orm_require_root_and_platform || return 1
    [[ "$original" == "$ORM_INSTALL_MANIFEST" \
        && -f "$original" && ! -L "$original" \
        && "$(stat -c '%u:%a' -- "$original")" == 0:600 \
        && -d "$TEST_FIXTURE_ROOT" && ! -L "$TEST_FIXTURE_ROOT" \
        && "$(stat -c '%u:%a' -- "$TEST_FIXTURE_ROOT")" == 0:700 ]] || return 1
    while IFS='|' read -r key source physical mode; do
        [[ "$physical" == "$ORM_TEST_TARGET_ROOT/"* ]] || return 1
        expected_targets[$key]="$physical"
    done < <(orm_package_file_map)
    translated="$(mktemp "$TEST_FIXTURE_ROOT/.orm-physical-manifest.XXXXXXXX")" || return 1
    if ! (
        IFS= read -r header && IFS= read -r version_line \
            && printf '%s\n%s\n' "$header" "$version_line" || exit 1
        while IFS='|' read -r key recorded_mode digest logical extra; do
            [[ "$key" =~ ^[a-z_]+$ && -z "${extra:-}" && "$logical" == /* \
                && "${expected_targets[$key]:-}" == "$ORM_TEST_TARGET_ROOT$logical" ]] || exit 1
            printf '%s|%s|%s|%s\n' "$key" "$recorded_mode" "$digest" "$ORM_TEST_TARGET_ROOT$logical"
        done
    ) < "$original" > "$translated"; then
        rm -f -- "$translated"
        return 1
    fi
    orm_validate_install_manifest_fixture_impl "$translated" "$validation_mode" || status=$?
    rm -f -- "$translated"
    return "$status"
}
orm_require_root_and_platform || {
    printf 'signed candidate fixture package targets escaped the disposable root.\n' >&2
    exit 1
}
if ! orm_installation_matches_current_package; then
    failed_checks=''
    orm_validate_install_manifest "$ORM_INSTALL_MANIFEST" || failed_checks+=' manifest'
    orm_installed_files_match_current_package || failed_checks+=' files'
    orm_current_install_directory_inventory_matches || failed_checks+=' inventory'
    orm_registration_state || failed_checks+=' registration'
    printf 'signed candidate did not exactly match the installed fixture before hook registration (checks:%s).\n' "$failed_checks" >&2
    exit 1
fi
SH
        # Execute the installer's exact signed-release body after fixture-only path overrides.
        tail -n +4 "$release_root/packaging/install.sh"
    } >"$runner"
    bash -n "$runner"
    chmod 0755 "$runner"
}

tree_snapshot() {
    local root="$1"
    {
        find "$root" -path "$root/var/cpanel/orm/updates" -prune -o -printf '%P|%y|%u|%g|%m\n' | sort
        find "$root" -path "$root/var/cpanel/orm/updates" -prune -o -type f -print0 | sort -z | xargs -0 -r sha256sum
    }
}

first_target="$(awk -F'|' '$1 == "cpanel_entry" { print $3 }' "$repo_root/packaging/release-install-map.txt")"
second_target="$(awk -F'|' '$1 == "whm_cgi" { print $3 }' "$repo_root/packaging/release-install-map.txt")"
broker_target="$(awk -F'|' '$1 == "broker_handler" { print $3 }' "$repo_root/packaging/release-install-map.txt")"
version_target="$(awk -F'|' '$1 == "release_version" { print $3 }' "$repo_root/packaging/release-install-map.txt")"

if [[ "$scenario_group" == all || "$scenario_group" == compatibility ]]; then
mark_checkpoint 'package compatibility and rejected applies'
# The updater may accept only the known application-discovery row and exact future EA Podman paths.
old_install_map="$test_root/installed-release-install-map.txt"
new_install_map="$repo_root/packaging/release-install-map.txt"
approved_additions=(
    'application_discovery|src/Orm/Cpanel/ApplicationDiscovery.php|/usr/local/cpanel/3rdparty/orm/src/Orm/Cpanel/ApplicationDiscovery.php|644'
    'broker_podman_metrics_collector|src/Orm/Broker/PodmanMetricsCollector.pm|/usr/local/cpanel/3rdparty/orm/lib/Orm/Broker/PodmanMetricsCollector.pm|644'
    'podman_metrics_collector|bin/orm-podman-metrics-collect.pl|/usr/local/cpanel/3rdparty/orm/bin/orm-podman-metrics-collect.pl|755'
    'podman_metrics_service|packaging/systemd/orm-podman-metrics.service|/etc/systemd/system/orm-podman-metrics.service|644'
    'podman_metrics_timer|packaging/systemd/orm-podman-metrics.timer|/etc/systemd/system/orm-podman-metrics.timer|644'
    'cpanel_group_icon|packaging/cpanel/icons/orm-cpanel-group-v4.svg|/usr/local/cpanel/base/frontend/jupiter/assets/application_icons/orm-cpanel-group-v4.svg|644'
    'cpanel_feature_icon_svg|packaging/cpanel/icons/orm-cpanel-feature-v4.svg|/usr/local/cpanel/base/frontend/jupiter/assets/application_icons/orm-cpanel-feature-v4.svg|644'
    'cpanel_feature_icon_png|packaging/cpanel/icons/orm-cpanel-feature-v4.png|/usr/local/cpanel/base/frontend/jupiter/assets/application_icons/orm-cpanel-feature-v4.png|644'
)
grep -Fvx -f <(printf '%s\n' "${approved_additions[@]}") "$new_install_map" >"$old_install_map"
orm_release_install_map_is_compatible "$new_install_map" "$old_install_map" \
    || { printf 'updater rejected its exact approved additive map migration.\n' >&2; exit 1; }
podman_old_install_map="$test_root/installed-map-with-application-discovery.txt"
grep -Fvx -f <(printf '%s\n' "${approved_additions[@]:1}") "$new_install_map" >"$podman_old_install_map"
orm_release_install_map_is_compatible "$new_install_map" "$podman_old_install_map" \
    || { printf 'updater rejected the approved EA Podman collector additions to a current installed map.\n' >&2; exit 1; }
future_install_map="$test_root/future-ea-podman-release-install-map.txt"
cp -- "$podman_old_install_map" "$future_install_map"
printf '%s\n' "${approved_additions[@]:1}" >>"$future_install_map"
orm_release_install_map_is_compatible "$future_install_map" "$podman_old_install_map" \
    || { printf 'updater rejected the exact future EA Podman collector paths.\n' >&2; exit 1; }
# The previous compatibility release has no native installer rows.
native_old_map="$test_root/installed-before-native-map.txt"
grep -v '^native_install_' "$new_install_map" >"$native_old_map"
orm_release_install_map_is_compatible "$new_install_map" "$native_old_map" \
    || { printf 'updater rejected the exact native installer map.\n' >&2; exit 1; }
sed 's#native_package_cli.py|755$#native_package_cli.py|777#' "$new_install_map" >"$test_root/tampered-native-map.txt"
if orm_release_install_map_is_compatible "$test_root/tampered-native-map.txt" "$native_old_map"; then
    printf 'updater accepted a modified native installer map row.\n' >&2; exit 1
fi
sed 's#orm-podman-metrics.service|644$#orm-podman-metrics.service|600#' "$future_install_map" \
    >"$test_root/tampered-future-release-install-map.txt"
if orm_release_install_map_is_compatible "$test_root/tampered-future-release-install-map.txt" "$podman_old_install_map"; then
    printf 'updater accepted a modified future install-map row.\n' >&2
    exit 1
fi
cp -- "$new_install_map" "$test_root/tampered-release-install-map.txt"
sed -i 's#ApplicationDiscovery.php|644$#ApplicationDiscovery.php|600#' "$test_root/tampered-release-install-map.txt"
if orm_release_install_map_is_compatible "$test_root/tampered-release-install-map.txt" "$old_install_map"; then
    printf 'updater accepted a modified install-map row.\n' >&2
    exit 1
fi

# The WHM job must bind its accepted candidate and digest to the locked apply transaction.
prepare_installation "$target_root" "$manifest"
before_identity_refusal="$(tree_snapshot "$target_root")"
if bash "$repo_root/packaging/apply-release.sh" "$metadata" "$signature" "$artifact" "$key_dir" "$installed_version" "$manifest" "$target_root" "$release_version" "$(printf '%064d' 0)" >/dev/null 2>&1; then
    printf 'release apply accepted an artifact digest different from the confirmed preview.\n' >&2
    exit 1
fi
if bash "$repo_root/packaging/apply-release.sh" "$metadata" "$signature" "$artifact" "$key_dir" "$installed_version" "$manifest" "$target_root" '0.9.9' "$artifact_digest" >/dev/null 2>&1; then
    printf 'release apply accepted a candidate version different from the confirmed preview.\n' >&2
    exit 1
fi
[[ "$before_identity_refusal" == "$(tree_snapshot "$target_root")" ]] || {
    printf 'release identity mismatch mutated the installation fixture.\n' >&2
    exit 1
}

# A local edit is a conflict and must be rejected before any mutation.
prepare_installation "$target_root" "$manifest"
printf 'locally modified by operator\n' >"$target_root$second_target"
before_conflict="$(tree_snapshot "$target_root")"
if bash "$repo_root/packaging/apply-release.sh" "$metadata" "$signature" "$artifact" "$key_dir" "$installed_version" "$manifest" "$target_root" >/dev/null 2>&1; then
    printf 'release apply accepted a locally modified target.\n' >&2
    exit 1
fi
[[ "$before_conflict" == "$(tree_snapshot "$target_root")" ]] || {
    printf 'conflict preflight mutated the installation fixture.\n' >&2
    exit 1
}
perl -MJSON::PP -e '
    my @rows = grep { ($_->{outcome} // "") eq "rejected" } map { decode_json($_) } <>;
    die "rejected transaction identity invalid\n" unless @rows == 1 && ($rows[0]{transactionId} // "") =~ /\Atransaction\.[A-Za-z0-9]{8}\z/;
' "$target_root/var/cpanel/orm/updates/update-audit.jsonl"

# Broker changes are not applied by the fixture transaction; they must fail before mutation.
prepare_installation "$target_root" "$manifest"
printf 'old broker revision\n' >"$target_root$broker_target"
broker_digest="$(sha256sum "$target_root$broker_target" | awk '{print $1}')"
awk -F'|' -v digest="$broker_digest" 'BEGIN { OFS = "|" } $1 == "broker_handler" { $3 = digest } { print }' \
    "$manifest" >"$manifest.next"
mv -- "$manifest.next" "$manifest"
before_broker_refusal="$(tree_snapshot "$target_root")"
if bash "$repo_root/packaging/apply-release.sh" "$metadata" "$signature" "$artifact" "$key_dir" "$installed_version" "$manifest" "$target_root" >/dev/null 2>&1; then
    printf 'release apply accepted an unsupported broker update.\n' >&2
    exit 1
fi
[[ "$before_broker_refusal" == "$(tree_snapshot "$target_root")" ]] || {
    printf 'unsupported broker update mutated the installation fixture.\n' >&2
    exit 1
}

# Fail the second atomic install after the first target changed; rollback must be exact.
prepare_installation "$target_root" "$manifest"
real_install="$(command -v install)"
install() {
    if [[ "${1:-}" == -m && "${4:-}" == *'/stage/orm-'* ]]; then
    count=0
    [[ ! -f "$TEST_INSTALL_COUNT" ]] || count="$(cat "$TEST_INSTALL_COUNT")"
    ((count += 1))
    printf '%s\n' "$count" >"$TEST_INSTALL_COUNT"
        [[ "$count" -ne 2 ]] || return 73
    fi
    "$TEST_REAL_INSTALL" "$@"
}
export -f install
before_rollback="$(tree_snapshot "$target_root")"
export TEST_INSTALL_COUNT="$test_root/install-count"
export TEST_REAL_INSTALL="$real_install"
if bash "$repo_root/packaging/apply-release.sh" "$metadata" "$signature" "$artifact" "$key_dir" "$installed_version" "$manifest" "$target_root" >"$test_root/rollback.out" 2>&1; then
    printf 'release apply ignored the injected replacement failure.\n' >&2
    exit 1
fi
unset TEST_INSTALL_COUNT TEST_REAL_INSTALL
unset -f install
[[ "$before_rollback" == "$(tree_snapshot "$target_root")" && "$(orm_install_manifest_version "$manifest")" == "$installed_version" ]] || {
    printf 'failed apply did not restore managed files, account state, and manifest.\n' >&2
    exit 1
}
[[ -z "$(find "$target_root/var/cpanel/orm/updates" -mindepth 1 -maxdepth 1 -name 'transaction.*' -print -quit 2>/dev/null)" ]] || {
    printf 'successful rollback left stale updater state.\n' >&2
    exit 1
}
grep -q '"outcome":"rolled_back"' "$target_root/var/cpanel/orm/updates/update-audit.jsonl" || {
    printf 'rollback outcome was not recorded in the updater audit log; current contents follow:\n' >&2
    cat "$target_root/var/cpanel/orm/updates/update-audit.jsonl" >&2
    printf 'updater output follows:\n' >&2
    cat "$test_root/rollback.out" >&2
    exit 1
}
perl -MJSON::PP -e '
    my @rows = map { decode_json($_) } <>;
    my @matches = grep { ($_->{outcome} // "") eq "rolled_back" } @rows;
    die "rollback transaction identity invalid\n" unless @matches == 1 && ($matches[0]{transactionId} // "") =~ /\Atransaction\.[A-Za-z0-9]{8}\z/;
' "$target_root/var/cpanel/orm/updates/update-audit.jsonl"

# A known allowlisted target absent from an older v3 manifest is added by a signed update.
prepare_installation "$target_root" "$manifest"
add_key='whm_icon'
add_target="$(awk -F'|' -v key="$add_key" '$1 == key { print $3 }' "$repo_root/packaging/release-install-map.txt")"
add_file="$target_root$add_target"
[[ -n "$add_target" && -f "$add_file" ]] || {
    printf 'additive-update fixture target is missing.\n' >&2
    exit 1
}
rm -- "$add_file"
grep -v "^$add_key|" "$manifest" >"$manifest.next"
mv -- "$manifest.next" "$manifest"
chmod 0600 "$manifest"
bash "$repo_root/packaging/apply-release.sh" "$metadata" "$signature" "$artifact" "$key_dir" "$installed_version" "$manifest" "$target_root" >"$test_root/additive-apply.out"
grep -q "^$add_key|" "$manifest" && [[ -f "$add_file" ]] || {
    printf 'signed apply did not add the allowlisted file missing from the v3 manifest.\n' >&2
    exit 1
}
[[ "$(stat -c '%a' "$add_file")" == 644 ]] || {
    printf 'signed apply added a file with the wrong mode.\n' >&2
    exit 1
}

fi

if [[ "$scenario_group" == all || "$scenario_group" == normal ]]; then
mark_checkpoint 'normal applies and hook registration'
# A pre-removal-hook v3 installation receives the hook files through a signed
# candidate-source apply, but its cPanel hook registry remains unchanged until
# the operator runs the exact signed release's installer separately.
mark_checkpoint 'pre-hook fixture setup'
prepare_installation "$target_root" "$manifest"
setup_hook_registration_mock "$target_root"
hook_registry="$target_root/.orm-test/hooks"
hook_actions="$target_root/.orm-test/hook-actions"
create_hook="$target_root/usr/local/cpanel/3rdparty/bin/orm-account-create-hook.php"
remove_hook="$target_root/usr/local/cpanel/3rdparty/bin/orm-account-remove-hook.php"
registry_before_update="$(cat -- "$hook_registry")"
[[ "$registry_before_update" == "$create_hook|Accounts::Create|post|0" ]] || {
    printf 'pre-hook fixture did not start with only the account-create registration.\n' >&2
    exit 1
}
for hook_key in account_remove_hook account_remove_hook_bin; do
    require_expected_removal_hook_row "$hook_key" \
        && [[ -f "$target_root$hook_target" && ! -L "$target_root$hook_target" ]] || {
        printf 'pre-hook fixture target is missing or unsafe: %s.\n' "$hook_key" >&2
        exit 1
    }
    rm -- "$target_root$hook_target"
done
awk -F'|' '$1 != "account_remove_hook" && $1 != "account_remove_hook_bin"' "$manifest" >"$manifest.next"
mv -- "$manifest.next" "$manifest"
chmod 0600 "$manifest"
mark_checkpoint 'pre-hook signed file apply'
bash "$repo_root/packaging/apply-release.sh" "$metadata" "$signature" "$artifact" "$key_dir" \
    "$installed_version" "$manifest" "$target_root" >"$test_root/pre-hook-update.out"
for hook_key in account_remove_hook account_remove_hook_bin; do
    require_expected_removal_hook_row "$hook_key" \
        && cmp -s -- "$release_root/$hook_source" "$target_root$hook_target" \
        && [[ "$(stat -c '%a' -- "$target_root$hook_target")" == "$hook_mode" ]] \
        && grep -Fqx "$hook_key|$hook_mode|$(sha256sum -- "$target_root$hook_target" | awk '{print $1}')|$hook_target" "$manifest" || {
        printf 'signed update did not install and manifest %s.\n' "$hook_key" >&2
        exit 1
    }
done
[[ "$(cat -- "$hook_registry")" == "$registry_before_update" && ! -e "$hook_actions" ]] || {
    printf 'signed file update changed the cPanel hook registry.\n' >&2
    exit 1
}
tar -xOf "$artifact" "orm-$release_version/packaging/install.sh" \
    | cmp -s - "$release_root/packaging/install.sh"
tar -xOf "$artifact" "orm-$release_version/packaging/lib.sh" \
    | cmp -s - "$release_root/packaging/lib.sh"
chmod 0711 "$target_root/etc/orm-instances" "$target_root/var/lib/orm-instances"
signed_manifest_digest="$(sha256sum -- "$manifest" | awk '{print $1}')"
write_post_update_installer_runner
mark_checkpoint 'post-update installer hook registration'
bash "$test_root/post-update-installer.sh" >"$test_root/post-update-installer.out"
[[ "$(wc -l <"$hook_registry")" -eq 2 \
    && "$(grep -Fxc "$registry_before_update" "$hook_registry")" -eq 1 \
    && "$(grep -Fxc "$remove_hook|Accounts::Remove|post|0" "$hook_registry")" -eq 1 \
    && "$(cat -- "$hook_actions")" == 'add|Accounts::Remove' ]] || {
    printf 'post-update installer did not register exactly one account-removal hook.\n' >&2
    exit 1
}
[[ "$(sha256sum -- "$manifest" | awk '{print $1}')" == "$signed_manifest_digest" ]] || {
    printf 'post-update hook registration changed the signed installed manifest.\n' >&2
    exit 1
}
registry_after_install="$(cat -- "$hook_registry")"
mark_checkpoint 'post-update installer idempotence'
bash "$test_root/post-update-installer.sh" >"$test_root/post-update-installer-repeat.out"
[[ "$(cat -- "$hook_registry")" == "$registry_after_install" \
    && "$(cat -- "$hook_actions")" == 'add|Accounts::Remove' \
    && "$(sha256sum -- "$manifest" | awk '{print $1}')" == "$signed_manifest_digest" ]] || {
    printf 'repeated post-update installer changed the hook registry.\n' >&2
    exit 1
}

# An exact root-owned candidate file omitted from an older v3 manifest is
# explicitly adopted. Apply records it without replacing the existing inode.
mark_checkpoint 'candidate adoption fixture setup'
prepare_installation "$target_root" "$manifest" 'application_discovery'
adopt_target="$(awk -F'|' '$1 == "application_discovery" { print $3 }' "$repo_root/packaging/release-install-map.txt")"
adopt_file="$target_root$adopt_target"
adopt_inode_before="$(stat -c '%i' "$adopt_file")"
adopt_digest_before="$(sha256sum "$adopt_file" | awk '{print $1}')"
if grep -q '^application_discovery|' "$manifest"; then
    printf 'adoption fixture unexpectedly included the managed-file record.\n' >&2
    exit 1
fi
mark_checkpoint 'candidate adoption signed apply'
bash "$repo_root/packaging/apply-release.sh" "$metadata" "$signature" "$artifact" "$key_dir" "$installed_version" "$manifest" "$target_root" >"$test_root/adopt-apply.out"
grep -Fqx "application_discovery|644|$adopt_digest_before|$adopt_target" "$manifest" \
    && [[ "$(stat -c '%i' "$adopt_file")" == "$adopt_inode_before" \
        && "$(sha256sum "$adopt_file" | awk '{print $1}')" == "$adopt_digest_before" ]] || {
    printf 'signed apply rewrote or failed to adopt the exact pre-existing candidate file.\n' >&2
    exit 1
}

# A CRLF-only candidate difference is reviewed, backed up, and replaced with
# the exact signed LF file.
mark_checkpoint 'CRLF normalization fixture setup'
prepare_installation "$target_root" "$manifest" 'application_discovery'
normalize_target="$target_root$adopt_target"
perl -pe 's/\r?\n/\r\n/g' "$normalize_target" >"$normalize_target.next"
mv -- "$normalize_target.next" "$normalize_target"
chmod 644 "$normalize_target"
mark_checkpoint 'CRLF normalization signed apply'
bash "$repo_root/packaging/apply-release.sh" "$metadata" "$signature" "$artifact" "$key_dir" "$installed_version" "$manifest" "$target_root" >"$test_root/normalize-apply.out"
cmp -s "$release_root/$(awk -F'|' '$1 == "application_discovery" { print $2 }' "$repo_root/packaging/release-install-map.txt")" "$normalize_target" \
    && grep -Fqx "application_discovery|644|$(sha256sum "$normalize_target" | awk '{print $1}')|$adopt_target" "$manifest" || {
    printf 'signed apply did not normalize the reviewed CRLF-only file to the exact candidate.\n' >&2
    exit 1
}

# A clean fixture applies and advances the v3 manifest without touching service data.
mark_checkpoint 'clean signed apply fixture setup'
prepare_installation "$target_root" "$manifest"
audit_file="$target_root/var/cpanel/orm/updates/update-audit.jsonl"
audit_root="$(dirname -- "$audit_file")"
[[ ! -e "$audit_root" && ! -L "$audit_root" ]] || {
    printf 'clean apply fixture unexpectedly contains persistent updater state.\n' >&2
    exit 1
}
mkdir -m 0700 -- "$audit_root"
(umask 077; printf '{"actor":"root","artifactSha256":"%064d","event":"release.update","fromVersion":"0.1.0-dev","outcome":"success","timestamp":"2026-01-01T00:00:00Z","toVersion":"0.2.0"}\n' 0 >"$audit_file")
[[ "$(stat -c '%u:%g:%a' -- "$audit_root")" == 0:0:700 \
    && "$(stat -c '%u:%g:%a' -- "$audit_file")" == 0:0:600 ]] || {
    printf 'clean apply fixture did not secure its synthetic updater state.\n' >&2
    exit 1
}
mark_checkpoint 'clean signed apply with existing audit record'
bash "$repo_root/packaging/apply-release.sh" "$metadata" "$signature" "$artifact" "$key_dir" "$installed_version" "$manifest" "$target_root" >"$test_root/apply.out"
[[ "$(orm_install_manifest_version "$manifest")" == "$release_version" ]] || {
    printf 'successful apply did not advance the installed manifest version.\n' >&2
    exit 1
}
[[ "$(cat "$target_root$version_target")" == "$release_version" ]] || {
    printf 'successful apply did not advance the installed VERSION file.\n' >&2
    exit 1
}
version_digest="$(sha256sum "$target_root$version_target" | awk '{print $1}')"
grep -Fqx "release_version|644|$version_digest|$version_target" "$manifest" || {
    printf 'successful apply manifest did not attest the installed VERSION file.\n' >&2
    exit 1
}
for target in "$first_target" "$second_target"; do
    source="$(awk -F'|' -v target="$target" '$3 == target { print $2 }' "$repo_root/packaging/release-install-map.txt")"
    cmp -s "$release_root/$source" "$target_root$target" || {
        printf 'successful apply did not install %s.\n' "$target" >&2
        exit 1
    }
done
[[ "$(cat "$target_root/etc/orm-instances/ormfixture.json")" == account-state-fixture
    && "$(cat "$target_root/var/lib/orm-instances/ormfixture/dump.rdb")" == redis-rdb-fixture
    && "$(cat "$target_root/var/cpanel/orm/provider-backend-policy")" == podman ]] || {
    printf 'apply changed account state, Redis data, or backend selection.\n' >&2
    exit 1
}
[[ -z "$(find "$target_root/var/cpanel/orm/updates" -mindepth 1 -maxdepth 1 -name 'transaction.*' -print -quit 2>/dev/null)" ]] || {
    printf 'successful apply left stale updater state.\n' >&2
    exit 1
}
grep -q '"outcome":"success"' "$target_root/var/cpanel/orm/updates/update-audit.jsonl" || {
    printf 'successful update outcome was not recorded in the updater audit log.\n' >&2
    exit 1
}
[[ "$(wc -l <"$audit_file")" -eq 2 ]] || {
    printf 'audit append did not preserve one JSON record per line.\n' >&2
    cat "$audit_file" >&2
    exit 1
}
perl -MJSON::PP -e 'while (my $line = <>) { chomp $line; my $record = decode_json($line); die "invalid audit record\n" unless ref($record) eq "HASH" }' "$audit_file" || {
    printf 'audit log contains a line that is not one valid JSON object.\n' >&2
    exit 1
}
perl -MJSON::PP -e '
    my @rows = map { decode_json($_) } <>;
    die "legacy record changed\n" if exists $rows[0]{transactionId};
    die "missing generated transaction identity\n" unless ($rows[1]{transactionId} // "") =~ /\Atransaction\.[A-Za-z0-9]{8}\z/;
' "$audit_file" || { printf 'update audit transaction identity is invalid.\n' >&2; exit 1; }

# A handled termination immediately after either atomic rename must still
# include that rename in rollback. The mv wrapper signals its parent only
# after the real rename succeeded, before apply resumes its next command.
fi

if [[ "$scenario_group" == all || "$scenario_group" == signals ]]; then
mark_checkpoint 'signal rollback and target conflicts'
signal_bin="$helper_root/signal-bin"
mkdir -m 0700 "$signal_bin"
real_mv="$(command -v mv)"
cat >"$signal_bin/mv" <<'SH'
#!/usr/bin/env bash
set -e
source_path="${@: -2:1}"
if [[ "$TEST_SIGNAL_KIND:$source_path" == before_file:*/.orm-update.* && ! -e "$TEST_SIGNAL_MARKER" ]]; then
    : >"$TEST_SIGNAL_MARKER"
    kill -TERM "$PPID"
    exit 1
fi
"$TEST_REAL_MV" "$@"
case "$TEST_SIGNAL_KIND:$source_path" in
    conflict_file:*/.orm-update.*|conflict_manifest:*/.orm-update-manifest.*)
        if [[ ! -e "$TEST_SIGNAL_MARKER" ]]; then
            printf 'unexpected conflict\n' >"${@: -1}"
            : >"$TEST_SIGNAL_MARKER"
            kill -TERM "$PPID"
        fi
        ;;
    file:*/.orm-update.*|manifest:*/.orm-update-manifest.*)
        if [[ ! -e "$TEST_SIGNAL_MARKER" ]]; then
            : >"$TEST_SIGNAL_MARKER"
            kill -TERM "$PPID"
        fi
        ;;
esac
SH
chmod 0755 "$signal_bin/mv"
sentinel_one="$test_root/inherited-temporary"
sentinel_two="$test_root/inherited-manifest-temporary"
printf 'sentinel\n' >"$sentinel_one"
printf 'sentinel\n' >"$sentinel_two"
# Reject during staging, after the EXIT trap is installed but before either
# temporary variable is assigned. Inherited environment paths remain intact.
prepare_installation "$target_root" "$manifest"
real_tar="$(command -v tar)"
cat >"$signal_bin/tar" <<'SH'
#!/usr/bin/env bash
if [[ "${1:-}" == --extract ]]; then
    : >"$TEST_EARLY_MARKER"
    exit 1
fi
exec "$TEST_REAL_TAR" "$@"
SH
chmod 0755 "$signal_bin/tar"
early_marker="$test_root/early-staging-failure"
if env -i PATH="$signal_bin:$PATH" ORM_LIFECYCLE_LOCK="$ORM_LIFECYCLE_LOCK" TEST_REAL_TAR="$real_tar" TEST_EARLY_MARKER="$early_marker" \
    TEST_REAL_MV="$real_mv" TEST_SIGNAL_KIND=none TEST_SIGNAL_MARKER="$test_root/early-signal" \
    temporary="$sentinel_one" temporary_manifest="$sentinel_two" bash "$repo_root/packaging/apply-release.sh" \
    "$metadata" "$signature" "$artifact" "$key_dir" "$installed_version" "$manifest" "$target_root" \
    >"$test_root/early-staging.out" 2>&1; then
    printf 'The injected staging failure unexpectedly succeeded.\n' >&2
    exit 1
fi
[[ -e "$early_marker" && "$(cat "$sentinel_one")" == sentinel && "$(cat "$sentinel_two")" == sentinel ]] || {
    printf 'Early failure modified an inherited sentinel or missed its checkpoint.\n' >&2
    cat "$test_root/early-staging.out" >&2
    exit 1
}
rm -- "$signal_bin/tar"
for signal_kind in before_file file manifest; do
    mark_checkpoint "verifying handled termination after $signal_kind rename"
    prepare_installation "$target_root" "$manifest"
    # Fixture-only old/new mode difference exercises rollback before rename.
    if [[ "$signal_kind" == before_file ]]; then
        chmod 0600 "$target_root$first_target"
        awk -F'|' 'BEGIN { OFS="|" } $1 == "cpanel_entry" { $2="600" } { print }' "$manifest" >"$manifest.next"
        mv -- "$manifest.next" "$manifest"
        chmod 0600 "$manifest"
    fi
    before_signal="$(tree_snapshot "$target_root")"
    signal_marker="$test_root/signal-$signal_kind"
    if env -i PATH="$signal_bin:$PATH" ORM_LIFECYCLE_LOCK="$ORM_LIFECYCLE_LOCK" TEST_REAL_MV="$real_mv" TEST_SIGNAL_KIND="$signal_kind" \
        TEST_SIGNAL_MARKER="$signal_marker" temporary="$sentinel_one" temporary_manifest="$sentinel_two" bash "$repo_root/packaging/apply-release.sh" \
        "$metadata" "$signature" "$artifact" "$key_dir" "$installed_version" "$manifest" "$target_root" \
        >"$test_root/signal-$signal_kind.out" 2>&1; then
        printf 'The terminated update unexpectedly succeeded.\n' >&2
        exit 1
    fi
    [[ -e "$signal_marker" && -f "$sentinel_one" && -f "$sentinel_two" ]] || {
        printf 'The signal did not fire or an inherited sentinel was modified.\n' >&2
        exit 1
    }
    if [[ "$signal_kind" == before_file ]]; then
        [[ -n "$(find "$target_root/var/cpanel/orm/updates" -mindepth 1 -maxdepth 1 -name 'transaction.*' -print -quit)" ]] || {
            printf 'A surviving temporary did not retain recovery material.\n' >&2
            exit 1
        }
        find "$target_root" -type f -name '.orm-update.*' -delete
    else
        [[ -z "$(find "$target_root/var/cpanel/orm/updates" -mindepth 1 -maxdepth 1 -name 'transaction.*' -print -quit)" ]] || {
            printf 'Handled termination left an unexpected transaction workspace.\n' >&2
            exit 1
        }
    fi
    [[ "$before_signal" == "$(tree_snapshot "$target_root")" ]] || {
        printf 'Handled termination did not restore the prior fixture tree.\n' >&2
        cat "$test_root/signal-$signal_kind.out" >&2
        exit 1
    }
done

# Conflicting target contents must not be overwritten during signal rollback.
for conflict_kind in conflict_file conflict_manifest; do
    prepare_installation "$target_root" "$manifest"
    conflict_marker="$test_root/$conflict_kind"
    if env -i PATH="$signal_bin:$PATH" ORM_LIFECYCLE_LOCK="$ORM_LIFECYCLE_LOCK" TEST_REAL_MV="$real_mv" TEST_SIGNAL_KIND="$conflict_kind" \
        TEST_SIGNAL_MARKER="$conflict_marker" bash "$repo_root/packaging/apply-release.sh" \
        "$metadata" "$signature" "$artifact" "$key_dir" "$installed_version" "$manifest" "$target_root" \
        >"$test_root/$conflict_kind.out" 2>&1; then
        printf 'The conflicting update unexpectedly succeeded.\n' >&2
        exit 1
    fi
    conflict_target="$target_root$first_target"
    [[ "$conflict_kind" != conflict_manifest ]] || conflict_target="$manifest"
    [[ -e "$conflict_marker" && "$(cat "$conflict_target")" == 'unexpected conflict' \
        && -n "$(find "$target_root/var/cpanel/orm/updates" -mindepth 1 -maxdepth 1 -name 'transaction.*' -print -quit)" ]] || {
        printf 'Conflict was overwritten or recovery material was not retained.\n' >&2
        cat "$test_root/$conflict_kind.out" >&2
        exit 1
    }
done

fi

if [[ "$scenario_group" == all || "$scenario_group" == recovery ]]; then
mark_checkpoint 'interrupted update and recovery'
# SIGKILL the updater after an atomic file replacement but before its next
# journal checkpoint. The transaction must remain recoverable and retries must
# not treat the partial installation as a completed release.
prepare_installation "$target_root" "$manifest" 'application_discovery'
adopt_file="$target_root$(awk -F'|' '$1 == "application_discovery" { print $3 }' "$repo_root/packaging/release-install-map.txt")"
perl -pe 's/\r?\n/\r\n/g' "$adopt_file" >"$adopt_file.next"
mv -- "$adopt_file.next" "$adopt_file"
chmod 644 "$adopt_file"
real_mv="$(command -v mv)"
crash_bin="$helper_root/crash-bin"
mkdir -m 0700 "$crash_bin"
cat >"$crash_bin/mv" <<'SH'
#!/usr/bin/env bash
set -e
source_path="${@: -2:1}"
"$TEST_REAL_MV" "$@"
case "$source_path" in
    */.orm-update.*)
        if [[ ! -e "$TEST_CRASH_MARKER" ]]; then
            printf '%s\n' "$$" >"$TEST_CRASH_WRAPPER_PID"
            : >"$TEST_CRASH_MARKER"
            while :; do sleep 1; done
        fi
        ;;
esac
SH
chmod 0755 "$crash_bin/mv"
marker="$test_root/crash-marker"
wrapper_pid_file="$test_root/crash-wrapper-pid"
manifest_before_interrupt="$(sha256sum "$manifest" | awk '{print $1}')"
adopt_file="$target_root$(awk -F'|' '$1 == "application_discovery" { print $3 }' "$repo_root/packaging/release-install-map.txt")"
adopt_digest_before_interrupt="$(sha256sum "$adopt_file" | awk '{print $1}')"
original_install_tree="$(tree_snapshot "$target_root")"
mark_checkpoint 'waiting for interrupted updater'
env -i PATH="$crash_bin:$PATH" ORM_LIFECYCLE_LOCK="$ORM_LIFECYCLE_LOCK" TEST_REAL_MV="$real_mv" TEST_CRASH_MARKER="$marker" \
    TEST_CRASH_WRAPPER_PID="$wrapper_pid_file" setsid bash "$repo_root/packaging/apply-release.sh" \
    "$metadata" "$signature" "$artifact" "$key_dir" "$installed_version" "$manifest" "$target_root" \
    >"$test_root/interrupted-apply.out" 2>&1 &
apply_pid=$!
marker_deadline=$((SECONDS + 600))
marker_failure=''
while [[ ! -f "$marker" ]]; do
    apply_state="$(ps -o stat= -p "$apply_pid" 2>/dev/null | tr -d '[:space:]')" || apply_state=''
    if [[ -z "$apply_state" || "$apply_state" == Z* ]]; then
        marker_failure='the updater exited before the atomic-replacement marker'
        break
    fi
    if ((SECONDS >= marker_deadline)); then
        marker_failure='the updater did not reach the atomic-replacement marker within 600 seconds'
        break
    fi
    sleep 1
done
[[ -f "$marker" && -f "$wrapper_pid_file" ]] || {
    kill -KILL -- "-$apply_pid" 2>/dev/null || true
    printf 'release apply interruption fixture failed: %s.\n' "${marker_failure:-marker wrapper identity missing}" >&2
    cat "$test_root/interrupted-apply.out" >&2
    exit 1
}
crash_pgid="$(ps -o pgid= -p "$(cat "$wrapper_pid_file")" | tr -d '[:space:]')"
[[ "$crash_pgid" =~ ^[1-9][0-9]*$ ]] || {
    kill -KILL -- "-$apply_pid" 2>/dev/null || true
    printf 'could not identify the isolated release-apply process group.\n' >&2
    exit 1
}
kill -KILL -- "-$crash_pgid"
set +e
wait "$apply_pid"
interruption_status=$?
set -e
finished_apply_group="$apply_pid"
apply_pid=''
for ((attempt = 0; attempt < 50; attempt += 1)); do
    group_has_live_processes "$finished_apply_group" || break
    sleep 0.1
done
if group_has_live_processes "$finished_apply_group"; then
    isolated_group_uncertain=1
    printf 'interrupted updater descendants did not exit after group termination.\n' >&2
    exit 1
fi
mark_checkpoint 'validating retained interruption state'
[[ "$interruption_status" -ne 0 ]] || {
    printf 'the interrupted release process unexpectedly reported success.\n' >&2
    exit 1
}
interrupted_workspace="$(find "$target_root/var/cpanel/orm/updates" -mindepth 1 -maxdepth 1 -type d -name 'transaction.*' -print -quit)"
[[ -n "$interrupted_workspace" && -d "$interrupted_workspace" \
    && "$(stat -c '%u:%a' "$interrupted_workspace")" == 0:700 \
    && -f "$interrupted_workspace/journal" \
    && "$(stat -c '%u:%a' "$interrupted_workspace/journal")" == 0:600 \
    && -f "$interrupted_workspace/install-manifest.old" \
    && "$(sha256sum "$interrupted_workspace/install-manifest.old" | awk '{print $1}')" == "$manifest_before_interrupt" \
    && -f "$interrupted_workspace/backup/cpanel_entry" ]] || {
    printf 'process interruption did not retain a protected journal and replaced-file backup.\n' >&2
    exit 1
}
grep -Fqx 'phase|applying' "$interrupted_workspace/journal" || {
    printf 'interrupted transaction journal did not preserve its in-progress phase.\n' >&2
    exit 1
}
grep -Fq 'application_discovery|normalize|' "$interrupted_workspace/journal" || {
    printf 'interrupted transaction did not preserve its normalized-file action in the journal.\n' >&2
    exit 1
}
[[ "$(orm_install_manifest_version "$manifest")" == "$installed_version" \
    && "$(sha256sum "$manifest" | awk '{print $1}')" == "$manifest_before_interrupt" ]] || {
    printf 'process interruption unexpectedly advanced the installed package version.\n' >&2
    exit 1
}
[[ "$(cat "$target_root/etc/orm-instances/ormfixture.json")" == account-state-fixture \
    && "$(cat "$target_root/var/lib/orm-instances/ormfixture/dump.rdb")" == redis-rdb-fixture \
    && "$(cat "$target_root/var/cpanel/orm/provider-backend-policy")" == podman ]] || {
    printf 'process interruption changed account state, Redis data, or backend selection.\n' >&2
    exit 1
}
if grep -q '"outcome":"success"' "$target_root/var/cpanel/orm/updates/update-audit.jsonl"; then
    printf 'process interruption recorded a successful update outcome.\n' >&2
    exit 1
fi
mark_checkpoint 'verifying interrupted retry refusal'
before_retry="$(tree_snapshot "$target_root")"
if bash "$repo_root/packaging/apply-release.sh" "$metadata" "$signature" "$artifact" "$key_dir" \
    "$installed_version" "$manifest" "$target_root" >"$test_root/interrupted-retry.out" 2>&1; then
    printf 'release apply retried against an interrupted transaction.\n' >&2
    exit 1
fi
[[ "$before_retry" == "$(tree_snapshot "$target_root")" ]] || {
    printf 'retry after interruption changed the partially applied installation.\n' >&2
    exit 1
}
grep -q 'failed integrity validation\|unfinished updater transaction' "$test_root/interrupted-retry.out" || {
    printf 'retry after interruption did not fail closed on the partial install or retained journal.\n' >&2
    cat "$test_root/interrupted-retry.out" >&2
    exit 1
}

# Recovery requires an exact preview and explicit transaction ID. The hard-kill
# point is between atomic replacement and its journal checkpoint.
mark_checkpoint 'inspecting complete-phase candidate without mutation'
complete_root="$test_root/complete-inspection"
cp -a -- "$target_root" "$complete_root"
complete_workspace="$complete_root/var/cpanel/orm/updates/$(basename -- "$interrupted_workspace")"
sed -i 's/^phase|.*/phase|complete/' "$complete_workspace/journal"
while IFS='|' read -r key action source target mode digest previous; do
    [[ "$key" == whm_appconfig ]] && continue
    mkdir -p -- "$(dirname -- "$complete_root$target")"
    install -m "$mode" -- "$release_root/$source" "$complete_root$target"
done <"$complete_workspace/actions.txt"
{
    printf 'orm-install-manifest-v3\nversion|%s\n' "$release_version"
    while IFS='|' read -r key action source target mode digest previous; do
        [[ "$key" != whm_appconfig ]] || digest="$(awk -F'|' '$1 == "whm_appconfig" { print $3 }' "$complete_workspace/install-manifest.old")"
        printf '%s|%s|%s|%s\n' "$key" "$mode" "$digest" "$target"
    done <"$complete_workspace/actions.txt"
} >"$complete_root${ORM_INSTALL_MANIFEST}"
chmod 0600 "$complete_root${ORM_INSTALL_MANIFEST}"
before_complete="$(tree_snapshot "$complete_root")"
bash "$repo_root/packaging/recover-release.sh" --preview "$(basename -- "$complete_workspace")" "$complete_root" >"$test_root/complete-preview.out" 2>&1 \
    || { cat "$test_root/complete-preview.out" >&2; exit 1; }
grep -q 'does not verify audit, broker state, durability, or commit' "$test_root/complete-preview.out" || exit 1
if bash "$repo_root/packaging/recover-release.sh" --confirm "$(basename -- "$complete_workspace")" "$complete_root" >/dev/null 2>&1; then
    printf 'complete-phase rollback was accepted.\n' >&2; exit 1
fi
[[ "$before_complete" == "$(tree_snapshot "$complete_root")" ]] || { printf 'complete inspection changed the fixture.\n' >&2; exit 1; }
appconfig_target="$(awk -F'|' '$1 == "whm_appconfig" { print $4 }' "$complete_workspace/actions.txt")"
appconfig_mode="$(awk -F'|' '$1 == "whm_appconfig" { print $5 }' "$complete_workspace/actions.txt")"
chmod 0666 "$complete_root$appconfig_target"
if bash "$repo_root/packaging/recover-release.sh" --preview "$(basename -- "$complete_workspace")" "$complete_root" >/dev/null 2>&1; then
    printf 'complete inspection accepted unsafe AppConfig mode.\n' >&2; exit 1
fi
chmod "$appconfig_mode" "$complete_root$appconfig_target"
ln "$complete_root$appconfig_target" "$complete_root$appconfig_target.hardlink"
if bash "$repo_root/packaging/recover-release.sh" --preview "$(basename -- "$complete_workspace")" "$complete_root" >/dev/null 2>&1; then
    printf 'complete inspection accepted hard-linked AppConfig.\n' >&2; exit 1
fi
rm -- "$complete_root$appconfig_target.hardlink"
printf 'unexpected content\n' >"$complete_root$first_target"
if bash "$repo_root/packaging/recover-release.sh" --preview "$(basename -- "$complete_workspace")" "$complete_root" >/dev/null 2>&1; then
    printf 'complete inspection accepted a mismatched candidate.\n' >&2; exit 1
fi
# Model a helper replacement in a copy of the real interrupted transaction.
# The apply fixture intentionally refuses native changes requiring maintenance,
# so the extra action and matching prior manifest/backup are synthetic.
mark_checkpoint 'recovering a mixed native-helper update with a completed native job'
mixed_root="$test_root/mixed-native-recovery"
cp -a -- "$target_root" "$mixed_root"
mixed_workspace="$mixed_root/var/cpanel/orm/updates/$(basename -- "$interrupted_workspace")"
mixed_manifest="$mixed_root${ORM_INSTALL_MANIFEST}"
mixed_native="$mixed_root/usr/local/cpanel/3rdparty/orm/bin/native_package_cli.py"
mixed_state="$mixed_root/var/cpanel/orm/native-install"
mkdir -m 0700 "$mixed_state"
: >"$mixed_state/lock"
chmod 0600 "$mixed_state/lock"
printf '{"id":"%s","manifest_sha256":"%s","schema":1,"state":"succeeded"}\n' \
    "$(printf '%032d' 0)" "$(printf '%064d' 0)" >"$mixed_state/state.json"
chmod 0600 "$mixed_state/state.json"
printf '# previous native CLI\n' >"$mixed_workspace/backup/native_install_cli"
chmod 0755 "$mixed_workspace/backup/native_install_cli"
mixed_old_digest="$(sha256sum "$mixed_workspace/backup/native_install_cli" | awk '{print $1}')"
for file in "$mixed_manifest" "$mixed_workspace/install-manifest.old"; do
    awk -F'|' -v OFS='|' -v digest="$mixed_old_digest" '$1 == "native_install_cli" { $3=digest } { print }' "$file" >"$file.next"
    mv -- "$file.next" "$file"
    chmod 0600 "$file"
done
for file in "$mixed_workspace/actions.txt" "$mixed_workspace/journal"; do
    sed -i 's/^native_install_cli|unchanged|/native_install_cli|replace|/' "$file"
    chmod 0600 "$file"
done
if orm_native_install_is_idle "$mixed_root"; then
    printf 'ordinary packaging accepted a helper that differs from its manifest.\n' >&2; exit 1
fi
printf '# unexpected helper drift\n' >"$mixed_native"
if bash "$repo_root/packaging/recover-release.sh" --confirm "$(basename -- "$mixed_workspace")" "$mixed_root" >/dev/null 2>&1; then
    printf 'recovery accepted an unexpected native helper digest.\n' >&2; exit 1
fi
install -m 0755 "$release_root/bin/native_package_cli.py" "$mixed_native"
sed -i 's/"state":"succeeded"/"state":"running"/' "$mixed_state/state.json"
if bash "$repo_root/packaging/recover-release.sh" --confirm "$(basename -- "$mixed_workspace")" "$mixed_root" >/dev/null 2>&1; then
    printf 'recovery accepted an active native package job.\n' >&2; exit 1
fi
sed -i 's/"state":"running"/"state":"succeeded"/' "$mixed_state/state.json"
bash "$repo_root/packaging/recover-release.sh" --preview "$(basename -- "$mixed_workspace")" "$mixed_root" >/dev/null
bash "$repo_root/packaging/recover-release.sh" --confirm "$(basename -- "$mixed_workspace")" "$mixed_root" >/dev/null
[[ "$(sha256sum "$mixed_native" | awk '{print $1}')" == "$mixed_old_digest" ]] || {
    printf 'recovery did not restore the previous native helper.\n' >&2; exit 1
}
orm_native_install_is_idle "$mixed_root" || { printf 'restored native state is not idle.\n' >&2; exit 1; }

mark_checkpoint 'previewing interrupted release recovery'
if ! bash "$repo_root/packaging/recover-release.sh" --preview "$(basename -- "$interrupted_workspace")" "$target_root" >"$test_root/recovery-preview.out" 2>&1; then
    cat "$test_root/recovery-preview.out" >&2
    exit 1
fi
grep -q 'No files changed' "$test_root/recovery-preview.out" || {
    printf 'recovery preview did not report its read-only validation.\n' >&2
    cat "$test_root/recovery-preview.out" >&2
    exit 1
}
printf 'operator edit\n' >"$target_root$first_target"
mark_checkpoint 'refusing recovery for an unexpected target digest'
unknown_target_snapshot="$(tree_snapshot "$target_root")"
if bash "$repo_root/packaging/recover-release.sh" --preview "$(basename -- "$interrupted_workspace")" "$target_root" >"$test_root/recovery-conflict.out" 2>&1; then
    printf 'recovery accepted a target with an unknown digest.\n' >&2
    exit 1
fi
[[ "$(tree_snapshot "$target_root")" == "$unknown_target_snapshot" ]] || {
    printf 'failed recovery preflight changed the operator-edited target or other fixture state.\n' >&2
    exit 1
}
first_source="$(awk -F'|' -v target="$first_target" '$3 == target { print $2 }' "$repo_root/packaging/release-install-map.txt")"
cp -- "$release_root/$first_source" "$target_root$first_target"
chmod 644 "$target_root$first_target"
mark_checkpoint 'refusing to retire rollback material when filesystem sync fails'
mkdir -p -- "$test_root/sync-fault-bin"
cat >"$test_root/sync-fault-bin/sync" <<'SH'
#!/usr/bin/env bash
exit 1
SH
chmod 0755 -- "$test_root/sync-fault-bin/sync"
if PATH="$test_root/sync-fault-bin:$PATH" bash "$repo_root/packaging/recover-release.sh" \
    --confirm "$(basename -- "$interrupted_workspace")" "$target_root" >"$test_root/sync-fault.out" 2>&1; then
    printf 'Recovery retired its workspace despite a filesystem sync failure.\n' >&2
    exit 1
fi
grep -q 'could not sync restored package files' "$test_root/sync-fault.out"
[[ -d "$interrupted_workspace" && -f "$interrupted_workspace/journal" ]]
mark_checkpoint 'confirming and verifying release recovery'
if ! bash "$repo_root/packaging/recover-release.sh" --confirm "$(basename -- "$interrupted_workspace")" "$target_root" >"$test_root/recovery.out" 2>&1; then
    cat "$test_root/recovery.out" >&2
    exit 1
fi
[[ "$(tree_snapshot "$target_root")" == "$original_install_tree" \
    && "$(orm_install_manifest_version "$manifest")" == "$installed_version" \
    && "$(sha256sum "$manifest" | awk '{print $1}')" == "$manifest_before_interrupt" ]] || {
    printf 'recovery did not restore the original managed package and manifest exactly.\n' >&2
    cat "$test_root/recovery.out" >&2
    exit 1
}
[[ "$(sha256sum "$adopt_file" | awk '{print $1}')" == "$adopt_digest_before_interrupt" ]] || {
    printf 'recovery did not restore the original CRLF bytes for the normalized file.\n' >&2
    exit 1
}
[[ -z "$(find "$target_root/var/cpanel/orm/updates" -mindepth 1 -maxdepth 1 -name 'transaction.*' -print -quit)" ]] || {
    printf 'verified recovery left the transaction workspace behind.\n' >&2
    exit 1
}
grep -q '"outcome":"rolled_back"' "$target_root/var/cpanel/orm/updates/update-audit.jsonl" || {
    printf 'recovery did not append a rollback outcome.\n' >&2
    exit 1
}
[[ "$(grep -c '"outcome":"rolled_back"' "$target_root/var/cpanel/orm/updates/update-audit.jsonl")" -eq 1 ]] || {
    printf 'recovery wrote duplicate rollback audit outcomes.\n' >&2
    exit 1
}
if bash "$repo_root/packaging/recover-release.sh" --confirm "$(basename -- "$interrupted_workspace")" "$target_root" >"$test_root/recovery-repeat.out" 2>&1; then
    printf 'recovery accepted an already removed transaction ID.\n' >&2
    exit 1
fi
[[ "$(tree_snapshot "$target_root")" == "$original_install_tree" ]] || {
    printf 'a repeated recovery attempt changed the restored installation.\n' >&2
    exit 1
}
[[ "$(cat "$target_root/etc/orm-instances/ormfixture.json")" == account-state-fixture \
    && "$(cat "$target_root/var/lib/orm-instances/ormfixture/dump.rdb")" == redis-rdb-fixture \
    && "$(cat "$target_root/var/cpanel/orm/provider-backend-policy")" == podman ]] || {
    printf 'recovery changed account state, Redis data, or backend selection.\n' >&2
    exit 1
}

fi

if [[ "$scenario_group" == all || "$scenario_group" == appconfig ]]; then
mark_checkpoint 'AppConfig apply and rollback'
# AppConfig changes use cPanel's registration utilities and survive both
# ordinary failures and a process death in the unregister/register gap.
appconfig_version='0.3.0'
appconfig_root="$test_root/orm-$appconfig_version"
appconfig_artifact="$test_root/orm-$appconfig_version.tar.gz"
appconfig_metadata="$test_root/orm-$appconfig_version.metadata"
appconfig_signature="$test_root/orm-$appconfig_version.sig"
mkdir -m 0700 "$appconfig_root"
cp -a "$release_root/." "$appconfig_root/"
sed -i 's#^entryurl=/cgi/addon_open_redis_manager.php$#entryurl=addon_open_redis_manager.php#' \
    "$appconfig_root/packaging/whm/open_redis_manager.conf"
printf '%s\n' "$appconfig_version" >"$appconfig_root/VERSION"
tar -czf "$appconfig_artifact" -C "$test_root" "orm-$appconfig_version"
appconfig_artifact_size="$(stat -c '%s' "$appconfig_artifact")"
appconfig_artifact_digest="$(sha256sum "$appconfig_artifact" | awk '{print $1}')"
{
    printf 'orm-release-metadata-v2\n'
    printf 'product|orm\nkey_id|test-release\nversion|%s\nchannel|stable\nsource_commit|0000000000000000000000000000000000000002\nstate_migrations|none\n' \
        "$appconfig_version"
    printf 'artifact|orm-%s.tar.gz\nartifact_size|%s\nartifact_sha256|%s\n' \
        "$appconfig_version" "$appconfig_artifact_size" "$appconfig_artifact_digest"
    printf 'min_from_version|%s\nmax_from_version|%s\n' "$installed_version" "$installed_version"
    printf 'created_at|%s\nexpires_at|%s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
        "$(date -u -d '+30 days' '+%Y-%m-%dT%H:%M:%SZ')"
} >"$appconfig_metadata"
chmod 0600 "$appconfig_metadata"
openssl dgst -sha256 -sign "$private_key" -out "$appconfig_signature" "$appconfig_metadata"
chmod 0600 "$appconfig_signature"
appconfig_target="$target_root/var/cpanel/apps/open_redis_manager.conf"
registered_marker="$target_root/.orm-test/registered"

mark_checkpoint 'applying a changed WHM AppConfig'
prepare_installation "$target_root" "$manifest"
if ! bash "$repo_root/packaging/apply-release.sh" "$appconfig_metadata" "$appconfig_signature" \
    "$appconfig_artifact" "$key_dir" "$installed_version" "$manifest" "$target_root" \
    >"$test_root/appconfig-success.out" 2>&1; then
    cat "$test_root/appconfig-success.out" >&2
    exit 1
fi
cmp -s "$appconfig_target" <(cat "$appconfig_root/packaging/whm/open_redis_manager.conf"; printf '\nname=open_redis_manager\n') \
    && [[ -f "$registered_marker" && "$(orm_install_manifest_version "$manifest")" == "$appconfig_version" \
        && "$(awk -F'|' '$1 == "whm_appconfig" { print $3 }' "$manifest")" == "$(sha256sum "$appconfig_target" | awk '{print $1}')" ]] || {
    printf 'signed update did not install and manifest the registered WHM AppConfig candidate.\n' >&2
    cat "$test_root/appconfig-success.out" >&2
    exit 1
}
orm_appconfig_source_matches "$appconfig_target" "$appconfig_root/packaging/whm/open_redis_manager.conf" || {
    printf 'registered AppConfig does not match the signed candidate source.\n' >&2
    exit 1
}
if orm_appconfig_matches_package "$appconfig_target"; then
    printf 'current-package AppConfig check accepted a configuration that differs from the bundled template.\n' >&2
    exit 1
fi

# A target change after the locked preview is observed by the AppConfig
# utility check and must fail closed without replacing the concurrent bytes.
mark_checkpoint 'rejecting a concurrent WHM AppConfig target change'
prepare_installation "$target_root" "$manifest"
before_concurrent_manifest="$(sha256sum "$manifest" | awk '{print $1}')"
before_concurrent_tree="$(tree_snapshot "$target_root")"
concurrent_appconfig_before="$(cat "$appconfig_target")"
expected_concurrent_appconfig="${concurrent_appconfig_before}"$'\nconcurrent_target_change=1'
: >"$target_root/.orm-test/mutate-after-registration-once"
if bash "$repo_root/packaging/apply-release.sh" "$appconfig_metadata" "$appconfig_signature" \
    "$appconfig_artifact" "$key_dir" "$installed_version" "$manifest" "$target_root" \
    >"$test_root/appconfig-concurrent-change.out" 2>&1; then
    printf 'AppConfig update accepted a target changed after its locked preview.\n' >&2
    exit 1
fi
[[ -f "$registered_marker" \
    && "$(sha256sum "$manifest" | awk '{print $1}')" == "$before_concurrent_manifest" \
    && "$(cat "$appconfig_target")" == "$expected_concurrent_appconfig" ]] || {
    printf 'concurrent AppConfig change did not remain visible with the prior manifest intact.\n' >&2
    cat "$test_root/appconfig-concurrent-change.out" >&2
    exit 1
}
if [[ "$(tree_snapshot "$target_root")" == "$before_concurrent_tree" ]]; then
    printf 'concurrent AppConfig fixture did not change its target.\n' >&2
    exit 1
fi

for failure in fail-unregister-once fail-unregister-after-once fail-register-once \
    fail-register-after-once fail-restart-once fail-restart-after-once \
    registration-indeterminate-after-unregister-once; do
    mark_checkpoint "rolling back AppConfig $failure"
    prepare_installation "$target_root" "$manifest"
    before_manifest="$(sha256sum "$manifest" | awk '{print $1}')"
    before_appconfig="$(sha256sum "$appconfig_target" | awk '{print $1}')"
    : >"$target_root/.orm-test/$failure"
    if [[ "$failure" == fail-restart-after-once ]]; then
        export ORM_TEST_REQUIRE_SECOND_RESTART_RESTORED_TARGET="$target_root$first_target"
        export ORM_TEST_REQUIRE_SECOND_RESTART_RESTORED_CONTENT='old cpanel_entry revision'
    else
        unset ORM_TEST_REQUIRE_SECOND_RESTART_RESTORED_TARGET ORM_TEST_REQUIRE_SECOND_RESTART_RESTORED_CONTENT
    fi
    if bash "$repo_root/packaging/apply-release.sh" "$appconfig_metadata" "$appconfig_signature" \
        "$appconfig_artifact" "$key_dir" "$installed_version" "$manifest" "$target_root" \
        >"$test_root/$failure.out" 2>&1; then
        printf 'AppConfig update ignored injected cPanel failure: %s\n' "$failure" >&2
        exit 1
    fi
    unset ORM_TEST_REQUIRE_SECOND_RESTART_RESTORED_TARGET ORM_TEST_REQUIRE_SECOND_RESTART_RESTORED_CONTENT
    [[ -f "$registered_marker" && "$(sha256sum "$appconfig_target" | awk '{print $1}')" == "$before_appconfig" \
        && "$(sha256sum "$manifest" | awk '{print $1}')" == "$before_manifest" \
        && -z "$(find "$target_root/var/cpanel/orm/updates" -mindepth 1 -maxdepth 1 -name 'transaction.*' -print -quit)" ]] || {
        printf 'AppConfig failure did not restore the registration and manifest: %s\n' "$failure" >&2
        cat "$test_root/$failure.out" >&2
        exit 1
    }
done

mark_checkpoint 'retaining candidate AppConfig when ordinary rollback fails'
prepare_installation "$target_root" "$manifest"
before_manifest="$(sha256sum "$manifest" | awk '{print $1}')"
before_appconfig="$(sha256sum "$appconfig_target" | awk '{print $1}')"
original_appconfig_install_tree="$(tree_snapshot "$target_root")"
expected_candidate_appconfig="$(orm_appconfig_rendered_digest "$appconfig_root/packaging/whm/open_redis_manager.conf")"
: >"$target_root/.orm-test/fail-restart-after-once"
real_mv="$(command -v mv)"
mv() {
    local source_path target_path
    source_path="${@: -2:1}"
    target_path="${@: -1}"
    if [[ "$target_path" == "$TEST_FAIL_ROLLBACK_MV_TARGET" \
        && "$source_path" == */.orm-update-rollback.* \
        && ! -e "$TEST_FAIL_ROLLBACK_MV_USED" ]]; then
        : >"$TEST_FAIL_ROLLBACK_MV_USED"
        return 73
    fi
    "$TEST_REAL_MV" "$@"
}
export -f mv
export TEST_REAL_MV="$real_mv"
export TEST_FAIL_ROLLBACK_MV_TARGET="$target_root$version_target"
export TEST_FAIL_ROLLBACK_MV_USED="$test_root/fail-rollback-mv-used"
export ORM_TEST_REQUIRE_SECOND_RESTART_RESTORED_TARGET="$target_root$version_target"
export ORM_TEST_REQUIRE_SECOND_RESTART_RESTORED_CONTENT="$installed_version"
if bash "$repo_root/packaging/apply-release.sh" "$appconfig_metadata" "$appconfig_signature" \
    "$appconfig_artifact" "$key_dir" "$installed_version" "$manifest" "$target_root" \
    >"$test_root/ordinary-rollback-failure.out" 2>&1; then
    printf 'AppConfig transaction unexpectedly completed despite the injected rollback failure.\n' >&2
    exit 1
fi
unset TEST_REAL_MV TEST_FAIL_ROLLBACK_MV_TARGET TEST_FAIL_ROLLBACK_MV_USED \
    ORM_TEST_REQUIRE_SECOND_RESTART_RESTORED_TARGET ORM_TEST_REQUIRE_SECOND_RESTART_RESTORED_CONTENT
unset -f mv
interrupted_appconfig_workspace="$(find "$target_root/var/cpanel/orm/updates" -mindepth 1 -maxdepth 1 \
    -type d -name 'transaction.*' -print -quit)"
[[ -f "$test_root/fail-rollback-mv-used" && -n "$interrupted_appconfig_workspace" \
    && -f "$registered_marker" \
    && "$(sha256sum "$appconfig_target" | awk '{print $1}')" == "$expected_candidate_appconfig" \
    && "$(cat "$target_root$version_target")" == "$appconfig_version" \
    && "$(sha256sum "$manifest" | awk '{print $1}')" == "$before_manifest" \
    && "$(cat "$target_root/.orm-test/restart-count")" == 1 ]] || {
    printf 'incomplete ordinary rollback switched AppConfig or failed to retain recovery material.\n' >&2
    cat "$test_root/ordinary-rollback-failure.out" >&2
    exit 1
}
transaction_name="$(basename "$interrupted_appconfig_workspace")"
bash "$repo_root/packaging/recover-release.sh" --preview "$transaction_name" "$target_root" \
    >"$test_root/ordinary-rollback-recovery-preview.out" 2>&1 || {
    cat "$test_root/ordinary-rollback-recovery-preview.out" >&2
    exit 1
}
export ORM_TEST_REQUIRE_RESTORED_TARGET="$target_root$version_target"
export ORM_TEST_REQUIRE_RESTORED_CONTENT="$installed_version"
bash "$repo_root/packaging/recover-release.sh" --confirm "$transaction_name" "$target_root" \
    >"$test_root/ordinary-rollback-recovery-confirm.out" 2>&1 || {
    cat "$test_root/ordinary-rollback-recovery-confirm.out" >&2
    exit 1
}
unset ORM_TEST_REQUIRE_RESTORED_TARGET ORM_TEST_REQUIRE_RESTORED_CONTENT
rm -f -- "$target_root/.orm-test/restart-count"
[[ -f "$registered_marker" && -f "$appconfig_target" \
    && "$(sha256sum "$appconfig_target" | awk '{print $1}')" == "$before_appconfig" \
    && "$(cat "$target_root$version_target")" == "$installed_version" \
    && "$(sha256sum "$manifest" | awk '{print $1}')" == "$before_manifest" \
    && -z "$(find "$target_root/var/cpanel/orm/updates" -mindepth 1 -maxdepth 1 -name 'transaction.*' -print -quit)" \
    && "$(tree_snapshot "$target_root")" == "$original_appconfig_install_tree" ]] || {
    printf 'recovery after ordinary rollback failure did not restore the exact original package.\n' >&2
    cat "$test_root/ordinary-rollback-recovery-confirm.out" >&2
    exit 1
}

mark_checkpoint 'rejecting indeterminate AppConfig registration'
prepare_installation "$target_root" "$manifest"
before_manifest="$(sha256sum "$manifest" | awk '{print $1}')"
before_appconfig="$(sha256sum "$appconfig_target" | awk '{print $1}')"
: >"$target_root/.orm-test/registration-indeterminate-once"
if bash "$repo_root/packaging/apply-release.sh" "$appconfig_metadata" "$appconfig_signature" \
    "$appconfig_artifact" "$key_dir" "$installed_version" "$manifest" "$target_root" \
    >"$test_root/registration-indeterminate.out" 2>&1; then
    printf 'AppConfig update accepted an indeterminate registration result.\n' >&2
    exit 1
fi
[[ -f "$registered_marker" && "$(sha256sum "$appconfig_target" | awk '{print $1}')" == "$before_appconfig" \
    && "$(sha256sum "$manifest" | awk '{print $1}')" == "$before_manifest" \
    && -z "$(find "$target_root/var/cpanel/orm/updates" -mindepth 1 -maxdepth 1 -name 'transaction.*' -print -quit)" ]] || {
    printf 'indeterminate registration check changed AppConfig or its manifest.\n' >&2
    cat "$test_root/registration-indeterminate.out" >&2
    exit 1
}

mark_checkpoint 'recovering an interrupted AppConfig registration'
prepare_installation "$target_root" "$manifest"
: >"$target_root/.orm-test/kill-after-unregister-once"
if bash "$repo_root/packaging/apply-release.sh" "$appconfig_metadata" "$appconfig_signature" \
    "$appconfig_artifact" "$key_dir" "$installed_version" "$manifest" "$target_root" \
    >"$test_root/appconfig-interrupted.out" 2>&1; then
    printf 'AppConfig transaction unexpectedly survived the injected process death.\n' >&2
    exit 1
fi
interrupted_appconfig_workspace="$(find "$target_root/var/cpanel/orm/updates" -mindepth 1 -maxdepth 1 \
    -type d -name 'transaction.*' -print -quit)"
[[ -n "$interrupted_appconfig_workspace" && ! -e "$appconfig_target" && ! -L "$appconfig_target" \
    && ! -e "$registered_marker" && -f "$interrupted_appconfig_workspace/backup/whm_appconfig" ]] || {
    printf 'process death did not retain the AppConfig rollback material and unregister gap.\n' >&2
    exit 1
}
transaction_name="$(basename "$interrupted_appconfig_workspace")"
bash "$repo_root/packaging/recover-release.sh" --preview "$transaction_name" "$target_root" \
    >"$test_root/appconfig-recovery-preview.out" 2>&1 || {
    cat "$test_root/appconfig-recovery-preview.out" >&2
    exit 1
}
export ORM_TEST_REQUIRE_RESTORED_TARGET="$target_root$first_target"
export ORM_TEST_REQUIRE_RESTORED_CONTENT='old cpanel_entry revision'
bash "$repo_root/packaging/recover-release.sh" --confirm "$transaction_name" "$target_root" \
    >"$test_root/appconfig-recovery-confirm.out" 2>&1 || {
    cat "$test_root/appconfig-recovery-confirm.out" >&2
    exit 1
}
unset ORM_TEST_REQUIRE_RESTORED_TARGET ORM_TEST_REQUIRE_RESTORED_CONTENT
[[ -f "$registered_marker" && -f "$appconfig_target" \
    && "$(sha256sum "$appconfig_target" | awk '{print $1}')" == "$(awk -F'|' '$1 == "whm_appconfig" { print $3 }' "$manifest")" \
    && "$(orm_install_manifest_version "$manifest")" == "$installed_version" ]] || {
    printf 'AppConfig recovery did not restore the prior registered configuration.\n' >&2
    cat "$test_root/appconfig-recovery-confirm.out" >&2
    exit 1
}

mark_checkpoint 'recovering an interrupted AppConfig registration after register'
prepare_installation "$target_root" "$manifest"
before_manifest="$(sha256sum "$manifest" | awk '{print $1}')"
before_appconfig="$(sha256sum "$appconfig_target" | awk '{print $1}')"
original_appconfig_install_tree="$(tree_snapshot "$target_root")"
expected_candidate_appconfig="$(orm_appconfig_rendered_digest "$appconfig_root/packaging/whm/open_redis_manager.conf")"
: >"$target_root/.orm-test/kill-after-register-once"
if bash "$repo_root/packaging/apply-release.sh" "$appconfig_metadata" "$appconfig_signature" \
    "$appconfig_artifact" "$key_dir" "$installed_version" "$manifest" "$target_root" \
    >"$test_root/appconfig-registered-interrupted.out" 2>&1; then
    printf 'AppConfig transaction unexpectedly survived the injected post-register process death.\n' >&2
    exit 1
fi
interrupted_appconfig_workspace="$(find "$target_root/var/cpanel/orm/updates" -mindepth 1 -maxdepth 1 \
    -type d -name 'transaction.*' -print -quit)"
[[ -n "$interrupted_appconfig_workspace" && -f "$registered_marker" \
    && -f "$appconfig_target" && "$(sha256sum "$appconfig_target" | awk '{print $1}')" == "$expected_candidate_appconfig" \
    && "$(sha256sum "$manifest" | awk '{print $1}')" == "$before_manifest" \
    && -f "$interrupted_appconfig_workspace/backup/whm_appconfig" ]] || {
    printf 'post-register process death did not retain the candidate registration and rollback material.\n' >&2
    exit 1
}
transaction_name="$(basename "$interrupted_appconfig_workspace")"
bash "$repo_root/packaging/recover-release.sh" --preview "$transaction_name" "$target_root" \
    >"$test_root/appconfig-registered-recovery-preview.out" 2>&1 || {
    cat "$test_root/appconfig-registered-recovery-preview.out" >&2
    exit 1
}
export ORM_TEST_REQUIRE_RESTORED_TARGET="$target_root$first_target"
export ORM_TEST_REQUIRE_RESTORED_CONTENT='old cpanel_entry revision'
bash "$repo_root/packaging/recover-release.sh" --confirm "$transaction_name" "$target_root" \
    >"$test_root/appconfig-registered-recovery-confirm.out" 2>&1 || {
    cat "$test_root/appconfig-registered-recovery-confirm.out" >&2
    exit 1
}
unset ORM_TEST_REQUIRE_RESTORED_TARGET ORM_TEST_REQUIRE_RESTORED_CONTENT
[[ -f "$registered_marker" && -f "$appconfig_target" \
    && "$(sha256sum "$appconfig_target" | awk '{print $1}')" == "$before_appconfig" \
    && "$(sha256sum "$manifest" | awk '{print $1}')" == "$before_manifest" \
    && "$(orm_install_manifest_version "$manifest")" == "$installed_version" \
    && -z "$(find "$target_root/var/cpanel/orm/updates" -mindepth 1 -maxdepth 1 -name 'transaction.*' -print -quit)" \
    && "$(tree_snapshot "$target_root")" == "$original_appconfig_install_tree" ]] || {
    printf 'post-register process recovery did not restore the exact original package and AppConfig.\n' >&2
    printf 'registration-marker=%s appconfig-digest=%s expected-appconfig-digest=%s manifest-digest=%s expected-manifest-digest=%s version=%s transaction=%s\n' \
        "$([[ -f "$registered_marker" ]] && printf present || printf missing)" \
        "$(sha256sum "$appconfig_target" | awk '{print $1}')" "$before_appconfig" \
        "$(sha256sum "$manifest" | awk '{print $1}')" "$before_manifest" \
        "$(orm_install_manifest_version "$manifest")" \
        "$(find "$target_root/var/cpanel/orm/updates" -mindepth 1 -maxdepth 1 -name 'transaction.*' -print -quit)" >&2
    diff -u <(printf '%s\n' "$original_appconfig_install_tree") <(tree_snapshot "$target_root") || true
    cat "$test_root/appconfig-registered-recovery-confirm.out" >&2
    exit 1
}

fi

printf 'Signed release apply %s checks passed.\n' "$scenario_group"
