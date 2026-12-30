#!/usr/bin/env bash
set -Eeuo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/lib.sh"

if [[ "${1:-}" == --help ]]; then
    printf 'Usage: sudo bash packaging/uninstall.sh\nRemoves ORM panel registrations and exact ORM-owned files while preserving existing instance metadata and data. Active ORM-managed instances must be stopped first.\n'
    exit 0
fi
[[ $# -eq 0 ]] || orm_die 'unexpected arguments.'
orm_require_root_and_platform
orm_acquire_lifecycle_lock "$0" "$@"
orm_no_unresolved_uninstall_timer_journal || orm_die 'an unresolved uninstall timer journal requires explicit recovery or administrator review.'
orm_no_retained_update_transaction || orm_die 'a retained or unverifiable signed update transaction requires recovery review before packaging operations.'
orm_native_install_is_idle || orm_die 'native package job state is active or unverified; review it before packaging operations.'
if orm_installation_is_absent; then
    if ! (
        archive="$(mktemp "${TMPDIR:-/tmp}/orm-cpanel-plugin.XXXXXXXX.tar.gz")"
        trap 'rm -f -- "$archive"' EXIT
        orm_make_cpanel_archive "$archive"
        "$ORM_UNINSTALL_PLUGIN" "$archive" --theme="$ORM_CPanel_THEME"
    ); then
        orm_die 'could not verify the already-uninstalled cPanel plugin state.'
    fi
    orm_refresh_cpanel_icon_sprite_cache_key
    printf 'Open Redis Manager is already uninstalled; no managed data or service state was changed.\n'
    exit 0
fi
instance_roots_populated=0
if orm_instances_exist; then
    instance_roots_populated=1
else
    instance_check=$?
    [[ "$instance_check" -eq 1 ]] || orm_die 'could not safely verify both instance metadata and data roots; refusing uninstall.'
fi
if orm_active_instance_units_exist; then
    orm_die 'an ORM-managed instance or per-instance metrics unit is active; refusing uninstall.'
else
    unit_check=$?
    [[ "$unit_check" -eq 1 ]] || orm_die 'could not safely verify active ORM-managed instance units; refusing uninstall.'
fi

archive="$(mktemp "${TMPDIR:-/tmp}/orm-cpanel-plugin.XXXXXXXX.tar.gz")"
backup_root=''
keep_backup=0
transaction_started=0
uninstall_succeeded=0
uninstall_tx_started=0
manual_recovery_required=0
cpanel_changed=0
files_touched=0
whm_registered=0
broker_stopped=0
instance_roots_removed=0
provider_events_timer_stopped=0
podman_metrics_timer_stopped=0
fleet_backup_timer_stopped=0
provider_events_service_stopped=0
podman_metrics_service_stopped=0
provider_events_timer_enabled_before=''
provider_events_timer_active_before=''
podman_metrics_timer_enabled_before=''
podman_metrics_timer_active_before=''
fleet_backup_timer_enabled_before=''
fleet_backup_timer_active_before=''
provider_events_service_active_before='inactive'
podman_metrics_service_active_before='inactive'

capture_timer_state() {
    local unit="$1" prefix="$2" enabled active
    enabled="$("$ORM_SYSTEMCTL" is-enabled "$unit" 2>/dev/null || true)"
    active="$("$ORM_SYSTEMCTL" is-active "$unit" 2>/dev/null || true)"
    case "$enabled" in enabled|disabled|enabled-runtime) ;; *) return 1 ;; esac
    case "$active" in active|inactive) ;; *) return 1 ;; esac
    printf -v "${prefix}_enabled_before" '%s' "$enabled"
    printf -v "${prefix}_active_before" '%s' "$active"
}

capture_service_activity() {
    local unit="$1" prefix="$2" active
    active="$("$ORM_SYSTEMCTL" is-active "$unit" 2>/dev/null || true)"
    case "$active" in active|inactive) ;; *) return 1 ;; esac
    printf -v "${prefix}_active_before" '%s' "$active"
}

