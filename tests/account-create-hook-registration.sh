#!/usr/bin/env bash
set -Eeuo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$repo_root/packaging/lib.sh"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/orm-account-hook.XXXXXXXX")"
trap 'rm -rf -- "$test_root"' EXIT

ORM_MANAGE_HOOKS="$test_root/manage_hooks"
ORM_ACCOUNT_CREATE_HOOK="$(command -v bash)"
export ORM_MANAGE_HOOKS ORM_ACCOUNT_CREATE_HOOK
cat >"$ORM_MANAGE_HOOKS" <<'SH'
#!/usr/bin/env bash
set -Eeuo pipefail
case "${1:-}" in
    list)
        if [[ -f "${ORM_HOOK_RAW_LIST:-}" ]]; then cat "$ORM_HOOK_RAW_LIST"; exit 0; fi
        if [[ -f "$ORM_HOOK_REGISTRY" ]]; then
            printf 'Whostmgr:\n   Accounts::Create:\n      stage: post\n      exectype: script\n      escalateprivs: 0\n      hook: %s --run\n      --\n' "$(<"$ORM_HOOK_REGISTRY")"
        else
            printf 'Whostmgr:\n'
        fi
        ;;
    add)
        [[ "$2" == script && "$3" == "$ORM_ACCOUNT_CREATE_HOOK" ]]
        [[ " $* " == *' --manual '* && " $* " == *' --category Whostmgr '* \
            && " $* " == *' --event Accounts::Create '* && " $* " == *' --stage post '* \
            && " $* " == *' --action=--run '* ]]
        printf '%s\n' "$ORM_ACCOUNT_CREATE_HOOK" >"$ORM_HOOK_REGISTRY"
        [[ "${ORM_FAIL_ADD_AFTER_WRITE:-0}" != 1 ]]
        ;;
    delete)
        [[ "$2" == script && "$3" == "$ORM_ACCOUNT_CREATE_HOOK" ]]
        [[ " $* " == *' --manual '* && " $* " == *' --category Whostmgr '* \
            && " $* " == *' --event Accounts::Create '* && " $* " == *' --stage post '* \
            && " $* " == *' --action=--run '* ]]
        rm -f -- "$ORM_HOOK_REGISTRY"
        [[ "${ORM_FAIL_DELETE_AFTER_REMOVE:-0}" != 1 ]]
        ;;
    *) exit 2 ;;
esac
SH
chmod 0755 "$ORM_MANAGE_HOOKS"
export ORM_HOOK_REGISTRY="$test_root/registry"

orm_ensure_account_create_hook
[[ "$ORM_ACCOUNT_HOOK_ADDED" -eq 1 ]]
orm_account_create_hook_state
ORM_ACCOUNT_HOOK_ADDED=0
orm_ensure_account_create_hook
[[ "$ORM_ACCOUNT_HOOK_ADDED" -eq 0 ]]
registered_hook="$ORM_ACCOUNT_CREATE_HOOK"
missing_hook="$test_root/missing-account-create-hook"
printf '%s\n' "$missing_hook" >"$ORM_HOOK_REGISTRY"
ORM_ACCOUNT_CREATE_HOOK="$missing_hook"
orm_account_create_hook_state
if orm_ensure_account_create_hook; then
    printf 'a registered but missing account-create executable was incorrectly accepted.\n' >&2
    exit 1
fi
[[ "$(<"$ORM_HOOK_REGISTRY")" == "$missing_hook" && ! -e "$missing_hook" ]] \
    || { printf 'missing-hook validation changed the registration or created a target.\n' >&2; exit 1; }
ORM_ACCOUNT_CREATE_HOOK="$registered_hook"
printf '%s\n' "$registered_hook" >"$ORM_HOOK_REGISTRY"

