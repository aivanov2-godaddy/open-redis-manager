#!/usr/bin/env bash
set -Eeuo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/lib.sh"

if [[ "${1:-}" == --help ]]; then
    printf 'Usage: sudo bash packaging/recover-uninstall.sh --confirm|--cleanup-retired\nRestores an interrupted ORM uninstall from its root-private durable transaction or removes a verified terminal retirement residue. Run from the exact trusted source release used to uninstall.\n'
    exit 0
fi
[[ $# -eq 1 && ( "$1" == --confirm || "$1" == --cleanup-retired ) ]] \
    || orm_die 'explicit --confirm or --cleanup-retired is required.'
orm_require_root_and_platform
orm_acquire_lifecycle_lock "$0" "$@"
orm_no_retained_update_transaction || orm_die 'a signed update transaction also needs recovery review.'
if [[ "$1" == --cleanup-retired ]]; then
    orm_uninstall_transaction_cleanup_retired \
        || orm_die 'retired uninstall residue is unsafe or an active transaction exists.'
    printf 'Verified retired uninstall residue was removed.\n'
    exit 0
fi
orm_uninstall_transaction_read_baseline || orm_die 'the uninstall transaction or snapshots are unsafe.'
orm_acquire_direct_maintenance_admission "$ORM_UPDATE_STATE_ROOT" \
    || orm_die 'could not hold exclusive broker admission for uninstall recovery.'
orm_uninstall_transaction_read_baseline || orm_die 'uninstall transaction changed while acquiring admission.'
case "$ORM_UNINSTALL_TX_PHASE" in
    removal-verified)
        orm_uninstall_transaction_removed_state || orm_die 'verified removal no longer matches; administrator review is required.'
        orm_uninstall_transaction_retire || orm_die 'could not retire the verified uninstall transaction.'
        printf 'The completed uninstall transaction was verified and retired.\n'
        exit 0
        ;;
    prepared|quiescing|mutation-intent|restore-intent|restored-verified) ;;
    *) orm_die 'unrecognized uninstall transaction phase.' ;;
esac