restore_timer_state() {
    local unit="$1" enabled_before="$2" active_before="$3" enabled active expected
    case "$unit" in
        orm-fleet-backup-step.timer) expected="$ORM_FLEET_BACKUP_STEP_TIMER" ;;
        orm-provider-events.timer) expected="$ORM_PROVIDER_EVENTS_TIMER" ;;
        orm-podman-metrics.timer) expected="$ORM_PODMAN_METRICS_TIMER" ;;
        *) return 1 ;;
    esac
    orm_uninstall_transaction_unit_origin_safe "$unit" "$expected" || return 1
    "$ORM_SYSTEMCTL" stop "$unit" >/dev/null 2>&1 || return 1
    case "$enabled_before" in
        enabled) "$ORM_SYSTEMCTL" enable "$unit" >/dev/null 2>&1 || return 1 ;;
        enabled-runtime) "$ORM_SYSTEMCTL" enable --runtime "$unit" >/dev/null 2>&1 || return 1 ;;
        disabled) "$ORM_SYSTEMCTL" disable "$unit" >/dev/null 2>&1 || return 1 ;;
        *) return 1 ;;
    esac
    if [[ "$active_before" == active ]]; then
        "$ORM_SYSTEMCTL" start "$unit" >/dev/null 2>&1 || return 1
    fi
    enabled="$("$ORM_SYSTEMCTL" is-enabled "$unit" 2>/dev/null || true)"
    active="$("$ORM_SYSTEMCTL" is-active "$unit" 2>/dev/null || true)"
    [[ "$enabled" == "$enabled_before" && "$active" == "$active_before" ]]
}

restore_service_activity() {
    local unit="$1" active_before="$2" active expected
    case "$unit" in
        orm-provider-events.service) expected="$ORM_PROVIDER_EVENTS_SERVICE" ;;
        orm-podman-metrics.service) expected="$ORM_PODMAN_METRICS_SERVICE" ;;
        *) return 1 ;;
    esac
    orm_uninstall_transaction_unit_origin_safe "$unit" "$expected" || return 1
    "$ORM_SYSTEMCTL" stop "$unit" >/dev/null 2>&1 || return 1
    if [[ "$active_before" == active ]]; then
        "$ORM_SYSTEMCTL" start "$unit" >/dev/null 2>&1 || return 1
    fi
    active="$("$ORM_SYSTEMCTL" is-active "$unit" 2>/dev/null || true)"
    [[ "$active" == "$active_before" ]]
}

restore_uninstalled_files() {
    local key source target mode saved workspace="$(orm_uninstall_transaction_path)"
    # Admit the entire target set before writing any file. A later actor may
    # recreate an unlinked path; never replace it with an old rollback copy.
    orm_uninstall_transaction_validate_snapshot || return 1
    while IFS='|' read -r key source target mode; do
        orm_uninstall_transaction_target_matches_snapshot "$key" "$target" "$mode" yes || return 1
    done < <(orm_package_file_map)
    orm_uninstall_transaction_target_matches_snapshot install_manifest "$ORM_INSTALL_MANIFEST" 600 yes || return 1
    local dynamicui="$ORM_CPANEL_ROOT/base/frontend/$ORM_CPanel_THEME/dynamicui" external_key
    for external_key in dynamicui_open_redis_manager dynamicui_group_orm_cache_control; do
        orm_uninstall_transaction_target_matches_snapshot "$external_key" \
            "$dynamicui/$external_key.conf" 644 yes || return 1
    done
    restore_snapshot_if_absent() {
        local restore_key="$1" restore_target="$2" restore_mode="$3" restore_temp
        orm_uninstall_transaction_target_matches_snapshot \
            "$restore_key" "$restore_target" "$restore_mode" yes || return 1
        [[ "$ORM_UNINSTALL_TX_TARGET_PRESENT" == 1 ]] || return 0
        [[ ! -e "$restore_target" && ! -L "$restore_target" ]] || return 0
        restore_temp="$(mktemp "$(dirname -- "$restore_target")/.orm-rollback.XXXXXXXX")" || return 1
        if ! cp -- "$workspace/files/$restore_key" "$restore_temp" \
            || ! chown root:root -- "$restore_temp" \
            || ! chmod "$restore_mode" -- "$restore_temp" \
            || ! cmp -s -- "$workspace/files/$restore_key" "$restore_temp" \
            || ! sync -f "$restore_temp" \
            || ! ln -T -- "$restore_temp" "$restore_target"; then
            rm -f -- "$restore_temp"
            return 1
        fi
        rm -f -- "$restore_temp" || return 1
        sync -f "$(dirname -- "$restore_target")" || return 1
        orm_uninstall_transaction_target_matches_snapshot "$restore_key" "$restore_target" "$restore_mode"
    }
    while IFS='|' read -r key source target mode; do
        [[ "$key" == whm_appconfig ]] && continue
        restore_snapshot_if_absent "$key" "$target" "$mode" || return 1
    done < <(orm_package_file_map)
    restore_snapshot_if_absent install_manifest "$ORM_INSTALL_MANIFEST" 600
}

