#!/usr/bin/env bash
set -Eeuo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../packaging" && pwd -P)/lib.sh"
fixture="$(mktemp -d "${TMPDIR:-/tmp}/orm-maintenance-jobs.XXXXXXXX")"
trap 'rm -rf -- "$fixture"' EXIT
cat >"$fixture/systemctl" <<'SH'
#!/usr/bin/env bash
directory="$(cd -- "$(dirname -- "$0")" && pwd -P)"
case "$1" in
    list-jobs) [[ ! -e "$directory/fail-jobs" ]] || exit 1; cat -- "$directory/jobs" ;;
    list-units) [[ ! -e "$directory/fail-units" ]] || exit 1; cat -- "$directory/units" ;;
    *) exit 1 ;;
esac
SH
chmod 0755 "$fixture/systemctl"
ORM_SYSTEMCTL="$fixture/systemctl"
expect_state() {
    local expected="$1" actual=0
    orm_maintenance_systemd_idle || actual=$?
    [[ "$actual" == "$expected" ]] || { printf 'Expected idle-check status %s, got %s.\n' "$expected" "$actual" >&2; exit 1; }
}
: >"$fixture/jobs"
: >"$fixture/units"
expect_state 0
printf '42 other.service start running\n' >"$fixture/jobs"; expect_state 0
printf '42 orm-instance@acct.service start running\n' >"$fixture/jobs"; expect_state 1
printf '42 orm-metrics-collect@acct.timer stop waiting\n' >"$fixture/jobs"; expect_state 1
printf '42 orm-instance@acct.service start unknown\n' >"$fixture/jobs"; expect_state 2
printf 'unparseable output\n' >"$fixture/jobs"; expect_state 2
: >"$fixture/jobs"
printf 'orm-instance@acct.service loaded activating start ORM instance\n' >"$fixture/units"; expect_state 1
printf 'orm-cache.service loaded maintenance maintenance ORM cache\n' >"$fixture/units"; expect_state 1
printf 'orm-cache.service loaded refreshing refresh ORM cache\n' >"$fixture/units"; expect_state 1
printf 'orm-cache.service loaded future_state waiting ORM cache\n' >"$fixture/units"; expect_state 2
printf 'orm-instance@acct.service loaded active running ORM instance\norm-broker.service loaded inactive dead ORM broker\norm-metrics@acct.service loaded failed failed ORM metrics\n' >"$fixture/units"; expect_state 0
printf 'orm-cache.service not-found inactive dead ORM cache\n' >"$fixture/units"; expect_state 2
printf 'malformed unit output\n' >"$fixture/units"; expect_state 2
: >"$fixture/units"
touch "$fixture/fail-jobs"; expect_state 2; rm -f -- "$fixture/fail-jobs"
touch "$fixture/fail-units"; expect_state 2; rm -f -- "$fixture/fail-units"
printf '\0' >"$fixture/jobs"; expect_state 2
printf '%065537d' 0 >"$fixture/jobs"; expect_state 2
printf 'ORM maintenance systemd idle guard fixtures passed.\n'
