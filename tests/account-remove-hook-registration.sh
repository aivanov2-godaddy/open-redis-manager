#!/usr/bin/env bash
set -Eeuo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$repo_root/packaging/lib.sh"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/orm-account-remove-hook.XXXXXXXX")"
trap 'rm -rf -- "$test_root"' EXIT

ORM_MANAGE_HOOKS="$test_root/manage_hooks"
ORM_ACCOUNT_REMOVE_HOOK="$(command -v bash)"
export ORM_MANAGE_HOOKS ORM_ACCOUNT_REMOVE_HOOK
export ORM_HOOK_REGISTRY="$test_root/registry"

cat >"$ORM_MANAGE_HOOKS" <<'SH'
#!/usr/bin/env bash
set -Eeuo pipefail
case "${1:-}" in
    list)
        if [[ -f "${ORM_HOOK_RAW_LIST:-}" ]]; then cat "$ORM_HOOK_RAW_LIST"; exit 0; fi
        printf 'Whostmgr:\n'
        if [[ -f "$ORM_HOOK_REGISTRY" ]]; then
            while IFS='|' read -r hook stage exectype escalate; do
                printf '   Accounts::Remove:\n      stage: %s\n      exectype: %s\n      escalateprivs: %s\n      hook: %s --run\n      --\n' \
                    "$stage" "$exectype" "$escalate" "$hook"
            done <"$ORM_HOOK_REGISTRY"
        fi
        ;;
    add)
        [[ "$2" == script && "$3" == "$ORM_ACCOUNT_REMOVE_HOOK" ]]
        [[ " $* " == *' --manual '* && " $* " == *' --category Whostmgr '* \
            && " $* " == *' --event Accounts::Remove '* && " $* " == *' --stage post '* \
            && " $* " == *' --action=--run '* && " $* " != *' --escalateprivs '* ]]
        printf '%s|post|script|0\n' "$ORM_ACCOUNT_REMOVE_HOOK" >>"$ORM_HOOK_REGISTRY"
        [[ "${ORM_FAIL_ADD_AFTER_WRITE:-0}" != 1 ]]
        ;;
    delete)
        [[ "$2" == script && "$3" == "$ORM_ACCOUNT_REMOVE_HOOK" ]]
        [[ " $* " == *' --manual '* && " $* " == *' --category Whostmgr '* \
            && " $* " == *' --event Accounts::Remove '* && " $* " == *' --stage post '* \
            && " $* " == *' --action=--run '* && " $* " != *' --escalateprivs '* ]]
        rm -f -- "$ORM_HOOK_REGISTRY"
        [[ "${ORM_FAIL_DELETE_AFTER_REMOVE:-0}" != 1 ]]
        ;;
    *) exit 2 ;;
esac
SH
chmod 0755 "$ORM_MANAGE_HOOKS"

orm_ensure_account_remove_hook
[[ "$ORM_ACCOUNT_REMOVE_HOOK_ADDED" -eq 1 ]]
orm_account_remove_hook_state
ORM_ACCOUNT_REMOVE_HOOK_ADDED=0
orm_ensure_account_remove_hook
[[ "$ORM_ACCOUNT_REMOVE_HOOK_ADDED" -eq 0 ]]

registered_hook="$ORM_ACCOUNT_REMOVE_HOOK"
missing_hook="$test_root/missing-account-remove-hook"
ORM_ACCOUNT_REMOVE_HOOK="$missing_hook"
if orm_ensure_account_remove_hook; then
    printf 'a missing account-removal executable was incorrectly accepted.\n' >&2
    exit 1
fi
[[ "$(<"$ORM_HOOK_REGISTRY")" == "$registered_hook|post|script|0" && ! -e "$missing_hook" ]] \
    || { printf 'missing-hook validation changed the registration or created a target.\n' >&2; exit 1; }
ORM_ACCOUNT_REMOVE_HOOK="$registered_hook"

# Exercise cPanel's human-readable format, including malformed descriptors and
# competing records. An ambiguous reference must not trigger add or delete.
raw_list="$test_root/raw-list"
export ORM_HOOK_RAW_LIST="$raw_list"
assert_ambiguous() {
    local state=0 before
    before="$(cat "$ORM_HOOK_REGISTRY")"
    orm_account_remove_hook_state || state=$?
    [[ "$state" -eq 2 ]] || { printf 'ambiguous hook was not rejected (state %s).\n' "$state" >&2; exit 1; }
    if orm_ensure_account_remove_hook || orm_remove_account_remove_hook; then
        printf 'ambiguous hook was accepted for mutation.\n' >&2; exit 1
    fi
    [[ "$(cat "$ORM_HOOK_REGISTRY")" == "$before" ]] || { printf 'ambiguous hook changed registry.\n' >&2; exit 1; }
}
write_raw() {
    printf 'Whostmgr:\n   Accounts::Remove:\n      stage: %s\n      exectype: %s\n%s      hook: %s\n      --\n' \
        "$1" "$2" "$3" "$4" >"$raw_list"
}
write_raw post script $'      escalateprivs: 0\n' "$registered_hook --run"
orm_account_remove_hook_state
write_raw post script $'      escalateprivs: 0\n      blocking: 0\n' "$registered_hook --run"
orm_account_remove_hook_state
cat >"$raw_list" <<EOF
Whostmgr:
   Accounts::Remove:
      stage: pre
      exectype: script
      blocking: 1
      hook: /some/other/hook --run
      --
      escalateprivs: 0
      hook: $registered_hook --run
      stage: post
      exectype: script
      --
      stage: post
      exectype: module
      hook: Other::Hook::run
      --
   Accounts::Create:
      hook: /another/hook --run
      --
