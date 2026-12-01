#!/usr/bin/env bash
# Root-only adversarial checks for the disposable broker fixture.
set -Eeuo pipefail
umask 077
[[ "$(id -u)" -eq 0 ]] || { printf 'These isolated checks require root.\n' >&2; exit 2; }
repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
script="$repo_root/tests/fleet-live-broker-fixture.sh"
parent_namespace="$(readlink /proc/self/ns/mnt)"
sandbox="$(mktemp -d /tmp/orm-fleet-guard.XXXXXXXX)"
fixture=''
cleanup() {
    [[ -z "$fixture" ]] || rm -rf -- "$fixture"
    rm -rf -- "$sandbox"
}
trap cleanup EXIT
check_denied() {
    local expected="$1" output status
    shift
    if output="$("$@" 2>&1)"; then
        printf 'Unsafe fixture was unexpectedly accepted.\n' >&2
        exit 1
    else
        status=$?
    fi
    [[ "$status" -eq 2 && "$output" == *"$expected"* ]] \
        || { printf 'Fixture did not fail for the expected reason.\n' >&2; exit 1; }
}
run_inner() {
    unshare --mount --propagation private bash "$script" --inner "$fixture" "$parent_namespace"
}

fixture="$(mktemp -d /tmp/orm-fleet-fixture.XXXXXXXX)"
chown 65534:65534 "$fixture"
check_denied 'Fixture directory metadata is unsafe.' run_inner
[[ ! -e "$fixture/broker.log" ]] || exit 1
rmdir -- "$fixture"
fixture=''

fixture="$(mktemp -d /tmp/orm-fleet-fixture.XXXXXXXX)"
mkdir "$fixture/accounts" "$fixture/instances" "$fixture/data" "$fixture/runtime"
chmod 0755 "$fixture/runtime"
printf x >"$fixture/passwd"
printf x >"$fixture/group"
for i in {1..5}; do
    printf x >"$fixture/accounts/ormfixture$i"
    mkdir "$fixture/instances/ormfixture$i"
done
mkdir "$fixture/instances/ormorphan"
printf 'sentinel-preserved\n' >"$sandbox/sentinel"
ln -s "$sandbox/sentinel" "$fixture/broker.log"
check_denied 'Fixture directory inventory is unexpected.' run_inner
[[ "$(cat "$sandbox/sentinel")" == sentinel-preserved ]] || exit 1
rm -- "$fixture/broker.log"

rm -- "$fixture/group"
ln -s "$sandbox/sentinel" "$fixture/group"
check_denied 'Fixture file metadata is unsafe.' run_inner
[[ "$(cat "$sandbox/sentinel")" == sentinel-preserved && ! -e "$fixture/broker.log" ]] || exit 1
rm -- "$fixture/group"
mkfifo "$fixture/group"
check_denied 'Fixture file metadata is unsafe.' run_inner
rm -- "$fixture/group"
ln "$fixture/passwd" "$fixture/group"
check_denied 'Fixture file metadata is unsafe.' run_inner
rm -- "$fixture/group"
printf x >"$fixture/group"
[[ "$(cat "$sandbox/sentinel")" == sentinel-preserved ]] || exit 1

check_denied 'A private mount namespace was not established.' bash "$script" --inner "$fixture" "$parent_namespace"
check_denied 'A fixture mount target does not have private propagation.' \
    unshare --mount --propagation private bash -c 'mount --make-shared /; exec bash "$1" --inner "$2" "$3"' \
    _ "$script" "$fixture" "$parent_namespace"
[[ ! -e "$fixture/broker.log" ]] || exit 1
printf 'Isolated fleet fixture safety checks passed.\n'