rollback_uninstall() {
    local rollback_failed=0 registration_status
    if [[ "$files_touched" -eq 1 ]]; then
        restore_uninstalled_files || {
            printf 'ORM uninstaller: rollback found unknown package or registration bytes; durable recovery is required.\n' >&2
            return 1
        }
    fi
    if [[ "$cpanel_changed" -eq 1 ]]; then
        local dynamicui="$ORM_CPANEL_ROOT/base/frontend/$ORM_CPanel_THEME/dynamicui" external_key
        for external_key in dynamicui_open_redis_manager dynamicui_group_orm_cache_control; do
            orm_uninstall_transaction_target_matches_snapshot "$external_key" \
                "$dynamicui/$external_key.conf" 644 yes || return 1
        done
        if orm_install_cpanel_plugin_registration "$archive" --theme "$ORM_CPanel_THEME" >/dev/null 2>&1; then
            orm_refresh_cpanel_icon_sprite_cache_key
        else
            rollback_failed=1
        fi
    fi
    if [[ "$whm_registered" -eq 1 ]]; then
        orm_uninstall_transaction_target_matches_snapshot whm_appconfig "$ORM_APPCONFIG" 600 yes \
            || return 1
        if orm_registration_state; then
            if [[ ! -f "$ORM_APPCONFIG" || -L "$ORM_APPCONFIG" ]]; then
                "$ORM_UNREGISTER_APPCONFIG" open_redis_manager >/dev/null 2>&1 || rollback_failed=1
                "$ORM_REGISTER_APPCONFIG" "$ORM_PACKAGE_ROOT/whm/open_redis_manager.conf" >/dev/null 2>&1 || rollback_failed=1
            fi
        else
            registration_status=$?
            if [[ "$registration_status" -eq 1 ]]; then
                if [[ -f "$ORM_APPCONFIG" && ! -L "$ORM_APPCONFIG" ]]; then
                    "$ORM_REGISTER_APPCONFIG" "$ORM_APPCONFIG" >/dev/null 2>&1 || rollback_failed=1
                else
                    "$ORM_REGISTER_APPCONFIG" "$ORM_PACKAGE_ROOT/whm/open_redis_manager.conf" >/dev/null 2>&1 || rollback_failed=1
                fi
            else
                rollback_failed=1
            fi
        fi
        orm_registration_state || rollback_failed=1
        orm_appconfig_matches_package "$ORM_APPCONFIG" || rollback_failed=1
    fi
    if [[ "$ORM_ACCOUNT_HOOK_REMOVED" -eq 1 ]]; then
        orm_ensure_account_create_hook || rollback_failed=1
    fi
    if [[ "$ORM_ACCOUNT_REMOVE_HOOK_REMOVED" -eq 1 ]]; then
        orm_ensure_account_remove_hook || rollback_failed=1
    fi
    if [[ "$instance_roots_removed" -eq 1 ]]; then
        orm_restore_instance_directories || rollback_failed=1
    fi
    if [[ "$files_touched" -eq 1 ]]; then
        "$ORM_SYSTEMCTL" daemon-reload >/dev/null 2>&1 || rollback_failed=1
    fi
    if [[ "$provider_events_service_stopped" -eq 1 ]]; then
        restore_service_activity orm-provider-events.service "$provider_events_service_active_before" || rollback_failed=1
    fi
    if [[ "$provider_events_timer_stopped" -eq 1 ]]; then
        restore_timer_state orm-provider-events.timer "$provider_events_timer_enabled_before" \
            "$provider_events_timer_active_before" || rollback_failed=1
    fi
    if [[ "$podman_metrics_service_stopped" -eq 1 ]]; then
        restore_service_activity orm-podman-metrics.service "$podman_metrics_service_active_before" || rollback_failed=1
    fi
    if [[ "$podman_metrics_timer_stopped" -eq 1 ]]; then
        restore_timer_state orm-podman-metrics.timer "$podman_metrics_timer_enabled_before" \
            "$podman_metrics_timer_active_before" || rollback_failed=1
    fi
    if [[ "$fleet_backup_timer_stopped" -eq 1 ]]; then
        restore_timer_state orm-fleet-backup-step.timer "$fleet_backup_timer_enabled_before" \
            "$fleet_backup_timer_active_before" || rollback_failed=1
    fi
    if [[ "$rollback_failed" -eq 0 ]]; then
        if [[ "$broker_stopped" -eq 1 ]] || ! orm_broker_state_matches_initial; then
            if orm_uninstall_transaction_unit_origin_safe orm-broker.service "$ORM_BROKER_UNIT" \
                && { [[ "$ORM_BROKER_ACTIVE_BEFORE" != active ]] || orm_uninstall_share_broker_admission; }; then
                orm_restore_broker_state >/dev/null 2>&1 || rollback_failed=1
            else
                rollback_failed=1
            fi
        fi
        if [[ "$rollback_failed" -eq 0 && "$ORM_BROKER_ACTIVE_BEFORE" == active ]]; then
            orm_wait_for_broker_socket || rollback_failed=1
        fi
    elif [[ -f "$ORM_BROKER_UNIT" ]]; then
        if orm_uninstall_transaction_unit_origin_safe orm-broker.service "$ORM_BROKER_UNIT"; then
            "$ORM_SYSTEMCTL" disable --now orm-broker.service >/dev/null 2>&1 || true
        fi
    fi
    if [[ "$rollback_failed" -ne 0 ]]; then
        printf 'ORM uninstaller: rollback was incomplete; the broker was left in its current state. Recovery files retained at %s.\n' "$backup_root" >&2
        return 1
    fi
    printf 'ORM uninstaller: the installation and service state were restored after the uninstall stopped early.\n' >&2
}

