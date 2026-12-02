#!/usr/bin/env bash
# Root-only disposable mount-namespace fixture. Does not install or restart ORM.
set -Eeuo pipefail
umask 077
export LC_ALL=C

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
[[ "$(id -u)" -eq 0 ]] || { printf 'This isolated fixture requires root.\n' >&2; exit 2; }
for path in /etc/orm-instances /var/lib/orm-instances /var/cpanel/users /run/orm; do
    [[ -d "$path" && ! -L "$path" ]] || { printf 'A required installed directory is unavailable.\n' >&2; exit 2; }
done
for command in unshare mount findmnt setpriv perl timeout; do
    command -v "$command" >/dev/null || { printf 'A fixture dependency is unavailable.\n' >&2; exit 2; }
done
[[ -x /usr/local/cpanel/3rdparty/bin/php ]] || { printf 'cPanel PHP is unavailable.\n' >&2; exit 2; }

if [[ "${1:-}" != --inner ]]; then
    test_root="$(mktemp -d /tmp/orm-fleet-fixture.XXXXXXXX)"
    trap 'rm -rf -- "$test_root"' EXIT
    chmod 0700 "$test_root"
    mkdir "$test_root/accounts" "$test_root/instances" "$test_root/data" "$test_root/runtime" "$test_root/maintenance"
    chmod 0755 "$test_root/runtime"
    chmod 0700 "$test_root/maintenance"
    install -o root -g root -m 0600 /dev/null "$test_root/maintenance/maintenance.lock"
    printf 'root:x:0:0:root:/root:/bin/bash\nnobody:x:65534:65534:nobody:/:/usr/sbin/nologin\n' >"$test_root/passwd"
    printf 'root:x:0:\nnobody:x:65534:\n' >"$test_root/group"
    for i in {1..5}; do
        printf 'ormfixture%s:x:%s:%s:fixture:/:/bin/false\n' "$i" "$((91000 + i))" "$((91000 + i))" >>"$test_root/passwd"
        printf 'ormfixture%s:x:%s:\n' "$i" "$((91000 + i))" >>"$test_root/group"
        printf 'PLAN=default\nOWNER=root\n' >"$test_root/accounts/ormfixture$i"
        mkdir "$test_root/instances/ormfixture$i"
    done
    # This directory has no matching account and must be counted as unverified.
    mkdir "$test_root/instances/ormorphan"
    parent_namespace="$(readlink /proc/self/ns/mnt)"
    unshare --mount --propagation private bash "$0" --inner "$test_root" "$parent_namespace"
    exit $?
fi

test_root="${2:-}"
parent_namespace="${3:-}"
[[ "$test_root" =~ ^/tmp/orm-fleet-fixture[.][A-Za-z0-9]{8}$ && -d "$test_root" && ! -L "$test_root" \
    && "$(realpath -e -- "$test_root")" == "$test_root" ]] \
    || { printf 'Fixture directory is invalid.\n' >&2; exit 2; }
