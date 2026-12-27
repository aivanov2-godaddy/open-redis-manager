#!/usr/bin/env bash
set -Eeuo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
fixture="$(mktemp -d "${TMPDIR:-/tmp}/orm-fleet-mutation.XXXXXXXX")"
trap 'rm -rf -- "$fixture"' EXIT
chmod 0700 -- "$fixture"
export TEST_FLEET_FIXTURE="$fixture"
cat >"$fixture/systemctl" <<'SH'
#!/usr/bin/env bash
set -Eeuo pipefail
fixture="$(cd -- "$(dirname -- "$0")" && pwd -P)"
case "$1:$2" in
    is-enabled:orm-fleet-backup-step.timer) cat "$fixture/timer-enabled" ;;
    is-active:orm-fleet-backup-step.timer)
        if [[ -e "$fixture/flip-timer" ]]; then
            count="$(cat "$fixture/timer-reads")"
            count=$((count + 1))
            printf '%s\n' "$count" >"$fixture/timer-reads"
            if (( count > 1 )); then printf 'active\n'; exit 0; fi
        fi
        cat "$fixture/timer-active" ;;
    is-enabled:orm-fleet-backup-step.service)
        if [[ -e "$fixture/flip-service" ]]; then
            count="$(cat "$fixture/service-reads")"
            count=$((count + 1))
            printf '%s\n' "$count" >"$fixture/service-reads"
            if (( count > 1 )); then printf 'enabled\n'; exit 0; fi
        fi
        cat "$fixture/service-enabled" ;;
    is-active:orm-fleet-backup-step.service) cat "$fixture/service-active" ;;
    list-jobs:*) [[ ! -e "$fixture/list-failure" ]] ;;
    list-units:*) [[ ! -e "$fixture/list-failure" ]] ;;
    *) exit 2 ;;
esac
SH
cat >"$fixture/perl" <<'SH'
#!/usr/bin/env bash
if [[ "$1" == -I ]]; then
    [[ ! -e "$TEST_FLEET_FIXTURE/store-unresolved" ]]
    exit $?
fi
exec /usr/bin/perl "$@"
SH
chmod 0700 -- "$fixture/systemctl" "$fixture/perl"
# shellcheck source=../packaging/lib.sh
source "$repo_root/packaging/lib.sh"
ORM_SYSTEMCTL="$fixture/systemctl"
ORM_PERL="$fixture/perl"
ORM_FLEET_BACKUP_STEP_TIMER="$fixture/orm-fleet-backup-step.timer"
ORM_FLEET_BACKUP_STEP_SERVICE="$fixture/orm-fleet-backup-step.service"
ORM_3RDPARTY="$fixture/orm"
fixture_store_root="$fixture/fleet-backup-jobs"
module="$ORM_3RDPARTY/lib/Orm/Broker/FleetBackupJobStore.pm"

check_ready() {
    _orm_fleet_backup_package_mutation_ready_at "$fixture_store_root"
}

set_state() {
    printf '%s\n' "$1" >"$fixture/timer-enabled"
    printf '%s\n' "$2" >"$fixture/timer-active"
    printf '%s\n' "$3" >"$fixture/service-enabled"
    printf '%s\n' "$4" >"$fixture/service-active"
}
expect_rejected() {
    if check_ready; then
        printf 'Unsafe fleet state was accepted: %s\n' "$1" >&2
        exit 1
    fi
}
set_state not-found not-found not-found not-found
check_ready
mkdir -p -- "$fixture_store_root"
expect_rejected 'orphan Store root without installed reader'
rmdir -- "$fixture_store_root"
mkdir -p -- "$(dirname -- "$module")"
printf 'fixture\n' >"$module"
printf 'fixture\n' >"$ORM_FLEET_BACKUP_STEP_TIMER"
printf 'fixture\n' >"$ORM_FLEET_BACKUP_STEP_SERVICE"
chmod 0644 -- "$module" "$ORM_FLEET_BACKUP_STEP_TIMER" "$ORM_FLEET_BACKUP_STEP_SERVICE"
set_state disabled inactive static inactive
check_ready

set_state enabled active static inactive; expect_rejected 'enabled timer'
set_state enabled-runtime inactive static inactive; expect_rejected 'runtime-enabled timer'
set_state disabled active static inactive; expect_rejected 'active timer'
set_state disabled inactive static active; expect_rejected 'active step'
set_state disabled inactive static failed; expect_rejected 'failed step'
set_state disabled inactive static unknown; expect_rejected 'unknown step'
set_state disabled inactive static inactive
touch "$fixture/store-unresolved"; expect_rejected 'unresolved Store'; rm "$fixture/store-unresolved"
touch "$fixture/list-failure"; expect_rejected 'unavailable systemd inventory'; rm "$fixture/list-failure"
printf '0\n' >"$fixture/timer-reads"
touch "$fixture/flip-timer"; expect_rejected 'timer changed after Store audit'; rm "$fixture/flip-timer"
printf '0\n' >"$fixture/service-reads"
touch "$fixture/flip-service"; expect_rejected 'step enablement changed after Store audit'; rm "$fixture/flip-service"
rm "$ORM_FLEET_BACKUP_STEP_SERVICE"; expect_rejected 'incomplete installed pair'
printf 'fixture\n' >"$ORM_FLEET_BACKUP_STEP_SERVICE"; chmod 0644 "$ORM_FLEET_BACKUP_STEP_SERVICE"
rm "$ORM_FLEET_BACKUP_STEP_TIMER"
ln -s -- "$fixture/timer-enabled" "$ORM_FLEET_BACKUP_STEP_TIMER"
expect_rejected 'symlinked timer unit'

for key in fleet_backup_step_bin fleet_backup_step_service fleet_backup_step_timer; do
    orm_package_file_map | grep -q "^${key}|"
    grep -q "^${key}|" "$repo_root/packaging/release-install-map.txt"
done
grep -q 'orm_fleet_backup_package_mutation_ready' "$repo_root/packaging/apply-release.sh"
grep -q 'orm_fleet_backup_package_mutation_ready' "$repo_root/packaging/recover-release.sh"
grep -q 'orm_fleet_backup_package_mutation_ready' "$repo_root/packaging/upgrade.sh"
grep -Fq '_orm_fleet_backup_package_mutation_ready_at /var/cpanel/orm/fleet-backup-jobs' "$repo_root/packaging/lib.sh"
grep -q 'orm_acquire_direct_maintenance_admission' "$repo_root/packaging/apply-release.sh"
grep -q 'orm_acquire_direct_maintenance_admission' "$repo_root/packaging/recover-release.sh"
printf 'Fleet package mutation guard fixtures passed.\n'
