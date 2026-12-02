#!/usr/bin/env bash
set -Eeuo pipefail

[[ "$(id -u)" -eq 0 ]] || { printf 'lifecycle lock tests must run as root.\n' >&2; exit 1; }
repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/orm-lifecycle-lock.XXXXXXXX")"
chmod 0700 "$test_root"
trap 'rm -rf -- "$test_root"' EXIT
source "$repo_root/packaging/lib.sh"
maintenance_state_root="$test_root/var/cpanel/orm/updates"
orm_prepare_maintenance_admission "$maintenance_state_root" \
    || { printf 'could not prepare the isolated maintenance admission state.\n' >&2; exit 1; }
printf '{}\n' >"$maintenance_state_root/maintenance.json"
chmod 0600 "$maintenance_state_root/maintenance.json"
if orm_prepare_maintenance_admission "$maintenance_state_root"; then
    printf 'packaging accepted a stale maintenance marker.\n' >&2
    exit 1
fi
rm -f -- "$maintenance_state_root/maintenance.json"
runner="$test_root/runner.sh"
cat >"$runner" <<'RUNNER'
#!/usr/bin/env bash
set -Eeuo pipefail
source "$ORM_TEST_REPO_ROOT/packaging/lib.sh"
orm_acquire_lifecycle_lock "$ORM_LIFECYCLE_RUNNER" --parent
[[ "${ORM_LIFECYCLE_LOCK_HELD:-0}" == 1 && "${ORM_LIFECYCLE_LOCK_FD:-}" =~ ^[0-9]+$ ]]

if [[ "${1:-}" == --parent ]]; then
    ORM_TEST_REPO_ROOT="$ORM_TEST_REPO_ROOT" ORM_LIFECYCLE_LOCK="$ORM_LIFECYCLE_LOCK" \
        ORM_LIFECYCLE_RUNNER="$ORM_LIFECYCLE_RUNNER" bash -c '
            set -Eeuo pipefail
            source "$ORM_TEST_REPO_ROOT/packaging/lib.sh"
            orm_acquire_lifecycle_lock "$ORM_LIFECYCLE_RUNNER" --inherited-child
            [[ "${ORM_LIFECYCLE_LOCK_HELD:-0}" == 1 ]]
        '

    if flock -n "$ORM_LIFECYCLE_LOCK" -c true; then
        printf 'A competing process acquired the lifecycle lock while the parent held it.\n' >&2
        exit 1
    fi

    if env -u ORM_LIFECYCLE_LOCK_FD bash -c '
        set -Eeuo pipefail
        source "$ORM_TEST_REPO_ROOT/packaging/lib.sh"
        orm_acquire_lifecycle_lock "$ORM_LIFECYCLE_RUNNER" --forged-environment
    ' >/dev/null 2>&1; then
        printf 'The lifecycle lock accepted a held marker without its inherited descriptor.\n' >&2
        exit 1
    fi

    touch "$ORM_LIFECYCLE_DECOY_FILE"
    chmod 0600 "$ORM_LIFECYCLE_DECOY_FILE"
    exec {decoy_fd}<>"$ORM_LIFECYCLE_DECOY_FILE"
    if ORM_LIFECYCLE_LOCK_FD="$decoy_fd" bash -c '
        set -Eeuo pipefail
        source "$ORM_TEST_REPO_ROOT/packaging/lib.sh"
        orm_acquire_lifecycle_lock "$ORM_LIFECYCLE_RUNNER" --wrong-descriptor
    ' >/dev/null 2>&1; then
        printf 'The lifecycle lock accepted a same-metadata descriptor for a different file.\n' >&2
        exit 1
    fi
    exec {decoy_fd}>&-
fi
RUNNER
chmod 0700 "$runner"

ORM_TEST_REPO_ROOT="$repo_root" \
ORM_LIFECYCLE_LOCK="$test_root/run/lock/orm-lifecycle.lock" \
ORM_LIFECYCLE_RUNNER="$runner" \
ORM_LIFECYCLE_DECOY_FILE="$test_root/decoy.lock" \
env -u ORM_LIFECYCLE_LOCK_HELD -u ORM_LIFECYCLE_LOCK_FD bash "$runner" --parent

printf 'Lifecycle lock descriptor handoff checks passed.\n'
