#!/usr/bin/env bash
# Tests for ci/check-argv.sh: it flags growing data passed as a jq --arg/--argjson value and accepts the safe forms.
# Usage: bash agents/ci/test-argv.sh
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected '$2', got '$3'"; fail=1; fi; }
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
# $1 = a line of script. Prints the exit status of the check on it.
try() { printf '%s\n' "$1" > "$tmp/s.sh"; bash "$here/check-argv.sh" "$tmp/s.sh" >/dev/null 2>&1; echo $?; }
check "--argjson with issues is flagged" 1 "$(try 'jq -nc --argjson i "$issues" "{i: \$i}"')"
check "--arg with a variable named page is flagged" 1 "$(try 'jq -c --arg p "$page" ".x" <<<"$y"')"
check "a jq variable named tickets is flagged" 1 "$(try 'jq -c --argjson tickets "$t" ".x"')"
check "all_records is flagged" 1 "$(try 'jq -c --argjson r "${all_records}" ".x"')"
check "--slurpfile is fine" 0 "$(try 'jq -nc --slurpfile i "$issues_file" "{i: \$i[0]}"')"
check "--rawfile is fine" 0 "$(try 'jq -nc --rawfile c "$tmp/new.yml" ".x"')"
check "a small value is fine" 0 "$(try 'jq -nc --arg t "$title" --argjson n "$now" ".x"')"
check "# small: explains why it stays small" 0 "$(try 'jq -nc --argjson i "$items" ".x"  # small: one week of deploys')"
check "names that only contain a word (allocate, pages_url) are fine" 0 "$(try 'jq -nc --arg a "$callback" --arg u "$homepage" ".x"')"
check "the scripts in agents/ are clean" 0 "$(bash "$here/check-argv.sh" >/dev/null 2>&1; echo $?)"
exit $fail