cleanup_on_exit() {
    local status=$?
    if [[ "$status" -ne 0 && "$uninstall_succeeded" -eq 0 \
        && "$transaction_started" -eq 1 && "$manual_recovery_required" -eq 0 ]]; then
        if ! rollback_uninstall; then
            status=1
            keep_backup=1
        elif [[ "$uninstall_tx_started" -eq 1 ]]; then
            # Explicit recovery must verify the durable transaction before
            # clearing it, including when in-process rollback looked complete.
            printf 'ORM uninstaller: durable recovery remains under %s.\n' \
                "$(orm_uninstall_transaction_path)" >&2
        fi
    fi
    rm -f -- "$archive"
    if [[ -n "$backup_root" && "$keep_backup" -ne 1 ]]; then rm -rf -- "$backup_root"; fi
    exit "$status"
}
trap cleanup_on_exit EXIT

orm_make_cpanel_archive "$archive"
if [[ -e "$ORM_INSTALL_MANIFEST" || -L "$ORM_INSTALL_MANIFEST" ]]; then
    orm_validate_install_manifest "$ORM_INSTALL_MANIFEST" \
        || orm_die 'the install manifest or an ORM-owned installed file failed integrity validation.'
fi

orm_verify_installed_files
orm_fleet_backup_uninstall_ready \
    || orm_die 'fleet backup job state is active, unsafe, or unverifiable; refusing uninstall and preserving its metadata.'
if orm_registration_state; then
    whm_registered=1
    [[ -f "$ORM_APPCONFIG" && ! -L "$ORM_APPCONFIG" ]] \
        || orm_die 'WHM reports ORM registered but its AppConfig file is missing or unsafe.'
    orm_appconfig_matches_package "$ORM_APPCONFIG" \
        || orm_die 'the registered WHM AppConfig file differs from this package; refusing uninstall.'
else
    registration_status=$?
    [[ "$registration_status" -eq 1 ]] || orm_die 'could not safely verify WHM AppConfig registration.'
    [[ ! -e "$ORM_APPCONFIG" && ! -L "$ORM_APPCONFIG" ]] \
        || orm_die 'an unregistered WHM AppConfig file remains; refusing to leave or remove an ambiguous registration.'
fi

orm_capture_broker_state || orm_die 'could not determine the broker state; refusing uninstall.'
if [[ -f "$ORM_PROVIDER_EVENTS_TIMER" ]]; then
    capture_timer_state orm-provider-events.timer provider_events_timer \
        || orm_die 'could not safely capture the provider event timer state; refusing uninstall.'
fi
if [[ -f "$ORM_PODMAN_METRICS_TIMER" ]]; then
    capture_timer_state orm-podman-metrics.timer podman_metrics_timer \
        || orm_die 'could not safely capture the EA Podman metrics timer state; refusing uninstall.'
fi
if [[ -f "$ORM_FLEET_BACKUP_STEP_TIMER" ]]; then
    capture_timer_state orm-fleet-backup-step.timer fleet_backup_timer \
        || orm_die 'could not safely capture the fleet backup timer state; refusing uninstall.'
fi
if [[ -f "$ORM_PROVIDER_EVENTS_SERVICE" ]]; then
    capture_service_activity orm-provider-events.service provider_events_service \
        || orm_die 'could not safely capture the provider event service state; refusing uninstall.'
fi
if [[ -f "$ORM_PODMAN_METRICS_SERVICE" ]]; then
    capture_service_activity orm-podman-metrics.service podman_metrics_service \
        || orm_die 'could not safely capture the EA Podman metrics collector state; refusing uninstall.'
fi
create_hook_state=0
orm_account_create_hook_state || create_hook_state=$?
[[ "$create_hook_state" -eq 0 || "$create_hook_state" -eq 1 ]] \
    || orm_die 'could not safely capture account-create hook registration.'