# The source package, not the partly removed installed copy, defines the fixed
# allowlist. The durable map and each saved byte must match this release.
workspace="$(orm_uninstall_transaction_path)"
record() {
    local key="$1" line
    line="$(awk -F'|' -v key="$key" '$1 == key { if (seen++) exit 2; print $2 "|" $3 } END { if (!seen) exit 1 }' \
        "$workspace/inventory")" || return 1
    printf '%s\n' "$line"
}
# Only an interrupted mutation may leave originally present paths missing.
# The terminal comparison also runs after a normal restore, before retirement.
require_exact=0
file_matches_snapshot_or_absent() {
    local target="$1" mode="$2" present="$3" digest="$4" metadata
    [[ ! -L "$target" ]] || return 1
    if [[ ! -e "$target" ]]; then
        [[ "$present" == 0 || "$require_exact" == 0 ]]
        return $?
    fi
    [[ "$present" == 1 && -f "$target" ]] || return 1
    orm_safe_root_owned_parent_chain "$target" || return 1
    metadata="$(stat -c '%u:%g:%a:%h' -- "$target" 2>/dev/null)" || return 1
    [[ "$metadata" == "0:0:$mode:1" \
        && "$(sha256sum "$target" | awk '{print $1}')" == "$digest" ]]
}
assert_external_known() {
    local key target present digest
    local dynamicui="$ORM_CPANEL_ROOT/base/frontend/$ORM_CPanel_THEME/dynamicui"
    for key in dynamicui_open_redis_manager dynamicui_group_orm_cache_control; do
        target="$dynamicui/$key.conf"
        IFS='|' read -r present digest < <(record "$key") || return 1
        file_matches_snapshot_or_absent "$target" 644 "$present" "$digest" || return 1
    done
}
assert_whm_known() {
    local present digest state=0
    IFS='|' read -r present digest < <(record whm_appconfig) || return 1
    orm_registration_state || state=$?
    [[ "$state" == 0 || "$state" == 1 ]] || return 1
    if [[ "${ORM_UNINSTALL_TX_BASELINE[whm_registered]}" == 1 ]]; then
        [[ "$present" == 1 && ( "$state" == 0 || "$require_exact" == 0 ) ]] || return 1
        if [[ "$state" == 0 ]]; then
            [[ -f "$ORM_APPCONFIG" ]] || return 1
            file_matches_snapshot_or_absent "$ORM_APPCONFIG" 600 1 "$digest" || return 1
        else
            # unregister_appconfig may clear its external state before
            # unlinking the exact original file.
            file_matches_snapshot_or_absent "$ORM_APPCONFIG" 600 1 "$digest" || return 1
        fi
    else
        [[ "$present" == 0 && "$state" == 1 \
            && ! -e "$ORM_APPCONFIG" && ! -L "$ORM_APPCONFIG" ]] || return 1
    fi
}
assert_hooks_known() {
    local current=0
    orm_account_create_hook_state || current=$?
    [[ "$current" == 0 || "$current" == 1 ]] || return 1
    [[ "$current" == "${ORM_UNINSTALL_TX_BASELINE[create_hook]}" || ( "$require_exact" == 0 && "$current" == 1 ) ]] || return 1
    current=0
    orm_account_remove_hook_state || current=$?
    [[ "$current" == 0 || "$current" == 1 ]] || return 1
    [[ "$current" == "${ORM_UNINSTALL_TX_BASELINE[remove_hook]}" || ( "$require_exact" == 0 && "$current" == 1 ) ]]
}
assert_targets_known() {
    local key source target mode present digest recorded_key extra
    exec {inventory_fd}<"$workspace/inventory" || return 1
    while IFS='|' read -r key source target mode; do
        IFS='|' read -r recorded_key present digest extra <&"$inventory_fd" || { exec {inventory_fd}<&-; return 1; }
        [[ "$key" == "$recorded_key" && -z "${extra:-}" ]] || { exec {inventory_fd}<&-; return 1; }
        file_matches_snapshot_or_absent "$target" "$mode" "$present" "$digest" \
            || { exec {inventory_fd}<&-; return 1; }
        if [[ "$present" == 1 && "$key" != whm_appconfig ]]; then
            source="$ORM_REPO_ROOT/$source"
            [[ -f "$source" && ! -L "$source" \
                && "$(sha256sum "$source" | awk '{print $1}')" == "$digest" ]] \
                || { exec {inventory_fd}<&-; return 1; }
        fi
    done <"$workspace/map"
    IFS='|' read -r recorded_key present digest extra <&"$inventory_fd" || { exec {inventory_fd}<&-; return 1; }
    exec {inventory_fd}<&-
    [[ "$recorded_key" == install_manifest && -z "${extra:-}" ]] || return 1
    file_matches_snapshot_or_absent "$ORM_INSTALL_MANIFEST" 600 "$present" "$digest"
}
assert_unit_states_known() {
    local specification key path unit present digest baseline_key expected_active expected_enabled
    for specification in \
        "fleet_backup_step_timer|$ORM_FLEET_BACKUP_STEP_TIMER|orm-fleet-backup-step.timer|fleet_timer" \
        "fleet_backup_step_service|$ORM_FLEET_BACKUP_STEP_SERVICE|orm-fleet-backup-step.service|step" \
        "provider_events_timer|$ORM_PROVIDER_EVENTS_TIMER|orm-provider-events.timer|provider_timer" \
        "provider_events_service|$ORM_PROVIDER_EVENTS_SERVICE|orm-provider-events.service|provider_service" \
        "podman_metrics_timer|$ORM_PODMAN_METRICS_TIMER|orm-podman-metrics.timer|podman_timer" \
        "podman_metrics_service|$ORM_PODMAN_METRICS_SERVICE|orm-podman-metrics.service|podman_service" \
        "broker_unit|$ORM_BROKER_UNIT|orm-broker.service|broker"; do
        IFS='|' read -r key path unit baseline_key <<<"$specification"
        IFS='|' read -r present digest < <(record "$key") || return 1
        if [[ "$require_exact" == 1 && "$baseline_key" != step && "$baseline_key" != broker ]]; then
            [[ "$present" == "${ORM_UNINSTALL_TX_BASELINE[${baseline_key}_present]}" ]] || return 1
        fi
        if [[ "$present" == 0 ]]; then
            orm_uninstall_transaction_absent_unit_safe "$unit" "$path" || return 1
            continue
        fi
        [[ "$require_exact" == 1 ]] || continue
        [[ "$("$ORM_SYSTEMCTL" show -p LoadState --value "$unit")" == loaded ]] || return 1
        # The step has no recorded active baseline. A start refused by the
        # retained transaction can leave an idle oneshot in the failed state.
        if [[ "$baseline_key" == step ]]; then
            case "$("$ORM_SYSTEMCTL" is-active "$unit" 2>/dev/null || true)" in
                inactive|failed) continue ;;
                *) return 1 ;;
            esac
        fi
        expected_active="${ORM_UNINSTALL_TX_BASELINE[${baseline_key}_active]}"
        [[ "$("$ORM_SYSTEMCTL" is-active "$unit" 2>/dev/null || true)" == "$expected_active" ]] || return 1
        if [[ "$unit" == *.timer || "$baseline_key" == broker ]]; then
            expected_enabled="${ORM_UNINSTALL_TX_BASELINE[${baseline_key}_enabled]}"
            [[ "$("$ORM_SYSTEMCTL" is-enabled "$unit" 2>/dev/null || true)" == "$expected_enabled" ]] || return 1
        fi
        if [[ "$baseline_key" == broker && "$expected_active" == active ]]; then
            orm_wait_for_broker_socket || return 1
        fi
    done
}
fixed_unit_path() {
    case "$1" in
        orm-fleet-backup-step.timer) printf '%s\n' "$ORM_FLEET_BACKUP_STEP_TIMER" ;;
        orm-fleet-backup-step.service) printf '%s\n' "$ORM_FLEET_BACKUP_STEP_SERVICE" ;;
        orm-provider-events.timer) printf '%s\n' "$ORM_PROVIDER_EVENTS_TIMER" ;;
        orm-provider-events.service) printf '%s\n' "$ORM_PROVIDER_EVENTS_SERVICE" ;;
        orm-podman-metrics.timer) printf '%s\n' "$ORM_PODMAN_METRICS_TIMER" ;;
        orm-podman-metrics.service) printf '%s\n' "$ORM_PODMAN_METRICS_SERVICE" ;;
        orm-broker.service) printf '%s\n' "$ORM_BROKER_UNIT" ;;
        *) return 1 ;;
    esac
}
assert_fixed_unit_origins_safe() {
    local unit path
    for unit in orm-fleet-backup-step.timer orm-fleet-backup-step.service \
        orm-provider-events.timer orm-provider-events.service \
        orm-podman-metrics.timer orm-podman-metrics.service orm-broker.service; do
        path="$(fixed_unit_path "$unit")" || return 1
        orm_uninstall_transaction_unit_origin_safe "$unit" "$path" || return 1
    done
}

