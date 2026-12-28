#!/usr/bin/env bash
set -Eeuo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/lib.sh"

orm_verify_jupiter_registration() {
    local -a test_root_args=()
    [[ -z "${TEST_ROOT:-}" ]] || test_root_args=(--test-root "$TEST_ROOT")
    python3 "$ORM_PACKAGE_ROOT/recover-legacy-upgrade.py" \
        --verify-jupiter-registration "${test_root_args[@]}"
}

orm_sync_jupiter_registration() {
    local dynamicui="$ORM_CPANEL_ROOT/base/frontend/$ORM_CPanel_THEME/dynamicui"
    sync -- "$dynamicui/dynamicui_open_redis_manager.conf" \
        "$dynamicui/dynamicui_group_orm_cache_control.conf" \
        && sync -f "$dynamicui"
}

retire_upgrade_workspace() {
    local tombstone="$ORM_UPDATE_STATE_ROOT/.cleanup-${workspace##*/}-$BASHPID-${RANDOM}${RANDOM}"
    [[ ! -e "$tombstone" && ! -L "$tombstone" ]] || return 1
    mv -- "$workspace" "$tombstone" || return 1
    sync -f "$ORM_UPDATE_STATE_ROOT" || {
        printf 'ORM upgrader: transaction is retired; hidden cleanup durability could not be confirmed at %s\n' \
            "$tombstone" >&2
        return 0
    }
    if [[ -n "${TEST_ROOT:-}" && "${ORM_TEST_UPGRADE_RETIRE_INTERRUPT_AFTER_RENAME:-0}" == 1 \
        && "${ORM_TEST_UPGRADE_RETIRE_INTERRUPT_TARGET_ROOT:-}" == "$TEST_ROOT" ]]; then
        kill -KILL "$$"
    fi
    if ! rm -rf -- "$tombstone"; then
        printf 'ORM upgrader: transaction is retired; hidden cleanup remains at %s\n' "$tombstone" >&2
        return 0
    fi
    sync -f "$ORM_UPDATE_STATE_ROOT" || \
        printf 'ORM upgrader: cleanup completed; state-directory sync could not be confirmed.\n' >&2
}

orm_cleanup_retired_upgrade_tombstones() {
    local -a test_root_args=()
    [[ -z "${TEST_ROOT:-}" ]] || test_root_args=(--test-root "$TEST_ROOT")
    python3 "$ORM_PACKAGE_ROOT/recover-legacy-upgrade.py" \
        --cleanup-tombstones "${test_root_args[@]}"
}

if [[ "${1:-}" == --help ]]; then
    printf 'Usage: sudo bash packaging/upgrade.sh\nUpgrades only an exact supported ORM v1 install; a verified current install is a no-op.\n'
    exit 0