remove_hook_state=0
orm_account_remove_hook_state || remove_hook_state=$?
[[ "$remove_hook_state" -eq 0 || "$remove_hook_state" -eq 1 ]] \
    || orm_die 'could not safely capture account-remove hook registration.'

baseline="$(printf 'whm_registered|%s\ncreate_hook|%s\nremove_hook|%s\nbroker_enabled|%s\nbroker_active|%s\nfleet_timer_present|%s\nfleet_timer_enabled|%s\nfleet_timer_active|%s\nprovider_timer_present|%s\nprovider_timer_enabled|%s\nprovider_timer_active|%s\nprovider_service_present|%s\nprovider_service_active|%s\npodman_timer_present|%s\npodman_timer_enabled|%s\npodman_timer_active|%s\npodman_service_present|%s\npodman_service_active|%s\n' \
    "$whm_registered" "$create_hook_state" "$remove_hook_state" \
    "$ORM_BROKER_ENABLED_BEFORE" "$ORM_BROKER_ACTIVE_BEFORE" \
    "$([[ -f "$ORM_FLEET_BACKUP_STEP_TIMER" ]] && printf 1 || printf 0)" \
    "${fleet_backup_timer_enabled_before:-absent}" "${fleet_backup_timer_active_before:-absent}" \
    "$([[ -f "$ORM_PROVIDER_EVENTS_TIMER" ]] && printf 1 || printf 0)" \
    "${provider_events_timer_enabled_before:-absent}" "${provider_events_timer_active_before:-absent}" \
    "$([[ -f "$ORM_PROVIDER_EVENTS_SERVICE" ]] && printf 1 || printf 0)" \
    "$provider_events_service_active_before" \
    "$([[ -f "$ORM_PODMAN_METRICS_TIMER" ]] && printf 1 || printf 0)" \
    "${podman_metrics_timer_enabled_before:-absent}" "${podman_metrics_timer_active_before:-absent}" \
    "$([[ -f "$ORM_PODMAN_METRICS_SERVICE" ]] && printf 1 || printf 0)" \
    "$podman_metrics_service_active_before")"
for absent_spec in \
    "$ORM_FLEET_BACKUP_STEP_TIMER|orm-fleet-backup-step.timer" \
    "$ORM_FLEET_BACKUP_STEP_SERVICE|orm-fleet-backup-step.service" \
    "$ORM_PROVIDER_EVENTS_TIMER|orm-provider-events.timer" \
    "$ORM_PROVIDER_EVENTS_SERVICE|orm-provider-events.service" \
    "$ORM_PODMAN_METRICS_TIMER|orm-podman-metrics.timer" \
    "$ORM_PODMAN_METRICS_SERVICE|orm-podman-metrics.service" \
    "$ORM_BROKER_UNIT|orm-broker.service"; do
    IFS='|' read -r absent_path absent_unit <<<"$absent_spec"
    if [[ ! -f "$absent_path" ]]; then
        orm_uninstall_transaction_absent_unit_safe "$absent_unit" "$absent_path" \
            || orm_die "an ORM unit without its package file is loaded or unsafe: $absent_unit"
    fi
done
orm_uninstall_transaction_all_unit_origins_safe \
    || orm_die 'a fixed ORM unit is loaded from an unknown systemd source; refusing uninstall.'
# A submitter could have queued work after preflight. Drain its shared
# lease and recheck before publishing a marker that would block that job.
orm_acquire_direct_maintenance_admission "$ORM_UPDATE_STATE_ROOT" \
    || orm_die 'could not hold exclusive broker-maintenance admission; no package files were removed.'
orm_fleet_backup_uninstall_ready \
    || orm_die 'fleet backup job state changed before the snapshot; no transaction was started.'
orm_uninstall_transaction_begin "$archive" "$baseline" \
    || orm_die 'could not durably snapshot the installed package and service state; no service or registration was changed.'
uninstall_tx_started=1
orm_uninstall_transaction_write_phase quiescing \
    || orm_die 'could not durably record uninstall quiescence intent; no service or registration was changed.'

backup_root="$(mktemp -d "${TMPDIR:-/tmp}/orm-uninstall.XXXXXXXX")"
chmod 0700 -- "$backup_root"
while IFS='|' read -r key source target mode; do
    if [[ -e "$target" || -L "$target" ]]; then
        [[ -f "$target" && ! -L "$target" ]] || orm_die "refusing to back up an unsafe ORM path: $target"
        cp -a -- "$target" "$backup_root/$key"
    fi
done < <(orm_package_file_map)
if [[ -e "$ORM_INSTALL_MANIFEST" ]]; then cp -a -- "$ORM_INSTALL_MANIFEST" "$backup_root/install_manifest"; fi
transaction_started=1

