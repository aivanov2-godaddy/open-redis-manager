#!/usr/bin/env bash
set -Eeuo pipefail

[[ "$(id -u)" == 0 ]] || { printf 'Run the native job interlock fixture as root.\n' >&2; exit 1; }
repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$repo_root/packaging/lib.sh"
for script in install.sh uninstall.sh upgrade.sh adopt-install-manifest.sh apply-release.sh recover-release.sh; do
    awk '
        /orm_acquire_lifecycle_lock/ { if (!lock) lock=NR }
        /orm_native_install_is_idle/ { if (!gate) gate=NR }
        END { exit !(lock && gate && lock < gate) }
    ' "$repo_root/packaging/$script" || { printf 'missing or misplaced native-job gate in %s\n' "$script" >&2; exit 1; }
done
root="$(mktemp -d "${TMPDIR:-/root}/orm-native-interlock.XXXXXXXX")"
chmod 0700 "$root"
trap 'rm -rf -- "$root"' EXIT
state="$root/var/cpanel/orm/native-install"
helper="$root/usr/local/cpanel/3rdparty/orm/bin/native_package_cli.py"

allowed() { orm_native_install_is_idle "$root" || { printf 'expected idle state was refused\n' >&2; exit 1; }; }
blocked() { if orm_native_install_is_idle "$root"; then printf 'unsafe native job state was accepted\n' >&2; exit 1; fi; }
record() {
    printf '{"id":"%s","manifest_sha256":"%s","schema":1,"state":"%s"}\n' \
        "$(printf '%032d' 0)" "$(printf '%064d' 0)" "$1" >"$state/state.json"
    chmod 0600 "$state/state.json"
}

allowed
unsafe_root="$root/unsafe-root"
mkdir -p "$unsafe_root/var/cpanel/orm"
chmod 0700 "$unsafe_root"
chmod 1777 "$unsafe_root/var/cpanel/orm"
if orm_native_install_is_idle "$unsafe_root"; then
    printf 'missing native state under writable parent was accepted\n' >&2
    exit 1
fi
mkdir -p "$state" "$(dirname -- "$helper")"
chmod 0700 "$state"
blocked # A state directory without its installed helper is not trusted.
printf '#!/usr/bin/python3\n' >"$helper"
chmod 0755 "$helper"
for file in native_package_journal.py native_package_verifier.py native_package_worker.py native_package_online_worker.py; do
    printf '# fixture\n' >"$(dirname -- "$helper")/$file"
    chmod 0644 "$(dirname -- "$helper")/$file"
done
blocked # A helper without its complete v3 manifest is unverified.
manifest="$root/usr/local/cpanel/3rdparty/orm/install-manifest"
{
    printf 'orm-install-manifest-v3\nversion|0.1.0\n'
    while IFS='|' read -r key name mode; do
        file="$(dirname -- "$helper")/$name"
        printf '%s|%s|%s|%s\n' "$key" "$mode" "$(sha256sum "$file" | awk '{print $1}')" \
            "/usr/local/cpanel/3rdparty/orm/bin/$name"
    done <<'MAP'
native_install_cli|native_package_cli.py|755
native_install_journal|native_package_journal.py|644
native_install_verifier|native_package_verifier.py|644
native_install_worker|native_package_worker.py|644
native_install_online_worker|native_package_online_worker.py|644
MAP
} >"$manifest"
chmod 0600 "$manifest"
blocked # An existing but empty native journal directory is incomplete.
: >"$state/lock"
chmod 0600 "$state/lock"
blocked # A lock without a state record is not an idle native journal.
record succeeded
allowed
for state_name in prepared running recovery_required; do record "$state_name"; blocked; done
record succeeded
allowed
printf '# drift\n' >>"$(dirname -- "$helper")/native_package_worker.py"
blocked
orm_native_install_is_idle "$root" recovery || { printf 'recovery gate rejected mixed helper digest\n' >&2; exit 1; }
record running
if orm_native_install_is_idle "$root" recovery; then printf 'recovery gate accepted a running native job\n' >&2; exit 1; fi
record succeeded
printf '# fixture\n' >"$(dirname -- "$helper")/native_package_worker.py"
allowed
printf '{"id":"%s","id":"%s","manifest_sha256":"%s","schema":1,"state":"succeeded"}\n' \
    "$(printf '%032d' 0)" "$(printf '%032d' 0)" "$(printf '%064d' 0)" >"$state/state.json"
blocked
record succeeded
chmod 0666 "$state/state.json"
blocked
chmod 0600 "$state/state.json"
mv "$state/state.json" "$root/outside"
ln -s "$root/outside" "$state/state.json"
blocked
rm "$state/state.json"
mv "$root/outside" "$state/state.json"
ln "$state/state.json" "$root/state-link"
blocked
rm "$root/state-link"
: >"$state/.state-interrupted"
blocked
rm "$state/.state-interrupted"
exec {held_fd}<>"$state/lock"
flock -x "$held_fd"
blocked
flock -u "$held_fd"
exec {held_fd}>&-
allowed
printf 'Native job lifecycle interlock checks passed.\n'