require_directory() {
    local path="$1" mode="$2"
    [[ -d "$path" && ! -L "$path" && "$(stat -c '%F|%u|%g|%a' -- "$path")" == "directory|0|0|$mode" ]] \
        || { printf 'Fixture directory metadata is unsafe.\n' >&2; exit 2; }
}
require_file() {
    local path="$1"
    [[ -f "$path" && ! -L "$path" && "$(stat -c '%u|%g|%a|%h' -- "$path")" == 'regular file|0|0|600|1' ]] \
        || { printf 'Fixture file metadata is unsafe.\n' >&2; exit 2; }
}
require_count() {
    local path="$1" expected="$2"
    local entries=("$path"/*)
    [[ "${#entries[@]}" -eq "$expected" ]] \
        || { printf 'Fixture directory inventory is unexpected.\n' >&2; exit 2; }
}
shopt -s dotglob nullglob
require_directory "$test_root" 700
require_count "$test_root" 7
require_file "$test_root/passwd"
require_file "$test_root/group"
for path in accounts instances data; do require_directory "$test_root/$path" 700; done
require_directory "$test_root/runtime" 755
require_directory "$test_root/maintenance" 700
require_count "$test_root/maintenance" 1
require_file "$test_root/maintenance/maintenance.lock"
require_count "$test_root/accounts" 5
require_count "$test_root/instances" 6
require_count "$test_root/data" 0
require_count "$test_root/runtime" 0
for i in {1..5}; do
    require_file "$test_root/accounts/ormfixture$i"
    require_directory "$test_root/instances/ormfixture$i" 700
    require_count "$test_root/instances/ormfixture$i" 0
done
require_directory "$test_root/instances/ormorphan" 700
require_count "$test_root/instances/ormorphan" 0
[[ -n "$parent_namespace" && "$(readlink "/proc/$PPID/ns/mnt")" == "$parent_namespace" \
    && "$(readlink /proc/self/ns/mnt)" != "$parent_namespace" ]] \
    || { printf 'A private mount namespace was not established.\n' >&2; exit 2; }
for path in / /etc/passwd /etc/group /var/cpanel/users /etc/orm-instances /var/lib/orm-instances /run/orm; do
    [[ "$(findmnt -n -o PROPAGATION --target "$path")" == private ]] \
        || { printf 'A fixture mount target does not have private propagation.\n' >&2; exit 2; }
done

# Noclobber creates a fresh regular log exclusively; a pre-existing path fails.
set -o noclobber
exec {broker_log}>"$test_root/broker.log"
set +o noclobber

mount --bind "$test_root/passwd" /etc/passwd
mount --bind "$test_root/group" /etc/group
mount --bind "$test_root/accounts" /var/cpanel/users
mount --bind "$test_root/instances" /etc/orm-instances
mount --bind "$test_root/data" /var/lib/orm-instances
mount --bind "$test_root/runtime" /run/orm

broker_pid=''
cleanup() {
    if [[ -n "$broker_pid" ]]; then
        kill "$broker_pid" 2>/dev/null || true
        wait "$broker_pid" 2>/dev/null || true
    fi
}
trap cleanup EXIT
if [[ "${ORM_FIXTURE_MIXED:-0}" == 1 ]]; then
    ORM_FIXTURE_MAINTENANCE_LOCK="$test_root/maintenance/maintenance.lock" \
        ORM_FIXTURE_MAINTENANCE_MARKER="$test_root/maintenance/maintenance.json" \
        PERL5LIB="$repo_root/src" perl "$repo_root/tests/fleet-live-mixed-broker.pl" >&"$broker_log" 2>&1 &
else
    ORM_FIXTURE_MAINTENANCE_LOCK="$test_root/maintenance/maintenance.lock" \
        ORM_FIXTURE_MAINTENANCE_MARKER="$test_root/maintenance/maintenance.json" \
        PERL5LIB="$repo_root/src" perl -MOrm::Broker::Server -e '
            Orm::Broker::Server->run(
                maintenance_lock_path => $ENV{ORM_FIXTURE_MAINTENANCE_LOCK},
                maintenance_marker_path => $ENV{ORM_FIXTURE_MAINTENANCE_MARKER},
            )
        ' >&"$broker_log" 2>&1 &
fi
broker_pid=$!
exec {broker_log}>&-
for _ in {1..100}; do
    [[ ! -S /run/orm/broker.sock ]] || break
    kill -0 "$broker_pid" 2>/dev/null || { printf 'The isolated broker failed to start.\n' >&2; exit 1; }
    sleep 0.1
done
[[ -S /run/orm/broker.sock ]] || { printf 'The isolated broker did not open its socket.\n' >&2; exit 1; }
printf '{"schema":"orm-maintenance-v1","phase":"draining"}\n' \
    >"$test_root/maintenance/maintenance.json"
chmod 0600 "$test_root/maintenance/maintenance.json"
timeout 10s /usr/local/cpanel/3rdparty/bin/php -r '
$socket = stream_socket_client("unix:///run/orm/broker.sock", $errno, $error, 3);
if (!$socket) { fwrite(STDERR, "Maintenance-gate fixture could not connect to the isolated broker.\n"); exit(1); }
stream_set_timeout($socket, 3);
fwrite($socket, "{\"operation\":\"identity\",\"version\":1}\n");
stream_socket_shutdown($socket, STREAM_SHUT_WR);
$response = stream_get_contents($socket);
fclose($socket);
if (!is_string($response) || $response !== "") {
    fwrite(STDERR, "The isolated broker served a request while the durable maintenance marker existed.\n"); exit(1);
}
echo "Durable maintenance marker denied broker admission.\n";
' || { printf 'The isolated broker did not enforce the durable maintenance marker.\n' >&2; exit 1; }
rm -f -- "$test_root/maintenance/maintenance.json"
if [[ "${ORM_FIXTURE_MIXED:-0}" == 1 ]]; then
    timeout 90s /usr/local/cpanel/3rdparty/bin/php "$repo_root/tests/fleet-live-mixed-report.php"
else
    timeout 90s /usr/local/cpanel/3rdparty/bin/php "$repo_root/tests/fleet-live-broker-fixture.php"
fi
sleep 1.1
cd /
timeout --signal=KILL 10s setpriv --reuid=65534 --regid=65534 --clear-groups /usr/local/cpanel/3rdparty/bin/php -r '
$socket = stream_socket_client("unix:///run/orm/broker.sock", $errno, $error, 3);
if (!$socket) { fwrite(STDERR, "Unprivileged fixture could not connect to the isolated socket.\n"); exit(1); }
stream_set_timeout($socket, 3);
fwrite($socket, "{\"offset\":0,\"operation\":\"fleet.search\",\"query\":\"ormfixture\",\"state\":\"all\",\"version\":1}\n");
stream_socket_shutdown($socket, STREAM_SHUT_WR);
$result = json_decode(stream_get_contents($socket), true);
fclose($socket);
if (!is_array($result) || ($result["success"] ?? null) !== false || ($result["error"] ?? null) !== "not_authorized") {
    fwrite(STDERR, "Unprivileged fixture did not receive the expected authorization denial.\n"); exit(1);
}
echo "Unprivileged fleet search denied.\n";
$socket = stream_socket_client("unix:///run/orm/broker.sock", $errno, $error, 3);
if (!$socket) { fwrite(STDERR, "Unprivileged versioned-summary fixture could not connect.\n"); exit(1); }
stream_set_timeout($socket, 3);
fwrite($socket, "{\"operation\":\"fleet.summary.v2\",\"version\":1}\n");
stream_socket_shutdown($socket, STREAM_SHUT_WR);
$result = json_decode(stream_get_contents($socket), true);
fclose($socket);
if (!is_array($result) || ($result["success"] ?? null) !== false || ($result["error"] ?? null) !== "not_authorized") {
    fwrite(STDERR, "Unprivileged versioned summary did not receive the expected authorization denial.\n"); exit(1);
}
echo "Unprivileged versioned fleet summary denied.\n";
sleep(2);
$socket = stream_socket_client("unix:///run/orm/broker.sock", $errno, $error, 3);
if (!$socket) { fwrite(STDERR, "Unprivileged v3-summary fixture could not connect.\n"); exit(1); }
stream_set_timeout($socket, 3);
fwrite($socket, "{\"operation\":\"fleet.summary.v3\",\"version\":1}\n");
stream_socket_shutdown($socket, STREAM_SHUT_WR);
$result = json_decode(stream_get_contents($socket), true);
fclose($socket);
if (!is_array($result) || ($result["success"] ?? null) !== false || ($result["error"] ?? null) !== "not_authorized") {
    fwrite(STDERR, "Unprivileged v3 summary did not receive the expected authorization denial.\n"); exit(1);
}
echo "Unprivileged v3 fleet summary denied.\n";
'
