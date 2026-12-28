#!/usr/bin/env bash
set -Eeuo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
fixture="$(mktemp -d "${TMPDIR:-/tmp}/orm-direct-admission.XXXXXXXX")"
trap 'rm -rf -- "$fixture"' EXIT
chmod 0700 -- "$fixture"
# shellcheck source=../packaging/lib.sh
source "$repo_root/packaging/lib.sh"
state_root="$fixture/updates"
ORM_LIFECYCLE_LOCK="$fixture/lifecycle.lock"
install -m 0600 /dev/null "$ORM_LIFECYCLE_LOCK"
if orm_acquire_direct_maintenance_admission "$state_root"; then
    printf 'A direct package mutation did not require a lifecycle lock.\n' >&2
    exit 1
fi
exec {life_fd}<>"$ORM_LIFECYCLE_LOCK"
flock -x -n "$life_fd"
ORM_LIFECYCLE_LOCK_HELD=1
ORM_LIFECYCLE_LOCK_FD="$life_fd"
orm_prepare_maintenance_admission "$state_root"
lock="$state_root/maintenance.lock"
exec {other_fd}<>"$lock"
flock -x -n "$other_fd"
if orm_acquire_direct_maintenance_admission "$state_root"; then
    printf 'A direct package mutation acquired a busy admission lock.\n' >&2
    exit 1
fi
exec {other_fd}>&-
orm_acquire_direct_maintenance_admission "$state_root"
[[ "${ORM_DIRECT_MAINTENANCE_ADMISSION_FD:-}" =~ ^[0-9]+$ ]]
exec {probe_fd}<>"$lock"
if flock -x -n "$probe_fd" 2>/dev/null; then
    printf 'A second admission acquisition was possible while the direct lock was held.\n' >&2
    exit 1
fi
exec {probe_fd}>&-
flock -u "$ORM_DIRECT_MAINTENANCE_ADMISSION_FD"
touch "$state_root/maintenance.json"
if orm_acquire_direct_maintenance_admission "$state_root"; then
    printf 'A direct package mutation ignored an active maintenance record.\n' >&2
    exit 1
fi
rm "$state_root/maintenance.json"
ORM_LIFECYCLE_LOCK_FD=9999
if orm_acquire_direct_maintenance_admission "$state_root"; then
    printf 'A direct package mutation accepted a forged lifecycle descriptor.\n' >&2
    exit 1
fi
ORM_LIFECYCLE_LOCK_FD="$life_fd"
chmod 0666 "$lock"
if orm_acquire_direct_maintenance_admission "$state_root"; then
    printf 'A direct package mutation accepted a writable admission lock.\n' >&2
    exit 1
fi
printf 'Direct maintenance admission fixtures passed.\n'
