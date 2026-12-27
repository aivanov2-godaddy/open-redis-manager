#!/usr/bin/env bash
set -Eeuo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/lib.sh"

[[ $# -eq 1 && "$1" =~ ^[a-f0-9]{32}$ ]] || orm_die 'expected one valid update job identifier.'
[[ "$(id -u)" -eq 0 ]] || orm_die 'run maintenance recovery as root.'

# Recovery is deliberately separate from normal admission setup: a retained
# marker is the safety barrier that prevents new broker and WHM work.
orm_acquire_lifecycle_lock "$0" "$@"
orm_no_unresolved_uninstall_timer_journal || orm_die 'an unresolved uninstall timer journal requires explicit recovery or administrator review.'

recovery="$ORM_3RDPARTY/bin/orm-maintenance-recovery.pl"
[[ -f "$recovery" && ! -L "$recovery" \
    && "$(stat -c '%u:%a:%h' -- "$recovery")" == 0:755:1 ]] \
    || orm_die 'the installed maintenance recovery tool is missing or unsafe.'
exec "$ORM_PERL" "$recovery" "$1"
