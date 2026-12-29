#!/usr/bin/env bash
set -Eeuo pipefail

[[ "$(id -u)" == 0 && "$(uname -s)" == Linux ]] || { echo 'isolated Linux root required' >&2; exit 1; }
repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$repo/packaging/lib.sh"
root="$(mktemp -d /run/orm-retained-fixture_XXXXXXXX)"
[[ "$root" =~ ^/run/orm-retained-fixture_[A-Za-z0-9]{8}$ && ! -L "$root" \
    && "$(stat -c '%u:%a' -- "$root")" == 0:700 ]] || exit 1
cleanup() {
    [[ "$root" =~ ^/run/orm-retained-fixture_[A-Za-z0-9]{8}$ && -d "$root" && ! -L "$root" \
        && "$(stat -c '%u:%a' -- "$root" 2>/dev/null)" == 0:700 ]] || return 1
    local mountpoint_status=0
    mountpoint -q -- "$root" || mountpoint_status=$?
    [[ "$mountpoint_status" == 32 ]] || return 1
    if mountpoint -q -- "$root/.orm-test/systemctl"; then
        umount -- "$root/.orm-test/systemctl" || return 1
    fi
    rm -rf -- "$root"
}
trap cleanup EXIT
state="$root/var/cpanel/orm/updates"
workspace="$state/transaction.fixture"
manifest="$root$ORM_INSTALL_MANIFEST"
marker="$state/maintenance.json"
journal="$state/maintenance.journal.json"
mock="$root/.orm-test/systemctl"
job='bcbcbcbcbcbcbcbcbcbcbcbcbcbcbcbc'
artifact="$(printf '%064d' 0 | tr 0 a)"
old='1.0.0'; candidate='2.0.0'
mkdir -p -- "$state" "$workspace/backup" "$workspace/stage/orm-$candidate" \
    "$(dirname -- "$manifest")" "$root/.orm-test" "$root/run/lock" \
    "$root$ORM_3RDPARTY/bin" "$root$ORM_3RDPARTY/lib/Orm/Broker" \
    "$root/etc/systemd/system"
chmod 0700 -- "$state" "$workspace" "$workspace/backup" "$root/.orm-test"
cp -- "$repo/bin/orm-maintenance-journal.pl" "$root$ORM_3RDPARTY/bin/orm-maintenance-journal.pl"
cp -- "$repo/src/Orm/Broker/FleetBackupJobStore.pm" "$root$ORM_3RDPARTY/lib/Orm/Broker/FleetBackupJobStore.pm"
chmod 0755 "$root$ORM_3RDPARTY/bin/orm-maintenance-journal.pl"
chmod 0644 "$root$ORM_3RDPARTY/lib/Orm/Broker/FleetBackupJobStore.pm"
cp -- "$repo/packaging/systemd/orm-fleet-backup-step.timer" "$root$ORM_FLEET_BACKUP_STEP_TIMER"
cp -- "$repo/packaging/systemd/orm-fleet-backup-step.service" "$root$ORM_FLEET_BACKUP_STEP_SERVICE"
chmod 0644 "$root$ORM_FLEET_BACKUP_STEP_TIMER" "$root$ORM_FLEET_BACKUP_STEP_SERVICE"
cat >"$mock" <<'SH'
#!/usr/bin/env bash
set -Eeuo pipefail
root="$(cd -- "$(dirname -- "$0")/.." && pwd -P)"
case "$1:${2:-}" in
    list-unit-files:*) printf 'orm-fleet-backup-step.timer %s\n' "$(cat "$root/.orm-test/timer-enabled")" ;;
    is-enabled:orm-fleet-backup-step.timer) cat "$root/.orm-test/timer-enabled" ;;
    is-enabled:orm-fleet-backup-step.service) printf 'static\n' ;;
    is-active:orm-fleet-backup-step.timer) cat "$root/.orm-test/timer-active" ;;
    is-active:orm-fleet-backup-step.service) cat "$root/.orm-test/service-active" ;;
    is-active:orm-broker.service) printf 'inactive\n' ;;
    list-jobs:*) : ;;
    list-units:*) printf 'orm-fleet-backup-step.timer loaded inactive dead ORM fleet\n'
        printf 'orm-fleet-backup-step.service loaded inactive dead ORM fleet\n' ;;
    *) exit 2 ;;
