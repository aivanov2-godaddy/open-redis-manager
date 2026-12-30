#!/usr/bin/env bash
set -Eeuo pipefail

ORM_PACKAGE_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
ORM_REPO_ROOT="$(cd -- "$ORM_PACKAGE_ROOT/.." && pwd -P)"
ORM_VERSION_FILE="$ORM_REPO_ROOT/VERSION"
ORM_CPANEL_ROOT=/usr/local/cpanel
ORM_CPanel_THEME=jupiter
ORM_INSTALL_PLUGIN="$ORM_CPANEL_ROOT/scripts/install_plugin"
ORM_UNINSTALL_PLUGIN="$ORM_CPANEL_ROOT/scripts/uninstall_plugin"
ORM_REGISTER_APPCONFIG="$ORM_CPANEL_ROOT/bin/register_appconfig"
ORM_UNREGISTER_APPCONFIG="$ORM_CPANEL_ROOT/bin/unregister_appconfig"
ORM_IS_REGISTERED="$ORM_CPANEL_ROOT/bin/is_registered_with_appconfig"
ORM_RESTART_CPANELD="$ORM_CPANEL_ROOT/scripts/restartsrv_cpsrvd"
ORM_MANAGE_HOOKS="$ORM_CPANEL_ROOT/bin/manage_hooks"
ORM_ACCOUNT_CREATE_HOOK="$ORM_CPANEL_ROOT/3rdparty/bin/orm-account-create-hook.php"
ORM_ACCOUNT_REMOVE_HOOK="$ORM_CPANEL_ROOT/3rdparty/bin/orm-account-remove-hook.php"
ORM_CPanel_LIVE="$ORM_CPANEL_ROOT/base/frontend/$ORM_CPanel_THEME/orm"
ORM_WHM_CGI="$ORM_CPANEL_ROOT/whostmgr/docroot/cgi"
ORM_WHM_ICONS="$ORM_CPANEL_ROOT/whostmgr/docroot/addon_plugins"
ORM_3RDPARTY="$ORM_CPANEL_ROOT/3rdparty/orm"
ORM_INSTALL_MANIFEST="$ORM_3RDPARTY/install-manifest"
ORM_APPCONFIG=/var/cpanel/apps/open_redis_manager.conf
ORM_LIFECYCLE_LOCK="${ORM_LIFECYCLE_LOCK:-/run/lock/orm-lifecycle.lock}"
ORM_UPDATE_STATE_ROOT="${ORM_UPDATE_STATE_ROOT:-/var/cpanel/orm/updates}"
ORM_BROKER_SOCKET=/run/orm/broker.sock
ORM_PERL=/usr/bin/perl
ORM_SYSTEMCTL=/usr/bin/systemctl
ORM_BROKER_BIN="$ORM_3RDPARTY/bin/orm-broker.pl"
ORM_BROKER_LIB="$ORM_3RDPARTY/lib/Orm/Broker"
ORM_BROKER_UNIT=/etc/systemd/system/orm-broker.service
ORM_INSTANCE_ROOT=/etc/orm-instances
ORM_INSTANCE_DATA=/var/lib/orm-instances
ORM_INSTANCE_UNIT=/etc/systemd/system/orm-instance@.service
ORM_INSTANCE_LAUNCHER="$ORM_3RDPARTY/bin/orm-instance-launcher"
ORM_METRICS_COLLECTOR="$ORM_3RDPARTY/bin/orm-metrics-collect.pl"
ORM_METRICS_SERVICE=/etc/systemd/system/orm-metrics-collect@.service
ORM_METRICS_TIMER=/etc/systemd/system/orm-metrics-collect@.timer
ORM_PROVIDER_EVENTS_CONFIG=/etc/orm-provider-events.json
ORM_PROVIDER_EVENTS_ROOT=/var/lib/orm-events
ORM_PROVIDER_EVENTS_OUTBOX="$ORM_PROVIDER_EVENTS_ROOT/outbox"
ORM_PROVIDER_EVENTS_SERVICE=/etc/systemd/system/orm-provider-events.service
ORM_PROVIDER_EVENTS_TIMER=/etc/systemd/system/orm-provider-events.timer
ORM_PODMAN_METRICS_SERVICE=/etc/systemd/system/orm-podman-metrics.service
ORM_PODMAN_METRICS_TIMER=/etc/systemd/system/orm-podman-metrics.timer
ORM_FLEET_BACKUP_STEP_SERVICE=/etc/systemd/system/orm-fleet-backup-step.service
ORM_FLEET_BACKUP_STEP_TIMER=/etc/systemd/system/orm-fleet-backup-step.timer
ORM_PODMAN_STATE_ROOT=/var/lib/orm-podman
ORM_CREATED_INSTANCE_ROOTS=()
ORM_CREATED_PROVIDER_EVENT_PATHS=()

orm_upgrade_journal_digest() {
    local sum
    sum="$(sha256sum -- "$1")" || return 1
    printf '%s\n' "${sum%% *}"
}

orm_note_upgrade_created_path() {
    local kind="$1" path="$2" identity="$3" journal="${ORM_LEGACY_UPGRADE_RUNTIME_PATHS:-}"
    [[ -z "$journal" ]] && return 0
    [[ "$kind" =~ ^[a-z_]+$ && "$path" == /* && "$path" != *'|'* \
        && "$identity" =~ ^[0-9]+:[0-9]+(:0(:0)?:[0-7]{3,4})?$ \
        && -f "$journal" && ! -L "$journal" ]] || return 1
    printf '%s|%s|%s\n' "$kind" "$path" "$identity" >>"$journal" || return 1
    sync -f "$journal" || return 1
    if [[ -n "${ORM_LEGACY_UPGRADE_PHASE:-}" ]] && declare -F write_upgrade_journal >/dev/null; then
        write_upgrade_journal "$ORM_LEGACY_UPGRADE_PHASE"
    fi
}

orm_die() { printf 'ORM installer: %s\n' "$*" >&2; exit 1; }

# manage_hooks exposes a human-readable registry. Verify the complete fixed
# descriptor, not just the executable path: a pre/blocking or privileged hook
# would have different effects on cPanel account creation.
orm_account_create_hook_state() {
    local listing
    [[ -x "$ORM_MANAGE_HOOKS" ]] || return 3
    listing="$("$ORM_MANAGE_HOOKS" list 2>/dev/null)" || return 3
    printf '%s\n' "$listing" | awk -v script="$ORM_ACCOUNT_CREATE_HOOK" -v expected="$ORM_ACCOUNT_CREATE_HOOK --run" '
        function finish_block() {
            if (target_seen) {
                appearances++
                if (category == "Whostmgr" && event == "Accounts::Create" && stage == "post" && exectype == "script" \
                    && escalate == "0" && hook == expected && stage_count == 1 && type_count == 1 \
                    && escalate_count == 1 && hook_count == 1 && check_count == 0 \
                    && blocking_count <= 1 && (blocking_count == 0 || blocking == "0")) matches++
            }
            hook=""; stage=""; exectype=""; escalate=""; blocking=""; target_seen=0
            stage_count=0; type_count=0; escalate_count=0; hook_count=0; check_count=0; blocking_count=0
        }
        /^[[:space:]]*--[[:space:]]*$/ { finish_block(); next }
        /^[^[:space:]].*:[[:space:]]*$/ {
            finish_block(); category=$1; sub(/:$/, "", category); event=""; next
        }
        /^[[:space:]]+[[:alnum:]_:]+:[[:space:]]*$/ {
            candidate=$1; sub(/:$/, "", candidate)
            if (index(candidate, "::") > 0) { finish_block(); event=candidate; next }
        }
        /^[[:space:]]+stage:[[:space:]]*/ { value=$0; sub(/^[[:space:]]+stage:[[:space:]]*/, "", value); stage=value; stage_count++; next }
        /^[[:space:]]+exectype:[[:space:]]*/ { value=$0; sub(/^[[:space:]]+exectype:[[:space:]]*/, "", value); exectype=value; type_count++; next }
        /^[[:space:]]+escalateprivs:[[:space:]]*/ { value=$0; sub(/^[[:space:]]+escalateprivs:[[:space:]]*/, "", value); escalate=value; escalate_count++; next }
        /^[[:space:]]+blocking:[[:space:]]*/ { value=$0; sub(/^[[:space:]]+blocking:[[:space:]]*/, "", value); blocking=value; blocking_count++; next }
        /^[[:space:]]+check:[[:space:]]*/ { check_count++; next }
        /^[[:space:]]+hook:[[:space:]]*/ {
            value=$0; sub(/^[[:space:]]+hook:[[:space:]]*/, "", value)
            hook=value; hook_count++
            if (value == script || (index(value, script) == 1 && substr(value, length(script) + 1, 1) ~ /[[:space:]]/)) target_seen=1
            next
        }
        END {
            finish_block()
            if (appearances == 0) exit 1
            if (appearances == 1 && matches == 1) exit 0
            exit 2
        }
    '
}

ORM_ACCOUNT_HOOK_ADDED=0
orm_ensure_account_create_hook() {
    local state=0 add_status=0
    [[ -x "$ORM_ACCOUNT_CREATE_HOOK" ]] || {
        printf 'ORM installer: the account-create hook executable is missing or not executable.\n' >&2
        return 1
    }
    orm_account_create_hook_state || state=$?
    case "$state" in
        0) return 0 ;;
        1) ;;
        *) printf 'ORM installer: the account-create hook registry is unavailable or ambiguous.\n' >&2; return 1 ;;
    esac
    "$ORM_MANAGE_HOOKS" add script "$ORM_ACCOUNT_CREATE_HOOK" --manual \
        --category Whostmgr --event 'Accounts::Create' --stage post --action=--run \
        >/dev/null || add_status=$?
    state=0
    orm_account_create_hook_state || state=$?
    if [[ "$state" -eq 0 ]]; then
        ORM_ACCOUNT_HOOK_ADDED=1
        [[ "$add_status" -eq 0 ]] || return 1
        return 0
    fi
    return 1
}

orm_remove_account_create_hook() {
    local state=0
    orm_account_create_hook_state || state=$?
    case "$state" in
        1) return 0 ;;
        0) ;;
        *) printf 'ORM uninstaller: the account-create hook registry is unavailable or ambiguous.\n' >&2; return 1 ;;
    esac
    "$ORM_MANAGE_HOOKS" delete script "$ORM_ACCOUNT_CREATE_HOOK" --manual \
        --category Whostmgr --event 'Accounts::Create' --stage post --action=--run \
        >/dev/null || true
    local remaining=0
    orm_account_create_hook_state || remaining=$?
    if [[ "$remaining" -eq 1 ]]; then
        ORM_ACCOUNT_HOOK_REMOVED=1
        return 0
    fi
    return 1
}

ORM_ACCOUNT_HOOK_REMOVED=0

orm_account_remove_hook_state() {
    local listing
    [[ -x "$ORM_MANAGE_HOOKS" ]] || return 3
    listing="$("$ORM_MANAGE_HOOKS" list 2>/dev/null)" || return 3
    printf '%s\n' "$listing" | awk -v script="$ORM_ACCOUNT_REMOVE_HOOK" -v expected="$ORM_ACCOUNT_REMOVE_HOOK --run" '
        function finish_block() {
            if (target_seen) {
                appearances++
                if (category == "Whostmgr" && event == "Accounts::Remove" && stage == "post" && exectype == "script" \
                    && escalate == "0" && hook == expected && stage_count == 1 && type_count == 1 \
                    && escalate_count == 1 && hook_count == 1 && check_count == 0 \
                    && blocking_count <= 1 && (blocking_count == 0 || blocking == "0")) matches++
            }
            hook=""; stage=""; exectype=""; escalate=""; blocking=""; target_seen=0
            stage_count=0; type_count=0; escalate_count=0; hook_count=0; check_count=0; blocking_count=0
        }
        /^[[:space:]]*--[[:space:]]*$/ { finish_block(); next }
        /^[^[:space:]].*:[[:space:]]*$/ {
            finish_block(); category=$1; sub(/:$/, "", category); event=""; next
        }
        /^[[:space:]]+[[:alnum:]_:]+:[[:space:]]*$/ {
            candidate=$1; sub(/:$/, "", candidate)
            if (index(candidate, "::") > 0) { finish_block(); event=candidate; next }
        }
        /^[[:space:]]+stage:[[:space:]]*/ { value=$0; sub(/^[[:space:]]+stage:[[:space:]]*/, "", value); stage=value; stage_count++; next }
        /^[[:space:]]+exectype:[[:space:]]*/ { value=$0; sub(/^[[:space:]]+exectype:[[:space:]]*/, "", value); exectype=value; type_count++; next }
        /^[[:space:]]+escalateprivs:[[:space:]]*/ { value=$0; sub(/^[[:space:]]+escalateprivs:[[:space:]]*/, "", value); escalate=value; escalate_count++; next }
        /^[[:space:]]+blocking:[[:space:]]*/ { value=$0; sub(/^[[:space:]]+blocking:[[:space:]]*/, "", value); blocking=value; blocking_count++; next }
        /^[[:space:]]+check:[[:space:]]*/ { check_count++; next }
        /^[[:space:]]+hook:[[:space:]]*/ {
            value=$0; sub(/^[[:space:]]+hook:[[:space:]]*/, "", value)
            hook=value; hook_count++
            if (value == script || (index(value, script) == 1 && substr(value, length(script) + 1, 1) ~ /[[:space:]]/)) target_seen=1
            next
        }
        END {
            finish_block()
            if (appearances == 0) exit 1
            if (appearances == 1 && matches == 1) exit 0
            exit 2
        }
    '
}

ORM_ACCOUNT_REMOVE_HOOK_ADDED=0
orm_ensure_account_remove_hook() {
    local state=0 add_status=0
    [[ -x "$ORM_ACCOUNT_REMOVE_HOOK" ]] || {
        printf 'ORM installer: the account-removal hook executable is missing or not executable.\n' >&2
        return 1
    }
    orm_account_remove_hook_state || state=$?
    case "$state" in
        0) return 0 ;;
        1) ;;
        *) printf 'ORM installer: the account-removal hook registry is unavailable or ambiguous.\n' >&2; return 1 ;;
    esac
    "$ORM_MANAGE_HOOKS" add script "$ORM_ACCOUNT_REMOVE_HOOK" --manual \
        --category Whostmgr --event 'Accounts::Remove' --stage post --action=--run \
        >/dev/null || add_status=$?
    state=0
    orm_account_remove_hook_state || state=$?
    if [[ "$state" -eq 0 ]]; then
        ORM_ACCOUNT_REMOVE_HOOK_ADDED=1
        [[ "$add_status" -eq 0 ]] || return 1
        return 0
    fi
    return 1
}

orm_remove_account_remove_hook() {
    local state=0
    orm_account_remove_hook_state || state=$?
    case "$state" in
        1) return 0 ;;
        0) ;;
        *) printf 'ORM uninstaller: the account-removal hook registry is unavailable or ambiguous.\n' >&2; return 1 ;;
    esac
    "$ORM_MANAGE_HOOKS" delete script "$ORM_ACCOUNT_REMOVE_HOOK" --manual \
        --category Whostmgr --event 'Accounts::Remove' --stage post --action=--run \
        >/dev/null || true
    local remaining=0
    orm_account_remove_hook_state || remaining=$?
    if [[ "$remaining" -eq 1 ]]; then
        ORM_ACCOUNT_REMOVE_HOOK_REMOVED=1
        return 0
    fi
    return 1
}

ORM_ACCOUNT_REMOVE_HOOK_REMOVED=0