# Neither phase needs another restore. Refuse drift before touching any
# registration, unit or package file. Keep the durable fence on mismatch.
case "$ORM_UNINSTALL_TX_PHASE" in
    prepared|restored-verified) require_exact=1 ;;
esac
assert_targets_known || orm_die 'a package target or source release is unknown; no recovery mutation was made.'
assert_external_known || orm_die 'cPanel Jupiter registration state is unknown; no recovery mutation was made.'
assert_whm_known || orm_die 'WHM AppConfig state is unknown; no recovery mutation was made.'
assert_hooks_known || orm_die 'account-hook registration state is unknown; no recovery mutation was made.'
assert_unit_states_known || orm_die 'an ORM unit is unsafe or differs from its required baseline; no recovery mutation was made.'
assert_fixed_unit_origins_safe || orm_die 'an ORM unit is loaded from an unknown systemd source; no recovery mutation was made.'
if orm_active_instance_units_exist; then
    orm_die 'an ORM-managed instance unit is active; recovery is unsafe.'
else
    unit_status=$?
    [[ "$unit_status" == 1 ]] || orm_die 'could not verify managed instance unit activity.'
fi
orm_uninstall_transaction_store_ready || orm_die 'fleet backup Store state is active or unsafe.'
step_active="$("$ORM_SYSTEMCTL" is-active orm-fleet-backup-step.service 2>/dev/null || true)"
[[ "$step_active" == inactive || "$step_active" == failed || "$step_active" == not-found ]] \
    || orm_die 'the fleet backup step is not idle.'

