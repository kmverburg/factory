#!/usr/bin/env bash
# Tests for agents/access/apply.sh (fake curl, no network). Usage: bash agents/access/test.sh
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected '$2', got '$3'"; fail=1; fi; }
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
mkdir -p "$t/bin"; export STATE="$t/state" LOG="$t/log"; mkdir -p "$STATE"

cat > "$t/bin/curl" <<'CU'
#!/usr/bin/env bash
method=GET; data=""; url=""; want=0
while [ $# -gt 0 ]; do case "$1" in -X) method=$2; shift ;; -d) data=$2; shift ;; -w) want=1; shift ;; https://*) url=$1 ;; esac; shift; done
[ "$want" = 0 ] || trap 'printf "\n200"' EXIT
echo "$method ${url#*client/v4} $(echo "$data" | jq -c . 2>/dev/null)" >> "$LOG"
ok() { echo "{\"success\":true,\"result\":$1}"; }
rules() { jq -c '{name, decision, include, exclude, require}' <<<"$1"; }
case "$url" in
  */access/policies/pol1) ok "$(jq -c '.[0]' "$STATE/policies")" ;;
  */access/policies*) [ -f "$STATE/policies" ] || echo '[]' > "$STATE/policies"
    if [ "$method" = POST ]; then jq -c --argjson d "$data" '. + [$d + {id: "pol1", reusable: true}]' "$STATE/policies" > "$STATE/p.new" && mv "$STATE/p.new" "$STATE/policies"; ok '{"id":"pol1"}'
    else ok "$(cat "$STATE/policies")"; fi ;;
  */access/apps/*/policies/*) ok '{}' ;;
  */access/apps/*) id=${url##*/access/apps/}; id=${id%%\?*}
    if [ "$method" = PUT ]; then jq -c --arg id "$id" --argjson d "$data" 'map(if .id == $id then $d else . end)' "$STATE/apps" > "$STATE/a.new" && mv "$STATE/a.new" "$STATE/apps"; fi
    ok "$(jq -c --arg id "$id" '.[] | select(.id == $id)' "$STATE/apps")" ;;
  */access/apps*) ok "$(cat "$STATE/apps")" ;;
  *) echo '{}' ;;
esac
CU
chmod +x "$t/bin/curl"
export PATH="$t/bin:$PATH" CLOUDFLARE_API_TOKEN=cfat_secretvalueABCD CLOUDFLARE_ACCOUNT_ID=acc
SAME='{"id":"p-same","name":"Koen","decision":"allow","reusable":false,"include":[{"email":{"email":"k@example.com"}},{"email_domain":{"domain":"example.com"}}],"exclude":[],"require":[]}'
SAME_REORDERED='{"id":"p-same2","name":"Mine","decision":"allow","reusable":false,"include":[{"email_domain":{"domain":"example.com"}},{"email":{"email":"k@example.com"}}]}'
OTHER='{"id":"p-other","name":"Koen only","decision":"allow","reusable":false,"include":[{"email":{"email":"linear@example.com"}}],"exclude":[],"require":[]}'
reset() {
  rm -f "$STATE/policies"; : > "$LOG"
  jq -nc --argjson s "$SAME" --argjson r "$SAME_REORDERED" --argjson o "$OTHER" '[
    {id: "a-bp", name: "Backpack", domain: "backpack.example.com", policies: [$s]},
    {id: "a-feast", name: "Feast", domain: "feast.example.com", policies: [$o]},
    {id: "a-fm", name: "Foreman", domain: "foreman.example.com", policies: [$r]}]' > "$STATE/apps"
}
run() { [ -z "$SHOW" ] || echo "--"; bash "$here/apply.sh" "$@" > "$t/out" 2>&1; echo $? > "$t/code"; }
calls() { grep -c -- "$1" "$LOG" || true; }

reset; run --dry-run backpack
check "dry run: exit ok" 0 "$(cat "$t/code")"
check "dry run: writes nothing" 0 "$(grep -c '^\(POST\|PUT\|DELETE\)' "$LOG" || true)"

reset; run backpack feast foreman nosuchapp
check "creates the reusable policy once, from Backpack's rules" 1 "$(calls '^POST /accounts/acc/access/policies .*"name":"Factory apps".*"email":"k@example.com"')"
check "an unknown app fails the run" 1 "$(cat "$t/code")"
check "an unknown app is named" 1 "$(grep -c 'nosuchapp: no Access application matches' "$t/out")"
check "Backpack: standard policy only" '["pol1"]' "$(jq -c '.[] | select(.id == "a-bp") | .policies' "$STATE/apps" | jq -c 'map(if type == "object" then .id else . end)')"
check "Backpack: identical app-specific policy removed" 1 "$(calls '^DELETE /accounts/acc/access/apps/a-bp/policies/p-same *$')"
check "Foreman: same rules in another order count as identical" 1 "$(calls '^DELETE /accounts/acc/access/apps/a-fm/policies/p-same2 *$')"
check "Feast: differing policy kept" 0 "$(calls 'DELETE /accounts/acc/access/apps/a-feast')"
check "Feast: standard policy added next to its own" '["p-other","pol1"]' "$(jq -c '.[] | select(.id == "a-feast") | .policies | map(if type == "object" then .id else . end) | sort' "$STATE/apps")"
check "Feast: output says it differs" 1 "$(grep -c 'feast.*keeps its own policy.*differ' "$t/out")"
check "attached before removed" "PUT DELETE" "$(grep -m2 -o '^\(PUT\|DELETE\)' "$LOG" | tr '\n' ' ' | sed 's/ $//')"
check "the token is never printed" 0 "$(grep -c 'secretvalue' "$t/out" || true)"

# Again: the existing policy is reused and nothing is written.
: > "$LOG"; run backpack feast foreman nosuchapp
check "again: policy reused, not created" 0 "$(calls '^POST')"
check "again: backpack and foreman are already done" 0 "$(calls 'a-bp.*"policies"')"
check "again: policy never rewritten" 0 "$(calls '^\(PUT\|DELETE\) /accounts/acc/access/policies')"

# A policy that exists is never overwritten, even with other rules.
reset; echo '[{"id":"pol1","name":"Factory apps","decision":"allow","include":[{"email":{"email":"other@example.com"}}],"exclude":[],"require":[],"reusable":true}]' > "$STATE/policies"
run backpack
check "existing policy: not created again" 0 "$(calls '^POST /accounts/acc/access/policies')"
check "existing policy: Backpack's policy differs, so it stays" 0 "$(calls '^DELETE')"
check "existing policy: its rules are untouched" "other@example.com" "$(jq -r '.[0].include[0].email.email' "$STATE/policies")"

exit $fail