esac
SH
chmod 0700 "$mock"
# /run is commonly mounted noexec. Bind only this private mock from the
# executable temporary filesystem, leaving the mount policy unchanged.
mock_source="$(mktemp /tmp/orm-retained-mock_XXXXXXXX)"
[[ "$mock_source" =~ ^/tmp/orm-retained-mock_[A-Za-z0-9]{8}$ && ! -L "$mock_source" ]] || exit 1
cp -- "$mock" "$mock_source"
chmod 0700 "$mock_source"
if ! mount --bind "$mock_source" "$mock"; then
    rm -- "$mock_source"
    exit 1
fi
rm -- "$mock_source"
printf 'enabled\n' >"$root/.orm-test/timer-enabled"
printf 'inactive\n' >"$root/.orm-test/timer-active"
printf 'inactive\n' >"$root/.orm-test/service-active"
cat >"$root/.orm-test/is_registered_appconfig" <<'SH'
#!/usr/bin/env bash
printf '1\n'
SH
chmod 0700 "$root/.orm-test/is_registered_appconfig"
printf 'orm-install-manifest-v3\nversion|%s\n' "$old" >"$workspace/install-manifest.old"
: >"$workspace/actions.txt"
while IFS='|' read -r key src target mode; do
    [[ "$src" == "$ORM_REPO_ROOT/"* ]] || exit 1
    src="${src#${ORM_REPO_ROOT}/}"
    [[ "$target" == /* && "$target" != *'/../'* && "$target" != *'/./'* \
        && -f "$repo/$src" && ! -L "$repo/$src" ]] || exit 1
    physical="$root$target"
    [[ "$physical" == "$root/"* ]] || exit 1
    mkdir -p -- "$(dirname -- "$physical")"
    if [[ "$key" == whm_appconfig ]]; then
        cat -- "$repo/$src" >"$physical"
        printf '\nname=open_redis_manager\n' >>"$physical"
        mkdir -p -- "$workspace/stage/orm-$candidate/$(dirname -- "$src")"
        cp -- "$repo/$src" "$workspace/stage/orm-$candidate/$src"
        digest="$(sha256sum "$repo/$src" | cut -d' ' -f1)"
    else
        cp -- "$repo/$src" "$physical"
        digest="$(sha256sum "$physical" | cut -d' ' -f1)"
    fi
    chmod "$mode" "$physical"
    previous="$(sha256sum "$physical" | cut -d' ' -f1)"
    printf '%s|%s|%s|%s\n' "$key" "$mode" "$previous" "$target" >>"$workspace/install-manifest.old"
    if [[ "$key" == cpanel_entry ]]; then
        replaced_target="$physical"
        cp -p -- "$physical" "$workspace/backup/$key"
        printf 'candidate fixture bytes\n' >"$physical"
        chmod "$mode" "$physical"
        digest="$(sha256sum "$physical" | cut -d' ' -f1)"
        action=replace
    else action=unchanged; fi
    printf '%s|%s|%s|%s|%s|%s|\n' "$key" "$action" "$src" "$target" "$mode" "$digest" >>"$workspace/actions.txt"
done < <(orm_package_file_map)
cp -p -- "$workspace/install-manifest.old" "$manifest"
chmod 0600 "$workspace/install-manifest.old" "$manifest" "$workspace/actions.txt"
{
    printf 'orm-update-transaction-v1\ninstalled_version|%s\ncandidate_version|%s\n' "$old" "$candidate"
    printf 'artifact_sha256|%s\nphase|applied_1\n' "$artifact"
    cat -- "$workspace/actions.txt"
} >"$workspace/journal"
chmod 0600 "$workspace/journal"
plan="$(/usr/bin/perl -MJSON::PP -MDigest::SHA=sha256_hex -e '
    use strict; use warnings;
    my ($actions,$out,$old,$candidate,$artifact)=@ARGV;
    open my $in,"<",$actions or die $!;
    my @actions;
    while (my $line=<$in>) {
        chomp $line; my ($key,$action,$source,$target,$mode,$sha,$previous)=split /\|/,$line,-1;
        push @actions,{key=>$key,action=>$action,source=>$source,target=>$target,
            mode=>$mode,sha256=>$sha,observedSha256=>$previous};
    }
    close $in;
    my $plan={installedVersion=>$old,candidateVersion=>$candidate,
        release=>{artifactSha256=>$artifact},summary=>{},fileActions=>\@actions};
    my $json=JSON::PP->new->canonical->utf8;
    open my $fh,">:raw",$out or die $!;
    print {$fh} $json->encode($plan) or die $!;
    close $fh or die $!;
    print sha256_hex($json->encode($plan));
' "$workspace/actions.txt" "$workspace/preview.json" "$old" "$candidate" "$artifact")"
chmod 0600 "$workspace/preview.json"
timer_digest="$(ORM_TEST_TARGET_ROOT="$root" ORM_SYSTEMCTL="$mock" orm_fleet_timer_enablement_digest)"
/usr/bin/perl -MJSON::PP -e '
    use strict; use warnings; use POSIX qw(strftime);
    my ($journal,$marker,$job,$old,$candidate,$artifact,$plan,$digest)=@ARGV;
    my $now=strftime("%Y-%m-%dT%H:%M:%SZ",gmtime());
    my $base={schema=>"orm-maintenance-journal-v1",job_id=>$job,phase=>"recovery_required",
        created_at=>$now,updated_at=>$now,installed_version=>$old,candidate_version=>$candidate,
        artifact_sha256=>$artifact,preview_plan_sha256=>$plan,timer_enablement_sha256=>$digest,
        broker_enabled=>"disabled",broker_active=>"inactive",active_timers=>["orm-fleet-backup-step.timer"],
        updater_outcome=>"none",coordinator_pid=>"1",coordinator_start_ticks=>"1",
        lifecycle_fd=>"9",admission_fd=>"10"};
    my $json=JSON::PP->new->canonical->utf8;
    open my $j,">:raw",$journal or die $!; print {$j} $json->encode($base); close $j or die $!;
    my %marker=map {$_=>$base->{$_}} qw(job_id phase coordinator_pid coordinator_start_ticks lifecycle_fd admission_fd installed_version candidate_version artifact_sha256 preview_plan_sha256);
    $marker{schema}="orm-maintenance-marker-v1";
    open my $m,">:raw",$marker or die $!; print {$m} $json->encode(\%marker); close $m or die $!;
' "$journal" "$marker" "$job" "$old" "$candidate" "$artifact" "$plan" "$timer_digest"
chmod 0600 "$journal" "$marker"
install -o root -g root -m 0600 /dev/null "$state/maintenance.lock"
recover() {
    printf 'fixture checkpoint: %s\n' "$2" >&2
    bash "$repo/packaging/recover-release.sh" --confirm-maintenance transaction.fixture "$1" "$root" >"$root/result" 2>&1
}
before="$(sha256sum "$replaced_target" | cut -d' ' -f1)"
if recover "$(printf '%032d' 0)" wrong-job; then echo 'wrong job accepted' >&2; exit 1; fi
[[ "$(sha256sum "$replaced_target" | cut -d' ' -f1)" == "$before" ]]
cp -p "$workspace/preview.json" "$root/preview.saved"
/usr/bin/perl -MJSON::PP -e 'local $/; my $p=decode_json(<>); $p->{summary}->{changed}=1; print JSON::PP->new->canonical->encode($p)' \
    <"$root/preview.saved" >"$workspace/preview.json"
chmod 0600 "$workspace/preview.json"
if recover "$job" changed-plan; then echo 'changed plan accepted' >&2; exit 1; fi
cp -p "$root/preview.saved" "$workspace/preview.json"
mv "$marker" "$root/marker.saved"
if recover "$job" missing-marker; then echo 'missing marker accepted' >&2; exit 1; fi
mv "$root/marker.saved" "$marker"
printf 'active\n' >"$root/.orm-test/timer-active"
if recover "$job" active-timer; then echo 'active timer accepted' >&2; exit 1; fi
printf 'inactive\n' >"$root/.orm-test/timer-active"
mkdir -m 0700 "$root/var/cpanel/orm/fleet-backup-jobs"
printf 'unsafe\n' >"$root/var/cpanel/orm/fleet-backup-jobs/unexpected"
if recover "$job" unsafe-store; then echo 'unsafe Store accepted' >&2; exit 1; fi
rm -- "$root/var/cpanel/orm/fleet-backup-jobs/unexpected"
rmdir "$root/var/cpanel/orm/fleet-backup-jobs"
recover "$job" valid-recovery || { cat "$root/result" >&2; exit 1; }
[[ ! -e "$workspace" && -f "$marker" && "$(cat "$root/.orm-test/timer-active")" == inactive ]]
[[ "$(sha256sum "$replaced_target" | cut -d' ' -f1)" != "$before" ]]
printf 'Retained maintenance transaction refusal and rollback fixture passed.\n'
