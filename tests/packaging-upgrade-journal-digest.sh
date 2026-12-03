#!/usr/bin/env bash
set -Eeuo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
source "$repo_root/packaging/lib.sh"

test_root="$(mktemp -d)"
trap 'rm -rf -- "$test_root"' EXIT

old_file="$test_root/old package file"
candidate_file="$test_root/candidate package file"
printf 'original package bytes\n' >"$old_file"
printf 'candidate\000package bytes\n' >"$candidate_file"

reference_digest() {
    sha256sum -- "$1" | awk '{print $1}'
}

for path in "$old_file" "$candidate_file"; do
    expected="$(reference_digest "$path")"
    actual="$(orm_upgrade_journal_digest "$path")"
    [[ "$actual" == "$expected" ]] || {
        printf 'upgrade journal digest differs from the original pipeline.\n' >&2
        exit 1
    }
done

old_reference="$(reference_digest "$old_file")"
candidate_reference="$(reference_digest "$candidate_file")"
old_digest="$(orm_upgrade_journal_digest "$old_file")"
candidate_digest="$(orm_upgrade_journal_digest "$candidate_file")"
expected_row="$(printf 'file|example|/fixture/target|1|644|%s|644|%s\n' "$old_reference" "$candidate_reference")"
actual_row="$(printf 'file|example|/fixture/target|1|644|%s|644|%s\n' "$old_digest" "$candidate_digest")"
[[ "$actual_row" == "$expected_row" ]] || {
    printf 'upgrade journal file row changed.\n' >&2
    exit 1
}

printf 'changed after the first journal write\n' >>"$candidate_file"
changed_digest="$(orm_upgrade_journal_digest "$candidate_file")"
[[ "$changed_digest" == "$(reference_digest "$candidate_file")" \
    && "$changed_digest" != "$candidate_digest" ]] || {
    printf 'upgrade journal digest was not recomputed after a file changed.\n' >&2
    exit 1
}

if orm_upgrade_journal_digest "$test_root/missing" >/dev/null 2>&1; then
    printf 'upgrade journal digest accepted a missing file.\n' >&2
    exit 1
fi

sha256sum() {
    printf '%064d  partial-output\n' 0
    return 17
}
if orm_upgrade_journal_digest "$candidate_file" >/dev/null 2>&1; then
    printf 'upgrade journal digest ignored a hash command failure.\n' >&2
    exit 1
fi
unset -f sha256sum

printf 'Upgrade journal digest equivalence checks passed.\n'