EOF
orm_account_remove_hook_state
write_raw post script $'      escalateprivs: 0\n      blocking: 1\n' "$registered_hook --run"
assert_ambiguous
write_raw post script $'      escalateprivs: 0\n      blocking:\n' "$registered_hook --run"
assert_ambiguous
write_raw post script $'      escalateprivs: 0\n      blocking: 0\n      blocking: 0\n' "$registered_hook --run"
assert_ambiguous
write_raw post script $'      escalateprivs: 1\n' "$registered_hook --run"
assert_ambiguous
write_raw post script '' "$registered_hook --run"
assert_ambiguous
write_raw post script $'      escalateprivs: unknown\n' "$registered_hook --run"
assert_ambiguous
write_raw post script $'      escalateprivs: 0\n      escalateprivs: 0\n' "$registered_hook --run"
assert_ambiguous
write_raw pre script $'      escalateprivs: 0\n' "$registered_hook --run"
assert_ambiguous
write_raw post module $'      escalateprivs: 0\n' "$registered_hook --run"
assert_ambiguous
write_raw post script $'      escalateprivs: 0\n' "$registered_hook"
assert_ambiguous
write_raw post script $'      escalateprivs: 0\n' "$registered_hook --other"
assert_ambiguous
write_raw post script $'      escalateprivs: 0\n      stage: post\n' "$registered_hook --run"
assert_ambiguous
write_raw post script $'      escalateprivs: 0\n      check: /unexpected/check\n' "$registered_hook --run"
assert_ambiguous
write_raw post script $'      escalateprivs: 0\n      check:\n' "$registered_hook --run"
assert_ambiguous
write_raw post script $'      stage:\n      escalateprivs: 0\n' "$registered_hook --run"
assert_ambiguous
write_raw post script $'      exectype:\n      escalateprivs: 0\n' "$registered_hook --run"
assert_ambiguous
write_raw post script $'      escalateprivs:\n      escalateprivs: 0\n' "$registered_hook --run"
assert_ambiguous
write_raw post script $'      escalateprivs: 0\n      hook:\n' "$registered_hook --run"
assert_ambiguous
write_raw post script $'      escalateprivs: 0\n' "$registered_hook --run"
printf '      stage: post\n      exectype: script\n      escalateprivs: 0\n      hook: %s --run\n      --\n' "$registered_hook" >>"$raw_list"
assert_ambiguous
unset ORM_HOOK_RAW_LIST

printf '%s\n' "$registered_hook|post|script|0" >>"$ORM_HOOK_REGISTRY"
state=0
orm_account_remove_hook_state || state=$?
[[ "$state" -eq 2 ]]
if orm_ensure_account_remove_hook; then
    printf 'duplicate account-removal hooks were incorrectly accepted.\n' >&2
    exit 1
fi
printf '%s|post|script|0\n' "$registered_hook" >"$ORM_HOOK_REGISTRY"

orm_remove_account_remove_hook
[[ "$ORM_ACCOUNT_REMOVE_HOOK_REMOVED" -eq 1 ]]
state=0
orm_account_remove_hook_state || state=$?
[[ "$state" -eq 1 ]]

ORM_ACCOUNT_REMOVE_HOOK_ADDED=0
export ORM_FAIL_ADD_AFTER_WRITE=1
if orm_ensure_account_remove_hook; then
    printf 'partial account-removal hook registration was incorrectly reported as success.\n' >&2
    exit 1
fi
unset ORM_FAIL_ADD_AFTER_WRITE
[[ "$ORM_ACCOUNT_REMOVE_HOOK_ADDED" -eq 1 ]]
orm_remove_account_remove_hook

ORM_ACCOUNT_REMOVE_HOOK_ADDED=0
orm_ensure_account_remove_hook
export ORM_FAIL_DELETE_AFTER_REMOVE=1
orm_remove_account_remove_hook
unset ORM_FAIL_DELETE_AFTER_REMOVE
[[ "$ORM_ACCOUNT_REMOVE_HOOK_REMOVED" -eq 1 ]]
state=0
orm_account_remove_hook_state || state=$?
[[ "$state" -eq 1 ]]

printf 'Account removal hook registration checks passed.\n'