if [[ -f "$ORM_FLEET_BACKUP_STEP_TIMER" ]]; then
    orm_uninstall_transaction_unit_origin_safe orm-fleet-backup-step.timer "$ORM_FLEET_BACKUP_STEP_TIMER" \
        || orm_die 'fleet backup timer origin changed before stop.'
    fleet_backup_timer_stopped=1
    "$ORM_SYSTEMCTL" stop orm-fleet-backup-step.timer \
        || orm_die 'could not stop the fleet backup timer; no package files were removed.'
    if [[ "$fleet_backup_timer_enabled_before" == enabled ]]; then
        orm_uninstall_transaction_unit_origin_safe orm-fleet-backup-step.timer "$ORM_FLEET_BACKUP_STEP_TIMER" \
            || orm_die 'fleet backup timer origin changed before disable.'
        "$ORM_SYSTEMCTL" disable orm-fleet-backup-step.timer \
            || orm_die 'could not disable the fleet backup timer; no package files were removed.'
    elif [[ "$fleet_backup_timer_enabled_before" == enabled-runtime ]]; then
        orm_uninstall_transaction_unit_origin_safe orm-fleet-backup-step.timer "$ORM_FLEET_BACKUP_STEP_TIMER" \
            || orm_die 'fleet backup timer origin changed before runtime disable.'
        "$ORM_SYSTEMCTL" disable --runtime orm-fleet-backup-step.timer \
            || orm_die 'could not disable the runtime fleet backup timer; no package files were removed.'
    fi
    [[ "$("$ORM_SYSTEMCTL" is-active orm-fleet-backup-step.timer 2>/dev/null || true)" == inactive ]] \
        || orm_die 'the fleet backup timer did not stop; no package files were removed.'
fi
if [[ -f "$ORM_FLEET_BACKUP_STEP_SERVICE" ]]; then
    orm_uninstall_transaction_unit_origin_safe orm-fleet-backup-step.service "$ORM_FLEET_BACKUP_STEP_SERVICE" \
        || orm_die 'fleet backup step origin changed before drain.'
    orm_wait_for_fleet_backup_step_idle \
        || orm_die 'the fleet backup step did not drain safely; no package files were removed.'
fi

# Recheck manual one-shots after draining the timer, still under admission.
if [[ -f "$ORM_FLEET_BACKUP_STEP_SERVICE" \
    || -f "$ORM_3RDPARTY/bin/orm-fleet-backup-step.pl" ]]; then
    if [[ -f "$ORM_FLEET_BACKUP_STEP_SERVICE" ]]; then
        orm_uninstall_transaction_unit_origin_safe orm-fleet-backup-step.service "$ORM_FLEET_BACKUP_STEP_SERVICE" \
            || orm_die 'fleet backup step origin changed before exclusive drain.'
        orm_wait_for_fleet_backup_step_idle \
            || orm_die 'the fleet backup step changed state before exclusive admission; no package files were removed.'
    fi
    orm_fleet_backup_uninstall_ready \
        || orm_die 'fleet backup job state changed before exclusive admission; no package files were removed.'
fi

orm_uninstall_transaction_write_phase mutation-intent \
    || orm_die 'could not durably record package mutation intent; no hooks or package files were removed.'
orm_remove_account_remove_hook || orm_die 'could not safely remove the account-removal cleanup hook; no package files were removed.'
orm_remove_account_create_hook || orm_die 'could not safely remove the non-blocking account-create hook; no package files were removed.'

if [[ -f "$ORM_BROKER_UNIT" ]]; then
    orm_uninstall_transaction_unit_origin_safe orm-broker.service "$ORM_BROKER_UNIT" \
        || orm_die 'broker unit origin changed before stop.'
    stop_status=0
    "$ORM_SYSTEMCTL" disable --now orm-broker.service || stop_status=$?
    stopped_enabled="$("$ORM_SYSTEMCTL" is-enabled orm-broker.service 2>/dev/null || true)"
    stopped_active="$("$ORM_SYSTEMCTL" is-active orm-broker.service 2>/dev/null || true)"
    if [[ "$stopped_enabled" != "${ORM_BROKER_ENABLED_BEFORE:-}" \
        || ( "$stopped_active" != "${ORM_BROKER_ACTIVE_BEFORE:-}" ) ]]; then broker_stopped=1; fi
    [[ "$stop_status" -eq 0 ]] || exit "$stop_status"
    broker_stopped=1
    [[ "$stopped_enabled" == disabled && ( "$stopped_active" == inactive || "$stopped_active" == failed ) ]] \
        || orm_die 'could not stop and disable the broker; no package files were removed.'