orm_refresh_cpanel_icon_sprite_cache_key() {
    local icon_root="$ORM_CPANEL_ROOT/base/frontend/$ORM_CPanel_THEME/assets/application_icons"
    local sprite="$icon_root/sprites/icon_spritemap.svg"
    local stylesheet="$icon_root/sprites/icon_spritemap.css"
    local digest current temporary sprite_mode stylesheet_mode sprite_generator icon icon_mode

    [[ -f "$sprite" && ! -L "$sprite" && -f "$stylesheet" && ! -L "$stylesheet" ]] || return 0
    orm_safe_root_owned_parent_chain "$sprite" && orm_safe_root_owned_parent_chain "$stylesheet" || {
        printf 'ORM installer: could not safely refresh the cPanel icon sprite cache key.\n' >&2
        return 0
    }
    sprite_mode="$(stat -c '%a' -- "$sprite" 2>/dev/null || true)"
    stylesheet_mode="$(stat -c '%a' -- "$stylesheet" 2>/dev/null || true)"
    [[ "$(stat -c '%u' -- "$sprite" 2>/dev/null || true)" == 0 \
        && "$(stat -c '%u' -- "$stylesheet" 2>/dev/null || true)" == 0 \
        && "$sprite_mode" =~ ^[0-7]{3,4}$ && "$stylesheet_mode" =~ ^[0-7]{3,4}$ ]] || {
        printf 'ORM installer: cPanel icon sprite files are not root-owned; leaving the cache key unchanged.\n' >&2
        return 0
    }
    (( (8#$sprite_mode & 0022) == 0 && (8#$stylesheet_mode & 0022) == 0 )) || {
        printf 'ORM installer: cPanel icon sprite files are writable by another user; leaving the cache key unchanged.\n' >&2
        return 0
    }

    # Jupiter needs the icon sources in application_icons. install_plugin
    # registers the entries but does not place their source files there.
    sprite_generator="$ORM_CPANEL_ROOT/bin/sprite_generator"
    if [[ -x "$sprite_generator" ]]; then
        for icon in \
            "$icon_root/orm-cpanel-group-v4.svg" \
            "$icon_root/orm-cpanel-feature-v4.svg" \
            "$icon_root/orm-cpanel-feature-v4.png"; do
            [[ -f "$icon" && ! -L "$icon" && "$(stat -c '%u' -- "$icon" 2>/dev/null || true)" == 0 ]] || {
                printf 'ORM installer: cPanel icon sources are not safely installed; leaving the sprite unchanged.\n' >&2
                return 0
            }
            icon_mode="$(stat -c '%a' -- "$icon" 2>/dev/null || true)"
            [[ "$icon_mode" =~ ^[0-7]{3,4}$ ]] && (( (8#$icon_mode & 0022) == 0 )) || {
                printf 'ORM installer: cPanel icon sources have unsafe permissions; leaving the sprite unchanged.\n' >&2
                return 0
            }
        done
        orm_safe_root_owned_parent_chain "$sprite_generator" || {
            printf 'ORM installer: cPanel sprite generator path is unsafe; leaving the cache key unchanged.\n' >&2
            return 0
        }
        [[ -f "$sprite_generator" && ! -L "$sprite_generator" \
            && "$(stat -c '%u' -- "$sprite_generator" 2>/dev/null || true)" == 0 ]] || {
            printf 'ORM installer: cPanel sprite generator is not a root-owned regular file; leaving the cache key unchanged.\n' >&2
            return 0
        }
        icon_mode="$(stat -c '%a' -- "$sprite_generator" 2>/dev/null || true)"
        [[ "$icon_mode" =~ ^[0-7]{3,4}$ ]] && (( (8#$icon_mode & 0022) == 0 )) || {
            printf 'ORM installer: cPanel sprite generator has unsafe permissions; leaving the cache key unchanged.\n' >&2
            return 0
        }
        if ! "$sprite_generator" --theme "$ORM_CPanel_THEME" \
            --source-directory "$icon_root" --target-directory "$icon_root" >/dev/null 2>&1; then
            printf 'ORM installer: cPanel sprite generation failed; leaving the cache key unchanged.\n' >&2
            return 0
        fi
        [[ -f "$sprite" && ! -L "$sprite" && -f "$stylesheet" && ! -L "$stylesheet" ]] || return 0
        orm_safe_root_owned_parent_chain "$sprite" && orm_safe_root_owned_parent_chain "$stylesheet" || return 0
        sprite_mode="$(stat -c '%a' -- "$sprite" 2>/dev/null || true)"
        stylesheet_mode="$(stat -c '%a' -- "$stylesheet" 2>/dev/null || true)"
        [[ "$(stat -c '%u' -- "$sprite" 2>/dev/null || true)" == 0 \
            && "$(stat -c '%u' -- "$stylesheet" 2>/dev/null || true)" == 0 \
            && "$sprite_mode" =~ ^[0-7]{3,4}$ && "$stylesheet_mode" =~ ^[0-7]{3,4}$ ]] || return 0
        (( (8#$sprite_mode & 0022) == 0 && (8#$stylesheet_mode & 0022) == 0 )) || return 0
    fi
    digest="$(sha256sum -- "$sprite" 2>/dev/null | awk '{print $1}')"
    [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || {
        printf 'ORM installer: could not hash the cPanel icon sprite; leaving the cache key unchanged.\n' >&2
        return 0
    }
    current="$(grep -oE 'icon_spritemap\.svg\?[0-9a-f]+_[0-9]+(\.[0-9]+)*' "$stylesheet" | head -n 1 || true)"
    [[ -n "$current" ]] || {
        printf 'ORM installer: cPanel icon stylesheet has an unknown sprite URL; leaving it unchanged.\n' >&2
        return 0
    }
    [[ "$current" != "icon_spritemap.svg?${digest}_"* ]] || return 0

    temporary="$(mktemp "$(dirname -- "$stylesheet")/.icon-spritemap.css.XXXXXXXX")" || {
        printf 'ORM installer: could not prepare the cPanel icon stylesheet cache refresh.\n' >&2
        return 0
    }
    if ! ORM_ICON_SPRITE_CACHE_KEY="$digest" perl -0pe \
        's{(icon_spritemap\.svg\?)[0-9a-f]+(_[0-9]+(?:\.[0-9]+)*)}{$1$ENV{ORM_ICON_SPRITE_CACHE_KEY}$2}g' \
        -- "$stylesheet" >"$temporary" \
        || ! chmod --reference="$stylesheet" -- "$temporary" \
        || ! chown --reference="$stylesheet" -- "$temporary" \
        || ! mv -f -- "$temporary" "$stylesheet"; then
        rm -f -- "$temporary"
        printf 'ORM installer: failed to refresh the cPanel icon sprite cache key.\n' >&2
        return 0
    fi
}

orm_lifecycle_lock_identity_is_safe() {
    local identity="${1:-}" descriptor="${2:-}" mode
    [[ "$identity" =~ ^0:0:600:1:[0-9]+:[0-9]+:[0-9a-fA-F]+$ && "$descriptor" == "$identity" ]] || return 1
    mode="${identity##*:}"
    (( (16#$mode & 0170000) == 0100000 ))
}

orm_acquire_lifecycle_lock() {
    local script_path="${1:-}" status lock_fd lock_identity fd_identity
    shift || true
    command -v flock >/dev/null 2>&1 || orm_die 'flock is required to serialize ORM package operations.'
    [[ ! -L "$ORM_LIFECYCLE_LOCK" && ! -d "$ORM_LIFECYCLE_LOCK" ]] \
        || orm_die 'the ORM lifecycle lock path is unsafe.'
    install -d -o root -g root -m 0755 "$(dirname -- "$ORM_LIFECYCLE_LOCK")"
    if [[ "${ORM_LIFECYCLE_LOCK_HELD:-0}" == 1 ]]; then
        lock_fd="${ORM_LIFECYCLE_LOCK_FD:-}"
        [[ "$lock_fd" =~ ^[0-9]+$ && -f "$ORM_LIFECYCLE_LOCK" && ! -L "$ORM_LIFECYCLE_LOCK" ]] \
            || orm_die 'the ORM lifecycle lock file is unsafe.'
        lock_identity="$(stat -Lc '%u:%g:%a:%h:%d:%i:%f' -- "$ORM_LIFECYCLE_LOCK")" \
            || orm_die 'could not inspect the ORM lifecycle lock file.'
        fd_identity="$(stat -Lc '%u:%g:%a:%h:%d:%i:%f' -- "/proc/$$/fd/$lock_fd" 2>/dev/null)" \
            || orm_die 'the inherited ORM lifecycle lock descriptor is unavailable.'
        orm_lifecycle_lock_identity_is_safe "$lock_identity" "$fd_identity" || orm_die 'the inherited ORM lifecycle lock descriptor does not match the protected lock file.'
        flock -n "$lock_fd" \
            || orm_die 'the inherited ORM lifecycle lock descriptor is not exclusively held.'
        return 0
    fi
    [[ -n "$script_path" && -f "$script_path" ]] || orm_die 'could not identify the lifecycle script to lock.'
    umask 077
    exec {lock_fd}<>"$ORM_LIFECYCLE_LOCK" || orm_die 'could not open the ORM lifecycle lock file.'
    lock_identity="$(stat -Lc '%u:%g:%a:%h:%d:%i:%f' -- "$ORM_LIFECYCLE_LOCK")" \
        || orm_die 'could not inspect the ORM lifecycle lock file.'
    fd_identity="$(stat -Lc '%u:%g:%a:%h:%d:%i:%f' -- "/proc/$$/fd/$lock_fd" 2>/dev/null)" \
        || orm_die 'could not inspect the opened ORM lifecycle lock descriptor.'
        orm_lifecycle_lock_identity_is_safe "$lock_identity" "$fd_identity" || orm_die 'the ORM lifecycle lock file has unsafe metadata.'
    if flock -n -E 75 "$lock_fd"; then
        status=0
    else
        status=$?
    fi
    [[ "$status" -ne 75 ]] || orm_die 'another ORM install, upgrade, update, or uninstall is already running.'
    [[ "$status" -eq 0 ]] || orm_die 'could not acquire the ORM lifecycle lock.'
    ORM_LIFECYCLE_LOCK_HELD=1
    ORM_LIFECYCLE_LOCK_FD="$lock_fd"
    export ORM_LIFECYCLE_LOCK_HELD
    export ORM_LIFECYCLE_LOCK_FD
    exec "$BASH" "$script_path" "$@"
}

# The signed updater retains transaction.* before it mutates managed files.
# Called under the lifecycle lock by other packaging operations; recovery must
# remain able to inspect and explicitly handle the retained transaction.
orm_no_retained_update_transaction() {
    local test_root="${1:-}"
    "$ORM_PERL" -MFcntl=:mode -e '
        use strict; use warnings;
        my $root=shift // q{};
        if ($root ne q{}) {
            exit 1 if $root !~ m{\A/} || $root =~ m{//|(?:\A|/)\.\.?(/|\z)};
            my @r=lstat($root);
            exit 1 if !@r || !S_ISDIR($r[2]) || $r[4]!=0 || ($r[2]&07777)!=0700;
            $root =~ s{/\z}{};
        }
        my $dir="$root/var/cpanel/orm/updates"; my $current=q{}; my $parent_mode=0755;
        for my $part (split m{/},$dir) {
            next if $part eq q{}; $current.="/$part";
            my @s=lstat($current);
            if (!@s && $!{ENOENT}) { exit(($parent_mode&0022) ? 1 : 0) }
            exit 1 if !@s || !S_ISDIR($s[2]) || $s[4]!=0
                || (($s[2]&0022) && !($s[2]&01000));
            $parent_mode=$s[2];
        }
        exit 1 if ($parent_mode&07777)!=0700;
        opendir(my $dh,$dir) or exit 1;
        my @entries=readdir($dh); closedir($dh) or exit 1;
        exit((grep { /\A(?:transaction\.|legacy-upgrade\.)/ } @entries) ? 1 : 0);
    ' "$test_root"
}

# A retained uninstall journal blocks every package lifecycle path until its
# timer-only recovery or administrator review has resolved it.
orm_no_unresolved_uninstall_timer_journal() {
    local root="$ORM_UPDATE_STATE_ROOT" entry
    orm_safe_target_parent_chain "$root/uninstall-timer-journal" || return 1
    [[ ! -L "$root" ]] || return 1
    [[ ! -e "$root" ]] && return 0
    [[ -d "$root" && "$(stat -c '%u:%g:%a' -- "$root" 2>/dev/null)" == 0:0:700 ]] || return 1
    orm_safe_root_owned_parent_chain "$root" || return 1
    for entry in "$root"/uninstall-timer-journal* "$root"/uninstall-transaction*; do
        [[ ! -e "$entry" && ! -L "$entry" ]] || return 1
    done
}

orm_uninstall_timer_journal_file() {
    printf '%s/uninstall-timer-journal\n' "$ORM_UPDATE_STATE_ROOT"
}

orm_uninstall_timer_journal_safe() {
    local path="$(orm_uninstall_timer_journal_file)"
    [[ -f "$path" && ! -L "$path" && "$(stat -c '%u:%g:%a:%h' -- "$path" 2>/dev/null)" == 0:0:600:1 ]] \
        && [[ -d "$ORM_UPDATE_STATE_ROOT" && ! -L "$ORM_UPDATE_STATE_ROOT" \
        && "$(stat -c '%u:%g:%a' -- "$ORM_UPDATE_STATE_ROOT" 2>/dev/null)" == 0:0:700 ]] \
        && orm_safe_root_owned_parent_chain "$path"
}

orm_uninstall_timer_journal_read() {
    local path="$(orm_uninstall_timer_journal_file)" line
    local -a lines=()
    orm_uninstall_timer_journal_safe || return 1
    mapfile -t lines <"$path" || return 1
    [[ "${#lines[@]}" == 6 && "${lines[0]}" == orm-uninstall-timer-v1 ]] || return 1
    [[ "${lines[1]}" == phase\|* && "${lines[2]}" == enabled\|* \
        && "${lines[3]}" == active\|* && "${lines[4]}" == manifest_sha256\|* \
        && "${lines[5]}" == timer_sha256\|* ]] || return 1
    ORM_UNINSTALL_JOURNAL_PHASE="${lines[1]#phase|}"
    ORM_UNINSTALL_JOURNAL_ENABLED="${lines[2]#enabled|}"
    ORM_UNINSTALL_JOURNAL_ACTIVE="${lines[3]#active|}"
    ORM_UNINSTALL_JOURNAL_MANIFEST_SHA256="${lines[4]#manifest_sha256|}"
    ORM_UNINSTALL_JOURNAL_TIMER_SHA256="${lines[5]#timer_sha256|}"
    case "$ORM_UNINSTALL_JOURNAL_PHASE" in prepared|timer-stopping|timer-stopped|package-mutation-intent) ;; *) return 1 ;; esac
    case "$ORM_UNINSTALL_JOURNAL_ENABLED" in enabled|enabled-runtime|disabled) ;; *) return 1 ;; esac
    case "$ORM_UNINSTALL_JOURNAL_ACTIVE" in active|inactive) ;; *) return 1 ;; esac
    [[ "$ORM_UNINSTALL_JOURNAL_MANIFEST_SHA256" =~ ^[a-f0-9]{64}$ \
        && "$ORM_UNINSTALL_JOURNAL_TIMER_SHA256" =~ ^[a-f0-9]{64}$ ]] || return 1
    cmp -s -- "$path" <(printf 'orm-uninstall-timer-v1\nphase|%s\nenabled|%s\nactive|%s\nmanifest_sha256|%s\ntimer_sha256|%s\n' \
        "$ORM_UNINSTALL_JOURNAL_PHASE" "$ORM_UNINSTALL_JOURNAL_ENABLED" \
        "$ORM_UNINSTALL_JOURNAL_ACTIVE" "$ORM_UNINSTALL_JOURNAL_MANIFEST_SHA256" \
        "$ORM_UNINSTALL_JOURNAL_TIMER_SHA256")
}

orm_uninstall_timer_journal_write() {
    local phase="$1" enabled="$2" active="$3" manifest_digest="$4" timer_digest="$5"
    local root="$ORM_UPDATE_STATE_ROOT" path temp
    path="$(orm_uninstall_timer_journal_file)"
    case "$phase" in prepared|timer-stopping|timer-stopped|package-mutation-intent) ;; *) return 1 ;; esac
    case "$enabled" in enabled|enabled-runtime|disabled) ;; *) return 1 ;; esac
    case "$active" in active|inactive) ;; *) return 1 ;; esac
    [[ "$manifest_digest" =~ ^[a-f0-9]{64}$ && "$timer_digest" =~ ^[a-f0-9]{64}$ ]] || return 1
    orm_prepare_maintenance_admission "$root" || return 1
    [[ ! -e "$path" && ! -L "$path" ]] || orm_uninstall_timer_journal_safe || return 1
    temp="$(mktemp "$root/uninstall-timer-journal.XXXXXXXX")" || return 1
    chmod 0600 -- "$temp" || return 1
    printf 'orm-uninstall-timer-v1\nphase|%s\nenabled|%s\nactive|%s\nmanifest_sha256|%s\ntimer_sha256|%s\n' \
        "$phase" "$enabled" "$active" "$manifest_digest" "$timer_digest" >"$temp" || return 1
    sync -f "$temp" || return 1
    mv -T -- "$temp" "$path" || return 1
    sync -f "$root" || return 1
    orm_uninstall_timer_journal_read
}

orm_uninstall_timer_journal_clear() {
    local path="$(orm_uninstall_timer_journal_file)"
    orm_uninstall_timer_journal_read || return 1
    rm -f -- "$path" || return 1
    sync -f "$ORM_UPDATE_STATE_ROOT" || return 1
}

# The v2 uninstall workspace is durable and independent of /tmp. A directory
# left during snapshotting is intentionally an unresolved lifecycle barrier.
orm_uninstall_transaction_path() {
    printf '%s/uninstall-transaction\n' "$ORM_UPDATE_STATE_ROOT"
}

orm_uninstall_transaction_mountpoint_prerequisite() {
    local status=0
    command -v mountpoint >/dev/null 2>&1 || return 1
    mountpoint -q -- /proc || return 1
    mountpoint -q -- /proc/self/fd || status=$?
    [[ "$status" == 32 ]]
}

# Persist logical source names, never an extraction directory. Recovery may
# re-extract the same trusted release elsewhere after a reboot, while target
# paths, modes, and snapshotted bytes remain bound to this transaction.
orm_uninstall_transaction_map() {
    local key source target mode
    while IFS='|' read -r key source target mode; do
        [[ "$source" == "$ORM_REPO_ROOT/"* ]] || return 1
        source="${source#"$ORM_REPO_ROOT/"}"
        [[ -n "$source" && "$source" != /* && "$source" != *'|'* ]] || return 1
        case "/$source/" in *"/../"*|*"/./"*) return 1 ;; esac
        printf '%s|%s|%s|%s\n' "$key" "$source" "$target" "$mode" || return 1
    done < <(orm_package_file_map)
}

orm_uninstall_transaction_entry_safe() {
    local entry="$1" kind="$2" expected_mode="$3" metadata
    [[ ! -L "$entry" ]] || return 1
    if [[ "$kind" == directory ]]; then [[ -d "$entry" ]]; else [[ -f "$entry" ]]; fi || return 1
    metadata="$(stat -c '%u:%g:%a:%h' -- "$entry" 2>/dev/null)" || return 1
    if [[ "$kind" == directory ]]; then
        [[ "$metadata" == "0:0:$expected_mode:2" || "$metadata" == "0:0:$expected_mode:3" ]] || return 1
    else
        [[ "$metadata" == "0:0:$expected_mode:1" ]] || return 1
    fi
}

orm_uninstall_transaction_read() {
    local workspace="$(orm_uninstall_transaction_path)" line
    local -a lines=()
    [[ -d "$workspace" && ! -L "$workspace" \
        && "$(stat -c '%u:%g:%a' -- "$workspace" 2>/dev/null)" == 0:0:700 ]] || return 1
    orm_safe_root_owned_parent_chain "$workspace/journal" || return 1
    orm_uninstall_transaction_entry_safe "$workspace/journal" file 600 || return 1
    mapfile -t lines <"$workspace/journal" || return 1
    [[ "${#lines[@]}" == 6 && "${lines[0]}" == orm-uninstall-transaction-v1 \
        && "${lines[1]}" == phase\|* && "${lines[2]}" == map_sha256\|* \
        && "${lines[3]}" == inventory_sha256\|* \
        && "${lines[4]}" == baseline_sha256\|* \
        && "${lines[5]}" == archive_sha256\|* ]] || return 1
    ORM_UNINSTALL_TX_PHASE="${lines[1]#phase|}"
    ORM_UNINSTALL_TX_MAP_SHA256="${lines[2]#map_sha256|}"
    ORM_UNINSTALL_TX_INVENTORY_SHA256="${lines[3]#inventory_sha256|}"
    ORM_UNINSTALL_TX_BASELINE_SHA256="${lines[4]#baseline_sha256|}"
    ORM_UNINSTALL_TX_ARCHIVE_SHA256="${lines[5]#archive_sha256|}"
    case "$ORM_UNINSTALL_TX_PHASE" in
        prepared|quiescing|mutation-intent|removal-verified|restore-intent|restored-verified) ;;
        *) return 1 ;;
    esac
    local digest
    for digest in "$ORM_UNINSTALL_TX_MAP_SHA256" "$ORM_UNINSTALL_TX_INVENTORY_SHA256" \
        "$ORM_UNINSTALL_TX_BASELINE_SHA256" "$ORM_UNINSTALL_TX_ARCHIVE_SHA256"; do
        [[ "$digest" =~ ^[a-f0-9]{64}$ ]] || return 1
    done
    cmp -s -- "$workspace/journal" <(printf 'orm-uninstall-transaction-v1\nphase|%s\nmap_sha256|%s\ninventory_sha256|%s\nbaseline_sha256|%s\narchive_sha256|%s\n' \
        "$ORM_UNINSTALL_TX_PHASE" "$ORM_UNINSTALL_TX_MAP_SHA256" "$ORM_UNINSTALL_TX_INVENTORY_SHA256" \
        "$ORM_UNINSTALL_TX_BASELINE_SHA256" "$ORM_UNINSTALL_TX_ARCHIVE_SHA256") || return 1
    local item expected
    for item in map inventory baseline cpanel-archive.tar.gz; do
        orm_uninstall_transaction_entry_safe "$workspace/$item" file 600 || return 1
    done
    [[ "$(sha256sum "$workspace/map" | awk '{print $1}')" == "$ORM_UNINSTALL_TX_MAP_SHA256" \
        && "$(sha256sum "$workspace/inventory" | awk '{print $1}')" == "$ORM_UNINSTALL_TX_INVENTORY_SHA256" \
        && "$(sha256sum "$workspace/baseline" | awk '{print $1}')" == "$ORM_UNINSTALL_TX_BASELINE_SHA256" \
        && "$(sha256sum "$workspace/cpanel-archive.tar.gz" | awk '{print $1}')" == "$ORM_UNINSTALL_TX_ARCHIVE_SHA256" ]] || return 1
    cmp -s -- "$workspace/map" <(orm_uninstall_transaction_map)
}

orm_uninstall_transaction_write_phase() {
    local phase="$1" workspace="$(orm_uninstall_transaction_path)" temporary
    case "$phase" in prepared|quiescing|mutation-intent|removal-verified|restore-intent|restored-verified) ;; *) return 1 ;; esac
    if [[ "$phase" != prepared ]]; then orm_uninstall_transaction_read || return 1; fi
    temporary="$(mktemp "$workspace/.journal-next.XXXXXXXX")" || return 1
    chmod 0600 -- "$temporary" || return 1
    printf 'orm-uninstall-transaction-v1\nphase|%s\nmap_sha256|%s\ninventory_sha256|%s\nbaseline_sha256|%s\narchive_sha256|%s\n' \
        "$phase" "$ORM_UNINSTALL_TX_MAP_SHA256" "$ORM_UNINSTALL_TX_INVENTORY_SHA256" \
        "$ORM_UNINSTALL_TX_BASELINE_SHA256" "$ORM_UNINSTALL_TX_ARCHIVE_SHA256" >"$temporary" || return 1
    sync -f "$temporary" || return 1
    mv -T -- "$temporary" "$workspace/journal" || return 1
    sync -f "$workspace" || return 1
    orm_uninstall_transaction_read
}

orm_uninstall_transaction_jupiter_record_known() {
    local path="$1" kind="$2"
    "$ORM_PERL" - "$path" "$kind" <<'PERL'
use strict; use warnings;
my ($path, $kind) = @ARGV;
my $label = q($LANG{'Open Redis Manager'});
my %expected = $kind eq 'open_redis_manager' ? (
    description => $label, feature => 'open_redis_manager',
    file => 'open_redis_manager', group => 'orm_cache_control',
    height => '48', imgtype => 'icon', itemdesc => $label,
    itemorder => '1', subtype => 'img', type => 'image',
    url => 'orm/index.live.php', width => '48',
) : $kind eq 'group_orm_cache_control' ? (
    description => $label, file => 'group_orm_cache_control',
    group => 'orm_cache_control', groupdesc => $label,
    grouporder => '75', height => '32', imgtype => 'icon',
    subtype => 'img', type => 'image', width => '32',
) : exit 1;
open my $in, '<:raw', $path or exit 1;
local $/;
my $content = <$in>;
close $in or exit 1;
defined($content) && length($content) <= 16384 or exit 1;
$content =~ s/^\s+|\s+$//g;
my %actual;
for my $field (split /,/, $content, -1) {
    my @parts = split /=>/, $field, -1;
    @parts == 2 or exit 1;
    for (@parts) { s/^\s+|\s+$//g }
    my ($key, $value) = @parts;
    length($key) && length($value) && !exists($actual{$key}) or exit 1;
    $actual{$key} = $value;
}
keys(%actual) == keys(%expected) or exit 1;
for my $key (keys %expected) {
    exists($actual{$key}) && $actual{$key} eq $expected{$key} or exit 1;
}
PERL
}

# Called only after all package and registration preflight checks, under the
# lifecycle lock, before the first timer or hook mutation.
orm_uninstall_transaction_begin() {
    local archive="$1" baseline="$2" workspace="$(orm_uninstall_transaction_path)"
    local key source target mode digest present saved
    [[ "${ORM_LIFECYCLE_LOCK_HELD:-0}" == 1 ]] || return 1
    orm_uninstall_transaction_mountpoint_prerequisite || return 1
    orm_prepare_maintenance_admission "$ORM_UPDATE_STATE_ROOT" || return 1
    [[ ! -e "$workspace" && ! -L "$workspace" ]] || return 1
    install -d -o root -g root -m 0700 -- "$workspace" || return 1
    sync -f "$ORM_UPDATE_STATE_ROOT" || return 1
    install -d -o root -g root -m 0700 -- "$workspace/files" || return 1
    orm_uninstall_transaction_map >"$workspace/map" || return 1
    printf '%s\n' "$baseline" >"$workspace/baseline" || return 1
    cp -- "$archive" "$workspace/cpanel-archive.tar.gz" || return 1
    : >"$workspace/inventory"
    for saved in map baseline cpanel-archive.tar.gz inventory; do
        chown root:root -- "$workspace/$saved" && chmod 0600 -- "$workspace/$saved" || return 1
    done
    while IFS='|' read -r key source target mode; do
        [[ "$key" =~ ^[a-z_]+$ && "$mode" =~ ^[0-7]{3,4}$ ]] || return 1
        present=0 digest=absent
        if [[ -e "$target" || -L "$target" ]]; then
            [[ -f "$target" && ! -L "$target" \
                && "$(stat -c '%u:%g:%a:%h' -- "$target" 2>/dev/null)" == "0:0:$mode:1" ]] || return 1
            orm_safe_root_owned_parent_chain "$target" || return 1
            digest="$(sha256sum -- "$target" | awk '{print $1}')" || return 1
            [[ "$digest" =~ ^[a-f0-9]{64}$ ]] || return 1
            cp -- "$target" "$workspace/files/$key" || return 1
            chown root:root -- "$workspace/files/$key" && chmod 0600 -- "$workspace/files/$key" || return 1
            [[ "$(sha256sum -- "$workspace/files/$key" | awk '{print $1}')" == "$digest" ]] || return 1
            sync -f "$workspace/files/$key" || return 1
            present=1
        fi
        printf '%s|%s|%s\n' "$key" "$present" "$digest" >>"$workspace/inventory" || return 1
    done <"$workspace/map"
    if [[ -e "$ORM_INSTALL_MANIFEST" || -L "$ORM_INSTALL_MANIFEST" ]]; then
        [[ -f "$ORM_INSTALL_MANIFEST" && ! -L "$ORM_INSTALL_MANIFEST" \
            && "$(stat -c '%u:%g:%a:%h' -- "$ORM_INSTALL_MANIFEST" 2>/dev/null)" == 0:0:600:1 ]] || return 1
        cp -- "$ORM_INSTALL_MANIFEST" "$workspace/files/install_manifest" || return 1
        chown root:root -- "$workspace/files/install_manifest" && chmod 0600 -- "$workspace/files/install_manifest" || return 1
        digest="$(sha256sum "$ORM_INSTALL_MANIFEST" | awk '{print $1}')" || return 1
        printf 'install_manifest|1|%s\n' "$digest" >>"$workspace/inventory" || return 1
        sync -f "$workspace/files/install_manifest" || return 1
    else
        printf 'install_manifest|0|absent\n' >>"$workspace/inventory" || return 1
    fi
    local dynamicui_root="$ORM_CPANEL_ROOT/base/frontend/$ORM_CPanel_THEME/dynamicui" external_key external_target
    local dynamicui_present=0
    for external_key in dynamicui_open_redis_manager dynamicui_group_orm_cache_control; do
        external_target="$dynamicui_root/$external_key.conf"
        present=0 digest=absent
        if [[ -e "$external_target" || -L "$external_target" ]]; then
            [[ -f "$external_target" && ! -L "$external_target" \
                && "$(stat -c '%u:%g:%a:%h' -- "$external_target" 2>/dev/null)" == 0:0:644:1 \
                && "$(stat -c '%s' -- "$external_target" 2>/dev/null)" -le 16384 ]] || return 1
            orm_safe_root_owned_parent_chain "$external_target" || return 1
            orm_uninstall_transaction_jupiter_record_known "$external_target" \
                "${external_key#dynamicui_}" || return 1
            cp -- "$external_target" "$workspace/files/$external_key" || return 1
            chown root:root -- "$workspace/files/$external_key" \
                && chmod 0600 -- "$workspace/files/$external_key" || return 1
            digest="$(sha256sum "$external_target" | awk '{print $1}')" || return 1
            [[ "$digest" =~ ^[a-f0-9]{64}$ \
                && "$(sha256sum "$workspace/files/$external_key" | awk '{print $1}')" == "$digest" ]] || return 1
            sync -f "$workspace/files/$external_key" || return 1
            present=1
            dynamicui_present=$((dynamicui_present + 1))
        fi
        printf '%s|%s|%s\n' "$external_key" "$present" "$digest" >>"$workspace/inventory" || return 1
    done
    [[ "$dynamicui_present" -eq 0 || "$dynamicui_present" -eq 2 ]] || return 1
    for saved in map baseline cpanel-archive.tar.gz inventory; do sync -f "$workspace/$saved" || return 1; done
    sync -f "$workspace/files" && sync -f "$workspace" || return 1
    ORM_UNINSTALL_TX_MAP_SHA256="$(sha256sum "$workspace/map" | awk '{print $1}')"
    ORM_UNINSTALL_TX_INVENTORY_SHA256="$(sha256sum "$workspace/inventory" | awk '{print $1}')"
    ORM_UNINSTALL_TX_BASELINE_SHA256="$(sha256sum "$workspace/baseline" | awk '{print $1}')"
    ORM_UNINSTALL_TX_ARCHIVE_SHA256="$(sha256sum "$workspace/cpanel-archive.tar.gz" | awk '{print $1}')"
    orm_uninstall_transaction_write_phase prepared
}

orm_uninstall_transaction_validate_snapshot() {
    local workspace="$(orm_uninstall_transaction_path)" key source target mode
    local recorded_key present digest extra actual files_expected='' files_actual
    orm_uninstall_transaction_read || return 1
    [[ -d "$workspace/files" && ! -L "$workspace/files" \
        && "$(stat -c '%u:%g:%a' -- "$workspace/files" 2>/dev/null)" == 0:0:700 ]] || return 1
    exec {inventory_fd}<"$workspace/inventory" || return 1
    while IFS='|' read -r key source target mode; do
        IFS='|' read -r recorded_key present digest extra <&"$inventory_fd" || { exec {inventory_fd}<&-; return 1; }
        [[ "$recorded_key" == "$key" && -z "${extra:-}" ]] || { exec {inventory_fd}<&-; return 1; }
        if [[ "$present" == 1 ]]; then
            [[ "$digest" =~ ^[a-f0-9]{64}$ ]] || { exec {inventory_fd}<&-; return 1; }
            orm_uninstall_transaction_entry_safe "$workspace/files/$key" file 600 \
                || { exec {inventory_fd}<&-; return 1; }
            [[ "$(sha256sum "$workspace/files/$key" | awk '{print $1}')" == "$digest" ]] \
                || { exec {inventory_fd}<&-; return 1; }
            files_expected+="$key"$'\n'
        else
            [[ "$present" == 0 && "$digest" == absent \
                && ! -e "$workspace/files/$key" && ! -L "$workspace/files/$key" ]] \
                || { exec {inventory_fd}<&-; return 1; }
        fi
    done <"$workspace/map"
    IFS='|' read -r recorded_key present digest extra <&"$inventory_fd" || { exec {inventory_fd}<&-; return 1; }
    [[ "$recorded_key" == install_manifest && -z "${extra:-}" ]] || { exec {inventory_fd}<&-; return 1; }
    if [[ "$present" == 1 ]]; then
        [[ "$digest" =~ ^[a-f0-9]{64}$ ]] || { exec {inventory_fd}<&-; return 1; }
        orm_uninstall_transaction_entry_safe "$workspace/files/install_manifest" file 600 \
            || { exec {inventory_fd}<&-; return 1; }
        [[ "$(sha256sum "$workspace/files/install_manifest" | awk '{print $1}')" == "$digest" ]] \
            || { exec {inventory_fd}<&-; return 1; }
        files_expected+="install_manifest"$'\n'
    else
        [[ "$present" == 0 && "$digest" == absent \
            && ! -e "$workspace/files/install_manifest" && ! -L "$workspace/files/install_manifest" ]] \
            || { exec {inventory_fd}<&-; return 1; }
    fi
    local external_key external_count=0
    for external_key in dynamicui_open_redis_manager dynamicui_group_orm_cache_control; do
        IFS='|' read -r recorded_key present digest extra <&"$inventory_fd" || { exec {inventory_fd}<&-; return 1; }
        [[ "$recorded_key" == "$external_key" && -z "${extra:-}" ]] || { exec {inventory_fd}<&-; return 1; }
        if [[ "$present" == 1 ]]; then
            [[ "$digest" =~ ^[a-f0-9]{64}$ ]] || { exec {inventory_fd}<&-; return 1; }
            orm_uninstall_transaction_entry_safe "$workspace/files/$external_key" file 600 \
                || { exec {inventory_fd}<&-; return 1; }
            [[ "$(sha256sum "$workspace/files/$external_key" | awk '{print $1}')" == "$digest" ]] \
                || { exec {inventory_fd}<&-; return 1; }
            orm_uninstall_transaction_jupiter_record_known "$workspace/files/$external_key" \
                "${external_key#dynamicui_}" || { exec {inventory_fd}<&-; return 1; }
            files_expected+="$external_key"$'\n'
            external_count=$((external_count + 1))
        else
            [[ "$present" == 0 && "$digest" == absent \
                && ! -e "$workspace/files/$external_key" && ! -L "$workspace/files/$external_key" ]] \
                || { exec {inventory_fd}<&-; return 1; }
        fi
    done
    [[ "$external_count" -eq 0 || "$external_count" -eq 2 ]] || { exec {inventory_fd}<&-; return 1; }
    if IFS= read -r extra <&"$inventory_fd"; then exec {inventory_fd}<&-; return 1; fi
    exec {inventory_fd}<&-
    files_actual="$(find "$workspace/files" -mindepth 1 -maxdepth 1 -printf '%f\n' | LC_ALL=C sort)" || return 1
    [[ "$files_actual" == "$(printf '%s' "$files_expected" | LC_ALL=C sort)" ]]
}

# Recheck the exact snapshotted target immediately before an unlink. This
# catches changes during timer drain rather than trusting the initial preflight.
orm_uninstall_transaction_target_matches_snapshot() {
    local key="$1" target="$2" mode="$3" allow_absent="${4:-no}" record present digest
    record="$(awk -F'|' -v wanted="$key" '
        $1 == wanted { if (seen++) exit 2; print $2 "|" $3 }
        END { if (seen != 1) exit 1 }
    ' "$(orm_uninstall_transaction_path)/inventory")" || return 1
    IFS='|' read -r present digest <<<"$record"
    ORM_UNINSTALL_TX_TARGET_PRESENT="$present"
    [[ ! -L "$target" ]] || return 1
    orm_safe_root_owned_parent_chain "$target" || return 1
    if [[ "$present" == 0 ]]; then
        [[ "$digest" == absent && ! -e "$target" ]]
        return $?
    fi
    if [[ "$allow_absent" == yes && ! -e "$target" ]]; then
        [[ "$present" == 1 && "$digest" =~ ^[a-f0-9]{64}$ ]] || return 1
        return 0
    fi
    [[ "$present" == 1 && "$digest" =~ ^[a-f0-9]{64}$ \
        && -f "$target" ]] || return 1
    [[ "$(stat -c '%u:%g:%a:%h' -- "$target" 2>/dev/null)" == "0:0:$mode:1" \
        && "$(sha256sum -- "$target" | awk '{print $1}')" == "$digest" ]]
}

orm_uninstall_transaction_read_baseline() {
    local workspace="$(orm_uninstall_transaction_path)" index key value
    local -a lines=() keys=(whm_registered create_hook remove_hook broker_enabled broker_active
        fleet_timer_present fleet_timer_enabled fleet_timer_active provider_timer_present
        provider_timer_enabled provider_timer_active provider_service_present provider_service_active
        podman_timer_present podman_timer_enabled podman_timer_active podman_service_present podman_service_active)
    orm_uninstall_transaction_validate_snapshot || return 1
    mapfile -t lines <"$workspace/baseline" || return 1
    [[ "${#lines[@]}" -eq "${#keys[@]}" ]] || return 1
    declare -gA ORM_UNINSTALL_TX_BASELINE=()
    for ((index=0; index<${#keys[@]}; index+=1)); do
        key="${keys[$index]}"
        [[ "${lines[$index]}" == "$key|"* ]] || return 1
        value="${lines[$index]#*|}"
        [[ -n "$value" && "$value" != *'|'* ]] || return 1
        ORM_UNINSTALL_TX_BASELINE[$key]="$value"
    done
    for key in whm_registered create_hook remove_hook fleet_timer_present provider_timer_present \
        provider_service_present podman_timer_present podman_service_present; do
        [[ "${ORM_UNINSTALL_TX_BASELINE[$key]}" == 0 \
            || "${ORM_UNINSTALL_TX_BASELINE[$key]}" == 1 ]] || return 1
    done
    case "${ORM_UNINSTALL_TX_BASELINE[broker_enabled]}" in enabled|enabled-runtime|disabled) ;; *) return 1 ;; esac
    case "${ORM_UNINSTALL_TX_BASELINE[broker_active]}" in active|inactive) ;; *) return 1 ;; esac
    for key in fleet provider podman; do
        if [[ "${ORM_UNINSTALL_TX_BASELINE[${key}_timer_present]}" == 1 ]]; then
            case "${ORM_UNINSTALL_TX_BASELINE[${key}_timer_enabled]}" in enabled|enabled-runtime|disabled) ;; *) return 1 ;; esac
            case "${ORM_UNINSTALL_TX_BASELINE[${key}_timer_active]}" in active|inactive) ;; *) return 1 ;; esac
        else
            [[ "${ORM_UNINSTALL_TX_BASELINE[${key}_timer_enabled]}" == absent \
                && "${ORM_UNINSTALL_TX_BASELINE[${key}_timer_active]}" == absent ]] || return 1
        fi
    done
    for key in provider podman; do
        case "${ORM_UNINSTALL_TX_BASELINE[${key}_service_active]}" in active|inactive) ;; *) return 1 ;; esac
        if [[ "${ORM_UNINSTALL_TX_BASELINE[${key}_service_present]}" == 0 ]]; then
            [[ "${ORM_UNINSTALL_TX_BASELINE[${key}_service_active]}" == inactive ]] || return 1
        fi
    done
}

orm_uninstall_transaction_store_ready() {
    [[ -f "$ORM_REPO_ROOT/src/Orm/Broker/FleetBackupJobStore.pm" \
        && ! -L "$ORM_REPO_ROOT/src/Orm/Broker/FleetBackupJobStore.pm" ]] || return 1
    "$ORM_PERL" -I "$ORM_REPO_ROOT/src" -MOrm::Broker::FleetBackupJobStore -e '
        my ($ready, $state) = Orm::Broker::FleetBackupJobStore->new()->uninstall_readiness();
        exit(defined($ready) && $ready && ($state eq "ready" || $state eq "absent") ? 0 : 1);
    '
}

orm_uninstall_transaction_absent_unit_safe() {
    local unit="$1" unit_file="$2" listed active enabled
    [[ ! -e "$unit_file" && ! -L "$unit_file" ]] || return 1
    listed="$("$ORM_SYSTEMCTL" list-unit-files --no-legend --no-pager "$unit" 2>/dev/null)" || return 1
    [[ -z "$listed" ]] || return 1
    active="$("$ORM_SYSTEMCTL" is-active "$unit" 2>/dev/null || true)"
    enabled="$("$ORM_SYSTEMCTL" is-enabled "$unit" 2>/dev/null || true)"
    [[ "$active" == inactive || "$active" == not-found ]] || return 1
    [[ "$enabled" == not-found ]]
}

# systemd may resolve a same-name vendor, generated, or runtime unit after the
# package target disappears. Never stop or restart it unless the loaded native
# fragment is the fixed ORM-owned path with no drop-ins or generator source.
orm_uninstall_transaction_unit_origin_safe() {
    local unit="$1" expected="$2" load fragment source dropins active
    load="$("$ORM_SYSTEMCTL" show -p LoadState --value "$unit" 2>/dev/null)" || return 1
    fragment="$("$ORM_SYSTEMCTL" show -p FragmentPath --value "$unit" 2>/dev/null)" || return 1
    source="$("$ORM_SYSTEMCTL" show -p SourcePath --value "$unit" 2>/dev/null)" || return 1
    dropins="$("$ORM_SYSTEMCTL" show -p DropInPaths --value "$unit" 2>/dev/null)" || return 1
    [[ -z "$source" && -z "$dropins" ]] || return 1
    case "$load" in
        loaded) [[ "$fragment" == "$expected" ]] ;;
        not-found)
            [[ -z "$fragment" ]] || return 1
            active="$("$ORM_SYSTEMCTL" is-active "$unit" 2>/dev/null || true)"
            [[ "$active" == inactive || "$active" == not-found ]]
            ;;
        *) return 1 ;;
    esac
}

orm_uninstall_transaction_all_unit_origins_safe() {
    local specification path unit
    for specification in \
        "$ORM_FLEET_BACKUP_STEP_TIMER|orm-fleet-backup-step.timer" \
        "$ORM_FLEET_BACKUP_STEP_SERVICE|orm-fleet-backup-step.service" \
        "$ORM_PROVIDER_EVENTS_TIMER|orm-provider-events.timer" \
        "$ORM_PROVIDER_EVENTS_SERVICE|orm-provider-events.service" \
        "$ORM_PODMAN_METRICS_TIMER|orm-podman-metrics.timer" \
        "$ORM_PODMAN_METRICS_SERVICE|orm-podman-metrics.service" \
        "$ORM_BROKER_UNIT|orm-broker.service"; do
        IFS='|' read -r path unit <<<"$specification"
        orm_uninstall_transaction_unit_origin_safe "$unit" "$path" || return 1
    done
}

orm_uninstall_transaction_removed_state() {
    local key source target mode state specification unit unit_file
    while IFS='|' read -r key source target mode; do
        [[ ! -e "$target" && ! -L "$target" ]] || return 1
    done < <(orm_package_file_map)
    [[ ! -e "$ORM_INSTALL_MANIFEST" && ! -L "$ORM_INSTALL_MANIFEST" ]] || return 1
    local dynamicui="$ORM_CPANEL_ROOT/base/frontend/$ORM_CPanel_THEME/dynamicui"
    [[ ! -e "$dynamicui/dynamicui_open_redis_manager.conf" \
        && ! -L "$dynamicui/dynamicui_open_redis_manager.conf" \
        && ! -e "$dynamicui/dynamicui_group_orm_cache_control.conf" \
        && ! -L "$dynamicui/dynamicui_group_orm_cache_control.conf" ]] || return 1
    orm_registration_state && return 1
    state=$?
    [[ "$state" == 1 ]] || return 1
    orm_account_create_hook_state && return 1
    state=$?
    [[ "$state" == 1 ]] || return 1
    orm_account_remove_hook_state && return 1
    state=$?
    [[ "$state" == 1 ]] || return 1
    orm_uninstall_transaction_store_ready || return 1
    if orm_active_instance_units_exist; then return 1; else
        state=$?
        [[ "$state" == 1 ]] || return 1
    fi
    for specification in \
        "$ORM_FLEET_BACKUP_STEP_TIMER|orm-fleet-backup-step.timer" \
        "$ORM_FLEET_BACKUP_STEP_SERVICE|orm-fleet-backup-step.service" \
        "$ORM_PROVIDER_EVENTS_TIMER|orm-provider-events.timer" \
        "$ORM_PROVIDER_EVENTS_SERVICE|orm-provider-events.service" \
        "$ORM_PODMAN_METRICS_TIMER|orm-podman-metrics.timer" \
        "$ORM_PODMAN_METRICS_SERVICE|orm-podman-metrics.service" \
        "$ORM_BROKER_UNIT|orm-broker.service"; do
        IFS='|' read -r unit_file unit <<<"$specification"
        orm_uninstall_transaction_absent_unit_safe "$unit" "$unit_file" || return 1
    done
}

# Only fixed transaction artifacts may be deleted. In particular, GNU find's
# -xdev skips children of a nested mount, so check the mountpoint itself and
# reject it before any recursive cleanup. The state root is private to root.
orm_uninstall_transaction_removal_tree_safe() {
    local root="$1" entry entries key source target mode kind metadata mount_status
    local -A allowed=()
    orm_uninstall_transaction_mountpoint_prerequisite || return 1
    orm_safe_root_owned_parent_chain "$root" || return 1
    allowed["$root"]=directory
    for key in journal map inventory baseline cpanel-archive.tar.gz; do
        allowed["$root/$key"]=file
    done
    allowed["$root/files"]=directory
    allowed["$root/appconfig-source"]=directory
    allowed["$root/appconfig-source/open_redis_manager.conf"]=file
    while IFS='|' read -r key source target mode; do
        [[ "$key" =~ ^[a-z_]+$ ]] || return 1
        allowed["$root/files/$key"]=file
    done < <(orm_package_file_map)
    for key in install_manifest dynamicui_open_redis_manager dynamicui_group_orm_cache_control; do
        allowed["$root/files/$key"]=file
    done
    entries="$(find "$root" -xdev -mindepth 1 -print)" || return 1
    for entry in "$root"; do
        kind="${allowed[$entry]:-}"
        [[ "$kind" == directory && -d "$entry" && ! -L "$entry" \
            && "$(stat -c '%u:%g:%a' -- "$entry" 2>/dev/null)" == 0:0:700 ]] || return 1
        mount_status=0
        mountpoint -q -- "$entry" || mount_status=$?
        [[ "$mount_status" == 32 ]] || return 1
    done
    [[ -z "$entries" ]] && return 0
    while IFS= read -r entry; do
        kind="${allowed[$entry]:-}"
        if [[ -z "$kind" && "$entry" == "$root/.journal-next."* ]]; then
            key="${entry#"$root/.journal-next."}"
            [[ "$key" =~ ^[A-Za-z0-9]{8}$ ]] || return 1
            kind=file
        fi
        [[ -n "$kind" && ! -L "$entry" ]] || return 1
        if [[ "$kind" == directory ]]; then
            [[ -d "$entry" \
                && "$(stat -c '%u:%g:%a' -- "$entry" 2>/dev/null)" == 0:0:700 ]] || return 1
        else
            [[ -f "$entry" \
                && "$(stat -c '%u:%g:%a:%h' -- "$entry" 2>/dev/null)" == 0:0:600:1 ]] || return 1
        fi
        mount_status=0
        mountpoint -q -- "$entry" || mount_status=$?
        [[ "$mount_status" == 32 ]] || return 1
    done <<<"$entries"
}

orm_uninstall_transaction_retire() {
    local workspace="$(orm_uninstall_transaction_path)" tombstone
    orm_uninstall_transaction_validate_snapshot || return 1
    [[ "$ORM_UNINSTALL_TX_PHASE" == removal-verified \
        || "$ORM_UNINSTALL_TX_PHASE" == restored-verified ]] || return 1
    tombstone="$ORM_UPDATE_STATE_ROOT/.uninstall-transaction-retired-$$"
    [[ ! -e "$tombstone" && ! -L "$tombstone" ]] || return 1
    orm_uninstall_transaction_removal_tree_safe "$workspace" || return 1
    mv -T -- "$workspace" "$tombstone" || return 1
    sync -f "$ORM_UPDATE_STATE_ROOT" || return 1
    orm_uninstall_transaction_removal_tree_safe "$tombstone" || return 1
    rm -rf --one-file-system -- "$tombstone" || return 1
    sync -f "$ORM_UPDATE_STATE_ROOT"
}

# A successful terminal retirement first renames its verified workspace. A
# power loss during deletion may leave a partial, hidden tombstone. It is not
# an active transaction and is safe to remove only through this explicit,
# narrowly scoped root-owned cleanup path.
orm_uninstall_transaction_cleanup_retired() {
    local entry name
    orm_prepare_maintenance_admission "$ORM_UPDATE_STATE_ROOT" || return 1
    [[ ! -e "$(orm_uninstall_transaction_path)" \
        && ! -L "$(orm_uninstall_transaction_path)" ]] || return 1
    for entry in "$ORM_UPDATE_STATE_ROOT"/.uninstall-transaction-retired-*; do
        [[ ! -e "$entry" && ! -L "$entry" ]] && continue
        name="${entry##*/}"
        [[ "$name" =~ ^\.uninstall-transaction-retired-[0-9]+$ ]] || return 1
        orm_uninstall_transaction_removal_tree_safe "$entry" || return 1
        rm -rf --one-file-system -- "$entry" || return 1
        sync -f "$ORM_UPDATE_STATE_ROOT" || return 1
    done
}

# Called only after acquiring the shared lifecycle lock. The experimental
# native package worker serializes preparation and execution with that lock;
# this check is inert until its fixed state directory exists.
orm_native_install_is_idle() {
    local test_root="${1:-}" mode="${2:-normal}"
    [[ "$mode" == normal || "$mode" == recovery ]] || return 1
    "$ORM_PERL" -MFcntl=:DEFAULT,:flock,:mode -MDigest::SHA -e '
        use strict; use warnings;
        my $root=shift // q{}; my $gate_mode=shift // q{};
        if ($root ne q{}) {
            exit 1 if $root !~ m{\A/} || $root =~ m{//|(?:\A|/)\.\.?(/|\z)};
            my @r=lstat($root); exit 1 if !@r || !S_ISDIR($r[2]) || $r[4]!=0 || ($r[2]&0777)!=0700;
            $root =~ s{/\z}{};
        }
        my $dir="$root/var/cpanel/orm/native-install";
        my $package="/usr/local/cpanel/3rdparty/orm";
        sub trusted_dirs {
            my ($path)=@_; my $current=q{}; my $parent_mode=0755;
            for my $part (split m{/},$path) {
                next if $part eq q{}; $current.="/$part";
                my @s=lstat($current);
                if (!@s && $!{ENOENT}) {
                    die "untrusted missing entry\n" if $parent_mode&0022;
                    return 0;
                }
                die "unsafe directory\n" if !@s || !S_ISDIR($s[2]) || $s[4]!=0
                    || (($s[2]&0022) && !($s[2]&01000));
                $parent_mode=$s[2];
            }
            return 1;
        }
        my $present=eval { trusted_dirs($dir) }; exit 1 if $@;
        exit 0 if !$present;
        my @d=lstat($dir); exit 1 if !@d || ($d[2]&07777)!=0700;
        my $trusted=eval { trusted_dirs("$root$package/bin") }; exit 1 if $@ || !$trusted;
        my $manifest="$root$package/install-manifest";
        sysopen(my $mf,$manifest,O_RDONLY|O_NOFOLLOW|O_NONBLOCK) or exit 1;
        my @m=stat($mf); my @mn=lstat($manifest);
        exit 1 if !@m || !@mn || !S_ISREG($m[2]) || $m[4]!=0 || $m[3]!=1
            || ($m[2]&07777)!=0600 || $m[7]>1048576 || $m[0]!=$mn[0] || $m[1]!=$mn[1];
        my @manifest=<$mf>; close($mf) or exit 1;
        exit 1 if !@manifest || shift(@manifest) ne "orm-install-manifest-v3\n";
        my $version=shift(@manifest) // q{};
        my $number=qr/(?:0|[1-9][0-9]*)/;
        my $pre=qr/(?:$number|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*)/;
        exit 1 if $version !~ /\Aversion\|$number\.$number\.$number(?:-$pre(?:\.$pre)*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?\n\z/;
        my %records;
        for my $line (@manifest) {
            exit 1 if $line !~ /\A([a-z_]+)\|([0-7]{3,4})\|([a-f0-9]{64})\|(\/[^|\r\n]+)\n\z/;
            exit 1 if exists $records{$1};
            $records{$1}=[$2,$3,$4];
        }
        my %modules=(
            native_install_cli => ["native_package_cli.py",0755],
            native_install_journal => ["native_package_journal.py",0644],
            native_install_verifier => ["native_package_verifier.py",0644],
            native_install_worker => ["native_package_worker.py",0644],
            native_install_online_worker => ["native_package_online_worker.py",0644],
        );
        for my $key (keys %modules) {
            my ($file,$mode)=@{$modules{$key}};
            my $target="$package/bin/$file";
            my $entry=$records{$key};
            exit 1 if ref($entry) ne q{ARRAY} || $entry->[0] ne sprintf("%o",$mode) || $entry->[2] ne $target;
            sysopen(my $file_handle,"$root$target",O_RDONLY|O_NOFOLLOW|O_NONBLOCK) or exit 1;
            my @f=stat($file_handle); my @fn=lstat("$root$target");
            exit 1 if !@f || !@fn || !S_ISREG($f[2]) || $f[4]!=0 || $f[5]!=0 || $f[3]!=1
                || ($f[2]&07777)!=$mode || $f[7]>1048576 || $f[0]!=$fn[0] || $f[1]!=$fn[1];
            my $digest=Digest::SHA->new(256)->addfile($file_handle)->hexdigest;
            close($file_handle) or exit 1;
            # Recovery independently validates every target against the old
            # manifest and its journal-derived candidate before changing files.
            exit 1 if $gate_mode ne q{recovery} && $digest ne $entry->[1];
        }
        opendir(my $dh,$dir) or exit 1;
        my @names=grep { $_ ne q{.} && $_ ne q{..} } readdir($dh); closedir($dh) or exit 1;
        exit 1 if grep { $_ ne q{lock} && $_ ne q{state.json} } @names;
        my $lock="$dir/lock"; my $state="$dir/state.json";
        my %names=map { $_=>1 } @names;
        exit 1 if !@names;
        exit 1 if !$names{lock};
        sysopen(my $lf,$lock,O_RDONLY|O_NOFOLLOW|O_NONBLOCK) or exit 1;
        my @l=stat($lf); my @ln=lstat($lock);
        exit 1 if !@l || !@ln || !S_ISREG($l[2]) || $l[4]!=0 || $l[3]!=1
            || ($l[2]&07777)!=0600 || $l[0]!=$ln[0] || $l[1]!=$ln[1];
        flock($lf,LOCK_SH|LOCK_NB) or exit 1;
        opendir(my $locked_dh,$dir) or exit 1;
        @names=grep { $_ ne q{.} && $_ ne q{..} } readdir($locked_dh);
        closedir($locked_dh) or exit 1;
        exit 1 if grep { $_ ne q{lock} && $_ ne q{state.json} } @names;
        %names=map { $_=>1 } @names;
        my @locked_name=lstat($lock);
        exit 1 if !$names{lock} || !@locked_name || $l[0]!=$locked_name[0] || $l[1]!=$locked_name[1];
        exit 1 if !$names{"state.json"};
        sysopen(my $sf,$state,O_RDONLY|O_NOFOLLOW|O_NONBLOCK) or exit 1;
        my @s=stat($sf); my @sn=lstat($state);
        exit 1 if !@s || !@sn || !S_ISREG($s[2]) || $s[4]!=0 || $s[3]!=1
            || ($s[2]&07777)!=0600 || $s[7]>2048 || $s[0]!=$sn[0] || $s[1]!=$sn[1];
        local $/; my $json=<$sf>; close($sf) or exit 1;
        exit 1 if !defined($json) || length($json)>2048;
        # The producer writes sorted, compact JSON and one final newline.
        exit 1 if $json !~ /\A\{"id":"[0-9a-f]{32}","manifest_sha256":"[0-9a-f]{64}","schema":1,"state":"succeeded"\}\n\z/;
        exit 0;
    ' "$test_root" "$mode"
}

orm_safe_target_parent_chain() {
    local target="${1:-}" parent rest component
    local -a components=()
    [[ "$target" == /* && "$target" != *//* ]] || return 1
    rest="${target#/}"
    IFS='/' read -r -a components <<<"$rest"
    for component in "${components[@]}"; do
        [[ "$component" != . && "$component" != .. ]] || return 1
    done
    parent="$(dirname -- "$target")"
    while [[ "$parent" != / ]]; do
        [[ ! -L "$parent" && ( ! -e "$parent" || -d "$parent" ) ]] || return 1
        parent="$(dirname -- "$parent")"
    done
}

orm_package_file_map() {
    printf '%s|%s|%s|%s\n' \
        cpanel_entry "$ORM_PACKAGE_ROOT/cpanel/files/orm/index.live.php" "$ORM_CPanel_LIVE/index.live.php" 644 \
        whm_cgi "$ORM_PACKAGE_ROOT/whm/cgi/addon_open_redis_manager.php" "$ORM_WHM_CGI/addon_open_redis_manager.php" 644 \
        whm_icon "$ORM_PACKAGE_ROOT/whm/icons/orm-whm.png" "$ORM_WHM_ICONS/orm-whm.png" 644 \
        cpanel_group_icon "$ORM_PACKAGE_ROOT/cpanel/icons/orm-cpanel-group-v4.svg" "$ORM_CPANEL_ROOT/base/frontend/$ORM_CPanel_THEME/assets/application_icons/orm-cpanel-group-v4.svg" 644 \
        cpanel_feature_icon_svg "$ORM_PACKAGE_ROOT/cpanel/icons/orm-cpanel-feature-v4.svg" "$ORM_CPANEL_ROOT/base/frontend/$ORM_CPanel_THEME/assets/application_icons/orm-cpanel-feature-v4.svg" 644 \
        cpanel_feature_icon_png "$ORM_PACKAGE_ROOT/cpanel/icons/orm-cpanel-feature-v4.png" "$ORM_CPANEL_ROOT/base/frontend/$ORM_CPanel_THEME/assets/application_icons/orm-cpanel-feature-v4.png" 644 \
        backend_discovery "$ORM_REPO_ROOT/src/Orm/Backend/BackendDiscovery.php" "$ORM_3RDPARTY/src/Orm/Backend/BackendDiscovery.php" 644 \
        persistence_change_preview "$ORM_REPO_ROOT/src/Orm/Backend/PersistenceChangePreview.php" "$ORM_3RDPARTY/src/Orm/Backend/PersistenceChangePreview.php" 644 \
        native_install_ui "$ORM_REPO_ROOT/src/Orm/Backend/NativeInstall.php" "$ORM_3RDPARTY/src/Orm/Backend/NativeInstall.php" 644 \
        whm_acl "$ORM_REPO_ROOT/src/Orm/Security/WhmAcl.php" "$ORM_3RDPARTY/src/Orm/Security/WhmAcl.php" 644 \
        session_request_guard "$ORM_REPO_ROOT/src/Orm/Security/SessionRequestGuard.php" "$ORM_3RDPARTY/src/Orm/Security/SessionRequestGuard.php" 644 \
        whm_audit_log "$ORM_REPO_ROOT/src/Orm/Security/WhmAuditLog.php" "$ORM_3RDPARTY/src/Orm/Security/WhmAuditLog.php" 644 \
        whm_audit_event_writer "$ORM_REPO_ROOT/src/Orm/Security/WhmAuditEventWriter.php" "$ORM_3RDPARTY/src/Orm/Security/WhmAuditEventWriter.php" 644 \
        whm_security_report "$ORM_REPO_ROOT/src/Orm/Security/WhmSecurityReport.php" "$ORM_3RDPARTY/src/Orm/Security/WhmSecurityReport.php" 644 \
        whm_support_report "$ORM_REPO_ROOT/src/Orm/Security/WhmSupportReport.php" "$ORM_3RDPARTY/src/Orm/Security/WhmSupportReport.php" 644 \
        whm_security_report_policy "$ORM_REPO_ROOT/src/Orm/Security/WhmSecurityReportPolicyStore.php" "$ORM_3RDPARTY/src/Orm/Security/WhmSecurityReportPolicyStore.php" 644 \
        account_context "$ORM_REPO_ROOT/src/Orm/Cpanel/AuthenticatedAccountContext.php" "$ORM_3RDPARTY/src/Orm/Cpanel/AuthenticatedAccountContext.php" 644 \
        account_create_hook "$ORM_REPO_ROOT/src/Orm/Cpanel/AccountCreateHook.php" "$ORM_3RDPARTY/src/Orm/Cpanel/AccountCreateHook.php" 644 \
        account_create_hook_bin "$ORM_REPO_ROOT/bin/orm-account-create-hook.php" "$ORM_CPANEL_ROOT/3rdparty/bin/orm-account-create-hook.php" 755 \
        account_remove_hook "$ORM_REPO_ROOT/src/Orm/Cpanel/AccountRemoveHook.php" "$ORM_3RDPARTY/src/Orm/Cpanel/AccountRemoveHook.php" 644 \
        account_remove_hook_bin "$ORM_REPO_ROOT/bin/orm-account-remove-hook.php" "$ORM_CPANEL_ROOT/3rdparty/bin/orm-account-remove-hook.php" 755 \
        hook_recovery_queue "$ORM_REPO_ROOT/src/Orm/Cpanel/HookRecoveryQueue.php" "$ORM_3RDPARTY/src/Orm/Cpanel/HookRecoveryQueue.php" 644 \
        hook_recovery_cli "$ORM_REPO_ROOT/bin/orm-hook-recovery.php" "$ORM_CPANEL_ROOT/3rdparty/bin/orm-hook-recovery.php" 755 \
        broker_identity "$ORM_REPO_ROOT/src/Orm/Cpanel/BrokerIdentityVerifier.php" "$ORM_3RDPARTY/src/Orm/Cpanel/BrokerIdentityVerifier.php" 644 \
        broker_client "$ORM_REPO_ROOT/src/Orm/Cpanel/BrokerClient.php" "$ORM_3RDPARTY/src/Orm/Cpanel/BrokerClient.php" 644 \
        connection_details "$ORM_REPO_ROOT/src/Orm/Cpanel/ConnectionDetails.php" "$ORM_3RDPARTY/src/Orm/Cpanel/ConnectionDetails.php" 644 \
        diagnostic_report "$ORM_REPO_ROOT/src/Orm/Cpanel/DiagnosticReport.php" "$ORM_3RDPARTY/src/Orm/Cpanel/DiagnosticReport.php" 644 \
        health_guidance "$ORM_REPO_ROOT/src/Orm/Cpanel/HealthGuidance.php" "$ORM_3RDPARTY/src/Orm/Cpanel/HealthGuidance.php" 644 \
        podman_cache_discovery "$ORM_REPO_ROOT/src/Orm/Cpanel/PodmanCacheDiscovery.php" "$ORM_3RDPARTY/src/Orm/Cpanel/PodmanCacheDiscovery.php" 644 \
        podman_lifecycle_manager "$ORM_REPO_ROOT/src/Orm/Cpanel/PodmanLifecycleManager.php" "$ORM_3RDPARTY/src/Orm/Cpanel/PodmanLifecycleManager.php" 644 \
        podman_install_job "$ORM_REPO_ROOT/src/Orm/Cpanel/PodmanInstallJob.php" "$ORM_3RDPARTY/src/Orm/Cpanel/PodmanInstallJob.php" 644 \
        podman_install_worker "$ORM_REPO_ROOT/bin/orm-podman-install-worker.php" "$ORM_CPANEL_ROOT/3rdparty/bin/orm-podman-install-worker.php" 755 \
        application_discovery "$ORM_REPO_ROOT/src/Orm/Cpanel/ApplicationDiscovery.php" "$ORM_3RDPARTY/src/Orm/Cpanel/ApplicationDiscovery.php" 644 \
        backend_policy_store "$ORM_REPO_ROOT/src/Orm/Backend/BackendPolicyStore.php" "$ORM_3RDPARTY/src/Orm/Backend/BackendPolicyStore.php" 644 \
        broker_bin "$ORM_REPO_ROOT/bin/orm-broker.pl" "$ORM_BROKER_BIN" 755 \
        fleet_backup_names_bin "$ORM_REPO_ROOT/bin/orm-fleet-backup-names.pl" "$ORM_3RDPARTY/bin/orm-fleet-backup-names.pl" 755 \
        fleet_backup_preflight_bin "$ORM_REPO_ROOT/bin/orm-fleet-backup-preflight.pl" "$ORM_3RDPARTY/bin/orm-fleet-backup-preflight.pl" 755 \
        fleet_backup_target_bin "$ORM_REPO_ROOT/bin/orm-fleet-backup-target.pl" "$ORM_3RDPARTY/bin/orm-fleet-backup-target.pl" 755 \
        fleet_backup_step_bin "$ORM_REPO_ROOT/bin/orm-fleet-backup-step.pl" "$ORM_3RDPARTY/bin/orm-fleet-backup-step.pl" 755 \
        instance_launcher "$ORM_REPO_ROOT/bin/orm-instance-launcher.pl" "$ORM_INSTANCE_LAUNCHER" 755 \
        metrics_collector "$ORM_REPO_ROOT/bin/orm-metrics-collect.pl" "$ORM_METRICS_COLLECTOR" 755 \
        broker_account_resolver "$ORM_REPO_ROOT/src/Orm/Broker/AccountResolver.pm" "$ORM_BROKER_LIB/AccountResolver.pm" 644 \
        broker_backend_policy "$ORM_REPO_ROOT/src/Orm/Broker/BackendPolicy.pm" "$ORM_BROKER_LIB/BackendPolicy.pm" 644 \
        broker_backup_recovery "$ORM_REPO_ROOT/src/Orm/Broker/BackupRecovery.pm" "$ORM_BROKER_LIB/BackupRecovery.pm" 644 \
        broker_backup_transaction "$ORM_REPO_ROOT/src/Orm/Broker/BackupTransaction.pm" "$ORM_BROKER_LIB/BackupTransaction.pm" 644 \
        broker_auto_backend_resolver "$ORM_REPO_ROOT/src/Orm/Broker/AutoBackendResolver.pm" "$ORM_BROKER_LIB/AutoBackendResolver.pm" 644 \
        broker_backup_rate_ledger "$ORM_REPO_ROOT/src/Orm/Broker/BackupRateLedger.pm" "$ORM_BROKER_LIB/BackupRateLedger.pm" 644 \
        broker_fleet_backup_job_store "$ORM_REPO_ROOT/src/Orm/Broker/FleetBackupJobStore.pm" "$ORM_BROKER_LIB/FleetBackupJobStore.pm" 644 \
        broker_fleet_backup_name_worker "$ORM_REPO_ROOT/src/Orm/Broker/FleetBackupNameWorker.pm" "$ORM_BROKER_LIB/FleetBackupNameWorker.pm" 644 \
        broker_fleet_backup_preflight_worker "$ORM_REPO_ROOT/src/Orm/Broker/FleetBackupPreflightWorker.pm" "$ORM_BROKER_LIB/FleetBackupPreflightWorker.pm" 644 \
        broker_fleet_backup_target_worker "$ORM_REPO_ROOT/src/Orm/Broker/FleetBackupTargetWorker.pm" "$ORM_BROKER_LIB/FleetBackupTargetWorker.pm" 644 \
        broker_fleet_backup_step_worker "$ORM_REPO_ROOT/src/Orm/Broker/FleetBackupStepWorker.pm" "$ORM_BROKER_LIB/FleetBackupStepWorker.pm" 644 \
        broker_handler "$ORM_REPO_ROOT/src/Orm/Broker/Handler.pm" "$ORM_BROKER_LIB/Handler.pm" 644 \
        broker_instance_manager "$ORM_REPO_ROOT/src/Orm/Broker/InstanceManager.pm" "$ORM_BROKER_LIB/InstanceManager.pm" 644 \
        broker_fleet_inventory "$ORM_REPO_ROOT/src/Orm/Broker/FleetInventory.pm" "$ORM_BROKER_LIB/FleetInventory.pm" 644 \
        broker_maintenance_worker "$ORM_REPO_ROOT/src/Orm/Broker/MaintenanceWorker.pm" "$ORM_BROKER_LIB/MaintenanceWorker.pm" 644 \
        broker_maintenance_denial_audit "$ORM_REPO_ROOT/src/Orm/Broker/MaintenanceDenialAudit.pm" "$ORM_BROKER_LIB/MaintenanceDenialAudit.pm" 644 \
        broker_peer_credentials "$ORM_REPO_ROOT/src/Orm/Broker/PeerCredentials.pm" "$ORM_BROKER_LIB/PeerCredentials.pm" 644 \
        broker_protocol "$ORM_REPO_ROOT/src/Orm/Broker/Protocol.pm" "$ORM_BROKER_LIB/Protocol.pm" 644 \
        broker_server "$ORM_REPO_ROOT/src/Orm/Broker/Server.pm" "$ORM_BROKER_LIB/Server.pm" 644 \
        broker_provider_event_config "$ORM_REPO_ROOT/src/Orm/Broker/ProviderEventConfig.pm" "$ORM_BROKER_LIB/ProviderEventConfig.pm" 644 \
        broker_provider_event_endpoint "$ORM_REPO_ROOT/src/Orm/Broker/ProviderEventEndpoint.pm" "$ORM_BROKER_LIB/ProviderEventEndpoint.pm" 644 \
        broker_provider_event_emitter "$ORM_REPO_ROOT/src/Orm/Broker/ProviderEventEmitter.pm" "$ORM_BROKER_LIB/ProviderEventEmitter.pm" 644 \
        broker_provider_event_queue "$ORM_REPO_ROOT/src/Orm/Broker/ProviderEventQueue.pm" "$ORM_BROKER_LIB/ProviderEventQueue.pm" 644 \
        broker_provider_event_transport "$ORM_REPO_ROOT/src/Orm/Broker/ProviderEventTransport.pm" "$ORM_BROKER_LIB/ProviderEventTransport.pm" 644 \
        broker_provider_events "$ORM_REPO_ROOT/src/Orm/Broker/ProviderEvents.pm" "$ORM_BROKER_LIB/ProviderEvents.pm" 644 \
        broker_podman_metrics_collector "$ORM_REPO_ROOT/src/Orm/Broker/PodmanMetricsCollector.pm" "$ORM_BROKER_LIB/PodmanMetricsCollector.pm" 644 \
        provider_events_worker "$ORM_REPO_ROOT/bin/orm-provider-events-worker.pl" "$ORM_3RDPARTY/bin/orm-provider-events-worker.pl" 755 \
        podman_metrics_collector "$ORM_REPO_ROOT/bin/orm-podman-metrics-collect.pl" "$ORM_3RDPARTY/bin/orm-podman-metrics-collect.pl" 755 \
        broker_unit "$ORM_PACKAGE_ROOT/systemd/orm-broker.service" "$ORM_BROKER_UNIT" 644 \
        provider_events_service "$ORM_PACKAGE_ROOT/systemd/orm-provider-events.service" "$ORM_PROVIDER_EVENTS_SERVICE" 644 \
        provider_events_timer "$ORM_PACKAGE_ROOT/systemd/orm-provider-events.timer" "$ORM_PROVIDER_EVENTS_TIMER" 644 \
        podman_metrics_service "$ORM_PACKAGE_ROOT/systemd/orm-podman-metrics.service" "$ORM_PODMAN_METRICS_SERVICE" 644 \
        podman_metrics_timer "$ORM_PACKAGE_ROOT/systemd/orm-podman-metrics.timer" "$ORM_PODMAN_METRICS_TIMER" 644 \
        fleet_backup_step_service "$ORM_PACKAGE_ROOT/systemd/orm-fleet-backup-step.service" "$ORM_FLEET_BACKUP_STEP_SERVICE" 644 \
        fleet_backup_step_timer "$ORM_PACKAGE_ROOT/systemd/orm-fleet-backup-step.timer" "$ORM_FLEET_BACKUP_STEP_TIMER" 644 \
        instance_unit "$ORM_PACKAGE_ROOT/systemd/orm-instance@.service" "$ORM_INSTANCE_UNIT" 644 \
        metrics_service "$ORM_PACKAGE_ROOT/systemd/orm-metrics-collect@.service" "$ORM_METRICS_SERVICE" 644 \
        metrics_timer "$ORM_PACKAGE_ROOT/systemd/orm-metrics-collect@.timer" "$ORM_METRICS_TIMER" 644 \
        provider_policy_store "$ORM_REPO_ROOT/src/Orm/Backend/ProviderPolicyStore.php" "$ORM_3RDPARTY/src/Orm/Backend/ProviderPolicyStore.php" 644 \
        broker_provider_policy "$ORM_REPO_ROOT/src/Orm/Broker/ProviderPolicy.pm" "$ORM_BROKER_LIB/ProviderPolicy.pm" 644 \
        release_version "$ORM_REPO_ROOT/VERSION" "$ORM_3RDPARTY/VERSION" 644 \
        release_preview "$ORM_PACKAGE_ROOT/preview-release.sh" "$ORM_3RDPARTY/packaging/preview-release.sh" 755 \
        release_apply "$ORM_PACKAGE_ROOT/apply-release.sh" "$ORM_3RDPARTY/packaging/apply-release.sh" 755 \
        release_recover "$ORM_PACKAGE_ROOT/recover-release.sh" "$ORM_3RDPARTY/packaging/recover-release.sh" 755 \
        release_recover_uninstall_timer "$ORM_PACKAGE_ROOT/recover-uninstall-timer.sh" "$ORM_3RDPARTY/packaging/recover-uninstall-timer.sh" 755 \
        release_recover_uninstall "$ORM_PACKAGE_ROOT/recover-uninstall.sh" "$ORM_3RDPARTY/packaging/recover-uninstall.sh" 755 \
        release_worker "$ORM_REPO_ROOT/bin/orm-update-worker.pl" "$ORM_3RDPARTY/bin/orm-update-worker.pl" 755 \
        release_maintenance_shell "$ORM_PACKAGE_ROOT/maintain-release.sh" "$ORM_3RDPARTY/packaging/maintain-release.sh" 755 \
        release_maintenance_coordinator "$ORM_REPO_ROOT/bin/orm-maintenance-coordinator.pl" "$ORM_3RDPARTY/bin/orm-maintenance-coordinator.pl" 755 \
        release_maintenance_journal "$ORM_REPO_ROOT/bin/orm-maintenance-journal.pl" "$ORM_3RDPARTY/bin/orm-maintenance-journal.pl" 755 \
        release_maintenance_recovery "$ORM_REPO_ROOT/bin/orm-maintenance-recovery.pl" "$ORM_3RDPARTY/bin/orm-maintenance-recovery.pl" 755 \
        backup_recovery_cli "$ORM_REPO_ROOT/bin/orm-backup-recovery.pl" "$ORM_3RDPARTY/bin/orm-backup-recovery.pl" 755 \
        release_recover_maintenance "$ORM_PACKAGE_ROOT/recover-maintenance.sh" "$ORM_3RDPARTY/packaging/recover-maintenance.sh" 755 \
        native_install_cli "$ORM_REPO_ROOT/bin/native_package_cli.py" "$ORM_3RDPARTY/bin/native_package_cli.py" 755 \
        native_install_journal "$ORM_REPO_ROOT/bin/native_package_journal.py" "$ORM_3RDPARTY/bin/native_package_journal.py" 644 \
        native_install_verifier "$ORM_REPO_ROOT/bin/native_package_verifier.py" "$ORM_3RDPARTY/bin/native_package_verifier.py" 644 \
        native_install_worker "$ORM_REPO_ROOT/bin/native_package_worker.py" "$ORM_3RDPARTY/bin/native_package_worker.py" 644 \
        native_install_online_worker "$ORM_REPO_ROOT/bin/native_package_online_worker.py" "$ORM_3RDPARTY/bin/native_package_online_worker.py" 644 \
        release_package_lib "$ORM_PACKAGE_ROOT/lib.sh" "$ORM_3RDPARTY/packaging/lib.sh" 644 \
        release_verification_lib "$ORM_PACKAGE_ROOT/release-lib.sh" "$ORM_3RDPARTY/packaging/release-lib.sh" 644 \
        release_archive_inspector "$ORM_PACKAGE_ROOT/inspect-release-archive.pl" "$ORM_3RDPARTY/packaging/inspect-release-archive.pl" 644 \
        release_preview_comparator "$ORM_PACKAGE_ROOT/compare-release-preview.pl" "$ORM_3RDPARTY/packaging/compare-release-preview.pl" 644 \
        release_install_map "$ORM_PACKAGE_ROOT/release-install-map.txt" "$ORM_3RDPARTY/packaging/release-install-map.txt" 644 \
        release_required_files "$ORM_PACKAGE_ROOT/release-required-files.txt" "$ORM_3RDPARTY/packaging/release-required-files.txt" 644 \
        release_preview_ui "$ORM_REPO_ROOT/src/Orm/Update/ReleasePreview.php" "$ORM_3RDPARTY/src/Orm/Update/ReleasePreview.php" 644 \
        release_apply_ui "$ORM_REPO_ROOT/src/Orm/Update/ReleaseApplyJob.php" "$ORM_3RDPARTY/src/Orm/Update/ReleaseApplyJob.php" 644 \
        release_signed_index "$ORM_REPO_ROOT/src/Orm/Update/SignedReleaseIndex.php" "$ORM_3RDPARTY/src/Orm/Update/SignedReleaseIndex.php" 644 \
        release_remote_feed "$ORM_REPO_ROOT/src/Orm/Update/RemoteReleaseFeed.php" "$ORM_3RDPARTY/src/Orm/Update/RemoteReleaseFeed.php" 644 \
        release_discovery_cli "$ORM_REPO_ROOT/bin/orm-release-discover.php" "$ORM_3RDPARTY/bin/orm-release-discover.php" 755 \
        whm_appconfig "$ORM_PACKAGE_ROOT/whm/open_redis_manager.conf" "$ORM_APPCONFIG" 600
}

orm_legacy_identity_v1_file_map() {
    local key source target mode
    while IFS='|' read -r key source target mode; do
        case "$key" in
            cpanel_entry|whm_cgi|whm_icon|backend_discovery|whm_acl|account_context|broker_identity|broker_bin|broker_account_resolver|broker_handler|broker_peer_credentials|broker_protocol|broker_server|broker_unit|whm_appconfig)
                printf '%s|%s|%s\n' "$key" "$target" "$mode"
                ;;
        esac
    done < <(orm_package_file_map)
}

orm_appconfig_matches_package() {
    local target="${1:-$ORM_APPCONFIG}" source="$ORM_PACKAGE_ROOT/whm/open_redis_manager.conf"
    local manifest_owner manifest_mode expected_digest actual_digest
    [[ -f "$target" && ! -L "$target" ]] || return 1
    # register_appconfig adds the registered application name after the packaged settings.
    if [[ -f "$source" && ! -L "$source" ]]; then
        if cmp -s -- "$target" <(cat -- "$source"; printf '\nname=open_redis_manager\n'); then
            return 0
        fi
        return 1
    fi

    # Older installs do not carry the package template beside the installed updater.
    # In that case, accept only the exact root-owned AppConfig digest in the install manifest.
    [[ -f "$ORM_INSTALL_MANIFEST" && ! -L "$ORM_INSTALL_MANIFEST" ]] || return 1
    manifest_owner="$(stat -c '%u' -- "$ORM_INSTALL_MANIFEST")" || return 1
    manifest_mode="$(stat -c '%a' -- "$ORM_INSTALL_MANIFEST")" || return 1
    [[ "$manifest_owner" == 0 && "$manifest_mode" == 600 ]] || return 1
    expected_digest="$(awk -F'|' '$1 == "whm_appconfig" { if (found++) exit 2; print $3 } END { if (!found) exit 1 }' \
        "$ORM_INSTALL_MANIFEST")" || return 1
    [[ "$expected_digest" =~ ^[a-f0-9]{64}$ ]] || return 1
    actual_digest="$(sha256sum -- "$target" | awk '{print $1}')" || return 1
    [[ "$actual_digest" == "$expected_digest" ]]
}

orm_appconfig_rendered_digest() {
    local source="$1"
    [[ -f "$source" && ! -L "$source" && "$(stat -c '%s' -- "$source")" -le 8192 ]] || return 1
    { cat -- "$source" && printf '\nname=open_redis_manager\n'; } \
        | sha256sum | awk '{ print $1 }'
}

orm_appconfig_source_matches() {
    local target="$1" source="$2" expected
    [[ -f "$target" && ! -L "$target" && "$(stat -c '%u:%a:%h' -- "$target")" == 0:600:1 ]] || return 1
    expected="$(orm_appconfig_rendered_digest "$source")" || return 1
    [[ "$(sha256sum -- "$target" | awk '{ print $1 }')" == "$expected" ]] \
        && cmp -s -- "$target" <(cat -- "$source"; printf '\nname=open_redis_manager\n')
}

orm_appconfig_source_from_registered() {
    local registered="$1" destination="$2" destination_dir
    destination_dir="$(dirname -- "$destination")"
    [[ -f "$registered" && ! -L "$registered" && "$(stat -c '%u:%a:%h' -- "$registered")" == 0:600:1 \
        && "$(stat -c '%s' -- "$registered")" -le 8192 \
        && "$(basename -- "$destination")" == open_redis_manager.conf \
        && -d "$destination_dir" && ! -L "$destination_dir" \
        && "$(stat -c '%u:%a' -- "$destination_dir")" == 0:700 \
        && ! -e "$destination" && ! -L "$destination" ]] || return 1
    "$ORM_PERL" -e '
        use strict; use warnings;
        my ($input, $output) = @ARGV;
        open my $in, "<:raw", $input or exit 1;
        local $/;
        my $bytes = <$in>;
        close $in or exit 1;
        my $suffix = "\nname=open_redis_manager\n";
        length($bytes) <= 8192 && substr($bytes, -length($suffix)) eq $suffix or exit 1;
        substr($bytes, -length($suffix)) = q{};
        open my $out, ">:raw", $output or exit 1;
        print {$out} $bytes or exit 1;
        close $out or exit 1;
    ' "$registered" "$destination" || return 1
    chown root:root -- "$destination" && chmod 0600 -- "$destination" \
        && [[ -f "$destination" && ! -L "$destination" && "$(stat -c '%u:%a:%h' -- "$destination")" == 0:600:1 ]] \
        && orm_appconfig_source_matches "$registered" "$destination"
}

orm_appconfig_registration_state() {
    local result
    if [[ -n "${ORM_TEST_TARGET_ROOT:-}" ]]; then
        result="$("$BASH" "$ORM_TEST_TARGET_ROOT/.orm-test/is_registered_appconfig" whostmgr open_redis_manager)" || return 2
    else
        result="$("$ORM_IS_REGISTERED" whostmgr open_redis_manager 2>/dev/null)" || return 2
    fi
    case "$result" in
        1) return 0 ;;
        0) return 1 ;;
        *) return 2 ;;
    esac
}

orm_appconfig_unregister() {
    if [[ -n "${ORM_TEST_TARGET_ROOT:-}" ]]; then
        "$BASH" "$ORM_TEST_TARGET_ROOT/.orm-test/unregister_appconfig" open_redis_manager
    else
        "$ORM_UNREGISTER_APPCONFIG" open_redis_manager
    fi
}

orm_appconfig_register() {
    local source="$1"
    if [[ -n "${ORM_TEST_TARGET_ROOT:-}" ]]; then
        "$BASH" "$ORM_TEST_TARGET_ROOT/.orm-test/register_appconfig" "$source"
    else
        "$ORM_REGISTER_APPCONFIG" "$source"
    fi
}

orm_appconfig_restart() {
    if [[ -n "${ORM_TEST_TARGET_ROOT:-}" ]]; then
        "$BASH" "$ORM_TEST_TARGET_ROOT/.orm-test/restartsrv_cpsrvd" --restart
    else
        "$ORM_RESTART_CPANELD" --restart
    fi
}

# Replace an already-registered WHM AppConfig through cPanel's own utilities.
# Recovery may also register the old configuration after an interrupted
# unregister/register gap, but it never overwrites an unknown file or state.
orm_appconfig_replace() {
    local target="$1" source="$2" expected_current="$3" desired_digest="$4" allow_unregistered="${5:-0}"
    local current_digest state=0
    [[ "$expected_current" =~ ^[a-f0-9]{64}$ && "$desired_digest" =~ ^[a-f0-9]{64}$ \
        && ( "$allow_unregistered" == 0 || "$allow_unregistered" == 1 ) ]] || return 1
    [[ "$(orm_appconfig_rendered_digest "$source")" == "$desired_digest" ]] || return 1
    if orm_appconfig_registration_state; then
        [[ -f "$target" && ! -L "$target" && "$(stat -c '%u:%a:%h' -- "$target")" == 0:600:1 ]] || return 1
        current_digest="$(sha256sum -- "$target" | awk '{ print $1 }')" || return 1
        if [[ "$current_digest" == "$desired_digest" ]]; then
            # cPanel only consumes AppConfig changes after a cpsrvd restart.
            # When the registered bytes already match, restarting would create
            # an unnecessary service interruption without applying any change.
            orm_appconfig_registration_state || return 1
            orm_appconfig_source_matches "$target" "$source"
            return $?
        fi
        [[ "$current_digest" == "$expected_current" ]] || return 1
    else
        state=$?
        [[ "$state" -eq 1 && "$allow_unregistered" == 1 \
            && ! -e "$target" && ! -L "$target" ]] || return 1
        orm_appconfig_register "$source" || return 1
        orm_appconfig_registration_state || return 1
        orm_appconfig_source_matches "$target" "$source" || return 1
        orm_appconfig_restart || return 1
        orm_appconfig_registration_state || return 1
        orm_appconfig_source_matches "$target" "$source"
        return $?
    fi

    orm_appconfig_unregister || return 1
    if orm_appconfig_registration_state; then return 1; else state=$?; fi
    [[ "$state" -eq 1 && ! -e "$target" && ! -L "$target" ]] || return 1
    orm_appconfig_register "$source" || return 1
    orm_appconfig_registration_state || return 1
    orm_appconfig_source_matches "$target" "$source" || return 1
    orm_appconfig_restart || return 1
    orm_appconfig_registration_state || return 1
    orm_appconfig_source_matches "$target" "$source"
}

orm_validate_legacy_identity_v1() {
    local manifest="$ORM_PACKAGE_ROOT/legacy/identity-v1/install.manifest"
    local key target mode expected_mode expected_digest actual_digest file_owner manifest_header
    local -A recorded=() expected=()
    [[ -f "$manifest" && ! -L "$manifest" ]] \
        || { printf 'ORM upgrader: legacy baseline manifest is missing or unsafe.\n' >&2; return 1; }
    manifest_header="$(head -n 1 -- "$manifest" | tr -d '\r')" \
        || { printf 'ORM upgrader: could not read the legacy baseline manifest header.\n' >&2; return 1; }
    [[ "$manifest_header" == orm-identity-install-v1 ]] \
        || { printf 'ORM upgrader: legacy baseline manifest version is unsupported.\n' >&2; return 1; }
    while IFS='|' read -r key mode expected_digest; do
        [[ "$key" =~ ^[a-z_]+$ && "$mode" =~ ^[0-7]{3,4}$ && "$expected_digest" =~ ^[a-f0-9]{64}$ ]] \
            || { printf 'ORM upgrader: legacy baseline manifest contains an invalid record.\n' >&2; return 1; }
        [[ -z "${recorded[$key]+present}" ]] \
            || { printf 'ORM upgrader: legacy baseline manifest repeats a file key.\n' >&2; return 1; }
        recorded[$key]="$mode|$expected_digest"
    done < <(tail -n +2 -- "$manifest" | sed 's/\r$//')
    while IFS='|' read -r key target mode; do
        expected[$key]=1
        orm_safe_target_parent_chain "$target" \
            || { printf 'ORM upgrader: legacy target directory is unsafe for %s.\n' "$key" >&2; return 1; }
        [[ -n "${recorded[$key]+present}" && -f "$target" && ! -L "$target" ]] \
            || { printf 'ORM upgrader: a legacy install file is missing or unsafe (%s).\n' "$key" >&2; return 1; }
        file_owner="$(stat -c '%u' -- "$target")" \
            || { printf 'ORM upgrader: could not read ownership for %s.\n' "$key" >&2; return 1; }
        [[ "$file_owner" == 0 ]] \
            || { printf 'ORM upgrader: legacy install file is not root-owned (%s).\n' "$key" >&2; return 1; }
        IFS='|' read -r expected_mode expected_digest <<<"${recorded[$key]}"
        [[ "$expected_mode" == "$mode" && "$(stat -c '%a' -- "$target")" == "$mode" ]] \
            || { printf 'ORM upgrader: legacy install file has an unexpected mode (%s).\n' "$key" >&2; return 1; }
        actual_digest="$(sha256sum -- "$target" | awk '{print $1}')" \
            || { printf 'ORM upgrader: could not verify the content of %s.\n' "$key" >&2; return 1; }
        [[ "$actual_digest" == "$expected_digest" ]] \
            || { printf 'ORM upgrader: legacy install file content does not match the baseline (%s).\n' "$key" >&2; return 1; }
    done < <(orm_legacy_identity_v1_file_map)
    [[ "${#recorded[@]}" -eq "${#expected[@]}" ]] \
        || { printf 'ORM upgrader: legacy baseline manifest file count does not match the supported package.\n' >&2; return 1; }
}

orm_legacy_managed_v1_file_map() {
    local map="$ORM_PACKAGE_ROOT/legacy/managed-v1/files.map"
    local key source_kind source_rel target_kind target_rel mode digest extra source_root target_root source target current_line
    local current_key current_source current_target current_mode count=0
    local -A seen=()
    [[ -f "$map" && ! -L "$map" ]] || return 1
    while IFS='|' read -r key source_kind source_rel target_kind target_rel mode digest extra; do
        [[ "$key" =~ ^[a-z_]+$ && -z "${seen[$key]+present}" \
            && ( "$source_kind" == package || "$source_kind" == repo ) \
            && "$source_rel" != /* && "$source_rel" != *'|'* \
            && "$target_rel" != /* && "$target_rel" != *'|'* \
            && "$mode" =~ ^[0-7]{3,4}$ && "$digest" =~ ^[a-f0-9]{64}$ \
            && -z "${extra:-}" ]] || return 1
        case "/$source_rel/" in *"/../"*|*"/./"*) return 1 ;; esac
        case "/$target_rel/" in *"/../"*|*"/./"*) return 1 ;; esac
        case "$source_kind" in
            package) source_root="$ORM_PACKAGE_ROOT" ;;
            repo) source_root="$ORM_REPO_ROOT" ;;
        esac
        case "$target_kind" in
            cpanel-live) target_root="$ORM_CPanel_LIVE" ;;
            whm-cgi) target_root="$ORM_WHM_CGI" ;;
            whm-icons) target_root="$ORM_WHM_ICONS" ;;
            thirdparty) target_root="$ORM_3RDPARTY" ;;
            systemd) target_root="$(dirname -- "$ORM_BROKER_UNIT")" ;;
            appconfig) target_root="$(dirname -- "$ORM_APPCONFIG")" ;;
            *) return 1 ;;
        esac
        source="$source_root/$source_rel"
        target="$target_root/$target_rel"
        current_line="$(orm_package_file_map | awk -F'|' -v wanted="$key" '$1 == wanted { print; count++ } END { if (count != 1) exit 1 }')" || return 1
        IFS='|' read -r current_key current_source current_target current_mode <<<"$current_line"
        [[ "$current_key" == "$key" && "$current_source" == "$source" \
            && "$current_target" == "$target" && "$current_mode" == "$mode" ]] || return 1
        seen[$key]=1
        ((count += 1))
        printf '%s|%s|%s|%s|%s\n' "$key" "$source" "$target" "$mode" "$digest"
    done <"$map"
    [[ "$count" -eq 28 ]]
}

orm_release_install_map_is_compatible() {
    local candidate="$1" installed="$2" line added_row approved
    local -a approved_additions=() added_rows=()
    approved_additions+=(
        'persistence_change_preview|src/Orm/Backend/PersistenceChangePreview.php|/usr/local/cpanel/3rdparty/orm/src/Orm/Backend/PersistenceChangePreview.php|644'
        'broker_backup_recovery|src/Orm/Broker/BackupRecovery.pm|/usr/local/cpanel/3rdparty/orm/lib/Orm/Broker/BackupRecovery.pm|644'
        'broker_backup_transaction|src/Orm/Broker/BackupTransaction.pm|/usr/local/cpanel/3rdparty/orm/lib/Orm/Broker/BackupTransaction.pm|644'
        'broker_auto_backend_resolver|src/Orm/Broker/AutoBackendResolver.pm|/usr/local/cpanel/3rdparty/orm/lib/Orm/Broker/AutoBackendResolver.pm|644'
        'broker_maintenance_worker|src/Orm/Broker/MaintenanceWorker.pm|/usr/local/cpanel/3rdparty/orm/lib/Orm/Broker/MaintenanceWorker.pm|644'
        'broker_maintenance_denial_audit|src/Orm/Broker/MaintenanceDenialAudit.pm|/usr/local/cpanel/3rdparty/orm/lib/Orm/Broker/MaintenanceDenialAudit.pm|644'
        'backup_recovery_cli|bin/orm-backup-recovery.pl|/usr/local/cpanel/3rdparty/orm/bin/orm-backup-recovery.pl|755'
        'broker_backup_rate_ledger|src/Orm/Broker/BackupRateLedger.pm|/usr/local/cpanel/3rdparty/orm/lib/Orm/Broker/BackupRateLedger.pm|644'
        'broker_fleet_backup_job_store|src/Orm/Broker/FleetBackupJobStore.pm|/usr/local/cpanel/3rdparty/orm/lib/Orm/Broker/FleetBackupJobStore.pm|644'
        'fleet_backup_names_bin|bin/orm-fleet-backup-names.pl|/usr/local/cpanel/3rdparty/orm/bin/orm-fleet-backup-names.pl|755'
        'broker_fleet_backup_name_worker|src/Orm/Broker/FleetBackupNameWorker.pm|/usr/local/cpanel/3rdparty/orm/lib/Orm/Broker/FleetBackupNameWorker.pm|644'
        'fleet_backup_preflight_bin|bin/orm-fleet-backup-preflight.pl|/usr/local/cpanel/3rdparty/orm/bin/orm-fleet-backup-preflight.pl|755'
        'broker_fleet_backup_preflight_worker|src/Orm/Broker/FleetBackupPreflightWorker.pm|/usr/local/cpanel/3rdparty/orm/lib/Orm/Broker/FleetBackupPreflightWorker.pm|644'
        'fleet_backup_target_bin|bin/orm-fleet-backup-target.pl|/usr/local/cpanel/3rdparty/orm/bin/orm-fleet-backup-target.pl|755'
        'broker_fleet_backup_target_worker|src/Orm/Broker/FleetBackupTargetWorker.pm|/usr/local/cpanel/3rdparty/orm/lib/Orm/Broker/FleetBackupTargetWorker.pm|644'
        'fleet_backup_step_bin|bin/orm-fleet-backup-step.pl|/usr/local/cpanel/3rdparty/orm/bin/orm-fleet-backup-step.pl|755'
        'broker_fleet_backup_step_worker|src/Orm/Broker/FleetBackupStepWorker.pm|/usr/local/cpanel/3rdparty/orm/lib/Orm/Broker/FleetBackupStepWorker.pm|644'
        'native_install_ui|src/Orm/Backend/NativeInstall.php|/usr/local/cpanel/3rdparty/orm/src/Orm/Backend/NativeInstall.php|644'
        'native_install_cli|bin/native_package_cli.py|/usr/local/cpanel/3rdparty/orm/bin/native_package_cli.py|755'
        'native_install_journal|bin/native_package_journal.py|/usr/local/cpanel/3rdparty/orm/bin/native_package_journal.py|644'
        'native_install_verifier|bin/native_package_verifier.py|/usr/local/cpanel/3rdparty/orm/bin/native_package_verifier.py|644'
        'native_install_worker|bin/native_package_worker.py|/usr/local/cpanel/3rdparty/orm/bin/native_package_worker.py|644'
        'native_install_online_worker|bin/native_package_online_worker.py|/usr/local/cpanel/3rdparty/orm/bin/native_package_online_worker.py|644'
        'application_discovery|src/Orm/Cpanel/ApplicationDiscovery.php|/usr/local/cpanel/3rdparty/orm/src/Orm/Cpanel/ApplicationDiscovery.php|644'
        'hook_recovery_queue|src/Orm/Cpanel/HookRecoveryQueue.php|/usr/local/cpanel/3rdparty/orm/src/Orm/Cpanel/HookRecoveryQueue.php|644'
        'hook_recovery_cli|bin/orm-hook-recovery.php|/usr/local/cpanel/3rdparty/bin/orm-hook-recovery.php|755'
        'broker_podman_metrics_collector|src/Orm/Broker/PodmanMetricsCollector.pm|/usr/local/cpanel/3rdparty/orm/lib/Orm/Broker/PodmanMetricsCollector.pm|644'
        'podman_metrics_collector|bin/orm-podman-metrics-collect.pl|/usr/local/cpanel/3rdparty/orm/bin/orm-podman-metrics-collect.pl|755'
        'podman_metrics_service|packaging/systemd/orm-podman-metrics.service|/etc/systemd/system/orm-podman-metrics.service|644'
        'podman_metrics_timer|packaging/systemd/orm-podman-metrics.timer|/etc/systemd/system/orm-podman-metrics.timer|644'
        'fleet_backup_step_service|packaging/systemd/orm-fleet-backup-step.service|/etc/systemd/system/orm-fleet-backup-step.service|644'
        'fleet_backup_step_timer|packaging/systemd/orm-fleet-backup-step.timer|/etc/systemd/system/orm-fleet-backup-step.timer|644'
        'cpanel_group_icon|packaging/cpanel/icons/orm-cpanel-group-v4.svg|/usr/local/cpanel/base/frontend/jupiter/assets/application_icons/orm-cpanel-group-v4.svg|644'
        'cpanel_feature_icon_svg|packaging/cpanel/icons/orm-cpanel-feature-v4.svg|/usr/local/cpanel/base/frontend/jupiter/assets/application_icons/orm-cpanel-feature-v4.svg|644'
        'cpanel_feature_icon_png|packaging/cpanel/icons/orm-cpanel-feature-v4.png|/usr/local/cpanel/base/frontend/jupiter/assets/application_icons/orm-cpanel-feature-v4.png|644'
        'release_maintenance_shell|packaging/maintain-release.sh|/usr/local/cpanel/3rdparty/orm/packaging/maintain-release.sh|755'
        'release_maintenance_coordinator|bin/orm-maintenance-coordinator.pl|/usr/local/cpanel/3rdparty/orm/bin/orm-maintenance-coordinator.pl|755'
        'release_maintenance_journal|bin/orm-maintenance-journal.pl|/usr/local/cpanel/3rdparty/orm/bin/orm-maintenance-journal.pl|755'
        'release_maintenance_recovery|bin/orm-maintenance-recovery.pl|/usr/local/cpanel/3rdparty/orm/bin/orm-maintenance-recovery.pl|755'
        'release_recover_maintenance|packaging/recover-maintenance.sh|/usr/local/cpanel/3rdparty/orm/packaging/recover-maintenance.sh|755'
        'release_recover_uninstall_timer|packaging/recover-uninstall-timer.sh|/usr/local/cpanel/3rdparty/orm/packaging/recover-uninstall-timer.sh|755'
        'release_recover_uninstall|packaging/recover-uninstall.sh|/usr/local/cpanel/3rdparty/orm/packaging/recover-uninstall.sh|755'
        'release_remote_feed|src/Orm/Update/RemoteReleaseFeed.php|/usr/local/cpanel/3rdparty/orm/src/Orm/Update/RemoteReleaseFeed.php|644'
        'release_discovery_cli|bin/orm-release-discover.php|/usr/local/cpanel/3rdparty/orm/bin/orm-release-discover.php|755'
    )
    [[ -f "$candidate" && ! -L "$candidate" && -f "$installed" && ! -L "$installed" ]] || return 1
    cmp -s -- "$candidate" "$installed" && return 0
    while IFS= read -r line; do
        grep -Fxq -- "$line" "$installed" && continue
        added_row=0
        for approved in "${approved_additions[@]}"; do
            if [[ "$line" == "$approved" ]]; then added_row=1; break; fi
        done
        [[ "$added_row" -eq 1 && "$(grep -Fxc -- "$line" "$candidate")" == 1 ]] || return 1
        added_rows+=("$line")
    done <"$candidate"
    ((${#added_rows[@]} > 0)) || return 1
    cmp -s -- <(grep -Fvx -f <(printf '%s\n' "${added_rows[@]}") "$candidate") "$installed"
}

orm_legacy_managed_v1_expected_manifest() {
    local key source target mode digest
    printf 'orm-install-manifest-v1\n'
    while IFS='|' read -r key source target mode digest; do
        printf '%s|%s|%s\n' "$key" "$mode" "$digest"
    done < <(orm_legacy_managed_v1_file_map)
}

orm_safe_root_owned_parent_chain() {
    local parent owner mode mode_bits
    parent="$(dirname -- "$1")"
    while [[ "$parent" != / ]]; do
        [[ -d "$parent" && ! -L "$parent" ]] || return 1
        owner="$(stat -c '%u' -- "$parent")" || return 1
        mode="$(stat -c '%a' -- "$parent")" || return 1
        [[ "$owner" == 0 && "$mode" =~ ^[0-7]{3,4}$ ]] || return 1
        mode_bits=$((8#$mode))
        if (( (mode_bits & 0022) != 0 && (mode_bits & 01000) == 0 )); then return 1; fi
        parent="$(dirname -- "$parent")"
    done
}

orm_prepare_maintenance_admission() {
    local state_root="${1:-$ORM_UPDATE_STATE_ROOT}" parent component rest lock_path metadata
    local -a components=()
    [[ "$state_root" == /* && "$state_root" != *//* ]] || return 1
    rest="${state_root#/}"
    IFS='/' read -r -a components <<<"$rest"
    for component in "${components[@]}"; do
        [[ "$component" != . && "$component" != .. ]] || return 1
    done

    parent="$(dirname -- "$state_root")"
    if [[ ! -e "$parent" && ! -L "$parent" ]]; then
        install -d -o root -g root -m 0711 -- "$parent" || return 1
    fi
    orm_safe_root_owned_parent_chain "$state_root" || return 1
    if [[ ! -e "$state_root" && ! -L "$state_root" ]]; then
        install -d -o root -g root -m 0700 -- "$state_root" || return 1
    fi
    [[ -d "$state_root" && ! -L "$state_root" \
        && "$(stat -c '%u:%g:%a' -- "$state_root" 2>/dev/null)" == 0:0:700 ]] || return 1

    lock_path="$state_root/maintenance.lock"
    if [[ ! -e "$lock_path" && ! -L "$lock_path" ]]; then
        install -o root -g root -m 0600 -- /dev/null "$lock_path" || return 1
    fi
    [[ -f "$lock_path" && ! -L "$lock_path" ]] || return 1
    metadata="$(stat -c '%u:%g:%a:%h:%s' -- "$lock_path" 2>/dev/null)" || return 1
    [[ "$metadata" == '0:0:600:1:0' ]] || return 1
    [[ ! -e "$state_root/maintenance.json" && ! -L "$state_root/maintenance.json" ]]
}

# Lifecycle lock must already be held. Keep this descriptor open until exit so
# broker submissions cannot race a direct signed apply or recovery Store audit.
orm_verify_lifecycle_ownership() {
    local life_fd life_named life_opened
    [[ "${ORM_LIFECYCLE_LOCK_HELD:-0}" == 1 ]] || return 1
    life_fd="${ORM_LIFECYCLE_LOCK_FD:-}"
    [[ "$life_fd" =~ ^[0-9]+$ && -f "$ORM_LIFECYCLE_LOCK" && ! -L "$ORM_LIFECYCLE_LOCK" ]] || return 1
    life_named="$(stat -Lc '%u:%g:%a:%h:%d:%i:%f' -- "$ORM_LIFECYCLE_LOCK" 2>/dev/null)" || return 1
    life_opened="$(stat -Lc '%u:%g:%a:%h:%d:%i:%f' -- "/proc/$$/fd/$life_fd" 2>/dev/null)" || return 1
    orm_lifecycle_lock_identity_is_safe "$life_named" "$life_opened" || return 1
    flock -x -n "$life_fd"
}

orm_acquire_direct_maintenance_admission() {
    local state_root="${1:-$ORM_UPDATE_STATE_ROOT}" path fd named opened
    orm_verify_lifecycle_ownership || return 1
    orm_prepare_maintenance_admission "$state_root" || return 1
    path="$state_root/maintenance.lock"
    exec {fd}<>"$path" || return 1
    named="$(stat -c '%d:%i:%u:%g:%a:%h:%s' -- "$path" 2>/dev/null)" || { exec {fd}>&-; return 1; }
    opened="$(stat -Lc '%d:%i:%u:%g:%a:%h:%s' -- "/proc/$$/fd/$fd" 2>/dev/null)" || { exec {fd}>&-; return 1; }
    if [[ -L "$path" || "$named" != "$opened" || "$named" != *':0:0:600:1:0' ]] \
        || ! flock -x -n "$fd"; then
        exec {fd}>&-
        return 1
    fi
    [[ ! -e "$state_root/maintenance.json" && ! -L "$state_root/maintenance.json"
        && ! -L "$path" && "$(stat -c '%d:%i:%u:%g:%a:%h:%s' -- "$path" 2>/dev/null)" == "$opened" ]] \
        || { exec {fd}>&-; return 1; }
    ORM_DIRECT_MAINTENANCE_ADMISSION_FD="$fd"
}

# Only after package writes finish, let the restored broker bind its socket.
# Lock conversion is not atomic. Keep lifecycle ownership and the durable
# request/worker fence across the handoff, even if conversion fails.
orm_uninstall_share_broker_admission() {
    local fd="${ORM_DIRECT_MAINTENANCE_ADMISSION_FD:-}" path="$ORM_UPDATE_STATE_ROOT/maintenance.lock"
    local named opened
    orm_verify_lifecycle_ownership || return 1
    [[ "$fd" =~ ^[0-9]+$ && -f "$path" && ! -L "$path" ]] || return 1
    orm_uninstall_transaction_read || return 1
    named="$(stat -c '%d:%i:%u:%g:%a:%h:%s' -- "$path")" || return 1
    opened="$(stat -Lc '%d:%i:%u:%g:%a:%h:%s' -- "/proc/$$/fd/$fd")" || return 1
    [[ "$named" == "$opened" && "$named" == *':0:0:600:1:0' ]] || return 1
    flock -s -n "$fd" || return 1
    [[ ! -L "$path" && "$(stat -c '%d:%i:%u:%g:%a:%h:%s' -- "$path")" == "$opened" \
        && ! -e "$ORM_UPDATE_STATE_ROOT/maintenance.json" && ! -L "$ORM_UPDATE_STATE_ROOT/maintenance.json" ]]
}

# A retained signed transaction may be rolled back while maintenance is
# recovery-required. Unlike direct admission, this requires an existing marker
# and never creates or removes maintenance state. Keep the descriptor open
# through the complete file rollback.
orm_acquire_retained_recovery_admission() {
    local state_root="${1:-$ORM_UPDATE_STATE_ROOT}" path fd named opened life_fd life_named life_opened owner_pid="$BASHPID"
    [[ "${ORM_LIFECYCLE_LOCK_HELD:-0}" == 1 ]] || return 1
    life_fd="${ORM_LIFECYCLE_LOCK_FD:-}"
    [[ "$life_fd" =~ ^[0-9]+$ && -f "$ORM_LIFECYCLE_LOCK" && ! -L "$ORM_LIFECYCLE_LOCK" ]] || return 1
    life_named="$(stat -Lc '%u:%g:%a:%h:%d:%i:%f' -- "$ORM_LIFECYCLE_LOCK" 2>/dev/null)" || return 1
    life_opened="$(stat -Lc '%u:%g:%a:%h:%d:%i:%f' -- "/proc/$owner_pid/fd/$life_fd" 2>/dev/null)" || return 1
    orm_lifecycle_lock_identity_is_safe "$life_named" "$life_opened" || return 1
    flock -x -n "$life_fd" || return 1
    orm_safe_root_owned_parent_chain "$state_root" || return 1
    [[ -d "$state_root" && ! -L "$state_root" \
        && "$(stat -c '%u:%g:%a' -- "$state_root" 2>/dev/null)" == 0:0:700 ]] || return 1
    [[ -f "$state_root/maintenance.json" && ! -L "$state_root/maintenance.json" ]] || return 1
    path="$state_root/maintenance.lock"
    [[ -f "$path" && ! -L "$path" \
        && "$(stat -c '%u:%g:%a:%h:%s' -- "$path" 2>/dev/null)" == '0:0:600:1:0' ]] || return 1
    exec {fd}<>"$path" || return 1
    named="$(stat -c '%d:%i:%u:%g:%a:%h:%s' -- "$path" 2>/dev/null)" || { exec {fd}>&-; return 1; }
    opened="$(stat -Lc '%d:%i:%u:%g:%a:%h:%s' -- "/proc/$owner_pid/fd/$fd" 2>/dev/null)" || { exec {fd}>&-; return 1; }
    if [[ -L "$path" || "$named" != "$opened" || "$named" != *':0:0:600:1:0' ]] \
        || ! flock -x -n "$fd"; then
        exec {fd}>&-
        return 1
    fi
    [[ -f "$state_root/maintenance.json" && ! -L "$state_root/maintenance.json" \
        && ! -L "$path" && "$(stat -c '%d:%i:%u:%g:%a:%h:%s' -- "$path" 2>/dev/null)" == "$opened" ]] \
        || { exec {fd}>&-; return 1; }
    ORM_RETAINED_RECOVERY_ADMISSION_FD="$fd"
}

orm_validate_legacy_managed_v1_instance_roots() {
    local path owner mode
    for path in "$ORM_INSTANCE_ROOT" "$ORM_INSTANCE_DATA"; do
        orm_safe_root_owned_parent_chain "$path" || return 1
        [[ ! -L "$path" ]] || return 1
        [[ ! -e "$path" ]] && continue
        [[ -d "$path" ]] || return 1
        owner="$(stat -c '%u' -- "$path")" || return 1
        mode="$(stat -c '%a' -- "$path")" || return 1
        [[ "$owner" == 0 && "$mode" == 711 ]] || return 1
    done
}

orm_record_upgrade_created_managed_directories() {
    local baseline="$1" recorded="$2" path identity changed=0
    [[ -f "$baseline" && ! -L "$baseline" && -f "$recorded" && ! -L "$recorded" ]] || return 1
    while IFS= read -r path; do
        [[ "$path" == "$ORM_3RDPARTY/"* ]] || return 1
        grep -Fxq -- "$path" "$baseline" && continue
        grep -Fq -- "$path|" "$recorded" && continue
        identity="$(stat -c '%d:%i:%u:%g:%a' -- "$path")" || return 1
        printf '%s|%s\n' "$path" "$identity" >>"$recorded" || return 1
        sync -f "$recorded" || return 1
        changed=1
    done < <(find "$ORM_3RDPARTY" -mindepth 1 -type d -print)
    if [[ "$changed" == 1 && -n "${ORM_LEGACY_UPGRADE_PHASE:-}" ]] \
        && declare -F write_upgrade_journal >/dev/null; then
        write_upgrade_journal "$ORM_LEGACY_UPGRADE_PHASE"
    fi
}

orm_remove_upgrade_created_managed_directories() {
    local recorded="$1" path identity actual
    [[ -f "$recorded" && ! -L "$recorded" ]] || return 1
    while IFS='|' read -r path identity; do
        [[ "$path" == "$ORM_3RDPARTY/"* \
            && "$identity" =~ ^[0-9]+:[0-9]+:0:0:[0-7]{3,4}$ ]] || return 1
        [[ ! -e "$path" && ! -L "$path" ]] && continue
        [[ -d "$path" && ! -L "$path" ]] || return 1
        actual="$(stat -c '%d:%i:%u:%g:%a' -- "$path")" || return 1
        [[ "$actual" == "$identity" ]] || return 1
        rmdir -- "$path" || return 1
    done < <(LC_ALL=C sort -t'|' -k1,1r -- "$recorded")
}

orm_prepare_upgrade_instance_directories() {
    local path identity
    ORM_CREATED_INSTANCE_ROOTS=()
    for path in "$ORM_INSTANCE_ROOT" "$ORM_INSTANCE_DATA"; do
        if [[ -e "$path" ]]; then
            [[ -d "$path" && ! -L "$path" \
                && "$(stat -c '%u:%a' -- "$path")" == 0:711 ]] \
                || orm_die 'an existing instance data root changed after preflight.'
            continue
        fi
        [[ ! -L "$path" ]] || orm_die 'an unsafe instance data root appeared after preflight.'
        mkdir -m 0711 -- "$path" || orm_die 'could not create an ORM runtime directory.'
        identity="$(stat -c '%d:%i:%u:%a' -- "$path")" || orm_die 'could not verify a new ORM runtime directory.'
        ORM_CREATED_INSTANCE_ROOTS+=("$path|$identity")
        orm_note_upgrade_created_path instance "$path" "$identity" \
            || orm_die "could not durably record the created runtime directory: $path"
        chown root:root -- "$path" || orm_die 'could not secure an ORM runtime directory.'
        chmod 0711 -- "$path" || orm_die 'could not set private traversal permissions on an ORM runtime directory.'
    done
}

orm_validate_legacy_managed_v1() {
    local manifest="$ORM_INSTALL_MANIFEST" baseline="$ORM_PACKAGE_ROOT/legacy/managed-v1/install.manifest"
    local key source target mode expected_digest actual_digest owner manifest_mode count=0
    local expected_inventory actual_inventory expected_cpanel_file actual_cpanel_files
    local -A targets=()
    [[ -f "$baseline" && ! -L "$baseline" ]] || return 1
    [[ -f "$manifest" && ! -L "$manifest" ]] || return 1
    owner="$(stat -c '%u' -- "$manifest")" || return 1
    manifest_mode="$(stat -c '%a' -- "$manifest")" || return 1
    [[ "$owner" == 0 && "$manifest_mode" == 600 ]] || return 1
    cmp -s -- "$baseline" "$manifest" \
        && cmp -s -- "$baseline" <(orm_legacy_managed_v1_expected_manifest) || return 1

    while IFS='|' read -r key source target mode expected_digest; do
        [[ -n "$key" && -z "${targets[$target]+present}" ]] || return 1
        orm_safe_root_owned_parent_chain "$target" || return 1
        [[ -f "$target" && ! -L "$target" ]] || return 1
        [[ "$(stat -c '%u' -- "$target")" == 0 \
            && "$(stat -c '%a' -- "$target")" == "$mode" ]] || return 1
        actual_digest="$(sha256sum -- "$target" | awk '{print $1}')" || return 1
        [[ "$actual_digest" == "$expected_digest" ]] || return 1
        targets[$target]=1
        ((count += 1))
    done < <(orm_legacy_managed_v1_file_map)
    [[ "$count" -eq 28 ]] || return 1

    expected_inventory="$(
        printf '%s\n' "$manifest"
        while IFS='|' read -r key source target mode expected_digest; do
            [[ "$target" == "$ORM_3RDPARTY/"* ]] || continue
            printf '%s\n' "$target"
            parent="$(dirname -- "$target")"
            while [[ "$parent" == "$ORM_3RDPARTY/"* ]]; do
                printf '%s\n' "$parent"
                parent="$(dirname -- "$parent")"
            done
        done < <(orm_legacy_managed_v1_file_map)
    )"
    actual_inventory="$(find "$ORM_3RDPARTY" -mindepth 1 -print | LC_ALL=C sort)" || return 1
    expected_inventory="$(printf '%s\n' "$expected_inventory" | LC_ALL=C sort -u)"
    [[ "$actual_inventory" == "$expected_inventory" ]] || return 1

    expected_cpanel_file="$ORM_CPanel_LIVE/index.live.php"
    [[ -d "$ORM_CPanel_LIVE" && ! -L "$ORM_CPanel_LIVE" ]] || return 1
    actual_cpanel_files="$(find "$ORM_CPanel_LIVE" -mindepth 1 -print | LC_ALL=C sort)" || return 1
    [[ "$actual_cpanel_files" == "$expected_cpanel_file" ]] || return 1
    orm_validate_legacy_managed_v1_instance_roots || return 1
}

orm_write_install_manifest() {
    local destination="$1" key source target mode digest owner temporary version
    version="$(orm_read_package_version)" || orm_die 'the package version file is missing or invalid.'
    temporary="${destination}.tmp.$$"
    (umask 077; printf 'orm-install-manifest-v3\nversion|%s\n' "$version" >"$temporary") \
        || orm_die 'could not create the ORM install manifest.'
    while IFS='|' read -r key source target mode; do
        [[ -f "$target" && ! -L "$target" ]] || orm_die "cannot manifest an unsafe installed file: $target"
        owner="$(stat -c '%u' -- "$target")" || orm_die "could not verify installed file owner: $target"
        [[ "$owner" == 0 ]] || orm_die "installed file is not root-owned: $target"
        [[ "$(stat -c '%a' -- "$target")" == "$mode" ]] || orm_die "installed file mode does not match the package: $target"
        digest="$(sha256sum -- "$target" | awk '{print $1}')" || orm_die "could not hash installed file: $target"
        printf '%s|%s|%s|%s\n' "$key" "$mode" "$digest" "$target" >>"$temporary"
    done < <(orm_package_file_map)
    chmod 0600 -- "$temporary"
    chown root:root -- "$temporary"
    sync -- "$temporary" || orm_die 'could not durably flush the ORM install manifest.'
    mv -f -- "$temporary" "$destination"
    sync -f "$(dirname -- "$destination")" \
        || orm_die 'could not durably flush the ORM install manifest directory.'
}

orm_adopt_current_install_manifest() {
    local manifest="$1" header installed_version package_version temporary
    [[ -f "$manifest" && ! -L "$manifest" ]] || return 1
    header="$(head -n 1 -- "$manifest")" || return 1
    case "$header" in
        orm-install-manifest-v1) ;;
        orm-install-manifest-v2)
            installed_version="$(orm_install_manifest_version "$manifest")" || return 1
            package_version="$(orm_read_package_version)" || return 1
            [[ "$installed_version" == "$package_version" ]] || return 1
            ;;
        *) return 1 ;;
    esac
    orm_validate_install_manifest "$manifest" || return 1
    orm_installed_files_match_current_package || return 1
    temporary="$(mktemp "$(dirname -- "$manifest")/.orm-adopt-manifest.XXXXXXXX")" || return 1
    if ! (orm_write_install_manifest "$temporary") || ! orm_validate_install_manifest "$temporary"; then
        rm -f -- "$temporary" "$temporary.tmp.$$"
        return 1
    fi
    if ! mv -f -- "$temporary" "$manifest"; then
        rm -f -- "$temporary"
        return 1
    fi
    sync -f "$(dirname -- "$manifest")" || return 1
}

orm_installed_files_match_current_package() {
    local key source target mode installed_mode owner
    while IFS='|' read -r key source target mode; do
        [[ -f "$source" && ! -L "$source" && -f "$target" && ! -L "$target" ]] || return 1
        owner="$(stat -c '%u' -- "$target")" || return 1
        installed_mode="$(stat -c '%a' -- "$target")" || return 1
        [[ "$owner" == 0 && "$installed_mode" == "$mode" ]] || return 1
        if [[ "$key" == whm_appconfig ]]; then
            orm_appconfig_matches_package "$target" || return 1
            continue
        fi
        cmp -s -- "$source" "$target" || return 1
    done < <(orm_package_file_map)
}

orm_installation_matches_current_package() {
    local key source target path owner mode
    [[ -f "$ORM_INSTALL_MANIFEST" && ! -L "$ORM_INSTALL_MANIFEST" ]] || return 1
    orm_validate_install_manifest "$ORM_INSTALL_MANIFEST" || return 1
    orm_installed_files_match_current_package || return 1
    orm_current_install_directory_inventory_matches || return 1
    while IFS='|' read -r key source target mode; do
        orm_safe_root_owned_parent_chain "$target" || return 1
    done < <(orm_package_file_map)
    orm_registration_state || return 1
    for path in "$ORM_INSTANCE_ROOT" "$ORM_INSTANCE_DATA"; do
        [[ -d "$path" && ! -L "$path" ]] || return 1
        owner="$(stat -c '%u' -- "$path")" || return 1
        mode="$(stat -c '%a' -- "$path")" || return 1
        [[ "$owner" == 0 && "$mode" == 711 ]] || return 1
    done
}

orm_current_install_directory_inventory_matches() {
    local key source target mode parent expected_inventory actual_inventory expected_cpanel_file actual_cpanel_inventory
    expected_inventory="$(
        printf '%s\n' "$ORM_INSTALL_MANIFEST"
        while IFS='|' read -r key source target mode; do
            [[ "$target" == "$ORM_3RDPARTY/"* ]] || continue
            printf '%s\n' "$target"
            parent="$(dirname -- "$target")"
            while [[ "$parent" == "$ORM_3RDPARTY/"* ]]; do
                printf '%s\n' "$parent"
                parent="$(dirname -- "$parent")"
            done
        done < <(orm_package_file_map)
    )" || return 1
    actual_inventory="$(find "$ORM_3RDPARTY" -xdev -mindepth 1 -print | LC_ALL=C sort)" || return 1
    expected_inventory="$(printf '%s\n' "$expected_inventory" | LC_ALL=C sort -u)" || return 1
    [[ "$actual_inventory" == "$expected_inventory" ]] || return 1

    expected_cpanel_file="$ORM_CPanel_LIVE/index.live.php"
    [[ -d "$ORM_CPanel_LIVE" && ! -L "$ORM_CPanel_LIVE" ]] || return 1
    actual_cpanel_inventory="$(find "$ORM_CPanel_LIVE" -xdev -mindepth 1 -print | LC_ALL=C sort)" || return 1
    [[ "$actual_cpanel_inventory" == "$expected_cpanel_file" ]]
}

orm_installation_is_absent() {
    local key source target mode status
    while IFS='|' read -r key source target mode; do
        [[ ! -e "$target" && ! -L "$target" ]] || return 1
    done < <(orm_package_file_map)
    [[ ! -e "$ORM_INSTALL_MANIFEST" && ! -L "$ORM_INSTALL_MANIFEST" \
        && ! -e "$ORM_APPCONFIG" && ! -L "$ORM_APPCONFIG" ]] || return 1
    if orm_registration_state; then
        return 1
    else
        status=$?
        [[ "$status" -eq 1 ]] || return 1
    fi
}

orm_validate_install_manifest() {
    local manifest="$1" validation_mode="${2:-strict}" key source target mode expected_digest actual_digest owner manifest_mode file_owner file_mode header version records_start recorded_target extra expected_target expected_mode release_version_path=''
    local -a installed_version_lines=()
    local -A recorded=() expected=() expected_targets=()
    [[ "$validation_mode" == strict || "$validation_mode" == allow-known-subset ]] || return 1
    [[ -f "$manifest" && ! -L "$manifest" ]] || return 1
    owner="$(stat -c '%u' -- "$manifest")" || return 1
    manifest_mode="$(stat -c '%a' -- "$manifest")" || return 1
    [[ "$owner" == 0 && "$manifest_mode" == 600 ]] || return 1
    header="$(head -n 1 -- "$manifest")"
    case "$header" in
        orm-install-manifest-v1) records_start=2 ;;
        orm-install-manifest-v2|orm-install-manifest-v3)
            IFS='|' read -r key version < <(sed -n '2p' -- "$manifest")
            [[ "$key" == version ]] && orm_valid_version "$version" || return 1
            records_start=3
            ;;
        *) return 1 ;;
    esac
    [[ "$validation_mode" != allow-known-subset || "$header" == orm-install-manifest-v3 ]] || return 1
    while IFS='|' read -r key mode expected_digest recorded_target extra; do
        [[ "$key" =~ ^[a-z_]+$ && "$mode" =~ ^[0-7]{3,4}$ && "$expected_digest" =~ ^[a-f0-9]{64}$ && -z "${extra:-}" ]] || return 1
        if [[ "$header" == orm-install-manifest-v3 ]]; then
            [[ "$recorded_target" == /* && "$recorded_target" != *'|'* ]] || return 1
        else
            [[ -z "${recorded_target:-}" ]] || return 1
        fi
        [[ -z "${recorded[$key]+present}" ]] || return 1
        recorded[$key]="$mode|$expected_digest|${recorded_target:-}"
    done < <(tail -n +"$records_start" -- "$manifest")
    [[ "${#recorded[@]}" -gt 0 ]] || return 1
    while IFS='|' read -r key source target mode; do
        [[ -z "${expected[$key]+present}" && -z "${expected_targets[$target]+present}" ]] || return 1
        expected[$key]="$target|$mode"
        expected_targets[$target]=1
        [[ "$key" != release_version ]] || release_version_path="$target"
        orm_safe_target_parent_chain "$target" || return 1
    done < <(orm_package_file_map)
    for key in "${!recorded[@]}"; do
        [[ -n "${expected[$key]+present}" ]] || return 1
        IFS='|' read -r expected_target expected_mode <<<"${expected[$key]}"
        IFS='|' read -r file_mode expected_digest recorded_target <<<"${recorded[$key]}"
        if [[ "$header" == orm-install-manifest-v3 ]]; then
            [[ "$recorded_target" == "$expected_target" ]] || return 1
        fi
        [[ "$file_mode" == "$expected_mode" && -f "$expected_target" && ! -L "$expected_target" ]] || return 1
        file_owner="$(stat -c '%u' -- "$expected_target")" || return 1
        [[ "$file_owner" == 0 ]] || return 1
        [[ "$(stat -c '%a' -- "$expected_target")" == "$expected_mode" ]] || return 1
        actual_digest="$(sha256sum -- "$expected_target" | awk '{print $1}')" || return 1
        [[ "$actual_digest" == "$expected_digest" ]] || return 1
    done
    if [[ "$header" != orm-install-manifest-v1 && -n "$release_version_path" ]]; then
        [[ -f "$release_version_path" && ! -L "$release_version_path" ]] || return 1
        mapfile -t installed_version_lines <"$release_version_path" || return 1
        [[ "${#installed_version_lines[@]}" -eq 1 && "${installed_version_lines[0]}" == "$version" ]] || return 1
    fi
    if [[ "$validation_mode" == strict ]]; then
        [[ "${#recorded[@]}" -eq "${#expected[@]}" ]]
    else
        [[ "${#recorded[@]}" -le "${#expected[@]}" ]]
    fi
}

orm_valid_version() {
    local version="${1:-}"
    "$ORM_PERL" -e '
        my $version = shift // q{};
        my $number = qr/(?:0|[1-9][0-9]*)/;
        my $prerelease = qr/(?:$number|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*)/;
        exit($version =~ /\A$number\.$number\.$number(?:-$prerelease(?:\.$prerelease)*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?\z/ ? 0 : 1);
    ' "$version"
}

orm_read_package_version() {
    local version
    [[ -f "$ORM_VERSION_FILE" && ! -L "$ORM_VERSION_FILE" ]] || return 1
    IFS= read -r version <"$ORM_VERSION_FILE" || return 1
    orm_valid_version "$version" || return 1
    [[ "$(wc -l <"$ORM_VERSION_FILE" | tr -d '[:space:]')" == 1 ]] || return 1
    printf '%s\n' "$version"
}

orm_install_manifest_version() {
    local manifest="$1" header key version
    [[ -f "$manifest" && ! -L "$manifest" ]] || return 1
    header="$(head -n 1 -- "$manifest")"
    case "$header" in
        orm-install-manifest-v1) return 0 ;;
        orm-install-manifest-v2|orm-install-manifest-v3)
            IFS='|' read -r key version < <(sed -n '2p' -- "$manifest")
            [[ "$key" == version ]] && orm_valid_version "$version" || return 1
            printf '%s\n' "$version"
            ;;
        *) return 1 ;;
    esac
}

orm_require_root_and_platform() {
    [[ "$(id -u)" -eq 0 ]] || orm_die 'run this script as root.'
    [[ "$(uname -s)" == Linux ]] || orm_die 'cPanel & WHM installation is supported only on Linux.'
    [[ -x "$ORM_INSTALL_PLUGIN" && -x "$ORM_UNINSTALL_PLUGIN" ]] || orm_die 'cPanel plugin lifecycle scripts were not found.'
    [[ -x "$ORM_REGISTER_APPCONFIG" && -x "$ORM_UNREGISTER_APPCONFIG" && -x "$ORM_IS_REGISTERED" ]] || orm_die 'WHM AppConfig lifecycle scripts were not found.'
    [[ -x "$ORM_PERL" && -x "$ORM_SYSTEMCTL" ]] || orm_die 'Perl or systemd is required for the ORM identity broker.'
    [[ -f "$ORM_CPANEL_ROOT/php/WHM.php" && -f "$ORM_CPANEL_ROOT/php/cpanel.php" ]] || orm_die 'expected cPanel PHP interface files were not found.'
}

orm_require_provider_event_tls() {
    "$ORM_PERL" -MIO::Socket::SSL -e 1 >/dev/null 2>&1 \
        || orm_die 'the provider event worker requires the IO::Socket::SSL Perl module.'
}

orm_make_cpanel_archive() {
    local destination="$1"
    local stage
    stage="$(mktemp -d "${TMPDIR:-/tmp}/orm-cpanel.XXXXXXXX")"
    if ! mkdir -p "$stage/orm" \
        || ! install -m 0644 "$ORM_PACKAGE_ROOT/cpanel/install.json" "$stage/orm/install.json" \
        || ! install -m 0644 "$ORM_PACKAGE_ROOT/cpanel/icons/orm-cpanel-group-v4.svg" "$stage/orm/orm-cpanel-group-v4.svg" \
        || ! install -m 0644 "$ORM_PACKAGE_ROOT/cpanel/icons/orm-cpanel-group-v4.png" "$stage/orm/orm-cpanel-group-v4.png" \
        || ! install -m 0644 "$ORM_PACKAGE_ROOT/cpanel/icons/orm-cpanel-feature-v4.svg" "$stage/orm/orm-cpanel-feature-v4.svg" \
        || ! install -m 0644 "$ORM_PACKAGE_ROOT/cpanel/icons/orm-cpanel-feature-v4.png" "$stage/orm/orm-cpanel-feature-v4.png" \
        || ! tar -czf "$destination" -C "$stage/orm" install.json orm-cpanel-group-v4.svg orm-cpanel-group-v4.png orm-cpanel-feature-v4.svg orm-cpanel-feature-v4.png; then
        rm -rf -- "$stage"
        return 1
    fi
    rm -rf -- "$stage"
}

orm_install_cpanel_plugin_registration() (
    # install_plugin creates dynamicui and Feature Manager metadata that cPanel
    # reads as the account user. Do not inherit the lifecycle lock's 077 umask.
    umask 022
    "$ORM_INSTALL_PLUGIN" "$@"
)

orm_make_legacy_identity_v1_cpanel_archive() {
    local destination="$1" legacy="$ORM_PACKAGE_ROOT/legacy/identity-v1/cpanel" stage
    stage="$(mktemp -d "${TMPDIR:-/tmp}/orm-cpanel-legacy.XXXXXXXX")"
    if ! mkdir -p "$stage/orm" \
        || ! install -m 0644 "$legacy/install.json" "$stage/orm/install.json" \
        || ! install -m 0644 "$legacy/icons/orm-group.svg" "$stage/orm/orm-group.svg" \
        || ! install -m 0644 "$legacy/icons/orm-feature.svg" "$stage/orm/orm-feature.svg" \
        || ! tar -czf "$destination" -C "$stage/orm" install.json orm-group.svg orm-feature.svg; then
        rm -rf -- "$stage"
        return 1
    fi
    rm -rf -- "$stage"
}

orm_make_legacy_managed_v1_cpanel_archive() {
    local destination="$1" legacy="$ORM_PACKAGE_ROOT/legacy/managed-v1/cpanel" stage
    stage="$(mktemp -d "${TMPDIR:-/tmp}/orm-cpanel-managed-legacy.XXXXXXXX")"
    if ! mkdir -p "$stage/orm" \
        || ! install -m 0644 "$legacy/install.json" "$stage/orm/install.json" \
        || ! install -m 0644 "$legacy/orm-group.svg" "$stage/orm/orm-group.svg" \
        || ! install -m 0644 "$legacy/orm-feature.svg" "$stage/orm/orm-feature.svg" \
        || ! tar -czf "$destination" -C "$stage/orm" install.json orm-group.svg orm-feature.svg; then
        rm -rf -- "$stage"
        return 1
    fi
    rm -rf -- "$stage"
}

orm_registration_state() {
    local result
    result="$("$ORM_IS_REGISTERED" whostmgr open_redis_manager 2>/dev/null)" || return 2
    case "$result" in
        1) return 0 ;;
        0) return 1 ;;
        *) return 2 ;;
    esac
}

orm_install_paths_are_clear() {
    local path unit_state source target mode key registration_status instance_check
    while IFS='|' read -r key source target mode; do
        orm_safe_target_parent_chain "$target" || orm_die "refusing an unsafe target directory: $(dirname -- "$target")"
        [[ ! -e "$target" && ! -L "$target" ]] || orm_die "refusing to overwrite existing path: $target"
    done < <(orm_package_file_map)
    path="$ORM_INSTALL_MANIFEST"
    [[ ! -e "$path" && ! -L "$path" ]] || orm_die "refusing to overwrite existing path: $path"
    path="$ORM_APPCONFIG"
    [[ ! -e "$path" && ! -L "$path" ]] || orm_die "refusing to overwrite existing path: $path"
    if [[ -e "$ORM_INSTANCE_ROOT" || -L "$ORM_INSTANCE_ROOT" \
        || -e "$ORM_INSTANCE_DATA" || -L "$ORM_INSTANCE_DATA" ]]; then
        instance_check=0
        orm_instances_exist || instance_check=$?
        [[ "$instance_check" -eq 0 || "$instance_check" -eq 1 ]] \
            || orm_die 'existing ORM instance metadata and data roots are incomplete or unsafe; refusing to install.'
    fi
    unit_state="$("$ORM_SYSTEMCTL" list-unit-files --no-legend --no-pager orm-broker.service 2>/dev/null || true)"
    [[ -z "$unit_state" ]] || orm_die 'an orm-broker.service unit already exists; refusing to replace it.'
    if orm_registration_state; then
        orm_die 'the WHM AppConfig application is already registered.'
    else
        registration_status=$?
        [[ "$registration_status" -eq 1 ]] || orm_die 'could not safely verify WHM AppConfig registration.'
    fi
}

orm_prepare_instance_directories() {
    local path identity existing_state=0
    ORM_CREATED_INSTANCE_ROOTS=()
    if [[ -e "$ORM_INSTANCE_ROOT" || -L "$ORM_INSTANCE_ROOT" \
        || -e "$ORM_INSTANCE_DATA" || -L "$ORM_INSTANCE_DATA" ]]; then
        orm_instances_exist || existing_state=$?
        [[ "$existing_state" -eq 0 || "$existing_state" -eq 1 ]] \
            || orm_die 'existing ORM instance roots changed after preflight; refusing to use them.'
        return 0
    fi
    for path in "$ORM_INSTANCE_ROOT" "$ORM_INSTANCE_DATA"; do
        [[ ! -e "$path" && ! -L "$path" ]] || orm_die "refusing to replace an existing ORM runtime path: $path"
        mkdir -m 0711 -- "$path" || orm_die "could not create the ORM runtime directory: $path"
        identity="$(stat -c '%d:%i:%u:%a' -- "$path")" || orm_die "could not verify the new ORM runtime directory: $path"
        ORM_CREATED_INSTANCE_ROOTS+=("$path|$identity")
        orm_note_upgrade_created_path instance "$path" "$identity" \
            || orm_die "could not durably record the created runtime directory: $path"
        chown root:root -- "$path" || orm_die "could not secure the ORM runtime directory: $path"
        chmod 0711 -- "$path" || orm_die "could not set private traversal permissions on: $path"
    done
}

orm_prepare_provider_event_storage() {
    local path owner mode identity
    ORM_CREATED_PROVIDER_EVENT_PATHS=()
    for path in "$ORM_PROVIDER_EVENTS_ROOT" "$ORM_PROVIDER_EVENTS_OUTBOX"; do
        if [[ ! -e "$path" && ! -L "$path" ]]; then
            mkdir -m 0700 -- "$path" || orm_die "could not create the provider event directory: $path"
            identity="$(stat -c '%d:%i' -- "$path")" || orm_die "could not identify the provider event directory: $path"
            ORM_CREATED_PROVIDER_EVENT_PATHS+=("$path|$identity|directory")
            orm_note_upgrade_created_path provider_directory "$path" "$identity" \
                || orm_die "could not durably record the created provider event directory: $path"
            chown root:root -- "$path" || orm_die "could not secure the provider event directory: $path"
            chmod 0700 -- "$path" || orm_die "could not set provider event directory permissions: $path"
        fi
        [[ -d "$path" && ! -L "$path" ]] || orm_die "provider event storage path is unsafe: $path"
        owner="$(stat -c '%u' -- "$path")" || orm_die "could not inspect provider event storage: $path"
        mode="$(stat -c '%a' -- "$path")" || orm_die "could not inspect provider event storage mode: $path"
        [[ "$owner" == 0 && "$mode" == 700 ]] || orm_die "provider event storage must be root-owned mode 0700: $path"
    done
    if [[ ! -e "$ORM_PROVIDER_EVENTS_CONFIG" && ! -L "$ORM_PROVIDER_EVENTS_CONFIG" ]]; then
        local temporary
        temporary="$(mktemp "$(dirname -- "$ORM_PROVIDER_EVENTS_CONFIG")/.orm-provider-events.XXXXXXXX")" \
            || orm_die 'could not create the default provider event configuration.'
        identity="$(stat -c '%d:%i' -- "$temporary")" || orm_die 'could not identify the temporary provider event configuration.'
        ORM_CREATED_PROVIDER_EVENT_PATHS+=("$temporary|$identity|temporary")
        orm_note_upgrade_created_path provider_temporary "$temporary" "$identity" \
            || orm_die 'could not durably record the provider event temporary file.'
        chmod 0600 -- "$temporary" || orm_die 'could not secure the provider event configuration.'
        printf '{"destination":"","enabled":false,"signing_key":"","version":1}\n' >"$temporary" \
            || orm_die 'could not write the default provider event configuration.'
        chown root:root -- "$temporary" || orm_die 'could not secure the provider event configuration owner.'
        ln -- "$temporary" "$ORM_PROVIDER_EVENTS_CONFIG" || orm_die 'could not install the default provider event configuration.'
        identity="$(stat -c '%d:%i' -- "$ORM_PROVIDER_EVENTS_CONFIG")" || orm_die 'could not identify the default provider event configuration.'
        ORM_CREATED_PROVIDER_EVENT_PATHS+=("$ORM_PROVIDER_EVENTS_CONFIG|$identity|config")
        orm_note_upgrade_created_path provider_config "$ORM_PROVIDER_EVENTS_CONFIG" "$identity" \
            || orm_die 'could not durably record the provider event configuration.'
        rm -f -- "$temporary"
    fi
    [[ -f "$ORM_PROVIDER_EVENTS_CONFIG" && ! -L "$ORM_PROVIDER_EVENTS_CONFIG" \
        && "$(stat -c '%u:%a' -- "$ORM_PROVIDER_EVENTS_CONFIG" 2>/dev/null)" == 0:600 ]] \
        || orm_die 'provider event configuration exists with unsafe ownership or permissions.'
}

orm_remove_prepared_provider_event_storage() {
    local entry path identity kind current_identity
    for (( index=${#ORM_CREATED_PROVIDER_EVENT_PATHS[@]}-1; index>=0; index-- )); do
        entry="${ORM_CREATED_PROVIDER_EVENT_PATHS[$index]}"
        IFS='|' read -r path identity kind <<< "$entry"
        [[ ! -e "$path" && ! -L "$path" ]] && continue
        current_identity="$(stat -c '%d:%i' -- "$path" 2>/dev/null)" || return 1
        [[ "$current_identity" == "$identity" ]] || return 1
        if [[ "$kind" == config ]]; then
            [[ -f "$path" && ! -L "$path" && "$(stat -c '%u:%a' -- "$path")" == 0:600 ]] || return 1
            cmp -s -- "$path" <(printf '{"destination":"","enabled":false,"signing_key":"","version":1}\n') || return 1
            rm -f -- "$path" || return 1
        elif [[ "$kind" == temporary ]]; then
            [[ -f "$path" && ! -L "$path" && "$(stat -c '%u:%a' -- "$path")" == 0:600 ]] || return 1
            rm -f -- "$path" || return 1
        else
            [[ -d "$path" && ! -L "$path" && "$(stat -c '%u:%a' -- "$path")" == 0:700 ]] || return 1
            rmdir -- "$path" || return 1
        fi
    done
    ORM_CREATED_PROVIDER_EVENT_PATHS=()
}

orm_remove_prepared_instance_directories() {
    local entry path identity current_identity
    for entry in "${ORM_CREATED_INSTANCE_ROOTS[@]}"; do
        IFS='|' read -r path identity <<< "$entry"
        [[ ! -e "$path" && ! -L "$path" ]] && continue
        [[ -d "$path" && ! -L "$path" ]] || return 1
        current_identity="$(stat -c '%d:%i:%u:%a' -- "$path" 2>/dev/null)" || return 1
        [[ "$current_identity" == "$identity" ]] || return 1
        rmdir -- "$path" || return 1
    done
    ORM_CREATED_INSTANCE_ROOTS=()
}

orm_remove_empty_owned_directories() {
    local path
    for path in \
        "$ORM_3RDPARTY/src/Orm/Backend" \
        "$ORM_3RDPARTY/src/Orm/Security" \
        "$ORM_3RDPARTY/src/Orm/Cpanel" \
        "$ORM_BROKER_LIB" \
        "$ORM_3RDPARTY/lib/Orm" \
        "$ORM_3RDPARTY/lib" \
        "$ORM_3RDPARTY/bin" \
        "$ORM_3RDPARTY/src/Orm/Update" \
        "$ORM_3RDPARTY/src/Orm" \
        "$ORM_3RDPARTY/src" \
        "$ORM_3RDPARTY/packaging" \
        "$ORM_3RDPARTY" \
        "$ORM_CPanel_LIVE"; do
        rmdir -- "$path" 2>/dev/null || true
    done
}

orm_remove_empty_instance_directories() {
    local path owner mode entries
    for path in "$ORM_INSTANCE_ROOT" "$ORM_INSTANCE_DATA"; do
        [[ -d "$path" && ! -L "$path" ]] || return 1
        owner="$(stat -c '%u' -- "$path" 2>/dev/null)" || return 1
        mode="$(stat -c '%a' -- "$path" 2>/dev/null)" || return 1
        [[ "$owner" == 0 && "$mode" == 711 ]] || return 1
        entries="$(find "$path" -mindepth 1 -print -quit 2>/dev/null)" || return 1
        [[ -z "$entries" ]] || return 1
        rmdir -- "$path" || return 1
    done
}

orm_restore_instance_directories() {
    local path owner mode
    for path in "$ORM_INSTANCE_ROOT" "$ORM_INSTANCE_DATA"; do
        if [[ ! -e "$path" && ! -L "$path" ]]; then
            mkdir -m 0711 -- "$path" || return 1
            chown root:root -- "$path" || return 1
            chmod 0711 -- "$path" || return 1
            continue
        fi
        [[ -d "$path" && ! -L "$path" ]] || return 1
        owner="$(stat -c '%u' -- "$path" 2>/dev/null)" || return 1
        mode="$(stat -c '%a' -- "$path" 2>/dev/null)" || return 1
        [[ "$owner" == 0 && "$mode" == 711 ]] || return 1
    done
}

orm_verify_installed_files() {
    local source target mode key owner installed_mode
    while IFS='|' read -r key source target mode; do
        [[ ! -e "$target" && ! -L "$target" ]] && continue
        orm_safe_root_owned_parent_chain "$target" \
            || orm_die "refusing to inspect or remove a path with an unsafe parent: $target"
        [[ -f "$target" && ! -L "$target" ]] || orm_die "refusing to remove an unexpected ORM path: $target"
        owner="$(stat -c '%u' -- "$target")" || orm_die "could not inspect ownership for an ORM path: $target"
        installed_mode="$(stat -c '%a' -- "$target")" || orm_die "could not inspect permissions for an ORM path: $target"
        [[ "$owner" == 0 && "$installed_mode" == "$mode" ]] \
            || orm_die "refusing to remove an ORM path with unexpected ownership or permissions: $target"
        if [[ "$key" == whm_appconfig ]]; then
            orm_appconfig_matches_package "$target" || orm_die 'the registered WHM AppConfig file differs from this package; refusing removal.'
            continue
        fi
        [[ -f "$source" && ! -L "$source" ]] || orm_die "the package source is missing or unsafe: $source"
        cmp -s -- "$source" "$target" || orm_die "installed file differs from this package; refusing removal: $target"
    done < <(orm_package_file_map)
}

orm_active_instance_units_exist() {
    local listing
    listing="$("$ORM_SYSTEMCTL" list-units --type=service,timer --state=active,activating,deactivating \
        --no-legend --no-pager 'orm-instance@*.service' 'orm-metrics-collect@*.service' 'orm-metrics-collect@*.timer' \
        2>/dev/null)" || return 2
    if printf '%s\n' "$listing" | awk '
        $1 ~ /^orm-instance@[[:alnum:]_-]+[.]service$/ && $3 ~ /^(active|activating|deactivating)$/ { found=1 }
        $1 ~ /^orm-metrics-collect@[[:alnum:]_-]+[.]service$/ && $3 ~ /^(active|activating|deactivating)$/ { found=1 }
        $1 ~ /^orm-metrics-collect@[[:alnum:]_-]+[.]timer$/ && $3 ~ /^(active|activating|deactivating)$/ { found=1 }
        END { exit found ? 0 : 1 }
    '; then
        return 0
    fi
    return 1
}

# 0 means no observed ORM jobs or transitional ORM units, 1 means busy,
# and 2 means systemd output could not be verified. This is not a quiesce lock.
orm_maintenance_systemd_idle() {
    local status=0
    "$ORM_PERL" -e '
        use strict; use warnings;
        my $systemctl = shift;
        local %ENV = (LC_ALL => "C", LANG => "C", SYSTEMD_COLORS => "0", PATH => "/usr/sbin:/usr/bin:/sbin:/bin");
        my @queries = (
            [qw(list-jobs --no-legend --no-pager --plain)],
            [qw(list-units --all --type=service,timer --no-legend --no-pager --plain), "orm-*"]
        );
        for my $index (0 .. $#queries) {
            open my $fh, "-|", "/usr/bin/timeout", "--signal=KILL", "5s", $systemctl, @{$queries[$index]} or exit 2;
            my $output = "";
            while (1) {
                my $n = read($fh, my $chunk, 4096);
                if (!defined($n)) { close $fh; exit 2 }
                last if $n == 0;
                $output .= $chunk;
                if (length($output) > 65536) { close $fh; exit 2 }
            }
            close $fh or exit 2;
            my $busy = 0;
            for my $line (split /\n/, $output, -1) {
                next if $line =~ /\A[ \t]*\z/;
                if ($index == 0) {
                    $line =~ /\A[ \t]*[0-9]+[ \t]+([!-~]+)[ \t]+[A-Za-z0-9_-]+[ \t]+(?:running|waiting)[ \t]*\z/ or exit 2;
                    $busy = 1 if index($1, "orm-") == 0;
                } else {
                    $line =~ /\A[ \t]*orm-[!-~]+[ \t]+([A-Za-z0-9_-]+)[ \t]+([A-Za-z0-9_-]+)[ \t]+[A-Za-z0-9_-]+(?:[ \t]+[^\n]*)?\z/ or exit 2;
                    my ($load, $state) = ($1, $2);
                    exit 2 if $load ne "loaded";
                    next if $state =~ /\A(?:active|inactive|failed)\z/;
                    exit 2 if $state !~ /\A(?:activating|deactivating|reloading|maintenance|refreshing)\z/;
                    $busy = 1;
                }
            }
            exit 1 if $busy;
        }
        exit 0;
    ' "$ORM_SYSTEMCTL" 2>/dev/null || status=$?
    case "$status" in 0|1) return "$status" ;; *) return 2 ;; esac
}

orm_instances_exist() {
    local path entries owner mode
    for path in "$ORM_INSTANCE_ROOT" "$ORM_INSTANCE_DATA"; do
        orm_safe_root_owned_parent_chain "$path" || return 2
        [[ -d "$path" && ! -L "$path" ]] || return 2
        owner="$(stat -c '%u' -- "$path" 2>/dev/null)" || return 2
        mode="$(stat -c '%a' -- "$path" 2>/dev/null)" || return 2
        [[ "$owner" == 0 && "$mode" == 711 ]] || return 2
        entries="$(find "$path" -mindepth 1 -print -quit 2>/dev/null)" || return 2
        [[ -z "$entries" ]] || return 0
    done
    return 1
}

orm_capture_broker_state() {
    local enabled active
    enabled="$("$ORM_SYSTEMCTL" is-enabled orm-broker.service 2>/dev/null || true)"
    active="$("$ORM_SYSTEMCTL" is-active orm-broker.service 2>/dev/null || true)"
    case "$enabled" in
        enabled|disabled|enabled-runtime) ;;
        *) return 1 ;;
    esac
    case "$active" in
        active) ;;
        inactive|failed) active=inactive ;;
        *) return 1 ;;
    esac
    ORM_BROKER_ENABLED_BEFORE="$enabled"
    ORM_BROKER_ACTIVE_BEFORE="$active"
}

orm_broker_state_matches_initial() {
    local enabled active
    enabled="$("$ORM_SYSTEMCTL" is-enabled orm-broker.service 2>/dev/null || true)"
    active="$("$ORM_SYSTEMCTL" is-active orm-broker.service 2>/dev/null || true)"
    case "$active" in
        active) ;;
        inactive|failed) active=inactive ;;
        *) return 1 ;;
    esac
    [[ "$enabled" == "${ORM_BROKER_ENABLED_BEFORE:-}" \
        && "$active" == "${ORM_BROKER_ACTIVE_BEFORE:-}" ]]
}

orm_stop_unit_if_active() {
    local unit="$1" active
    active="$("$ORM_SYSTEMCTL" is-active "$unit" 2>/dev/null || true)"
    case "$active" in
        active)
            "$ORM_SYSTEMCTL" stop "$unit" >/dev/null 2>&1 || return 1
            active="$("$ORM_SYSTEMCTL" is-active "$unit" 2>/dev/null || true)"
            [[ "$active" == inactive || "$active" == failed || "$active" == not-found ]]
            ;;
        inactive|failed|not-found) return 0 ;;
        *) return 1 ;;
    esac
}

orm_fleet_backup_uninstall_ready() {
    "$ORM_PERL" -I "$ORM_3RDPARTY/lib" -MOrm::Broker::FleetBackupJobStore -e '
        my %options = @ARGV ? (directory => $ARGV[0]) : ();
        my ($ready, $state) = Orm::Broker::FleetBackupJobStore->new(%options)->uninstall_readiness();
        exit(defined($ready) && $ready && ($state eq "ready" || $state eq "absent") ? 0 : 1);
    ' "$@"
}

# A fleet step may already be running when its timer is stopped. Never kill a
# backup in progress or replace its worker code while systemd still owns it.
orm_wait_for_fleet_backup_step_idle() {
    local attempt active
    for ((attempt = 0; attempt < 360; attempt += 1)); do
        active="$("$ORM_SYSTEMCTL" is-active orm-fleet-backup-step.service 2>/dev/null || true)"
        case "$active" in
            inactive) return 0 ;;
            active|activating|deactivating) sleep 1 ;;
            *) return 1 ;;
        esac
    done
    return 1
}

# The signed updater has no durable fleet-timer state in its recovery journal.
# Direct package replacement requires an already disabled timer and no
# unresolved fleet job. The coordinated caller may accept a stopped enabled
# timer only inside an owned maintenance window. This never changes systemd.
_orm_fleet_backup_package_mutation_ready_at() {
    local timer_present=0 service_present=0 module_present=0 path identity
    local timer_enabled timer_active service_enabled service_active
    local store_root="$1" allow_stopped_enabled="${2:-0}"
    [[ "$allow_stopped_enabled" == 0 || "$allow_stopped_enabled" == 1 ]] || return 1
    for path in "$ORM_FLEET_BACKUP_STEP_TIMER" "$ORM_FLEET_BACKUP_STEP_SERVICE"; do
        orm_safe_root_owned_parent_chain "$path" || return 1
        if [[ -e "$path" || -L "$path" ]]; then
            [[ -f "$path" && ! -L "$path" ]] || return 1
            identity="$(stat -c '%u:%a:%h' -- "$path" 2>/dev/null)" || return 1
            [[ "$identity" == 0:644:1 ]] || return 1
            if [[ "$path" == "$ORM_FLEET_BACKUP_STEP_TIMER" ]]; then timer_present=1; else service_present=1; fi
        fi
    done
    [[ "$timer_present" == "$service_present" ]] || return 1
    timer_enabled="$("$ORM_SYSTEMCTL" is-enabled orm-fleet-backup-step.timer 2>/dev/null || true)"
    timer_active="$("$ORM_SYSTEMCTL" is-active orm-fleet-backup-step.timer 2>/dev/null || true)"
    service_enabled="$("$ORM_SYSTEMCTL" is-enabled orm-fleet-backup-step.service 2>/dev/null || true)"
    service_active="$("$ORM_SYSTEMCTL" is-active orm-fleet-backup-step.service 2>/dev/null || true)"
    if (( timer_present )); then
        [[ ( "$timer_enabled" == disabled \
            || ( "$allow_stopped_enabled" == 1 \
                && ( "$timer_enabled" == enabled || "$timer_enabled" == enabled-runtime ) ) ) \
            && "$timer_active" == inactive
            && "$service_enabled" == static && "$service_active" == inactive ]] || return 1
    else
        [[ "$timer_enabled" == not-found && ( "$timer_active" == not-found || "$timer_active" == inactive )
            && "$service_enabled" == not-found && ( "$service_active" == not-found || "$service_active" == inactive ) ]] || return 1
    fi
    path="$ORM_3RDPARTY/lib/Orm/Broker/FleetBackupJobStore.pm"
    if [[ -e "$path" || -L "$path" ]]; then
        [[ -f "$path" && ! -L "$path" ]] || return 1
        orm_safe_root_owned_parent_chain "$path" || return 1
        [[ "$(stat -c '%u:%a:%h' -- "$path" 2>/dev/null)" == 0:644:1 ]] || return 1
        module_present=1
    fi
    if (( timer_present && ! module_present )); then return 1; fi
    # Preserved job data without its reader cannot be proved idle.
    if (( ! module_present )) && [[ -e "$store_root" || -L "$store_root" ]]; then return 1; fi
    if (( module_present )); then orm_fleet_backup_uninstall_ready "$store_root" || return 1; fi
    orm_maintenance_systemd_idle || return 1
    # A timer or one-shot may have changed while the Store audit ran.
    [[ "$("$ORM_SYSTEMCTL" is-enabled orm-fleet-backup-step.timer 2>/dev/null || true)" == "$timer_enabled"
        && "$("$ORM_SYSTEMCTL" is-active orm-fleet-backup-step.timer 2>/dev/null || true)" == "$timer_active"
        && "$("$ORM_SYSTEMCTL" is-enabled orm-fleet-backup-step.service 2>/dev/null || true)" == "$service_enabled"
        && "$("$ORM_SYSTEMCTL" is-active orm-fleet-backup-step.service 2>/dev/null || true)" == "$service_active" ]]
}

orm_fleet_backup_package_mutation_ready() {
    _orm_fleet_backup_package_mutation_ready_at /var/cpanel/orm/fleet-backup-jobs
}

orm_fleet_timer_enablement_digest() {
    "$ORM_SYSTEMCTL" list-unit-files --type=timer --no-legend --no-pager 'orm-*' \
        | "$ORM_PERL" -MDigest::SHA=sha256_hex -e '
            use strict;
            use warnings;
            my @records;
            my %seen;
            my $size = 0;
            while (my $line = <STDIN>) {
                $size += length($line);
                die "timer inventory too large\n" if $size > 65536;
                next if $line =~ /\A\s*\z/;
                my ($unit, $state) = split /\s+/, $line;
                die "invalid timer inventory\n"
                    if !defined($state) || $seen{$unit}++
                    || $unit !~ /\A(?:orm-(?:provider-events|podman-metrics|fleet-backup-step)\.timer|orm-metrics-collect\@[A-Za-z0-9_.-]*\.timer)\z/
                    || $state !~ /\A(?:enabled|enabled-runtime|disabled|static|indirect|generated|transient|linked|masked|masked-runtime|alias)\z/;
                push @records, "$unit $state";
            }
            print sha256_hex(join("\n", sort @records) . "\n"), "\n";
        '
}

# Only a live, exactly bound maintenance coordinator may replace package files
# while a previously enabled fleet timer is stopped. Direct apply, upgrade,
# and recovery keep the disabled-timer policy above. Validate ownership before
# and after the Store/systemd audit so a stale marker cannot grant this path.
_orm_fleet_backup_coordinated_package_mutation_ready_at() {
    [[ $# -eq 6 ]] || return 1
    local store_root="$1" job_id="$2" installed="$3" candidate="$4" artifact="$5" plan="$6"
    local journal_tool="$ORM_3RDPARTY/bin/orm-maintenance-journal.pl"
    local enablement_digest
    [[ "$job_id" =~ ^[a-f0-9]{32}$ \
        && "$artifact" =~ ^[a-f0-9]{64}$ && "$plan" =~ ^[a-f0-9]{64}$ ]] || return 1
    enablement_digest="$(orm_fleet_timer_enablement_digest)" || return 1
    "$ORM_PERL" "$journal_tool" validate-apply "$job_id" "$installed" "$candidate" "$artifact" "$plan" "$enablement_digest" \
        || return 1
    _orm_fleet_backup_package_mutation_ready_at "$store_root" 1 || return 1
    enablement_digest="$(orm_fleet_timer_enablement_digest)" || return 1
    "$ORM_PERL" "$journal_tool" validate-apply "$job_id" "$installed" "$candidate" "$artifact" "$plan" "$enablement_digest"
}

orm_fleet_backup_coordinated_package_mutation_ready() {
    _orm_fleet_backup_coordinated_package_mutation_ready_at \
        /var/cpanel/orm/fleet-backup-jobs "$@"
}

orm_restore_systemd_unit_state() {
    local unit="$1" desired_enabled="$2" desired_active="$3" enabled active
    enabled="$("$ORM_SYSTEMCTL" is-enabled "$unit" 2>/dev/null || true)"
    active="$("$ORM_SYSTEMCTL" is-active "$unit" 2>/dev/null || true)"
    case "$desired_enabled" in
        enabled)
            case "$enabled" in
                enabled) ;;
                enabled-runtime) "$ORM_SYSTEMCTL" enable "$unit" >/dev/null 2>&1 || return 1 ;;
                disabled) "$ORM_SYSTEMCTL" enable "$unit" >/dev/null 2>&1 || return 1 ;;
                *) return 1 ;;
            esac
            ;;
        enabled-runtime)
            case "$enabled" in
                enabled-runtime) ;;
                enabled|disabled)
                    [[ "$enabled" != enabled ]] || "$ORM_SYSTEMCTL" disable "$unit" >/dev/null 2>&1 || return 1
                    "$ORM_SYSTEMCTL" enable --runtime "$unit" >/dev/null 2>&1 || return 1
                    ;;
                *) return 1 ;;
            esac
            ;;
        disabled)
            case "$enabled" in
                disabled) ;;
                enabled)
                    "$ORM_SYSTEMCTL" disable "$unit" >/dev/null 2>&1 || return 1
                    enabled="$("$ORM_SYSTEMCTL" is-enabled "$unit" 2>/dev/null || true)"
                    [[ "$enabled" != enabled-runtime ]] || "$ORM_SYSTEMCTL" disable --runtime "$unit" >/dev/null 2>&1 || return 1
                    ;;
                enabled-runtime) "$ORM_SYSTEMCTL" disable --runtime "$unit" >/dev/null 2>&1 || return 1 ;;
                *) return 1 ;;
            esac
            ;;
        not-found|static|indirect|masked|masked-runtime|linked|linked-runtime|alias)
            [[ "$enabled" == "$desired_enabled" ]] || return 1
            ;;
        *) return 1 ;;
    esac
    enabled="$("$ORM_SYSTEMCTL" is-enabled "$unit" 2>/dev/null || true)"
    [[ "$enabled" == "$desired_enabled" ]] || return 1
    case "$desired_active" in
        active)
            [[ "$enabled" != not-found ]] || return 1
            if [[ "$active" != active ]]; then "$ORM_SYSTEMCTL" start "$unit" >/dev/null 2>&1 || return 1; fi
            active="$("$ORM_SYSTEMCTL" is-active "$unit" 2>/dev/null || true)"
            [[ "$active" == active ]]
            ;;
        inactive|failed)
            if [[ "$active" == active ]]; then "$ORM_SYSTEMCTL" stop "$unit" >/dev/null 2>&1 || return 1; fi
            active="$("$ORM_SYSTEMCTL" is-active "$unit" 2>/dev/null || true)"
            [[ "$active" == inactive || "$active" == failed || "$active" == not-found ]]
            ;;
        not-found)
            [[ "$active" == not-found ]]
            ;;
        *) return 1 ;;
    esac
}

orm_wait_for_broker_socket() {
    local attempt active socket_identity runtime_identity
    for ((attempt = 0; attempt < 100; attempt += 1)); do
        active="$("$ORM_SYSTEMCTL" is-active orm-broker.service 2>/dev/null || true)"
        case "$active" in
            failed|inactive) return 1 ;;
        esac
        if [[ -e "$ORM_BROKER_SOCKET" || -L "$ORM_BROKER_SOCKET" ]]; then
            [[ -S "$ORM_BROKER_SOCKET" && ! -L "$ORM_BROKER_SOCKET" ]] || return 1
            [[ -d "$(dirname -- "$ORM_BROKER_SOCKET")" && ! -L "$(dirname -- "$ORM_BROKER_SOCKET")" ]] || return 1
            socket_identity="$(stat -c '%u:%a' -- "$ORM_BROKER_SOCKET" 2>/dev/null)" || return 1
            runtime_identity="$(stat -c '%u:%a' -- "$(dirname -- "$ORM_BROKER_SOCKET")" 2>/dev/null)" || return 1
            [[ "$active" == active && "$socket_identity" == 0:666 && "$runtime_identity" == 0:755 ]] && return 0
        fi
        sleep 0.1
    done
    return 1
}

orm_broker_health_matches_initial() {
    local active
    orm_broker_state_matches_initial || return 1
    active="$("$ORM_SYSTEMCTL" is-active orm-broker.service 2>/dev/null || true)"
    [[ "$active" == "${ORM_BROKER_ACTIVE_BEFORE:-}" ]] || return 1
    [[ "$active" != active ]] || orm_wait_for_broker_socket
}

orm_restore_broker_state() {
    case "${ORM_BROKER_ENABLED_BEFORE:-}" in
        enabled) "$ORM_SYSTEMCTL" enable orm-broker.service || return 1 ;;
        disabled) "$ORM_SYSTEMCTL" disable orm-broker.service || return 1 ;;
        enabled-runtime) "$ORM_SYSTEMCTL" enable --runtime orm-broker.service || return 1 ;;
        *) return 1 ;;
    esac
    case "${ORM_BROKER_ACTIVE_BEFORE:-}" in
        active) "$ORM_SYSTEMCTL" start orm-broker.service || return 1 ;;
        inactive) "$ORM_SYSTEMCTL" stop orm-broker.service || return 1 ;;
        *) return 1 ;;
    esac
}