if [[ "$require_exact" == 1 ]]; then
    if [[ "$ORM_UNINSTALL_TX_PHASE" == prepared ]]; then
        orm_uninstall_transaction_write_phase restored-verified \
            || orm_die 'could not record the unchanged installation.'
    fi
    orm_uninstall_transaction_retire || orm_die 'could not retire the verified installation.'
    printf 'The original installation was verified and the interrupted transaction retired.\n'
    exit 0
fi

orm_uninstall_transaction_write_phase restore-intent \
    || orm_die 'could not durably record uninstall recovery intent.'
# Quiesce only fixed ORM units. The admission descriptor remains held until exit.
for unit in orm-fleet-backup-step.timer orm-provider-events.timer orm-podman-metrics.timer \
    orm-provider-events.service orm-podman-metrics.service orm-broker.service; do
    unit_path="$(fixed_unit_path "$unit")" || orm_die 'unknown ORM unit before recovery stop.'
    orm_uninstall_transaction_unit_origin_safe "$unit" "$unit_path" \
        || orm_die "unit origin changed before recovery stop: $unit"
    active="$("$ORM_SYSTEMCTL" is-active "$unit" 2>/dev/null || true)"
    case "$active" in
        active) "$ORM_SYSTEMCTL" stop "$unit" || orm_die "could not stop $unit for recovery." ;;
        inactive|failed|not-found) ;;
        *) orm_die "could not verify $unit activity for recovery." ;;
    esac
done
orm_uninstall_transaction_store_ready || orm_die 'fleet backup Store changed during recovery.'
assert_targets_known && assert_external_known && assert_whm_known && assert_hooks_known \
    && assert_unit_states_known \
    || orm_die 'package or registration state changed during recovery.'

restore_saved_file() {
    local key="$1" target="$2" mode="$3" present="$4" digest="$5" temporary
    [[ "$present" == 1 ]] || { [[ ! -e "$target" && ! -L "$target" ]]; return $?; }
    file_matches_snapshot_or_absent "$target" "$mode" 1 "$digest" || return 1
    [[ -e "$target" ]] && return 0
    orm_safe_root_owned_parent_chain "$target" || return 1
    [[ -d "$(dirname -- "$target")" ]] || return 1
    temporary="$(mktemp "$(dirname -- "$target")/.orm-uninstall-restore.XXXXXXXX")" || return 1
    if ! cp -- "$workspace/files/$key" "$temporary" \
        || ! chown root:root -- "$temporary" || ! chmod "$mode" -- "$temporary" \
        || [[ "$(sha256sum "$temporary" | awk '{print $1}')" != "$digest" ]] \
        || ! sync -f "$temporary" \
        || ! ln -T -- "$temporary" "$target"; then
        rm -f -- "$temporary"
        return 1
    fi
    # The link creates the target atomically without replacing a path that
    # appeared after the absence check. Remove the private link before readback.
    rm -- "$temporary" || return 1
    sync -f "$(dirname -- "$target")" || return 1
    [[ -f "$target" && ! -L "$target" \
        && "$(stat -c '%u:%g:%a:%h' -- "$target")" == "0:0:$mode:1" \
        && "$(sha256sum "$target" | awk '{print $1}')" == "$digest" ]]
}
exec {inventory_fd}<"$workspace/inventory" || orm_die 'could not read uninstall inventory.'
while IFS='|' read -r key source target mode; do
    IFS='|' read -r recorded_key present digest extra <&"$inventory_fd" || orm_die 'uninstall inventory is incomplete.'
    [[ "$key" == "$recorded_key" ]] || orm_die 'uninstall inventory changed.'
    [[ "$key" == whm_appconfig ]] && continue
    restore_saved_file "$key" "$target" "$mode" "$present" "$digest" \
        || orm_die "could not safely restore $key."