fi

if [[ -f "$ORM_PROVIDER_EVENTS_TIMER" ]]; then
    if [[ "$provider_events_timer_enabled_before" == enabled \
        || "$provider_events_timer_enabled_before" == enabled-runtime \
        || "$provider_events_timer_active_before" == active ]]; then
        orm_uninstall_transaction_unit_origin_safe orm-provider-events.timer "$ORM_PROVIDER_EVENTS_TIMER" \
            || orm_die 'provider event timer origin changed before stop.'
        provider_events_timer_stopped=1
        "$ORM_SYSTEMCTL" disable --now orm-provider-events.timer || orm_die 'could not stop the provider event timer; no files were removed.'
    fi
fi
if [[ "$provider_events_service_active_before" == active ]]; then
    orm_uninstall_transaction_unit_origin_safe orm-provider-events.service "$ORM_PROVIDER_EVENTS_SERVICE" \
        || orm_die 'provider event service origin changed before stop.'
    provider_events_service_stopped=1
    "$ORM_SYSTEMCTL" stop orm-provider-events.service >/dev/null \
        || orm_die 'could not stop the provider event service; no package files were removed.'
fi
if [[ -f "$ORM_PROVIDER_EVENTS_SERVICE" ]]; then
    provider_service_active="$("$ORM_SYSTEMCTL" is-active orm-provider-events.service 2>/dev/null || true)"
    [[ "$provider_service_active" == inactive || "$provider_service_active" == failed ]] \
        || orm_die 'could not verify that the provider event service stopped; no package files were removed.'
fi

if [[ -f "$ORM_PODMAN_METRICS_TIMER" ]]; then
    if [[ "$podman_metrics_timer_enabled_before" == enabled \
        || "$podman_metrics_timer_enabled_before" == enabled-runtime \
        || "$podman_metrics_timer_active_before" == active ]]; then
        orm_uninstall_transaction_unit_origin_safe orm-podman-metrics.timer "$ORM_PODMAN_METRICS_TIMER" \
            || orm_die 'Podman metrics timer origin changed before stop.'
        podman_metrics_timer_stopped=1
        "$ORM_SYSTEMCTL" disable --now orm-podman-metrics.timer || orm_die 'could not stop the EA Podman metrics timer; no files were removed.'
    fi
fi
if [[ "$podman_metrics_service_active_before" == active ]]; then
    orm_uninstall_transaction_unit_origin_safe orm-podman-metrics.service "$ORM_PODMAN_METRICS_SERVICE" \
        || orm_die 'Podman metrics service origin changed before stop.'
    podman_metrics_service_stopped=1
    "$ORM_SYSTEMCTL" stop orm-podman-metrics.service >/dev/null \
        || orm_die 'could not stop the EA Podman metrics collector; no files were removed.'
fi
if [[ -f "$ORM_PODMAN_METRICS_SERVICE" ]]; then
    podman_service_active="$("$ORM_SYSTEMCTL" is-active orm-podman-metrics.service 2>/dev/null || true)"
    [[ "$podman_service_active" == inactive || "$podman_service_active" == failed ]] \
        || orm_die 'could not verify that the EA Podman metrics collector stopped; no files were removed.'
fi

instance_check=0
orm_instances_exist || instance_check=$?
[[ "$instance_check" -eq 0 || "$instance_check" -eq 1 ]] \
    || orm_die 'could not safely recheck the instance roots; no files were removed.'
if [[ "$instance_roots_populated" -eq 0 && "$instance_check" -eq 0 ]]; then
    orm_die 'managed instance files appeared during uninstall; no files were removed.'
fi
if orm_active_instance_units_exist; then
    orm_die 'an ORM-managed instance or per-instance metrics unit became active during uninstall; no package files were removed.'
else
    unit_check=$?
    [[ "$unit_check" -eq 1 ]] || orm_die 'could not safely recheck active ORM-managed instance units; no files were removed.'
fi

orm_fleet_backup_uninstall_ready \
    || orm_die 'fleet backup job state changed or is unverifiable; no package files were removed.'

orm_uninstall_transaction_validate_snapshot \
    || { manual_recovery_required=1; orm_die 'durable uninstall snapshots changed during timer drain; no files were removed.'; }
cpanel_changed=1
"$ORM_UNINSTALL_PLUGIN" "$archive" --theme="$ORM_CPanel_THEME"
sync -f "$ORM_CPANEL_ROOT/base/frontend/$ORM_CPanel_THEME/dynamicui" \
    || orm_die 'could not sync cPanel registration removal.'
