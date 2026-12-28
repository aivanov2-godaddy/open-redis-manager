#!/usr/bin/env bash
set -Eeuo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
fixture="$(mktemp -d)"
trap 'rm -rf -- "$fixture"' EXIT
cat >"$fixture/systemctl" <<'SH'
#!/usr/bin/env bash
set -Eeuo pipefail
printf '%s\n' "$*" >>"$TEST_SYSTEMCTL_CALLS"
[[ "$*" == 'is-active orm-fleet-backup-step.service' ]] || exit 1
count="$(cat -- "$TEST_SYSTEMCTL_COUNT")"
count=$((count + 1))
printf '%s\n' "$count" >"$TEST_SYSTEMCTL_COUNT"
case "$TEST_SYSTEMCTL_MODE:$count" in
    drain:1) printf 'active\n' ;;
    drain:2) printf 'inactive\n' ;;
    failed:*) printf 'failed\n' ;;
    missing:*) printf 'not-found\n' ;;
    *) exit 1 ;;
esac
SH
chmod 0700 -- "$fixture/systemctl"
export TEST_SYSTEMCTL_CALLS="$fixture/calls"
export TEST_SYSTEMCTL_COUNT="$fixture/count"
# shellcheck source=../packaging/lib.sh
source "$repo_root/packaging/lib.sh"
ORM_SYSTEMCTL="$fixture/systemctl"

printf '0\n' >"$TEST_SYSTEMCTL_COUNT"
export TEST_SYSTEMCTL_MODE=drain
orm_wait_for_fleet_backup_step_idle
[[ "$(cat -- "$TEST_SYSTEMCTL_COUNT")" == 2 ]]
[[ "$(grep -c '^is-active orm-fleet-backup-step.service$' "$TEST_SYSTEMCTL_CALLS")" == 2 ]]
! grep -q '^stop ' "$TEST_SYSTEMCTL_CALLS"

printf '0\n' >"$TEST_SYSTEMCTL_COUNT"
export TEST_SYSTEMCTL_MODE=failed
if orm_wait_for_fleet_backup_step_idle; then
    printf 'A failed one-shot must not be treated as drained.\n' >&2
    exit 1
fi

printf '0\n' >"$TEST_SYSTEMCTL_COUNT"
export TEST_SYSTEMCTL_MODE=missing
if orm_wait_for_fleet_backup_step_idle; then
    printf 'An unverifiable one-shot must not be treated as drained.\n' >&2
    exit 1
fi
printf 'Fleet timer drain fixture passed.\n'