fi
[[ $# -eq 0 ]] || orm_die 'unexpected arguments.'
orm_require_root_and_platform
orm_acquire_lifecycle_lock "$0" "$@"
orm_no_unresolved_uninstall_timer_journal || orm_die 'an unresolved uninstall timer journal requires explicit recovery or administrator review.'
orm_no_retained_update_transaction || orm_die 'a retained or unverifiable signed update transaction requires recovery review before packaging operations.'
command -v python3 >/dev/null 2>&1 || orm_die 'Python 3 is required to verify the generated cPanel registration safely.'
orm_cleanup_retired_upgrade_tombstones
orm_native_install_is_idle || orm_die 'native package job state is active or unverified; review it before packaging operations.'
if orm_installation_matches_current_package; then
    printf 'Open Redis Manager already matches this package; no legacy upgrade was needed.\n'
    exit 0
fi
orm_require_provider_event_tls

legacy_install_kind=identity
if [[ -e "$ORM_INSTALL_MANIFEST" || -L "$ORM_INSTALL_MANIFEST" ]]; then
    orm_validate_legacy_managed_v1 \
        || orm_die 'the installed managed v1 package does not exactly match the supported baseline; no files were changed.'
    legacy_install_kind=managed
else
    orm_validate_legacy_identity_v1 \
        || orm_die 'installed files do not exactly match the supported identity-only v1 baseline; no files were changed.'
    for path in "$ORM_INSTANCE_ROOT" "$ORM_INSTANCE_DATA"; do
        [[ ! -e "$path" && ! -L "$path" ]] \
            || orm_die "the identity-only v1 upgrade requires absent instance roots; refusing to touch: $path"
    done
fi

[[ -f "$ORM_APPCONFIG" && ! -L "$ORM_APPCONFIG" ]] \
    || orm_die 'the registered WHM AppConfig file is missing or unsafe.'
appconfig_owner="$(stat -c '%u' -- "$ORM_APPCONFIG")"
appconfig_mode="$(stat -c '%a' -- "$ORM_APPCONFIG")"
[[ "$appconfig_owner" == 0 ]] && (( (8#$appconfig_mode & 0022) == 0 )) \
    || orm_die 'the registered WHM AppConfig file has unsafe ownership or permissions.'
if [[ "$legacy_install_kind" == identity ]]; then
    orm_appconfig_matches_package "$ORM_APPCONFIG" \
        || orm_die 'the registered WHM AppConfig file differs from the supported v1 baseline.'
fi
if orm_registration_state; then
    :
else
    registration_status=$?
    [[ "$registration_status" -eq 1 ]] \
        || orm_die 'could not safely verify the WHM AppConfig registration state.'
    orm_die 'the WHM AppConfig registration is missing; refusing an incomplete install.'
fi
orm_verify_jupiter_registration

declare -A legacy_targets=()
if [[ "$legacy_install_kind" == managed ]]; then
    while IFS='|' read -r key source target mode expected_digest; do legacy_targets[$target]=1; done \
        < <(orm_legacy_managed_v1_file_map)
    legacy_targets[$ORM_INSTALL_MANIFEST]=1
else
    while IFS='|' read -r key target mode; do legacy_targets[$target]=1; done \
        < <(orm_legacy_identity_v1_file_map)
fi
while IFS='|' read -r key source target mode; do
    [[ -f "$source" && ! -L "$source" ]] || orm_die "package file is missing or unsafe: $source"
    if [[ -n "${legacy_targets[$target]+present}" ]]; then
        continue
    fi
    [[ ! -e "$target" && ! -L "$target" ]] \
        || orm_die "an unexpected ORM target already exists; refusing to overwrite it: $target"
done < <(orm_package_file_map)

if [[ -d "$ORM_3RDPARTY" && ! -L "$ORM_3RDPARTY" ]]; then
    while IFS= read -r path; do
        [[ -n "${legacy_targets[$path]+present}" ]] \
            || orm_die "an unmanifested file exists in the ORM package directory: $path"
    done < <(find "$ORM_3RDPARTY" -type f -o -type l)
else
    orm_die 'the expected ORM package directory is missing or unsafe.'
fi
package_root_owner="$(stat -c '%u' -- "$ORM_3RDPARTY")"
package_root_mode="$(stat -c '%a' -- "$ORM_3RDPARTY")"
[[ "$package_root_owner" == 0 ]] && (( (8#$package_root_mode & 0022) == 0 )) \
    || orm_die 'the ORM package directory has unsafe ownership or permissions.'
if [[ -d "$ORM_CPanel_LIVE" && ! -L "$ORM_CPanel_LIVE" ]]; then
    unexpected_cpanel_file="$(find "$ORM_CPanel_LIVE" -mindepth 1 ! -path "$ORM_CPanel_LIVE/index.live.php" -print -quit)"
    [[ -z "$unexpected_cpanel_file" ]] \
        || orm_die "an unmanifested file exists in the cPanel ORM directory: $unexpected_cpanel_file"
else
    orm_die 'the expected cPanel ORM directory is missing or unsafe.'
fi

capture_systemd_unit_state() {
    local unit="$1" enabled_name="$2" active_name="$3" enabled active
    enabled="$("$ORM_SYSTEMCTL" is-enabled "$unit" 2>/dev/null || true)"
    active="$("$ORM_SYSTEMCTL" is-active "$unit" 2>/dev/null || true)"
    case "$enabled" in
        enabled|enabled-runtime|disabled|static|indirect|masked|masked-runtime|linked|linked-runtime|alias|not-found) ;;
        *) return 1 ;;
    esac
    case "$active" in
        active|inactive|failed|unknown|not-found) ;;
        *) return 1 ;;
    esac
    printf -v "$enabled_name" '%s' "$enabled"
    printf -v "$active_name" '%s' "$active"
}

orm_prepare_maintenance_admission || orm_die 'the persistent broker-maintenance admission state is unavailable or unsafe.'
events_timer_enabled_before=''
events_timer_active_before=''
events_service_enabled_before=''
events_service_active_before=''
podman_timer_enabled_before=''
podman_timer_active_before=''
podman_service_enabled_before=''
podman_service_active_before=''
broker_socket_before_identity=absent
orm_capture_broker_state || orm_die 'could not determine the broker enabled and active state.'
capture_systemd_unit_state orm-provider-events.timer events_timer_enabled_before events_timer_active_before \
    || orm_die 'could not capture the provider-events timer state.'
capture_systemd_unit_state orm-provider-events.service events_service_enabled_before events_service_active_before \
    || orm_die 'could not capture the provider-events service state.'
capture_systemd_unit_state orm-podman-metrics.timer podman_timer_enabled_before podman_timer_active_before \
    || orm_die 'could not capture the Podman metrics timer state.'
capture_systemd_unit_state orm-podman-metrics.service podman_service_enabled_before podman_service_active_before \
    || orm_die 'could not capture the Podman metrics service state.'
orm_fleet_backup_package_mutation_ready \
    || orm_die 'fleet backup timer or job state is active, unresolved, or unverifiable; no package files were changed.'
if [[ "$ORM_BROKER_ACTIVE_BEFORE" == active ]]; then
    command -v ss >/dev/null 2>&1 || orm_die 'ss is required to drain broker requests without interrupting active operations.'
    [[ -S "$ORM_BROKER_SOCKET" && ! -L "$ORM_BROKER_SOCKET" ]] \
        || orm_die 'the active broker socket is missing or unsafe.'
    socket_identity="$(stat -c '%u:%a' -- "$ORM_BROKER_SOCKET")"
    runtime_identity="$(stat -c '%u:%a' -- "$(dirname -- "$ORM_BROKER_SOCKET")")"
    [[ "$socket_identity" == 0:666 && "$runtime_identity" == 0:755 ]] \
        || orm_die 'the active broker socket or runtime directory has unexpected ownership or permissions.'
    broker_socket_before_identity="$(stat -c '%d:%i:%u:%a' -- "$ORM_BROKER_SOCKET")"
elif [[ -e "$ORM_BROKER_SOCKET" || -L "$ORM_BROKER_SOCKET" ]]; then
    orm_die 'a broker socket exists while the broker service is inactive; refusing to replace a stale socket.'
fi

umask 077
workspace="$(mktemp -d "$ORM_UPDATE_STATE_ROOT/legacy-upgrade.XXXXXXXX")"
chmod 0700 -- "$workspace"
chown root:root -- "$workspace"
(umask 077; printf 'orm-legacy-upgrade-transaction-v1\nphase|snapshotting\n' >"$workspace/.journal-next")
chmod 0600 -- "$workspace/.journal-next"
chown root:root -- "$workspace/.journal-next"
sync -f "$workspace/.journal-next"
mv -f -- "$workspace/.journal-next" "$workspace/journal"
sync -f "$workspace"
journal_ready=1
backup_root="$workspace/backup"
candidate_root="$workspace/candidate"
mkdir -m 0700 -- "$backup_root" "$candidate_root"
runtime_paths_file="$workspace/runtime-paths"
runtime_before_file="$workspace/runtime-before"
: >"$runtime_paths_file"
: >"$runtime_before_file"
chmod 0600 -- "$runtime_paths_file" "$runtime_before_file"
export ORM_LEGACY_UPGRADE_RUNTIME_PATHS="$runtime_paths_file"
current_archive="$workspace/cpanel-current.tar.gz"
legacy_archive="$workspace/cpanel-identity-v1.tar.gz"
managed_legacy_archive="$workspace/cpanel-managed-v1.tar.gz"
rollback_archive="$legacy_archive"
cpanel_changed=0
broker_stopped=0
socket_quarantined=0
instance_roots_prepared=0
files_touched=0
upgrade_succeeded=0
provider_events_timer_started=0
podman_metrics_timer_started=0
keep_backup=0
quarantine_path=''
manifest_before_present=0
manifest_before_digest=absent
manifest_candidate_digest=''
broker_socket_quarantine_path=absent
appconfig_before_digest=''
appconfig_candidate_digest=''
cpanel_before_archive_digest=''
cpanel_candidate_archive_digest=''
write_upgrade_journal() {
    local phase="$1" journal_tmp key source target mode old_present old_mode old_digest candidate_digest
    local -A legacy_mode=()
    [[ "$phase" =~ ^[a-z_]+$ && -d "$workspace" && ! -L "$workspace" ]] || return 1
    if [[ "$legacy_install_kind" == managed ]]; then
        while IFS='|' read -r key source target mode digest; do legacy_mode[$key]="$mode"; done \
            < <(orm_legacy_managed_v1_file_map)
    else
        while IFS='|' read -r key target mode; do legacy_mode[$key]="$mode"; done \
            < <(orm_legacy_identity_v1_file_map)
    fi
    journal_tmp="$workspace/.journal-next"
    [[ ! -e "$journal_tmp" && ! -L "$journal_tmp" ]] || return 1
    {
        printf 'orm-legacy-upgrade-transaction-v1\n'
        printf 'phase|%s\n' "$phase"
        printf 'baseline|%s\n' "$legacy_install_kind"
        printf 'appconfig_before|%s\n' "$appconfig_before_digest"
        printf 'appconfig_candidate|%s\n' "$appconfig_candidate_digest"
        printf 'appconfig_registration_before|registered\n'
        printf 'cpanel_before_archive|%s\n' "$cpanel_before_archive_digest"
        printf 'cpanel_candidate_archive|%s\n' "$cpanel_candidate_archive_digest"
        printf 'manifest_before_present|%s\n' "$manifest_before_present"
        printf 'manifest_before_digest|%s\n' "$manifest_before_digest"
        printf 'manifest_candidate_digest|%s\n' "$manifest_candidate_digest"
        printf 'broker_socket_before_identity|%s\n' "$broker_socket_before_identity"
        printf 'broker_socket_quarantine_path|%s\n' "$broker_socket_quarantine_path"
        printf 'broker_enabled_before|%s\n' "$ORM_BROKER_ENABLED_BEFORE"
        printf 'broker_active_before|%s\n' "$ORM_BROKER_ACTIVE_BEFORE"
        printf 'events_timer_enabled_before|%s\n' "$events_timer_enabled_before"
        printf 'events_timer_active_before|%s\n' "$events_timer_active_before"
        printf 'events_service_enabled_before|%s\n' "$events_service_enabled_before"
        printf 'events_service_active_before|%s\n' "$events_service_active_before"
        printf 'podman_timer_enabled_before|%s\n' "$podman_timer_enabled_before"
        printf 'podman_timer_active_before|%s\n' "$podman_timer_active_before"
        printf 'podman_service_enabled_before|%s\n' "$podman_service_enabled_before"
        printf 'podman_service_active_before|%s\n' "$podman_service_active_before"
        while IFS='|' read -r path state; do
            printf 'runtime_before|%s|%s\n' "$path" "$state"
        done <"$runtime_before_file"
        while IFS='|' read -r kind path identity; do
            printf 'runtime_created|%s|%s|%s\n' "$kind" "$path" "$identity"
        done <"$runtime_paths_file"
        while IFS= read -r path; do printf 'package_dir_before|%s\n' "$path"; done \
            <"$backup_root/managed-directory-inventory-v1"
        while IFS='|' read -r path identity; do printf 'package_dir_created|%s|%s\n' "$path" "$identity"; done \
            <"$backup_root/managed-directory-created-v1"
        while IFS='|' read -r key source target mode; do
            if [[ -f "$backup_root/$key" && ! -L "$backup_root/$key" ]]; then
                old_present=1
                old_mode="${legacy_mode[$key]:-}"
                [[ "$old_mode" =~ ^[0-7]{3,4}$ ]] || return 1
                old_digest="$(orm_upgrade_journal_digest "$backup_root/$key")" || return 1
            else
                old_present=0
                old_mode=absent
                old_digest=absent
            fi
            candidate_digest="$(orm_upgrade_journal_digest "$candidate_root/$key")" || return 1
                printf 'file|%s|%s|%s|%s|%s|%s|%s\n' \
                "$key" "$target" "$old_present" "$old_mode" "$old_digest" "$mode" "$candidate_digest"
        done < <(orm_package_file_map)
    } >"$journal_tmp" || return 1
    chmod 0600 -- "$journal_tmp" && chown root:root -- "$journal_tmp" \
        && [[ "$(stat -c '%u:%a:%h' -- "$journal_tmp")" == 0:600:1 ]] \
        && sync -f "$journal_tmp" && mv -f -- "$journal_tmp" "$workspace/journal" \
        && sync -f "$workspace" || return 1
    journal_ready=1
}

upgrade_checkpoint() {
    local phase="$1"
    ORM_LEGACY_UPGRADE_PHASE="$phase"
    write_upgrade_journal "$phase" || orm_die 'could not durably record the legacy upgrade transaction.'
    if [[ -n "${ORM_TEST_UPGRADE_INTERRUPT_PHASE:-}" && "$ORM_TEST_UPGRADE_INTERRUPT_PHASE" == "$phase" \
        && -n "${TEST_ROOT:-}" && "${ORM_TEST_UPGRADE_INTERRUPT_TARGET_ROOT:-}" == "$TEST_ROOT" ]]; then
        kill -KILL "$$"
    fi
}

sync_upgrade_workspace() {
    find "$workspace" -type f -exec sync -- {} + || return 1
    find "$workspace" -depth -type d -exec sync -- {} + || return 1
}

rollback_upgrade() {
    local rollback_failed=0 key source target mode saved current_active
    local -A legacy_modes=()
    if [[ "$legacy_install_kind" == managed ]]; then
        while IFS='|' read -r key source target mode expected_digest; do legacy_modes[$key]="$mode"; done \
            < <(orm_legacy_managed_v1_file_map)
    else
        while IFS='|' read -r key target mode; do legacy_modes[$key]="$mode"; done \
            < <(orm_legacy_identity_v1_file_map)
    fi
    if [[ "$broker_stopped" -eq 1 ]]; then
        if ! "$ORM_SYSTEMCTL" stop orm-broker.service >/dev/null 2>&1; then
            printf 'ORM upgrader: rollback could not stop the broker; package restoration was not attempted.\n' >&2
            return 1
        fi
        current_active="$("$ORM_SYSTEMCTL" is-active orm-broker.service 2>/dev/null || true)"
        if [[ "$current_active" != inactive && "$current_active" != failed ]]; then
            printf 'ORM upgrader: rollback could not confirm the broker stopped; package restoration was not attempted.\n' >&2
            return 1
        fi
    elif [[ "$socket_quarantined" -eq 1 && -S "$quarantine_path" && ! -e "$ORM_BROKER_SOCKET" ]]; then
        chmod 0666 -- "$quarantine_path" || rollback_failed=1
        mv -- "$quarantine_path" "$ORM_BROKER_SOCKET" || rollback_failed=1
        socket_quarantined=0
    fi
    for unit in orm-provider-events.timer orm-provider-events.service \
        orm-podman-metrics.timer orm-podman-metrics.service; do
        orm_stop_unit_if_active "$unit" || rollback_failed=1
    done
    provider_events_timer_started=0
    podman_metrics_timer_started=0
    if [[ "$rollback_failed" -eq 0 && "$files_touched" -eq 1 ]]; then
        if [[ -n "${temporary:-}" ]]; then
            if [[ -f "$temporary" && ! -L "$temporary" ]]; then
                rm -f -- "$temporary" || rollback_failed=1
            elif [[ -e "$temporary" || -L "$temporary" ]]; then
                rollback_failed=1
            fi
            temporary=''
        fi
        while IFS='|' read -r key source target mode; do
            [[ "$key" == whm_appconfig ]] && continue
            if [[ -f "$backup_root/$key" && ! -L "$backup_root/$key" ]]; then
                mkdir -p -- "$(dirname -- "$target")" || rollback_failed=1
                saved="$(mktemp "$(dirname -- "$target")/.orm-rollback.XXXXXXXX")" || { rollback_failed=1; continue; }
                if [[ -n "${legacy_modes[$key]:-}" ]] \
                    && cp -a -- "$backup_root/$key" "$saved" \
                    && chmod "${legacy_modes[$key]}" -- "$saved" \
                    && chown root:root -- "$saved" \
                    && mv -f -- "$saved" "$target"; then
                    :
                else
                    rollback_failed=1
                    [[ ! -f "$saved" || -L "$saved" ]] || rm -f -- "$saved" || rollback_failed=1
                fi
                saved=''
            elif [[ -e "$target" || -L "$target" ]]; then
                if [[ -f "$target" && ! -L "$target" ]] && cmp -s -- "$source" "$target"; then
                    rm -f -- "$target" || rollback_failed=1
                else
                    rollback_failed=1
                fi
            fi
        done < <(orm_package_file_map)
        if [[ "$legacy_install_kind" == managed ]]; then
            if [[ -f "$backup_root/install-manifest-v1" && ! -L "$backup_root/install-manifest-v1" ]]; then
                saved="$(mktemp "$(dirname -- "$ORM_INSTALL_MANIFEST")/.orm-rollback-manifest.XXXXXXXX")" \
                    || { rollback_failed=1; saved=''; }
                if [[ -n "$saved" ]]; then
                    cp -a -- "$backup_root/install-manifest-v1" "$saved" \
                        && mv -f -- "$saved" "$ORM_INSTALL_MANIFEST" || rollback_failed=1
                fi
            else
                rollback_failed=1
            fi
            orm_remove_upgrade_created_managed_directories \
                "$backup_root/managed-directory-created-v1" \
                || { printf 'ORM upgrader: rollback could not remove a transaction-created empty directory.\n' >&2; rollback_failed=1; }
        else
            [[ ! -f "$ORM_INSTALL_MANIFEST" || -L "$ORM_INSTALL_MANIFEST" ]] \
                || rm -f -- "$ORM_INSTALL_MANIFEST" || rollback_failed=1
            orm_remove_upgrade_created_managed_directories \
                "$backup_root/managed-directory-created-v1" \
                || { printf 'ORM upgrader: rollback could not remove a transaction-created empty directory.\n' >&2; rollback_failed=1; }
        fi
    fi
    if [[ "$cpanel_changed" -eq 1 ]]; then
        if orm_install_cpanel_plugin_registration "$rollback_archive" --theme "$ORM_CPanel_THEME" >/dev/null 2>&1; then
            orm_verify_jupiter_registration && orm_sync_jupiter_registration \
                && orm_refresh_cpanel_icon_sprite_cache_key || rollback_failed=1
        else
            rollback_failed=1
        fi
    fi
    if [[ "$legacy_install_kind" == managed ]]; then
        orm_validate_legacy_managed_v1 \
            || { printf 'ORM upgrader: rollback did not restore the exact managed v1 baseline.\n' >&2; rollback_failed=1; }
    fi
    if [[ "$files_touched" -eq 1 || "$broker_stopped" -eq 1 ]]; then
        "$ORM_SYSTEMCTL" daemon-reload >/dev/null 2>&1 || rollback_failed=1
    fi
    if [[ "$rollback_failed" -eq 0 && "$instance_roots_prepared" -eq 1 ]]; then
        orm_remove_prepared_instance_directories || rollback_failed=1
    fi
    if [[ "$rollback_failed" -eq 0 ]]; then
        orm_remove_prepared_provider_event_storage || rollback_failed=1
    fi
    if [[ "$rollback_failed" -eq 0 ]]; then
        orm_restore_systemd_unit_state orm-provider-events.timer "$events_timer_enabled_before" "$events_timer_active_before" || rollback_failed=1
        orm_restore_systemd_unit_state orm-provider-events.service "$events_service_enabled_before" "$events_service_active_before" || rollback_failed=1
        orm_restore_systemd_unit_state orm-podman-metrics.timer "$podman_timer_enabled_before" "$podman_timer_active_before" || rollback_failed=1
        orm_restore_systemd_unit_state orm-podman-metrics.service "$podman_service_enabled_before" "$podman_service_active_before" || rollback_failed=1
    fi
    if [[ "$rollback_failed" -eq 0 ]]; then
        orm_restore_systemd_unit_state orm-broker.service "$ORM_BROKER_ENABLED_BEFORE" "$ORM_BROKER_ACTIVE_BEFORE" || rollback_failed=1
        if [[ "$rollback_failed" -eq 0 && "$ORM_BROKER_ACTIVE_BEFORE" == active ]]; then
            orm_wait_for_broker_socket || rollback_failed=1
        fi
    fi
    if [[ "$rollback_failed" -ne 0 ]]; then
        printf 'ORM upgrader: rollback was incomplete; keep any instance roots and recovery data untouched while inspecting cPanel registration and ORM package files.\n' >&2
        return 1
    fi
    if [[ "$legacy_install_kind" == managed ]]; then
        printf 'ORM upgrader: the verified managed v1 installation was restored.\n' >&2
    else
        printf 'ORM upgrader: the verified identity-only v1 installation was restored.\n' >&2
    fi
}

cleanup_upgrade() {
    local status=$?
    local rollback_completed=0
    trap - INT TERM
    if [[ "$status" -ne 0 && "$upgrade_succeeded" -eq 0 ]]; then
        [[ "$journal_ready" -eq 0 ]] || write_upgrade_journal rolling_back || true
        if ! rollback_upgrade; then
            status=1
            keep_backup=1
            printf 'ORM upgrader: recovery files retained at %s\n' "$backup_root" >&2
        else
            rollback_completed=1
        fi
    fi
    if [[ "$journal_ready" -eq 1 ]]; then
        if [[ "$upgrade_succeeded" -eq 1 ]]; then
            write_upgrade_journal complete || {
                status=1
                keep_backup=1
                printf 'ORM upgrader: completion could not be durably recorded; recovery files retained at %s\n' "$workspace" >&2
            }
            if [[ "$keep_backup" -eq 0 && "${ORM_TEST_UPGRADE_INTERRUPT_PHASE:-}" == complete \
                && -n "${TEST_ROOT:-}" && "${ORM_TEST_UPGRADE_INTERRUPT_TARGET_ROOT:-}" == "$TEST_ROOT" ]]; then
                kill -KILL "$$"
            fi
        elif [[ "$rollback_completed" -eq 1 ]]; then
            write_upgrade_journal rolled_back || {
                status=1
                keep_backup=1
                printf 'ORM upgrader: rollback could not be durably recorded; recovery files retained at %s\n' \
                    "$workspace" >&2
            }
            if [[ "$keep_backup" -eq 0 && "${ORM_TEST_UPGRADE_INTERRUPT_PHASE:-}" == rolled_back \
                && -n "${TEST_ROOT:-}" && "${ORM_TEST_UPGRADE_INTERRUPT_TARGET_ROOT:-}" == "$TEST_ROOT" ]]; then
                kill -KILL "$$"
            fi
        elif [[ "$status" -ne 0 ]]; then
            write_upgrade_journal rolling_back || true
        fi
    fi
    [[ -z "${temporary:-}" || ! -f "$temporary" || -L "$temporary" ]] || rm -f -- "$temporary"
    [[ ! -f "${ORM_INSTALL_MANIFEST}.tmp.$$" || -L "${ORM_INSTALL_MANIFEST}.tmp.$$" ]] \
        || rm -f -- "${ORM_INSTALL_MANIFEST}.tmp.$$"
    if [[ "$keep_backup" -eq 1 ]]; then
        write_upgrade_journal recovery_required || true
        printf 'ORM upgrader: recovery material retained at %s\n' "$workspace" >&2
    else
        if ! retire_upgrade_workspace; then
            status=1
            printf 'ORM upgrader: transaction could not be atomically retired; recovery files remain at %s\n' \
                "$workspace" >&2
        fi
    fi
    exit "$status"
}
trap cleanup_upgrade EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

orm_make_cpanel_archive "$current_archive"
orm_make_legacy_identity_v1_cpanel_archive "$legacy_archive"
if [[ "$legacy_install_kind" == managed ]]; then
    orm_make_legacy_managed_v1_cpanel_archive "$managed_legacy_archive"
    rollback_archive="$managed_legacy_archive"
    while IFS='|' read -r key source target mode expected_digest; do
        [[ -f "$target" && ! -L "$target" ]] || orm_die 'a managed v1 package file changed after preflight.'
        cp -a -- "$target" "$backup_root/$key"
        chmod 0600 -- "$backup_root/$key"
    done < <(orm_legacy_managed_v1_file_map)
    cp -a -- "$ORM_INSTALL_MANIFEST" "$backup_root/install-manifest-v1"
    chmod 0600 -- "$backup_root/install-manifest-v1"
    manifest_before_present=1
    manifest_before_digest="$(sha256sum -- "$backup_root/install-manifest-v1" | awk '{print $1}')"
else
    while IFS='|' read -r key target mode; do
        [[ -f "$target" && ! -L "$target" ]] || orm_die "legacy file changed after preflight: $target"
        cp -a -- "$target" "$backup_root/$key"
        chmod 0600 -- "$backup_root/$key"
    done < <(orm_legacy_identity_v1_file_map)
fi
appconfig_before_digest="$(sha256sum -- "$backup_root/whm_appconfig" | awk '{print $1}')"
if [[ -f "$ORM_INSTALL_MANIFEST" && ! -L "$ORM_INSTALL_MANIFEST" ]]; then
    manifest_before_present=1
    manifest_before_digest="$(sha256sum -- "$ORM_INSTALL_MANIFEST" | awk '{print $1}')"
fi
while IFS='|' read -r key source target mode; do
    if [[ "$key" == whm_appconfig ]]; then
        { cat -- "$source"; printf '\nname=open_redis_manager\n'; } >"$candidate_root/$key"
        chmod 0600 -- "$candidate_root/$key"
    else
        install -m "$mode" "$source" "$candidate_root/$key"
        chmod 0600 -- "$candidate_root/$key"
    fi
done < <(orm_package_file_map)
appconfig_candidate_digest="$(sha256sum -- "$candidate_root/whm_appconfig" | awk '{print $1}')"
candidate_version="$(orm_read_package_version)" || orm_die 'the candidate package version is missing or invalid.'
{
    printf 'orm-install-manifest-v3\nversion|%s\n' "$candidate_version"
    while IFS='|' read -r key source target mode; do
        digest="$(sha256sum -- "$candidate_root/$key" | awk '{print $1}')"
        printf '%s|%s|%s|%s\n' "$key" "$mode" "$digest" "$target"
    done < <(orm_package_file_map)
} >"$candidate_root/install-manifest"
chmod 0600 -- "$candidate_root/install-manifest"
chown root:root -- "$candidate_root/install-manifest"
manifest_candidate_digest="$(sha256sum -- "$candidate_root/install-manifest" | awk '{print $1}')"
cpanel_before_archive_digest="$(sha256sum -- "$rollback_archive" | awk '{print $1}')"
cpanel_candidate_archive_digest="$(sha256sum -- "$current_archive" | awk '{print $1}')"
find "$ORM_3RDPARTY" -mindepth 1 -type d -print | LC_ALL=C sort \
    >"$backup_root/managed-directory-inventory-v1"
: >"$backup_root/managed-directory-created-v1"
for path in "$ORM_INSTANCE_ROOT" "$ORM_INSTANCE_DATA" "$ORM_PROVIDER_EVENTS_ROOT" \
    "$ORM_PROVIDER_EVENTS_OUTBOX" "$ORM_PROVIDER_EVENTS_CONFIG"; do
    if [[ -e "$path" || -L "$path" ]]; then state=present; else state=absent; fi
    printf '%s|%s\n' "$path" "$state" >>"$runtime_before_file"
done
chmod 0600 -- "$backup_root/managed-directory-inventory-v1" "$backup_root/managed-directory-created-v1"
sync -f "$backup_root/managed-directory-inventory-v1"
sync -f "$backup_root/managed-directory-created-v1"
sync -f "$runtime_before_file"
sync_upgrade_workspace || orm_die 'could not durably flush the legacy upgrade snapshots and candidate files.'
upgrade_checkpoint prepared
upgrade_checkpoint runtime_preparing
instance_roots_prepared=1
if [[ "$legacy_install_kind" == managed ]]; then
    orm_prepare_upgrade_instance_directories
else
    orm_prepare_instance_directories
fi
orm_prepare_provider_event_storage
upgrade_checkpoint runtime_prepared

if [[ "$ORM_BROKER_ACTIVE_BEFORE" == active ]]; then
    upgrade_checkpoint broker_draining
    broker_pid="$("$ORM_SYSTEMCTL" show -p MainPID --value orm-broker.service 2>/dev/null)"
    [[ "$broker_pid" =~ ^[1-9][0-9]*$ ]] || orm_die 'could not identify the active broker process.'
    quarantine_path="${ORM_BROKER_SOCKET}.orm-upgrade-${broker_pid}"
    broker_socket_quarantine_path="$quarantine_path"
    [[ ! -e "$quarantine_path" && ! -L "$quarantine_path" ]] || orm_die 'the broker socket quarantine path already exists.'
    upgrade_checkpoint broker_socket_quarantining
    mv -- "$ORM_BROKER_SOCKET" "$quarantine_path"
    socket_quarantined=1
    chmod 0600 -- "$quarantine_path"
    # The supported identity-only v1 server expires idle clients after 1.5 seconds.
    # Keep the listener alive past that deadline after unlinking the public socket path.
    sleep 2
    stable_idle=0
    drain_started="$SECONDS"
    while (( SECONDS - drain_started < 120 )); do
        active_connections="$(ss -xapn state established 2>/dev/null | awk -v token="pid=${broker_pid}," '
            function has_client_fd(line, field, fd) {
                while (match(line, /pid=[0-9]+,fd=[0-9]+/)) {
                    field = substr(line, RSTART, RLENGTH)
                    sub(/^.*fd=/, "", field)
                    sub(/[^0-9].*$/, "", field)
                    fd = field + 0
                    if (fd > 2) return 1
                    line = substr(line, RSTART + RLENGTH)
                }
                return 0
            }
            index($0, token) && has_client_fd($0) { count++ }
            END { print count + 0 }
        ')" \
            || orm_die 'could not inspect broker connections; the socket remains quarantined.'
        queued_connections="$(ss -xlpH 2>/dev/null | awk -v token="pid=${broker_pid}," 'index($0, token) && $2 == "LISTEN" { count += $3 } END { print count + 0 }')" \
            || orm_die 'could not inspect the broker accept queue; the socket remains quarantined.'
        if [[ "$active_connections" == 0 && "$queued_connections" == 0 ]]; then
            ((stable_idle += 1))
            [[ "$stable_idle" -ge 3 ]] && break
        else
            stable_idle=0
        fi
        sleep 0.1
    done
    [[ "$stable_idle" -ge 3 ]] || orm_die 'broker requests did not drain within 120 seconds; no package files were changed.'
    "$ORM_SYSTEMCTL" stop orm-broker.service
    broker_stopped=1
    stopped_state="$("$ORM_SYSTEMCTL" is-active orm-broker.service 2>/dev/null || true)"
    [[ "$stopped_state" == inactive || "$stopped_state" == failed ]] \
        || orm_die 'the broker did not stop after its connections drained.'
    [[ ! -e "$ORM_BROKER_SOCKET" && ! -L "$ORM_BROKER_SOCKET" ]] \
        || orm_die 'the broker socket path was recreated during shutdown.'
    [[ ! -e "$quarantine_path" && ! -L "$quarantine_path" ]] || rm -f -- "$quarantine_path"
    socket_quarantined=0
    upgrade_checkpoint broker_stopped
fi

orm_fleet_backup_package_mutation_ready \
    || orm_die 'fleet backup timer or job state changed before package mutation.'
cpanel_changed=1
upgrade_checkpoint installing_cpanel_candidate
orm_install_cpanel_plugin_registration "$current_archive" --theme "$ORM_CPanel_THEME"
orm_verify_jupiter_registration
orm_sync_jupiter_registration
upgrade_checkpoint cpanel_candidate_installed
files_touched=1
upgrade_checkpoint installing_package_files
while IFS='|' read -r key source target mode; do
    # register_appconfig owns this file; it was validated and is included in the manifest,
    # but cPanel recommends changing AppConfig only through its utilities.
    [[ "$key" == whm_appconfig ]] && continue
    mkdir -p -- "$(dirname -- "$target")"
    orm_record_upgrade_created_managed_directories \
        "$backup_root/managed-directory-inventory-v1" \
        "$backup_root/managed-directory-created-v1" \
        || orm_die 'could not track transaction-created ORM package directories.'
    sync -f "$backup_root/managed-directory-created-v1"
    temporary="$(mktemp "$(dirname -- "$target")/.orm-upgrade.XXXXXXXX")"
    temporary_identity="$(stat -c '%d:%i' -- "$temporary")" \
        || orm_die 'could not identify the package staging file.'
    orm_note_upgrade_created_path package_temporary "$temporary" "$temporary_identity" \
        || orm_die 'could not durably record the package staging file.'
    install -m "$mode" "$source" "$temporary"
    chown root:root -- "$temporary"
    sync -- "$temporary"
    mv -f -- "$temporary" "$target"
    sync -f "$(dirname -- "$target")"
    temporary=''
done < <(orm_package_file_map)
upgrade_checkpoint package_files_installed
orm_refresh_cpanel_icon_sprite_cache_key
upgrade_checkpoint manifest_writing
orm_write_install_manifest "$ORM_INSTALL_MANIFEST"
upgrade_checkpoint manifest_written
"$ORM_SYSTEMCTL" daemon-reload
upgrade_checkpoint systemd_reloaded
if [[ "$ORM_BROKER_ACTIVE_BEFORE" == active ]]; then
    upgrade_checkpoint broker_starting
    "$ORM_SYSTEMCTL" start orm-broker.service
    orm_wait_for_broker_socket \
        || orm_die 'the upgraded broker did not become ready with its expected Unix socket.'
    upgrade_checkpoint broker_started
fi

orm_validate_install_manifest "$ORM_INSTALL_MANIFEST" \
    || orm_die 'the upgraded file manifest failed validation.'
if [[ "$legacy_install_kind" == managed ]]; then
    cmp -s -- "$backup_root/whm_appconfig" "$ORM_APPCONFIG" \
        || orm_die 'the registered WHM AppConfig changed during upgrade.'
else
    orm_appconfig_matches_package "$ORM_APPCONFIG" \
        || orm_die 'the registered WHM AppConfig changed during upgrade.'
fi
orm_registration_state || orm_die 'the WHM AppConfig registration is missing after upgrade.'
[[ "$(sha256sum -- "$ORM_APPCONFIG" | awk '{print $1}')" == "$appconfig_before_digest" ]] \
    || orm_die 'the registered WHM AppConfig changed during the legacy bridge upgrade.'
upgrade_checkpoint appconfig_preserved
if ! orm_broker_state_matches_initial; then
    enabled_after="$("$ORM_SYSTEMCTL" is-enabled orm-broker.service 2>/dev/null || true)"
    active_after="$("$ORM_SYSTEMCTL" is-active orm-broker.service 2>/dev/null || true)"
    orm_die "broker state changed (expected enabled=$ORM_BROKER_ENABLED_BEFORE, active=$ORM_BROKER_ACTIVE_BEFORE; observed enabled=$enabled_after, active=$active_after)."
fi
upgrade_checkpoint enabling_provider_events_timer
provider_events_timer_started=1
"$ORM_SYSTEMCTL" enable --now orm-provider-events.timer
upgrade_checkpoint provider_events_timer_enabled
podman_metrics_timer_started=1
upgrade_checkpoint enabling_podman_metrics_timer
"$ORM_SYSTEMCTL" enable --now orm-podman-metrics.timer
upgrade_checkpoint podman_metrics_timer_enabled
upgrade_checkpoint validated
upgrade_succeeded=1
if [[ "$legacy_install_kind" == managed ]]; then
    printf 'Open Redis Manager managed v1 installation upgraded. Broker state, existing instance data, and cPanel-managed containers were preserved.\n'
else
    printf 'Open Redis Manager identity-only v1 installation upgraded. Broker state was preserved; only empty, root-owned instance roots were prepared.\n'
fi