done <"$workspace/map"
IFS='|' read -r recorded_key present digest extra <&"$inventory_fd" || orm_die 'manifest record is missing.'
exec {inventory_fd}<&-
[[ "$recorded_key" == install_manifest ]] || orm_die 'manifest record is unknown.'
restore_saved_file install_manifest "$ORM_INSTALL_MANIFEST" 600 "$present" "$digest" \
    || orm_die 'could not safely restore the install manifest.'
"$ORM_SYSTEMCTL" daemon-reload || orm_die 'could not reload ORM systemd units.'
assert_fixed_unit_origins_safe || orm_die 'ORM unit origin changed after systemd reload.'

# cPanel registration is regenerated only from the previously snapshotted archive.
IFS='|' read -r cpanel_present cpanel_digest < <(record dynamicui_open_redis_manager)
if [[ "$cpanel_present" == 1 ]]; then
    orm_install_cpanel_plugin_registration "$workspace/cpanel-archive.tar.gz" --theme "$ORM_CPanel_THEME" \
        || orm_die 'could not restore the cPanel registration.'
    local_dynamicui="$ORM_CPANEL_ROOT/base/frontend/$ORM_CPanel_THEME/dynamicui"
    for key in dynamicui_open_redis_manager dynamicui_group_orm_cache_control; do
        IFS='|' read -r present digest < <(record "$key")
        [[ -f "$local_dynamicui/$key.conf" \
            && "$(stat -c '%u:%g:%a:%h' -- "$local_dynamicui/$key.conf" 2>/dev/null)" == 0:0:644:1 \
            && "$(sha256sum "$local_dynamicui/$key.conf" | awk '{print $1}')" == "$digest" ]] \
            || orm_die 'cPanel registration differs from the original exact records.'
    done
    sync -f "$local_dynamicui" || orm_die 'could not sync restored cPanel registration.'
fi

