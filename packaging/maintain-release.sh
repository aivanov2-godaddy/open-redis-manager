#!/usr/bin/env bash
set -Eeuo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/lib.sh"

[[ $# -eq 1 && "$1" =~ ^[a-f0-9]{32}$ ]] || orm_die 'expected one valid update job identifier.'
[[ "$(id -u)" -eq 0 ]] || orm_die 'run the signed maintenance coordinator as root.'

orm_acquire_lifecycle_lock "$0" "$@"
orm_no_unresolved_uninstall_timer_journal || orm_die 'an unresolved uninstall timer journal requires explicit recovery or administrator review.'
orm_prepare_maintenance_admission "$ORM_UPDATE_STATE_ROOT" \
    || orm_die 'the persistent broker-maintenance admission state is unavailable or unsafe.'

coordinator="$ORM_3RDPARTY/bin/orm-maintenance-coordinator.pl"
[[ -f "$coordinator" && ! -L "$coordinator" && "$(stat -c '%u:%a:%h' -- "$coordinator")" == 0:755:1 ]] \
    || orm_die 'the installed maintenance coordinator is missing or unsafe.'
exec "$ORM_PERL" "$coordinator" "$1"