# Reject an ORM path registered with a different stage, privilege, action or
# blocking behavior. The cPanel listing can put the first entry immediately
# after the event heading, followed by more entries separated by -- lines.
raw_list="$test_root/raw-list"
export ORM_HOOK_RAW_LIST="$raw_list"
write_raw() {
    printf 'Whostmgr:\n   Accounts::Create:\n      stage: %s\n      exectype: %s\n%s      hook: %s\n      --\n' \
        "$1" "$2" "$3" "$4" >"$raw_list"
}
assert_ambiguous() {
    local state=0 before
    before="$(cat "$ORM_HOOK_REGISTRY")"
    orm_account_create_hook_state || state=$?
    [[ "$state" -eq 2 ]] || { printf 'ambiguous create hook was not rejected (state %s).\n' "$state" >&2; exit 1; }
    if orm_ensure_account_create_hook || orm_remove_account_create_hook; then
        printf 'ambiguous create hook was accepted for mutation.\n' >&2; exit 1
    fi
    [[ "$(cat "$ORM_HOOK_REGISTRY")" == "$before" ]] || { printf 'ambiguous create hook changed registry.\n' >&2; exit 1; }
}
write_raw post script $'      escalateprivs: 0\n' "$registered_hook --run"
orm_account_create_hook_state
write_raw post script $'      escalateprivs: 0\n      blocking: 0\n' "$registered_hook --run"
orm_account_create_hook_state
cat >"$raw_list" <<EOF
Whostmgr:
   Accounts::Create:
      stage: post
      exectype: script
      escalateprivs: 1
      hook: /some/other/hook --run
      --
      escalateprivs: 0
      hook: $registered_hook --run
      stage: post
      exectype: script
      --
      stage: pre
      exectype: module
      hook: Other::Hook::run
      --
   Accounts::Remove:
      hook: /another/hook --run
      --
EOF
orm_account_create_hook_state
write_raw pre script $'      escalateprivs: 0\n' "$registered_hook --run"
assert_ambiguous
write_raw post module $'      escalateprivs: 0\n' "$registered_hook --run"
assert_ambiguous
write_raw post script $'      escalateprivs: 1\n' "$registered_hook --run"
assert_ambiguous
write_raw post script '' "$registered_hook --run"
assert_ambiguous
write_raw post script $'      escalateprivs: 0\n      escalateprivs: 0\n' "$registered_hook --run"
assert_ambiguous
write_raw post script $'      escalateprivs: 0\n      blocking: 1\n' "$registered_hook --run"
assert_ambiguous
write_raw post script $'      escalateprivs: 0\n      blocking: 0\n      blocking: 0\n' "$registered_hook --run"
assert_ambiguous
write_raw post script $'      escalateprivs: 0\n      blocking:\n' "$registered_hook --run"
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
write_raw post script $'      escalateprivs: 0\n      check: /unexpected/check\n' "$registered_hook --run"
assert_ambiguous
write_raw post script $'      escalateprivs: 0\n' "$registered_hook"
assert_ambiguous
write_raw post script $'      escalateprivs: 0\n' "$registered_hook --other"
assert_ambiguous
write_raw post script $'      escalateprivs: 0\n' "$registered_hook --run"
printf '      stage: post\n      exectype: script\n      escalateprivs: 0\n      hook: %s --run\n      --\n' "$registered_hook" >>"$raw_list"
assert_ambiguous
unset ORM_HOOK_RAW_LIST

orm_remove_account_create_hook
[[ "$ORM_ACCOUNT_HOOK_REMOVED" -eq 1 ]]
state=0
orm_account_create_hook_state || state=$?
[[ "$state" -eq 1 ]]
ORM_ACCOUNT_HOOK_ADDED=0
orm_ensure_account_create_hook
[[ "$ORM_ACCOUNT_HOOK_ADDED" -eq 1 ]]
rm -f -- "$ORM_HOOK_REGISTRY"
ORM_ACCOUNT_HOOK_ADDED=0
export ORM_FAIL_ADD_AFTER_WRITE=1
if orm_ensure_account_create_hook; then
    printf 'partial hook registration failure was incorrectly reported as success.\n' >&2
    exit 1
fi
unset ORM_FAIL_ADD_AFTER_WRITE
[[ "$ORM_ACCOUNT_HOOK_ADDED" -eq 1 ]]
orm_remove_account_create_hook
[[ "$ORM_ACCOUNT_HOOK_REMOVED" -eq 1 ]]

ORM_ACCOUNT_HOOK_ADDED=0
orm_ensure_account_create_hook
export ORM_FAIL_DELETE_AFTER_REMOVE=1
orm_remove_account_create_hook
unset ORM_FAIL_DELETE_AFTER_REMOVE
[[ "$ORM_ACCOUNT_HOOK_REMOVED" -eq 1 ]]
state=0
orm_account_create_hook_state || state=$?
[[ "$state" -eq 1 ]]
ORM_ACCOUNT_HOOK_ADDED=0
orm_ensure_account_create_hook
[[ "$ORM_ACCOUNT_HOOK_ADDED" -eq 1 ]]

printf 'Account create hook registration checks passed.\n'
