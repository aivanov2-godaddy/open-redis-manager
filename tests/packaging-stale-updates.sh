#!/usr/bin/env bash
set -Eeuo pipefail
[[ "$(id -u)" == 0 ]] || { printf 'This fixture requires root.\n' >&2; exit 1; }
repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$repo_root/packaging/lib.sh"
root="$(mktemp -d "${TMPDIR:-/root}/orm-stale-update.XXXXXXXX")"
chmod 0700 "$root"
trap 'rm -rf -- "$root"' EXIT
state="$root/var/cpanel/orm/updates"
allowed() { orm_no_retained_update_transaction "$root" || { printf 'safe update state refused\n' >&2; exit 1; }; }
blocked() { if orm_no_retained_update_transaction "$root"; then printf 'unsafe update state accepted\n' >&2; exit 1; fi; }
allowed
unsafe_root="$root/unsafe-root"
mkdir -p "$unsafe_root/var/cpanel/orm"
chmod 0700 "$unsafe_root"
chmod 1777 "$unsafe_root/var/cpanel/orm"
if orm_no_retained_update_transaction "$unsafe_root"; then
    printf 'missing update directory below writable parent was accepted\n' >&2; exit 1
fi
mkdir -p "$state"
chmod 0700 "$state"
allowed
printf '{}\n' >"$state/update-audit.jsonl"
allowed
mkdir "$state/transaction.fixture"
blocked
rmdir "$state/transaction.fixture"
: >"$state/transaction.fixture"
blocked
rm "$state/transaction.fixture"
mkfifo "$state/transaction.fixture"
blocked
rm "$state/transaction.fixture"
ln -s /does-not-exist "$state/transaction.fixture"
blocked
rm "$state/transaction.fixture"
chmod 0777 "$state"
blocked
chmod 0700 "$state"
mv "$state" "$root/other"
ln -s "$root/other" "$state"
blocked
rm "$state"
mv "$root/other" "$state"
allowed
mv "$root/var/cpanel/orm" "$root/moved-orm"
ln -s "$root/moved-orm" "$root/var/cpanel/orm"
blocked
rm "$root/var/cpanel/orm"
: >"$root/var/cpanel/orm"
blocked
rm "$root/var/cpanel/orm"
mv "$root/moved-orm" "$root/var/cpanel/orm"
allowed
for script in install.sh uninstall.sh upgrade.sh adopt-install-manifest.sh; do
    awk '/orm_acquire_lifecycle_lock/ { if (!lock) lock=NR } /orm_no_retained_update_transaction/ { if (!guard) guard=NR } END { exit !(lock && guard && lock < guard) }' \
        "$repo_root/packaging/$script" || { printf 'missing or misplaced update guard: %s\n' "$script" >&2; exit 1; }
done
if grep -q 'orm_no_retained_update_transaction' "$repo_root/packaging/recover-release.sh"; then
    printf 'recovery must retain access to update workspaces\n' >&2; exit 1
fi
printf 'Retained update transaction packaging checks passed.\n'