orm_refresh_cpanel_icon_sprite_cache_key
files_touched=1
while IFS='|' read -r key source target mode; do
    [[ "$key" == whm_appconfig ]] && continue
    orm_uninstall_transaction_target_matches_snapshot "$key" "$target" "$mode" \
        || { manual_recovery_required=1; orm_die "installed package target changed during uninstall: $key"; }
    [[ "$ORM_UNINSTALL_TX_TARGET_PRESENT" == 1 ]] || continue
    rm -f -- "$target" || orm_die "could not remove package target: $key"
    sync -f "$(dirname -- "$target")" || orm_die "could not sync package target removal: $key"
done < <(orm_package_file_map)
orm_uninstall_transaction_target_matches_snapshot install_manifest "$ORM_INSTALL_MANIFEST" 600 \
    || { manual_recovery_required=1; orm_die 'install manifest changed during uninstall.'; }
if [[ "$ORM_UNINSTALL_TX_TARGET_PRESENT" == 1 ]]; then
    rm -f -- "$ORM_INSTALL_MANIFEST" || orm_die 'could not remove install manifest.'
    sync -f "$(dirname -- "$ORM_INSTALL_MANIFEST")" || orm_die 'could not sync install manifest removal.'
fi
"$ORM_SYSTEMCTL" daemon-reload

if [[ "$whm_registered" -eq 1 ]]; then
    orm_uninstall_transaction_target_matches_snapshot whm_appconfig "$ORM_APPCONFIG" 600 \
        || { manual_recovery_required=1; orm_die 'WHM AppConfig changed during uninstall.'; }
    "$ORM_UNREGISTER_APPCONFIG" open_redis_manager
    if orm_registration_state; then
        orm_die 'WHM still reports ORM registered after unregister_appconfig.'
    else
        registration_status=$?
        [[ "$registration_status" -eq 1 ]] || orm_die 'could not verify WHM AppConfig unregistration.'
    fi
    if [[ -e "$ORM_APPCONFIG" || -L "$ORM_APPCONFIG" ]]; then
        orm_uninstall_transaction_target_matches_snapshot whm_appconfig "$ORM_APPCONFIG" 600 \
            || { manual_recovery_required=1; orm_die 'unregistered WHM AppConfig file changed during uninstall.'; }
        rm -- "$ORM_APPCONFIG" || orm_die 'could not remove exact unregistered WHM AppConfig file.'
    fi
    sync -f "$(dirname -- "$ORM_APPCONFIG")" || orm_die 'could not sync WHM AppConfig removal.'
fi

uninstall_succeeded=1
transaction_started=0
orm_uninstall_transaction_removed_state \
    || orm_die 'uninstall removal state is incomplete or unverifiable; the durable transaction remains.'
orm_uninstall_transaction_write_phase removal-verified \
    || orm_die 'uninstall files were removed but durable completion could not be recorded; administrator review is required.'
orm_uninstall_transaction_retire \
    || orm_die 'could not retire the durable uninstall transaction; administrator review is required.'
orm_remove_empty_owned_directories
if [[ "$instance_roots_populated" -eq 0 ]]; then
    orm_remove_empty_instance_directories \
        || printf 'ORM uninstaller: empty instance roots remain for administrator review.\n' >&2
else
    printf 'ORM uninstaller: preserved the existing instance metadata and data directories.\n'
fi
podman_state_dir="$ORM_PODMAN_STATE_ROOT"
if [[ -d "$podman_state_dir" && ! -L "$podman_state_dir" \
    && "$("$ORM_SYSTEMCTL" is-active orm-podman-metrics.service 2>/dev/null || true)" != active \
    && "$(stat -c '%u:%g:%a' -- "$podman_state_dir" 2>/dev/null || true)" == '0:0:700' ]]; then
    podman_state_safe=1
    for state_file in "$podman_state_dir/counter-baseline.json" "$podman_state_dir/counter-baseline.json.lock"; do
        if [[ -e "$state_file" || -L "$state_file" ]]; then
            [[ -f "$state_file" && ! -L "$state_file" \
                && "$(stat -c '%u:%g:%a:%h' -- "$state_file" 2>/dev/null || true)" == '0:0:600:1' ]] \
                || { podman_state_safe=0; break; }
        fi
    done
    if [[ "$podman_state_safe" -eq 1 ]]; then
        rm -f -- "$podman_state_dir/counter-baseline.json" "$podman_state_dir/counter-baseline.json.lock"
    else
        printf 'ORM uninstaller: preserved an unsafe EA Podman continuity-state path for manual review.\n' >&2
    fi
fi
printf 'Open Redis Manager panel files and registrations removed. Existing instance metadata, data, Redis/Valkey configuration, and the private anonymous Podman metrics snapshot were preserved.\n'
