#!/usr/bin/env bash
set -Eeuo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/lib.sh"

if [[ "${1:-}" == --help ]]; then
    printf 'Usage: sudo bash packaging/recover-uninstall-timer.sh\nRestores only a fleet timer stopped by an interrupted uninstall before hook or package mutation. A package-mutation marker requires administrator review.\n'
    exit 0
fi
[[ $# -eq 0 ]] || orm_die 'unexpected arguments.'
orm_require_root_and_platform
orm_acquire_lifecycle_lock "$0" "$@"
orm_no_retained_update_transaction \
    || orm_die 'a retained signed update transaction also needs recovery review.'

orm_uninstall_timer_journal_read \
    || orm_die 'the uninstall timer journal is missing or unsafe; administrator review is required.'
case "$ORM_UNINSTALL_JOURNAL_PHASE" in
    prepared|timer-stopping|timer-stopped) ;;
    *) orm_die 'uninstall may have changed hooks or package registration; timer-only recovery is unsafe.' ;;
esac
# This path can restore only the original timer. Even a partial workspace
# belongs to durable uninstall recovery, which also owns the package snapshot.
require_timer_only_journal() {
    local entry
    for entry in "$ORM_UPDATE_STATE_ROOT"/uninstall-transaction* "$ORM_UPDATE_STATE_ROOT"/uninstall-timer-journal*; do
        [[ "$entry" == "$(orm_uninstall_timer_journal_file)" ]] && continue
        [[ ! -e "$entry" && ! -L "$entry" ]] \
            || orm_die 'another uninstall artifact needs administrator review.'
    done
}

require_fleet_units() {
    local unit path
    for path in "$ORM_FLEET_BACKUP_STEP_TIMER" "$ORM_FLEET_BACKUP_STEP_SERVICE"; do
        unit="${path##*/}"
        orm_uninstall_transaction_unit_origin_safe "$unit" "$path" \
            && [[ "$("$ORM_SYSTEMCTL" show -p LoadState --value "$unit")" == loaded ]] \
            || orm_die 'fleet timer or service origin is unsafe; administrator review is required.'
    done
}

require_timer_only_journal
require_fleet_units
[[ -f "$ORM_INSTALL_MANIFEST" && ! -L "$ORM_INSTALL_MANIFEST" \
    && -f "$ORM_FLEET_BACKUP_STEP_TIMER" && ! -L "$ORM_FLEET_BACKUP_STEP_TIMER" \
    && -f "$ORM_FLEET_BACKUP_STEP_SERVICE" && ! -L "$ORM_FLEET_BACKUP_STEP_SERVICE" ]] \
    || orm_die 'the installed fleet package is incomplete; timer-only recovery is unsafe.'
orm_validate_install_manifest "$ORM_INSTALL_MANIFEST" \
    || orm_die 'the installed package no longer matches its manifest; timer-only recovery is unsafe.'
[[ "$(sha256sum "$ORM_INSTALL_MANIFEST" | cut -d' ' -f1)" == "$ORM_UNINSTALL_JOURNAL_MANIFEST_SHA256" \
    && "$(sha256sum "$ORM_FLEET_BACKUP_STEP_TIMER" | cut -d' ' -f1)" == "$ORM_UNINSTALL_JOURNAL_TIMER_SHA256" ]] \
    || orm_die 'the installed package identity differs from the journal; timer-only recovery is unsafe.'
original_journal="$(sha256sum -- "$(orm_uninstall_timer_journal_file)")"
orm_acquire_direct_maintenance_admission "$ORM_UPDATE_STATE_ROOT" \
    || orm_die 'could not hold exclusive broker admission for timer recovery.'
require_fleet_units
orm_wait_for_fleet_backup_step_idle \
    || orm_die 'the fleet backup step is not idle; timer recovery is unsafe.'
orm_fleet_backup_uninstall_ready \
    || orm_die 'fleet backup job state is active or unsafe; timer recovery is unsafe.'
orm_uninstall_timer_journal_read \
    || orm_die 'the uninstall timer journal changed during recovery.'
case "$ORM_UNINSTALL_JOURNAL_PHASE" in
    prepared|timer-stopping|timer-stopped) ;;
    *) orm_die 'uninstall package mutation may have started; timer recovery is unsafe.' ;;
esac
orm_validate_install_manifest "$ORM_INSTALL_MANIFEST" \
    || orm_die 'the installed package changed during recovery.'
[[ "$(sha256sum "$ORM_INSTALL_MANIFEST" | cut -d' ' -f1)" == "$ORM_UNINSTALL_JOURNAL_MANIFEST_SHA256" \
    && "$(sha256sum "$ORM_FLEET_BACKUP_STEP_TIMER" | cut -d' ' -f1)" == "$ORM_UNINSTALL_JOURNAL_TIMER_SHA256" ]] \
    || orm_die 'the installed package identity changed during recovery.'
require_original_state() {
    require_timer_only_journal
    orm_uninstall_timer_journal_safe \
        && [[ "$(sha256sum -- "$(orm_uninstall_timer_journal_file)")" == "$original_journal" ]] \
        || orm_die 'the original timer journal changed; administrator review is required.'
    require_fleet_units
}
require_original_state
"$ORM_SYSTEMCTL" stop orm-fleet-backup-step.timer \
    || orm_die 'could not stop the fleet timer for restoration.'
require_original_state
case "$ORM_UNINSTALL_JOURNAL_ENABLED" in
    enabled) "$ORM_SYSTEMCTL" enable orm-fleet-backup-step.timer ;;
    enabled-runtime) "$ORM_SYSTEMCTL" enable --runtime orm-fleet-backup-step.timer ;;
    disabled) "$ORM_SYSTEMCTL" disable orm-fleet-backup-step.timer ;;
esac || orm_die 'could not restore the fleet timer enablement.'
if [[ "$ORM_UNINSTALL_JOURNAL_ACTIVE" == active ]]; then
    require_original_state
    "$ORM_SYSTEMCTL" start orm-fleet-backup-step.timer \
        || orm_die 'could not reactivate the fleet timer.'
fi
[[ "$("$ORM_SYSTEMCTL" is-enabled orm-fleet-backup-step.timer 2>/dev/null || true)" == "$ORM_UNINSTALL_JOURNAL_ENABLED" \
    && "$("$ORM_SYSTEMCTL" is-active orm-fleet-backup-step.timer 2>/dev/null || true)" == "$ORM_UNINSTALL_JOURNAL_ACTIVE" ]] \
    || orm_die 'fleet timer restoration did not reach the journaled state.'
require_original_state
orm_uninstall_timer_journal_clear \
    || orm_die 'fleet timer restored, but the journal could not be cleared; administrator review is required.'
printf 'The interrupted uninstall stopped before package mutation. Fleet timer state was restored.\n'