IFS='|' read -r whm_present whm_digest < <(record whm_appconfig)
if [[ "${ORM_UNINSTALL_TX_BASELINE[whm_registered]}" == 1 ]]; then
    registration_status=0
    orm_registration_state || registration_status=$?
    if [[ "$registration_status" -ne 0 ]]; then
        [[ "$registration_status" -eq 1 ]] || orm_die 'WHM registration state became unknown.'
        if [[ -e "$ORM_APPCONFIG" || -L "$ORM_APPCONFIG" ]]; then
            file_matches_snapshot_or_absent "$ORM_APPCONFIG" 600 1 "$whm_digest" \
                || orm_die 'unregistered WHM AppConfig file changed before restoration.'
            rm -- "$ORM_APPCONFIG" || orm_die 'could not retire exact unregistered WHM AppConfig file.'
            sync -f "$(dirname -- "$ORM_APPCONFIG")" \
                || orm_die 'could not sync WHM AppConfig cleanup.'
        fi
        source_dir="$workspace/appconfig-source"
        source_file="$source_dir/open_redis_manager.conf"
        if [[ ! -e "$source_dir" && ! -L "$source_dir" ]]; then
            install -d -o root -g root -m 0700 -- "$source_dir" \
                || orm_die 'could not prepare private WHM AppConfig source directory.'
            sync -f "$workspace" || orm_die 'could not sync WHM AppConfig source directory.'
        fi
        [[ -d "$source_dir" && ! -L "$source_dir" \
            && "$(stat -c '%u:%g:%a' -- "$source_dir" 2>/dev/null)" == 0:0:700 ]] \
            || orm_die 'private WHM AppConfig source directory is unsafe.'
        if [[ ! -e "$source_file" && ! -L "$source_file" ]]; then
            orm_appconfig_source_from_registered "$workspace/files/whm_appconfig" "$source_file" \
                || orm_die 'could not prepare exact WHM AppConfig source.'
            sync -f "$source_file" && sync -f "$source_dir" \
                || orm_die 'could not durably prepare WHM AppConfig source.'
        else
            [[ -f "$source_file" && ! -L "$source_file" \
                && "$(stat -c '%u:%g:%a:%h' "$source_file")" == 0:0:600:1 ]] \
                || orm_die 'retained WHM AppConfig source is unsafe.'
            orm_appconfig_source_matches "$workspace/files/whm_appconfig" "$source_file" \
                || orm_die 'retained WHM AppConfig source changed.'
        fi
        "$ORM_REGISTER_APPCONFIG" "$source_file" || orm_die 'could not re-register WHM AppConfig.'
    fi
    orm_registration_state || orm_die 'WHM AppConfig registration was not restored.'
    [[ -f "$ORM_APPCONFIG" && ! -L "$ORM_APPCONFIG" \
        && "$(stat -c '%u:%g:%a:%h' -- "$ORM_APPCONFIG")" == 0:0:600:1 \
        && "$(sha256sum "$ORM_APPCONFIG" | awk '{print $1}')" == "$whm_digest" ]] \
        || orm_die 'WHM AppConfig bytes differ from the original registration.'
    sync -f "$(dirname -- "$ORM_APPCONFIG")" \
        || orm_die 'could not sync restored WHM AppConfig registration.'
    "$ORM_RESTART_CPANELD" --restart || orm_die 'could not refresh WHM AppConfig registration.'
fi

if [[ "${ORM_UNINSTALL_TX_BASELINE[create_hook]}" == 0 ]]; then
    orm_ensure_account_create_hook || orm_die 'could not restore the account-create hook.'
fi
if [[ "${ORM_UNINSTALL_TX_BASELINE[remove_hook]}" == 0 ]]; then
    orm_ensure_account_remove_hook || orm_die 'could not restore the account-remove hook.'
fi

restore_timer() {
    local unit="$1" wanted_enabled="$2" wanted_active="$3" observed_enabled observed_active path
    path="$(fixed_unit_path "$unit")" || return 1
    orm_uninstall_transaction_unit_origin_safe "$unit" "$path" || return 1
    case "$wanted_enabled" in
        enabled) "$ORM_SYSTEMCTL" enable "$unit" || return 1 ;;
        enabled-runtime) "$ORM_SYSTEMCTL" enable --runtime "$unit" || return 1 ;;
        disabled) "$ORM_SYSTEMCTL" disable "$unit" || return 1 ;;
        *) return 1 ;;
    esac
    if [[ "$wanted_active" == active ]]; then "$ORM_SYSTEMCTL" start "$unit" || return 1; fi
    observed_enabled="$("$ORM_SYSTEMCTL" is-enabled "$unit" 2>/dev/null || true)"
    observed_active="$("$ORM_SYSTEMCTL" is-active "$unit" 2>/dev/null || true)"
    [[ "$observed_enabled" == "$wanted_enabled" && "$observed_active" == "$wanted_active" ]]
}
restore_service() {
    local unit="$1" wanted_active="$2" observed_active path
    path="$(fixed_unit_path "$unit")" || return 1
    orm_uninstall_transaction_unit_origin_safe "$unit" "$path" || return 1
    if [[ "$wanted_active" == active ]]; then "$ORM_SYSTEMCTL" start "$unit" || return 1; fi
    observed_active="$("$ORM_SYSTEMCTL" is-active "$unit" 2>/dev/null || true)"
    [[ "$observed_active" == "$wanted_active" ]]
}
if [[ "${ORM_UNINSTALL_TX_BASELINE[provider_service_present]}" == 1 ]]; then
    restore_service orm-provider-events.service "${ORM_UNINSTALL_TX_BASELINE[provider_service_active]}" \
        || orm_die 'could not restore provider event service activity.'
