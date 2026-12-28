#!/usr/bin/env bash
set -Eeuo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/lib.sh"

if [[ "${1:-}" == --help ]]; then
    printf 'Usage: sudo bash packaging/install.sh\nInstalls the ORM cPanel/WHM entries and account-scoped Redis/Valkey lifecycle adapter.\n'
    exit 0
fi
[[ $# -eq 0 ]] || orm_die 'unexpected arguments.'
orm_require_root_and_platform
orm_acquire_lifecycle_lock "$0" "$@"
orm_no_unresolved_uninstall_timer_journal || orm_die 'an unresolved uninstall timer journal requires explicit recovery or administrator review.'
orm_no_retained_update_transaction || orm_die 'a retained or unverifiable signed update transaction requires recovery review before packaging operations.'
orm_prepare_maintenance_admission || orm_die 'the persistent broker-maintenance admission state is unavailable or unsafe.'
orm_native_install_is_idle || orm_die 'native package job state is active or unverified; review it before packaging operations.'
if orm_installation_matches_current_package; then
    orm_ensure_account_create_hook || orm_die 'could not verify or register the non-blocking account-create hook.'
    orm_ensure_account_remove_hook || orm_die 'could not verify or register the account-removal cleanup hook.'
    printf 'Open Redis Manager already matches this package; account lifecycle hook registrations are verified.\n'
    exit 0
fi
orm_require_provider_event_tls
orm_install_paths_are_clear

archive="$(mktemp "${TMPDIR:-/tmp}/orm-cpanel-plugin.XXXXXXXX.tar.gz")"
registered_cpanel=0
registered_whm=0
installed_files=0
broker_started=0
provider_events_timer_started=0
podman_metrics_timer_started=0
cleanup_on_error() {
    local status=$?
    if [[ "$status" -ne 0 ]]; then
        if [[ "$ORM_ACCOUNT_HOOK_ADDED" -eq 1 ]]; then
            orm_remove_account_create_hook >/dev/null 2>&1 || true
        fi
        if [[ "$ORM_ACCOUNT_REMOVE_HOOK_ADDED" -eq 1 ]]; then
            orm_remove_account_remove_hook >/dev/null 2>&1 || true
        fi
        if [[ "$broker_started" -eq 1 ]]; then
            "$ORM_SYSTEMCTL" disable --now orm-broker.service >/dev/null 2>&1 || true
        fi
        if [[ "$provider_events_timer_started" -eq 1 ]]; then
            "$ORM_SYSTEMCTL" disable --now orm-provider-events.timer >/dev/null 2>&1 || true
            "$ORM_SYSTEMCTL" stop orm-provider-events.service >/dev/null 2>&1 || true
        fi
        if [[ "$podman_metrics_timer_started" -eq 1 ]]; then
            "$ORM_SYSTEMCTL" disable --now orm-podman-metrics.timer >/dev/null 2>&1 || true
            "$ORM_SYSTEMCTL" stop orm-podman-metrics.service >/dev/null 2>&1 || true
        fi
        if [[ "$registered_whm" -eq 1 ]]; then
            "$ORM_UNREGISTER_APPCONFIG" open_redis_manager >/dev/null 2>&1 || true
        fi
        if [[ "$registered_cpanel" -eq 1 ]]; then
            if "$ORM_UNINSTALL_PLUGIN" "$archive" --theme="$ORM_CPanel_THEME" >/dev/null 2>&1; then
                orm_refresh_cpanel_icon_sprite_cache_key
            fi
        fi
        if [[ "$installed_files" -eq 1 ]]; then
            local key source target mode
            while IFS='|' read -r key source target mode; do
                if [[ "$key" == whm_appconfig ]]; then
                    if orm_appconfig_matches_package "$target"; then rm -f -- "$target"; fi
                    continue
                fi
                if [[ -f "$target" && ! -L "$target" ]] && cmp -s -- "$source" "$target"; then
                    rm -f -- "$target"
                fi
            done < <(orm_package_file_map)
            [[ ! -f "$ORM_INSTALL_MANIFEST" || -L "$ORM_INSTALL_MANIFEST" ]] || rm -f -- "$ORM_INSTALL_MANIFEST"
            "$ORM_SYSTEMCTL" daemon-reload >/dev/null 2>&1 || true
            orm_remove_prepared_instance_directories || true
            orm_remove_prepared_provider_event_storage || true
            orm_remove_empty_owned_directories
        fi
    fi
    rm -f -- "$archive"
    exit "$status"
}
trap cleanup_on_error EXIT

orm_make_cpanel_archive "$archive"
registered_cpanel=1
orm_install_cpanel_plugin_registration "$archive" --theme "$ORM_CPanel_THEME"

umask 022
installed_files=1
orm_prepare_instance_directories
orm_prepare_provider_event_storage
while IFS='|' read -r key source target mode; do
    if [[ "$key" == whm_appconfig ]]; then continue; fi
    [[ -f "$source" ]] || orm_die "package file is missing: $source"
    mkdir -p -- "$(dirname -- "$target")"
    install -m "$mode" "$source" "$target"
done < <(orm_package_file_map)
orm_refresh_cpanel_icon_sprite_cache_key
"$ORM_SYSTEMCTL" daemon-reload
broker_started=1
"$ORM_SYSTEMCTL" enable --now orm-broker.service
provider_events_timer_started=1
"$ORM_SYSTEMCTL" enable --now orm-provider-events.timer
podman_metrics_timer_started=1
"$ORM_SYSTEMCTL" enable --now orm-podman-metrics.timer
registered_whm=1
"$ORM_REGISTER_APPCONFIG" "$ORM_PACKAGE_ROOT/whm/open_redis_manager.conf"
orm_ensure_account_create_hook || orm_die 'could not register the non-blocking account-create hook.'
orm_ensure_account_remove_hook || orm_die 'could not register the account-removal cleanup hook.'
orm_write_install_manifest "$ORM_INSTALL_MANIFEST"
printf 'Open Redis Manager installed. Account-scoped lifecycle, hourly usage history, and backup/restore controls are available; disposable-host validation is still required.\n'
