#!/usr/bin/env bash
set -Eeuo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/lib.sh"
source "$ORM_PACKAGE_ROOT/release-lib.sh"

usage() {
    cat <<'HELP'
Usage:
  sudo bash packaging/recover-release.sh --list [TEST_TARGET_ROOT]
  sudo bash packaging/recover-release.sh --preview TRANSACTION_ID [TEST_TARGET_ROOT]
  sudo bash packaging/recover-release.sh --confirm TRANSACTION_ID [TEST_TARGET_ROOT]
  sudo bash packaging/recover-release.sh --confirm-maintenance TRANSACTION_ID JOB_ID [PRIVATE_TEST_ROOT]

Preview inspects one retained transaction without changing files. Confirm
restores the exact previous allowlisted ORM file set. TEST_TARGET_ROOT is only
for isolated root-owned Linux fixtures.
Confirm-maintenance requires the recovery-required maintenance marker, a
matching signed release plan, and exclusive lifecycle and admission locks.
HELP
}

if [[ "${1:-}" == --help ]]; then usage; exit 0; fi
[[ "$(id -u)" -eq 0 ]] || orm_die 'run signed-release recovery as root.'
[[ $# -ge 1 && $# -le 4 ]] || orm_die 'invalid recovery arguments; use --help.'
operation="$1"
transaction_id="${2:-}"
test_target_root="${3:-}"
maintenance_job_id=''
unset ORM_TEST_TARGET_ROOT
if [[ "$operation" == --list ]]; then
    [[ $# -le 2 ]] || orm_die '--list accepts at most one test root.'
    test_target_root="${2:-}"
    transaction_id=''
elif [[ "$operation" == --confirm-maintenance ]]; then
    [[ ( $# -eq 3 || $# -eq 4 ) && "${3:-}" =~ ^[a-f0-9]{32}$ ]] \
        || orm_die 'maintenance rollback requires an exact transaction and update job ID.'
    maintenance_job_id="$3"
    test_target_root="${4:-}"
    [[ "$transaction_id" =~ ^transaction\.[A-Za-z0-9]+$ ]] \
        || orm_die 'transaction ID must be an exact transaction.<suffix> directory name.'
elif [[ "$operation" == --preview || "$operation" == --confirm ]]; then
    [[ $# -le 3 ]] || orm_die 'too many recovery arguments.'
    [[ "$transaction_id" =~ ^transaction\.[A-Za-z0-9]+$ ]] || orm_die 'transaction ID must be an exact transaction.<suffix> directory name.'
else
    orm_die 'operation must be --list, --preview, or --confirm.'
fi
if [[ -n "$test_target_root" ]]; then
    if [[ "$operation" == --confirm-maintenance ]]; then
        [[ "$test_target_root" =~ ^/run/orm-retained-fixture_[A-Za-z0-9]{8}$ ]] \
            || orm_die 'maintenance fixture root must be a private /run test directory.'
    fi
    [[ "$test_target_root" == /* && -d "$test_target_root" && ! -L "$test_target_root" \
        && "$(stat -c '%u:%a' -- "$test_target_root")" == 0:700 ]] \
        || orm_die 'test target root must be an existing root-owned directory with mode 0700.'
    export ORM_TEST_TARGET_ROOT="$test_target_root"
    if [[ "$operation" == --confirm-maintenance ]]; then
        ORM_LIFECYCLE_LOCK="$test_target_root/run/lock/orm-lifecycle.lock"
        ORM_UPDATE_STATE_ROOT="$test_target_root/var/cpanel/orm/updates"
        ORM_MAINTENANCE_TESTING=1
        ORM_MAINTENANCE_STATE_ROOT="$ORM_UPDATE_STATE_ROOT"
        ORM_SYSTEMCTL="$test_target_root/.orm-test/systemctl"
        [[ -f "$ORM_SYSTEMCTL" && ! -L "$ORM_SYSTEMCTL" \
            && "$(stat -c '%u:%a' -- "$ORM_SYSTEMCTL")" == 0:700 ]] \
            || orm_die 'maintenance fixture systemctl is missing or unsafe.'
        export ORM_LIFECYCLE_LOCK ORM_UPDATE_STATE_ROOT ORM_MAINTENANCE_TESTING ORM_MAINTENANCE_STATE_ROOT
    fi
fi

orm_acquire_lifecycle_lock "$0" "$@"
if [[ -n "${test_target_root:-}" ]]; then
    ORM_UPDATE_STATE_ROOT="${test_target_root%/}/var/cpanel/orm/updates"
fi
orm_no_unresolved_uninstall_timer_journal || orm_die 'an unresolved uninstall timer journal requires explicit recovery or administrator review.'
orm_native_install_is_idle "$test_target_root" recovery || orm_die 'native package job state is active or unverified; review it before packaging operations.'
[[ -n "$test_target_root" ]] || orm_require_root_and_platform

if [[ -n "$test_target_root" ]]; then
    state_root="${test_target_root%/}/var/cpanel/orm/updates"
    manifest="${test_target_root%/}${ORM_INSTALL_MANIFEST}"
else
    state_root=/var/cpanel/orm/updates
    manifest="$ORM_INSTALL_MANIFEST"
fi
[[ -d "$state_root" && ! -L "$state_root" && "$(stat -c '%u:%g:%a' "$state_root")" == 0:0:700 ]] \
    || orm_die 'the updater state directory is missing or unsafe.'

physical_target() {
    if [[ -n "$test_target_root" ]]; then printf '%s%s\n' "${test_target_root%/}" "$1"; else printf '%s\n' "$1"; fi
}

if [[ "$operation" == --list ]]; then
    find "$state_root" -mindepth 1 -maxdepth 1 -type d -name 'transaction.*' -printf '%f\n' | sort
    exit 0
fi

workspace="$state_root/$transaction_id"
[[ -d "$workspace" && ! -L "$workspace" && "$(stat -c '%u:%g:%a' "$workspace")" == 0:0:700 ]] \
    || orm_die 'the selected transaction is missing or not a root-owned mode-0700 directory.'
while IFS= read -r entry; do
    [[ ! -L "$entry" && "$(stat -c '%u' -- "$entry")" == 0 ]] \
        || orm_die 'transaction workspace contains a symlink or non-root-owned entry.'
    case "$(basename -- "$entry")" in
        stage|backup|preview.json|actions.txt|install-manifest.new|install-manifest.old|journal|.journal.*) ;;
        *) orm_die 'transaction workspace contains an unexpected entry; preserve it for administrator review.' ;;
    esac
done < <(find "$workspace" -mindepth 1 -maxdepth 1 -print)
for required in journal actions.txt install-manifest.old backup; do
    [[ -e "$workspace/$required" && ! -L "$workspace/$required" ]] \
        || orm_die "transaction material is missing or unsafe: $required"
done
[[ -f "$workspace/journal" && -f "$workspace/actions.txt" && -f "$workspace/install-manifest.old" \
    && -d "$workspace/backup" && "$(stat -c '%u:%g:%a' "$workspace/backup")" == 0:0:700 ]] \
    || orm_die 'transaction journal, action list, old manifest, or backup directory is unsafe.'
for file in journal actions.txt install-manifest.old; do
    [[ "$(stat -c '%u:%g:%a' "$workspace/$file")" == 0:0:600 ]] \
        || orm_die "transaction file must be root-owned mode 0600: $file"
done
[[ "$(stat -c '%s' "$workspace/journal")" -le 131072 && "$(stat -c '%s' "$workspace/actions.txt")" -le 65536 \
    && "$(stat -c '%s' "$workspace/install-manifest.old")" -le 65536 ]] \
    || orm_die 'transaction metadata exceeds its safe size limit.'

temporary="$(mktemp)"
candidate_manifest="$(mktemp)"
appconfig_source_dir=''
cleanup_recovery() {
    rm -f -- "$temporary" "$candidate_manifest"
    if [[ -n "$appconfig_source_dir" && "$appconfig_source_dir" == /run/orm-appconfig-source.* \
        && -d "$appconfig_source_dir" && ! -L "$appconfig_source_dir" \
        && "$(stat -c '%u:%a' -- "$appconfig_source_dir" 2>/dev/null || true)" == 0:700 ]]; then
        rm -f -- "$appconfig_source_dir/open_redis_manager.conf"
        rmdir -- "$appconfig_source_dir" 2>/dev/null || true
    fi
}
trap cleanup_recovery EXIT

# Parse and bind the journal and action file to this build's fixed package map.
declare -A map_source=() map_target=() map_mode=() old_digest=() previous_digest=() action=() source=() target=() mode=() candidate_digest=() candidate_appconfig_digest=()
while IFS='|' read -r key src dst perm extra; do
    [[ "$key" =~ ^[a-z_]+$ && -z "${extra:-}" && -z "${map_target[$key]+x}" ]] || orm_die 'compiled package allowlist is invalid.'
    map_source[$key]="$src"; map_target[$key]="$dst"; map_mode[$key]="$perm"
done < <(orm_package_file_map)

head -n 1 -- "$workspace/journal" | grep -Fxq 'orm-update-transaction-v1' || orm_die 'journal format is unsupported.'
mapfile -t journal_lines <"$workspace/journal"
(( ${#journal_lines[@]} >= 6 )) || orm_die 'journal is truncated.'
installed_version="${journal_lines[1]#installed_version|}"
candidate_version="${journal_lines[2]#candidate_version|}"
artifact_digest="${journal_lines[3]#artifact_sha256|}"
phase="${journal_lines[4]#phase|}"
[[ "${journal_lines[1]}" == installed_version\|* && "${journal_lines[2]}" == candidate_version\|* \
    && "${journal_lines[3]}" == artifact_sha256\|* && "${journal_lines[4]}" == phase\|* ]] \
    || orm_die 'journal header fields are malformed.'
[[ "$installed_version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$ \
    && "$candidate_version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$ \
    && "$artifact_digest" =~ ^[a-f0-9]{64}$ ]] || orm_die 'journal release identity is malformed.'
case "$phase" in
    applying|manifest_written|rolling_back) ;;
    applied_*) [[ "${phase#applied_}" =~ ^[1-9][0-9]*$ ]] || orm_die 'journal phase is malformed.' ;;
    complete) [[ "$operation" == --preview ]] || orm_die 'complete-phase transactions cannot be rolled back or finalized by this command.' ;;
    *) orm_die 'journal phase is unsupported; no files were changed.' ;;
esac
tail -n +6 -- "$workspace/journal" >"$temporary"
cmp -s -- "$temporary" "$workspace/actions.txt" || orm_die 'journal actions do not exactly match actions.txt.'

while IFS='|' read -r key op src dst perm digest previous extra || [[ -n "${key:-}" ]]; do
    [[ "$key" =~ ^[a-z_]+$ ]] || orm_die 'journal contains an invalid action key.'
    expected_source="${map_source[$key]:-}"
    expected_source="${expected_source#${ORM_REPO_ROOT}/}"
    [[ -n "$key" && -z "${extra:-}" && -n "${map_target[$key]+x}" \
        && -z "${action[$key]+x}" && "$op" =~ ^(add|adopt|normalize|replace|unchanged)$ \
        && "$src" == "$expected_source" && "$dst" == "${map_target[$key]}" \
        && "$perm" == "${map_mode[$key]}" && "$digest" =~ ^[a-f0-9]{64}$ ]] \
        || orm_die 'journal contains an unknown, duplicate, or malformed package action.'
    if [[ "$op" == normalize ]]; then
        [[ "${previous:-}" =~ ^[a-f0-9]{64}$ ]] || orm_die 'normalize journal action has no previous file digest.'
    else
        [[ -z "${previous:-}" ]] || orm_die 'journal contains an unexpected previous file digest.'
    fi
    action[$key]="$op"; source[$key]="$src"; target[$key]="$dst"; mode[$key]="$perm"; candidate_digest[$key]="$digest"
    previous_digest[$key]="${previous:-}"
done <"$workspace/actions.txt"
[[ ${#action[@]} -eq ${#map_target[@]} ]] || orm_die 'journal does not cover the complete compiled package allowlist.'
broker_files_changed=0
while IFS='|' read -r key op; do
    case "$key:$op" in
        broker_*:unchanged|broker_*:adopt|broker_bin:unchanged|broker_bin:adopt|broker_unit:unchanged|broker_unit:adopt|instance_unit:unchanged|instance_unit:adopt|metrics_service:unchanged|metrics_service:adopt|metrics_timer:unchanged|metrics_timer:adopt) ;;
        broker_*:*|broker_bin:*|broker_unit:*|instance_unit:*|metrics_service:*|metrics_timer:*) broker_files_changed=1 ;;
    esac
done <"$workspace/actions.txt"

# The old manifest is authoritative for prior content hashes. Validate its
# schema against the fixed map without requiring partially replaced targets to
# already match it.
[[ "$(head -n 1 "$workspace/install-manifest.old")" == orm-install-manifest-v3 ]] || orm_die 'old manifest format is unsupported.'
[[ "$(sed -n '2p' "$workspace/install-manifest.old")" == "version|$installed_version" ]] || orm_die 'old manifest version does not match the transaction.'
while IFS='|' read -r key perm digest dst extra || [[ -n "${key:-}" ]]; do
    [[ "$key" =~ ^[a-z_]+$ ]] || orm_die 'old manifest contains an invalid file key.'
    [[ -n "$key" && -z "${extra:-}" && -n "${map_target[$key]+x}" && -z "${old_digest[$key]+x}" \
        && "$perm" == "${map_mode[$key]}" && "$digest" =~ ^[a-f0-9]{64}$ && "$dst" == "${map_target[$key]}" ]] \
        || orm_die 'old manifest contains an invalid or duplicate file record.'
    old_digest[$key]="$digest"
done < <(tail -n +3 -- "$workspace/install-manifest.old")
[[ ${#old_digest[@]} -gt 0 ]] || orm_die 'old manifest has no managed files.'

while IFS='|' read -r key op src dst perm digest previous; do
    [[ "$key" != whm_appconfig ]] || {
        [[ ( "$op" == unchanged || "$op" == replace ) && -n "${old_digest[$key]+x}" ]] \
            || orm_die 'WHM AppConfig action is invalid for signed-release recovery.'
        [[ "$(physical_target "$dst")" == "$ORM_APPCONFIG" || -n "$test_target_root" ]] \
            || orm_die 'WHM AppConfig target is not the fixed registration path.'
        appconfig_path="$(physical_target "$dst")"
        orm_safe_target_parent_chain "$appconfig_path" \
            || orm_die 'WHM AppConfig parent chain is unsafe.'
        candidate_source="$workspace/stage/orm-$candidate_version/$src"
        [[ -f "$candidate_source" && ! -L "$candidate_source" \
            && "$(sha256sum -- "$candidate_source" | awk '{print $1}')" == "$digest" ]] \
            || orm_die 'signed WHM AppConfig recovery source is missing or differs from the journal.'
        candidate_appconfig_digest[$key]="$(orm_appconfig_rendered_digest "$candidate_source")" \
            || orm_die 'could not calculate the candidate registered WHM AppConfig digest.'
        if [[ "$op" == replace && "${candidate_appconfig_digest[$key]}" != "${old_digest[$key]}" ]]; then
            backup="$workspace/backup/$key"
            [[ -f "$backup" && ! -L "$backup" \
                && "$(stat -c '%u:%g:%a:%h' "$backup")" == "0:0:$perm:1" \
                && "$(sha256sum -- "$backup" | awk '{print $1}')" == "${old_digest[$key]}" ]] \
                || orm_die 'WHM AppConfig rollback backup is missing, unsafe, or differs from the old manifest.'
        else
            [[ "${candidate_appconfig_digest[$key]}" == "${old_digest[$key]}" ]] \
                || orm_die 'unchanged WHM AppConfig differs from the old manifest.'
        fi
        if orm_appconfig_registration_state; then
            [[ -f "$appconfig_path" && ! -L "$appconfig_path" \
                && "$(stat -c '%u:%a:%h' "$appconfig_path")" == "0:$perm:1" ]] \
                || orm_die 'registered WHM AppConfig target is missing or unsafe.'
            current="$(sha256sum -- "$appconfig_path" | awk '{print $1}')"
            [[ "$current" == "${old_digest[$key]}" || "$current" == "${candidate_appconfig_digest[$key]}" ]] \
                || orm_die 'registered WHM AppConfig has an unexpected digest; preserve it for review.'
            [[ "$phase" != complete || "$current" == "${candidate_appconfig_digest[$key]}" ]] \
                || orm_die 'complete-phase WHM AppConfig does not match the candidate.'
        else
            registration_state=$?
            [[ "$registration_state" -eq 1 && "$op" == replace && "$phase" != complete \
                && ! -e "$appconfig_path" && ! -L "$appconfig_path" ]] \
                || orm_die 'WHM AppConfig registration state is incomplete or unsafe.'
        fi
        continue
    }
    case "$op" in
        add) [[ -z "${old_digest[$key]+x}" ]] || orm_die "add action conflicts with the old manifest: $key" ;;
        adopt) [[ -z "${old_digest[$key]+x}" ]] || orm_die "adopt action conflicts with the old manifest: $key" ;;
        normalize) [[ -z "${old_digest[$key]+x}" ]] || orm_die "normalize action conflicts with the old manifest: $key" ;;
        replace|unchanged) [[ -n "${old_digest[$key]+x}" ]] || orm_die "action is missing from the old manifest: $key" ;;
    esac
    [[ "$op" != unchanged || "$digest" == "${old_digest[$key]}" ]] || orm_die "unchanged action differs from the old manifest: $key"
    physical="$(physical_target "$dst")"
    orm_safe_target_parent_chain "$physical" || orm_die "target parent chain is unsafe: $key"
    parent="$(dirname -- "$physical")"
    while [[ "$parent" != / ]]; do
        [[ -d "$parent" && ! -L "$parent" && "$(stat -c '%u' "$parent")" == 0 ]] \
            || orm_die "target parent is not a root-owned real directory: $key"
        parent="$(dirname -- "$parent")"
    done
    if [[ "$op" == replace ]]; then
        backup="$workspace/backup/$key"
        [[ -f "$backup" && ! -L "$backup" && "$(stat -c '%u:%g:%a' "$backup")" == "0:0:$perm" \
            && "$(sha256sum "$backup" | awk '{print $1}')" == "${old_digest[$key]}" ]] \
            || orm_die "replacement backup is missing, unsafe, or does not match the old manifest: $key"
        [[ -f "$physical" && ! -L "$physical" && "$(stat -c '%u:%a' "$physical")" == "0:$perm" ]] \
            || orm_die "replacement target is missing or unsafe: $key"
        current="$(sha256sum "$physical" | awk '{print $1}')"
        [[ "$current" == "${old_digest[$key]}" || "$current" == "$digest" ]] \
            || orm_die "replacement target has an unexpected digest; preserve it for administrator review: $key"
    elif [[ "$op" == normalize ]]; then
        backup="$workspace/backup/$key"
        [[ -z "${old_digest[$key]+x}" && -f "$backup" && ! -L "$backup" \
            && "$(stat -c '%u:%g:%a' "$backup")" == "0:0:$perm" \
            && "$(sha256sum "$backup" | awk '{print $1}')" == "${previous_digest[$key]}" ]] \
            || orm_die "normalize backup is missing, unsafe, or does not match the recorded previous file: $key"
        [[ -f "$physical" && ! -L "$physical" && "$(stat -c '%u:%a' "$physical")" == "0:$perm" ]] \
            || orm_die "normalized target is missing or unsafe: $key"
        current="$(sha256sum "$physical" | awk '{print $1}')"
        [[ "$current" == "${previous_digest[$key]}" || "$current" == "$digest" ]] \
            || orm_die "normalized target has an unexpected digest; preserve it for administrator review: $key"
        [[ "$(orm_release_crlf_normalized_sha256 "$backup")" == "$digest" ]] \
            || orm_die "normalize backup does not normalize to the signed candidate: $key"
    elif [[ "$op" == add ]]; then
        if [[ -e "$physical" || -L "$physical" ]]; then
            [[ -f "$physical" && ! -L "$physical" && "$(stat -c '%u:%a' "$physical")" == "0:$perm" \
                && "$(sha256sum "$physical" | awk '{print $1}')" == "$digest" ]] \
                || orm_die "added target is not the exact candidate file; preserve it for administrator review: $key"
        fi
    elif [[ "$op" == adopt ]]; then
        [[ -f "$physical" && ! -L "$physical" && "$(stat -c '%u:%a' "$physical")" == "0:$perm" \
            && "$(sha256sum "$physical" | awk '{print $1}')" == "$digest" ]] \
            || orm_die "adopted target is not the exact candidate file; preserve it for administrator review: $key"
    else
        [[ -f "$physical" && ! -L "$physical" && "$(stat -c '%u:%a' "$physical")" == "0:$perm" \
            && "$(sha256sum "$physical" | awk '{print $1}')" == "${old_digest[$key]}" ]] \
            || orm_die "unchanged target no longer matches the old manifest: $key"
    fi
done <"$workspace/actions.txt"

backup_keys="$(find "$workspace/backup" -mindepth 1 -maxdepth 1 -type f -printf '%f\n' | sort)"
expected_backup_keys="$(while IFS='|' read -r key op _; do
    if [[ "$op" == replace || "$op" == normalize ]]; then
        if [[ "$key" != whm_appconfig ]]; then printf '%s\n' "$key";
        elif [[ "${candidate_appconfig_digest[$key]:-}" != "${old_digest[$key]:-}" ]]; then printf '%s\n' "$key"; fi
    fi
done <"$workspace/actions.txt" | sort)"
[[ -z "$(find "$workspace/backup" -mindepth 1 -maxdepth 1 ! -type f -print -quit)" ]] || orm_die 'backup directory contains a non-regular or symlink entry.'
[[ "$backup_keys" == "$expected_backup_keys" ]] || orm_die 'backup directory has missing or unexpected entries.'

# Build the only acceptable post-update manifest from the journal and compare
# the installed one with either that value or the byte-identical old manifest.
{
    printf 'orm-install-manifest-v3\nversion|%s\n' "$candidate_version"
    while IFS='|' read -r key op src dst perm digest previous; do
        [[ "$key" != whm_appconfig ]] || digest="${candidate_appconfig_digest[$key]}"
        printf '%s|%s|%s|%s\n' "$key" "$perm" "$digest" "$dst"
    done <"$workspace/actions.txt"
} >"$candidate_manifest"
chmod 0600 "$candidate_manifest"
old_manifest_hash="$(sha256sum "$workspace/install-manifest.old" | awk '{print $1}')"
current_manifest_hash=''
if [[ -f "$manifest" && ! -L "$manifest" && "$(stat -c '%u:%a' "$manifest")" == 0:600 ]]; then
    current_manifest_hash="$(sha256sum "$manifest" | awk '{print $1}')"
fi
candidate_manifest_hash="$(sha256sum "$candidate_manifest" | awk '{print $1}')"
[[ "$current_manifest_hash" == "$old_manifest_hash" || "$current_manifest_hash" == "$candidate_manifest_hash" ]] \
    || orm_die 'installed manifest is neither the exact old nor journal-derived candidate manifest.'
if [[ "$phase" == complete ]]; then
    [[ "$current_manifest_hash" == "$candidate_manifest_hash" ]] \
        || orm_die 'complete-phase candidate manifest does not match; state requires administrator review.'
    while IFS='|' read -r key op src dst perm digest previous; do
        [[ "$key" != whm_appconfig ]] || digest="${candidate_appconfig_digest[$key]}"
        physical="$(physical_target "$dst")"
        [[ -f "$physical" && ! -L "$physical" && "$(stat -c '%u:%a:%h' "$physical")" == "0:$perm:1" \
            && "$(sha256sum -- "$physical" | awk '{print $1}')" == "$digest" ]] \
            || orm_die "complete-phase candidate file does not match; state requires administrator review: $key"
    done <"$workspace/actions.txt"
    printf 'Candidate files and manifest match the complete-phase journal for %s. This does not verify audit, broker state, durability, or commit; no files changed.\n' "$transaction_id"
    exit 0
fi
if (( broker_files_changed )) && [[ -z "$test_target_root" ]]; then
    [[ "$("$ORM_SYSTEMCTL" is-active orm-broker.service 2>/dev/null || true)" != active ]] \
        || orm_die 'broker is active; recovery will not change broker or systemd files.'
fi

if [[ "$operation" == --preview ]]; then
    printf 'Validated rollback for %s: %s -> %s; phase=%s; managed files=%s. No files changed.\n' \
        "$transaction_id" "$candidate_version" "$installed_version" "$phase" "${#action[@]}"
    exit 0
fi
[[ "$operation" == --confirm || "$operation" == --confirm-maintenance ]] \
    || orm_die 'expected --preview, --confirm, or --confirm-maintenance.'
if [[ "$operation" == --confirm-maintenance ]]; then
    preview="$workspace/preview.json"
    [[ -f "$preview" && ! -L "$preview" \
        && "$(stat -c '%u:%g:%a:%h' -- "$preview")" == '0:0:600:1' \
        && "$(stat -c '%s' -- "$preview")" -le 1048576 ]] \
        || orm_die 'the maintenance transaction has no safe, bounded signed preview.'
    "$ORM_PERL" -MJSON::PP -MDigest::SHA=sha256_hex -e '
        use strict; use warnings;
        local $/;
        my $preview = decode_json(<STDIN>);
        ref($preview) eq "HASH" && ref($preview->{release}) eq "HASH"
            && ref($preview->{summary}) eq "HASH" && ref($preview->{fileActions}) eq "ARRAY"
            && ($preview->{installedVersion} // "") eq $ARGV[0]
            && ($preview->{candidateVersion} // "") eq $ARGV[1]
            && ($preview->{release}->{artifactSha256} // "") eq $ARGV[2]
            or die "retained preview identity is invalid\n";
        my $plan = {
            installedVersion => $preview->{installedVersion},
            candidateVersion => $preview->{candidateVersion},
            release => $preview->{release}, summary => $preview->{summary},
            fileActions => $preview->{fileActions},
        };
        print sha256_hex(JSON::PP->new->canonical->utf8->encode($plan)), "\n";
        for my $action (@{$preview->{fileActions}}) {
            ref($action) eq "HASH" or die "invalid preview action\n";
            for my $field (qw(key action target mode sha256)) {
                defined($action->{$field}) or die "incomplete preview action\n";
            }
            my $source = $action->{source} // q{};
            my $previous = $action->{observedSha256} // q{};
            my $row = join(q{|}, @{$action}{qw(key action)}, $source,
                @{$action}{qw(target mode sha256)}, $previous);
            $row =~ /\A[a-z_]+\|(?:add|adopt|normalize|replace|unchanged)\|[^|]*\|\/[^|]+\|(?:600|644|755)\|[a-f0-9]{64}\|(?:[a-f0-9]{64})?\z/
                or die "malformed preview action\n";
            print "$row\n";
        }
    ' "$installed_version" "$candidate_version" "$artifact_digest" <"$preview" >"$temporary" \
        || orm_die 'the retained signed preview is invalid.'
    plan_digest="$(head -n 1 -- "$temporary")"
    [[ "$plan_digest" =~ ^[a-f0-9]{64}$ ]] \
        && tail -n +2 -- "$temporary" | cmp -s - "$workspace/actions.txt" \
        || orm_die 'the retained preview does not match the journaled file actions.'
    orm_acquire_retained_recovery_admission "$state_root" \
        || orm_die 'maintenance recovery could not hold its protected admission lock.'
    retained_recovery_ready() {
        local digest journal_tool="${test_target_root:+$test_target_root}$ORM_3RDPARTY/bin/orm-maintenance-journal.pl" store_root
        store_root="${test_target_root:+$test_target_root}/var/cpanel/orm/fleet-backup-jobs"
        digest="$(orm_fleet_timer_enablement_digest)" || return 1
        "$ORM_PERL" "$journal_tool" validate-retained-recovery \
            "$maintenance_job_id" "$installed_version" "$candidate_version" "$artifact_digest" \
            "$plan_digest" "$digest" "$$" "$ORM_LIFECYCLE_LOCK_FD" "$ORM_RETAINED_RECOVERY_ADMISSION_FD" \
            || return 1
        [[ "$("$ORM_SYSTEMCTL" is-active orm-broker.service 2>/dev/null || true)" == inactive ]] || return 1
        (
            ORM_3RDPARTY="${test_target_root:+$test_target_root}$ORM_3RDPARTY"
            ORM_FLEET_BACKUP_STEP_TIMER="${test_target_root:+$test_target_root}$ORM_FLEET_BACKUP_STEP_TIMER"
            ORM_FLEET_BACKUP_STEP_SERVICE="${test_target_root:+$test_target_root}$ORM_FLEET_BACKUP_STEP_SERVICE"
            _orm_fleet_backup_package_mutation_ready_at "$store_root" 1
        ) || return 1
        digest="$(orm_fleet_timer_enablement_digest)" || return 1
        "$ORM_PERL" "$journal_tool" validate-retained-recovery \
            "$maintenance_job_id" "$installed_version" "$candidate_version" "$artifact_digest" \
            "$plan_digest" "$digest" "$$" "$ORM_LIFECYCLE_LOCK_FD" "$ORM_RETAINED_RECOVERY_ADMISSION_FD"
    }
    retained_recovery_ready \
        || orm_die 'fleet or maintenance recovery state is unsafe; no package files were changed.'
elif [[ -z "$test_target_root" ]]; then
    orm_acquire_direct_maintenance_admission "$state_root" \
        || orm_die 'signed recovery could not hold exclusive broker-maintenance admission.'
    orm_fleet_backup_package_mutation_ready \
        || orm_die 'fleet backup timer or job state is active, unresolved, or unverifiable; recovery did not change package files.'
fi
printf 'Confirmed rollback of %s: %s -> %s.\n' "$transaction_id" "$candidate_version" "$installed_version"

declare -A recovery_filesystems=()
track_recovery_filesystem() {
    local directory="$1" device
    while [[ ! -d "$directory" && "$directory" != / ]]; do
        directory="$(dirname -- "$directory")"
    done
    device="$(stat -c '%d' -- "$directory")" || return 1
    recovery_filesystems["$device"]="$directory"
}

# Restore from verified backups in reverse package order. Each operation is
# digest-classified before it runs, so a second invocation safely resumes.
mapfile -t action_keys < <(awk -F'|' '$2 != "unchanged" && $2 != "adopt" && $1 != "whm_appconfig" { print $1 }' "$workspace/actions.txt")
for ((index=${#action_keys[@]}-1; index>=0; index--)); do
    key="${action_keys[$index]}"; op="${action[$key]}"; physical="$(physical_target "${target[$key]}")"
    orm_safe_target_parent_chain "$physical" || orm_die "target parent changed during recovery: $key"
    if [[ "$op" == add ]]; then
        if [[ -e "$physical" || -L "$physical" ]]; then
            [[ -f "$physical" && ! -L "$physical" && "$(sha256sum "$physical" | awk '{print $1}')" == "${candidate_digest[$key]}" ]] \
                || orm_die "added target changed during recovery: $key"
            rm -- "$physical"
        fi
    else
        current="$(sha256sum "$physical" | awk '{print $1}')"
        expected_old="${old_digest[$key]:-${previous_digest[$key]:-}}"
        if [[ "$current" != "$expected_old" ]]; then
            temp_file="$(mktemp "$(dirname -- "$physical")/.orm-recover.XXXXXXXX")"
            if ! cp -p -- "$workspace/backup/$key" "$temp_file" \
                || ! chown root:root "$temp_file" || ! chmod "${mode[$key]}" "$temp_file" \
                || ! mv -f -- "$temp_file" "$physical"; then
                rm -f -- "$temp_file"
                orm_die "could not atomically restore the old managed file: $key"
            fi
        fi
    fi
    track_recovery_filesystem "$(dirname -- "$physical")" \
        || orm_die "could not identify recovered target filesystem: $key."
done

if (( broker_files_changed )) && [[ -z "$test_target_root" ]]; then
    "$ORM_SYSTEMCTL" daemon-reload || orm_die 'systemd could not reload restored ORM unit files; recovery material is retained.'
    [[ "$("$ORM_SYSTEMCTL" is-active orm-broker.service 2>/dev/null || true)" != active ]] \
        || orm_die 'broker became active during recovery; recovery material is retained for review.'
fi

# Reload the prior AppConfig only after package rollback is complete, so
# cpsrvd cannot restart with restored routing pointed at candidate files.
if [[ "${action[whm_appconfig]}" == replace \
    && "${candidate_appconfig_digest[whm_appconfig]}" != "${old_digest[whm_appconfig]}" ]]; then
    appconfig_backup="$workspace/backup/whm_appconfig"
    orm_safe_root_owned_parent_chain /run/orm-appconfig-source.XXXXXXXX \
        || orm_die 'temporary AppConfig source parent is unsafe; recovery material is retained.'
    appconfig_source_dir="$(mktemp -d /run/orm-appconfig-source.XXXXXXXX)"
    chmod 0700 -- "$appconfig_source_dir"
    chown root:root -- "$appconfig_source_dir"
    [[ "$(stat -c '%u:%a' -- "$appconfig_source_dir")" == 0:700 ]] \
        || orm_die 'temporary AppConfig source directory is unsafe; recovery material is retained.'
    appconfig_source="$appconfig_source_dir/open_redis_manager.conf"
    if ! orm_appconfig_source_from_registered "$appconfig_backup" "$appconfig_source" \
        || ! orm_appconfig_replace "$(physical_target "${target[whm_appconfig]}")" "$appconfig_source" \
            "${candidate_appconfig_digest[whm_appconfig]}" "${old_digest[whm_appconfig]}" 1; then
        orm_die 'could not restore the prior WHM AppConfig registration; recovery material is retained.'
    fi
    rm -f -- "$appconfig_source" && rmdir -- "$appconfig_source_dir" \
        || orm_die 'could not remove the temporary AppConfig rollback source.'
    appconfig_source_dir=''
fi

if [[ "$current_manifest_hash" != "$old_manifest_hash" ]]; then
    manifest_parent="$(dirname -- "$manifest")"
    orm_safe_target_parent_chain "$manifest" || orm_die 'installed manifest parent changed during recovery.'
    temp_manifest="$(mktemp "$manifest_parent/.orm-recover-manifest.XXXXXXXX")"
    cp -p -- "$workspace/install-manifest.old" "$temp_manifest"
    chown root:root "$temp_manifest"; chmod 0600 "$temp_manifest"
    mv -f -- "$temp_manifest" "$manifest"
fi
track_recovery_filesystem "$(dirname -- "$manifest")" \
    || orm_die 'could not identify the restored manifest filesystem.'
if [[ -z "$test_target_root" && -f "$ORM_APPCONFIG" ]]; then
    track_recovery_filesystem "$(dirname -- "$ORM_APPCONFIG")" \
        || orm_die 'could not identify the WHM registration filesystem.'
fi
# Flush each affected filesystem once before retiring rollback material.
for recovery_directory in "${recovery_filesystems[@]}"; do
    sync -f "$recovery_directory" \
        || orm_die 'could not sync restored package files; recovery material is retained.'
done

# Verify every restored managed file using the saved v3 manifest and fixed map.
if [[ -z "$test_target_root" ]]; then
    orm_validate_install_manifest "$manifest" allow-known-subset || orm_die 'restored installation did not pass manifest validation; recovery material is retained.'
    orm_registration_state || orm_die 'WHM registration could not be verified after rollback; recovery material is retained.'
else
    while IFS='|' read -r key perm digest dst; do
        physical="$(physical_target "$dst")"
        [[ -f "$physical" && ! -L "$physical" && "$(stat -c '%u:%a' "$physical")" == "0:$perm" \
            && "$(sha256sum "$physical" | awk '{print $1}')" == "$digest" ]] \
            || orm_die "restored fixture file failed verification: $key"
    done < <(tail -n +3 "$workspace/install-manifest.old")
fi

audit_file="$state_root/update-audit.jsonl"
[[ ! -L "$audit_file" && ( ! -e "$audit_file" || -f "$audit_file" ) ]] || orm_die 'updater audit path is unsafe; recovery material is retained.'
if [[ ! -e "$audit_file" ]]; then (umask 077; : >"$audit_file"); fi
chown root:root "$audit_file"; chmod 0600 "$audit_file"
[[ "$(stat -c '%s' "$audit_file")" -le 1048576 ]] || orm_die 'updater audit log is full; recovery material is retained.'
if ! ORM_RECOVERY_TRANSACTION_ID="$transaction_id" "$ORM_PERL" -MJSON::PP -e '
    my ($path, $from, $to, $digest) = @ARGV;
    open my $fh, "<", $path or exit 2;
    while (my $line = <$fh>) {
        my $row = eval { JSON::PP->new->decode($line) };
        exit 0 if ref($row) eq "HASH" && ($row->{event}//"") eq "release.update"
            && ($row->{outcome}//"") eq "rolled_back" && ($row->{fromVersion}//"") eq $from
            && ($row->{toVersion}//"") eq $to && ($row->{artifactSha256}//"") eq $digest
            && ($row->{transactionId}//"") eq $ENV{ORM_RECOVERY_TRANSACTION_ID};
    }
    exit 1;
' "$audit_file" "$installed_version" "$candidate_version" "$artifact_digest"; then
    timestamp="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    record="{\"actor\":\"root\",\"artifactSha256\":\"$artifact_digest\",\"event\":\"release.update\",\"fromVersion\":\"$installed_version\",\"outcome\":\"rolled_back\",\"timestamp\":\"$timestamp\",\"toVersion\":\"$candidate_version\",\"transactionId\":\"$transaction_id\"}"$'\n'
    exec {audit_fd}>>"$audit_file"
    flock -x "$audit_fd"
    [[ "$(stat -c '%s' "$audit_file")" -le 1048576 ]] || {
        flock -u "$audit_fd"; exec {audit_fd}>&-
        orm_die 'updater audit log became full; recovery material is retained.'
    }
    printf '%s' "$record" >&"$audit_fd"
    flock -u "$audit_fd"
    exec {audit_fd}>&-
fi

sync -f "$audit_file" && sync -f "$state_root" \
    || orm_die 'could not sync the rollback audit; recovery material is retained.'
rm -rf -- "$workspace"
sync -f "$state_root" || orm_die 'rollback completed but transaction retirement could not be synced.'
printf 'Rollback verified and finalized for %s. The prior managed files and manifest are restored; account data, Redis/Valkey data, and backend policy were not touched.\n' "$transaction_id"