fi
# Podman uses a distinct unit name from provider events.
if [[ "${ORM_UNINSTALL_TX_BASELINE[podman_service_present]}" == 1 ]]; then
    restore_service orm-podman-metrics.service "${ORM_UNINSTALL_TX_BASELINE[podman_service_active]}" \
        || orm_die 'could not restore Podman metrics service activity.'
fi
if [[ "${ORM_UNINSTALL_TX_BASELINE[provider_timer_present]}" == 1 ]]; then
    restore_timer orm-provider-events.timer "${ORM_UNINSTALL_TX_BASELINE[provider_timer_enabled]}" \
        "${ORM_UNINSTALL_TX_BASELINE[provider_timer_active]}" || orm_die 'could not restore provider timer.'
fi
if [[ "${ORM_UNINSTALL_TX_BASELINE[podman_timer_present]}" == 1 ]]; then
    restore_timer orm-podman-metrics.timer "${ORM_UNINSTALL_TX_BASELINE[podman_timer_enabled]}" \
        "${ORM_UNINSTALL_TX_BASELINE[podman_timer_active]}" || orm_die 'could not restore Podman timer.'
fi
if [[ "${ORM_UNINSTALL_TX_BASELINE[fleet_timer_present]}" == 1 ]]; then
    restore_timer orm-fleet-backup-step.timer "${ORM_UNINSTALL_TX_BASELINE[fleet_timer_enabled]}" \
        "${ORM_UNINSTALL_TX_BASELINE[fleet_timer_active]}" || orm_die 'could not restore fleet backup timer.'
fi
IFS='|' read -r broker_present broker_digest < <(record broker_unit)
if [[ "$broker_present" == 1 ]]; then
    orm_uninstall_transaction_unit_origin_safe orm-broker.service "$ORM_BROKER_UNIT" \
        || orm_die 'broker unit origin changed before restoration.'
    case "${ORM_UNINSTALL_TX_BASELINE[broker_enabled]}" in
        enabled) "$ORM_SYSTEMCTL" enable orm-broker.service ;;
        enabled-runtime) "$ORM_SYSTEMCTL" enable --runtime orm-broker.service ;;
        disabled) "$ORM_SYSTEMCTL" disable orm-broker.service ;;
    esac || orm_die 'could not restore broker enablement.'
    if [[ "${ORM_UNINSTALL_TX_BASELINE[broker_active]}" == active ]]; then
        orm_uninstall_share_broker_admission || orm_die 'could not hand off admission for broker startup.'
        "$ORM_SYSTEMCTL" start orm-broker.service || orm_die 'could not restart broker.'
        orm_wait_for_broker_socket || orm_die 'broker socket did not become ready.'
    fi
    [[ "$("$ORM_SYSTEMCTL" is-enabled orm-broker.service 2>/dev/null || true)" == "${ORM_UNINSTALL_TX_BASELINE[broker_enabled]}" \
        && "$("$ORM_SYSTEMCTL" is-active orm-broker.service 2>/dev/null || true)" == "${ORM_UNINSTALL_TX_BASELINE[broker_active]}" ]] \
        || orm_die 'broker did not return to its original state.'
fi
require_exact=1
assert_targets_known && assert_external_known && assert_whm_known && assert_hooks_known \
    && assert_unit_states_known && assert_fixed_unit_origins_safe \
    || orm_die 'restored package, registration or service state failed final verification.'
orm_uninstall_transaction_write_phase restored-verified \
    || orm_die 'restored state could not be durably recorded.'
orm_uninstall_transaction_retire || orm_die 'could not retire restored uninstall transaction.'
printf 'The interrupted uninstall was restored to its original package and registration state.\n'
