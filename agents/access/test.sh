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
  */access/apps*)
    if [ "$method" = POST ]; then
      [ -z "$FAIL_POST" ] || { trap - EXIT; printf '{"success":false,"errors":[{"message":"Authentication error"}]}\n403'; exit 0; }
      jq -c --argjson d "$data" '. + [$d + {id: "a-pub", aud: "pubaud"}]' "$STATE/apps" > "$STATE/a.new" && mv "$STATE/a.new" "$STATE/apps"; ok '{"id":"a-pub"}'
    else ok "$(cat "$STATE/apps")"; fi ;;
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

# Public routes (public-paths.json): a path-scoped Bypass application, created once, reused, dry-run writes nothing.
echo '{"foreman": ["/api/usage"]}' > "$t/public.json"; export PUBLIC_PATHS_FILE="$t/public.json"
pub() { bash "$here/public.sh" "$@" > "$t/out" 2>&1; echo $? > "$t/code"; }
reset; pub --dry-run
check "public dry run: exit ok" 0 "$(cat "$t/code")"
check "public dry run: says it would create" 1 "$(grep -c 'dry run: foreman.example.com/api/usage: would create' "$t/out")"
check "public dry run: warns that everything below is public too" 1 "$(grep -c 'foreman.example.com/api/usage is public, including everything below it (/api/usage/…)' "$t/out")"
check "public dry run: writes nothing" 0 "$(grep -c '^\(POST\|PUT\|DELETE\)' "$LOG" || true)"
reset; pub
check "public: exit ok" 0 "$(cat "$t/code")"
check "public: created for the domain plus the path" 1 "$(calls '^POST /accounts/acc/access/apps .*"domain":"foreman.example.com/api/usage"')"
check "public: Bypass policy for everyone" 1 "$(calls '^POST /accounts/acc/access/apps .*"decision":"bypass".*"include":\[{"everyone":{}}\]')"
check "public: self-hosted application" 1 "$(calls '^POST /accounts/acc/access/apps .*"type":"self_hosted"')"
check "public: warns that everything below is public too" 1 "$(grep -c 'foreman.example.com/api/usage is public, including everything below it (/api/usage/…)' "$t/out")"
check "public: output says created" 1 "$(grep -c 'foreman.example.com/api/usage: created' "$t/out")"
check "public: the login application is untouched" 0 "$(calls '^\(PUT\|DELETE\)')"
: > "$LOG"; pub
check "public again: reused, nothing created" 0 "$(calls '^POST')"
check "public again: output says reused" 1 "$(grep -c 'foreman.example.com/api/usage: reused' "$t/out")"
check "public again: dry run says it would reuse" 1 "$(bash "$here/public.sh" --dry-run 2>&1 | grep -c 'would reuse')"
# The standard login policy is never attached to the path application: apply.sh finds the app's own application.
: > "$LOG"; bash "$here/apply.sh" foreman > "$t/out" 2>&1
check "apply after public: the login application is the one changed" 1 "$(calls "^PUT.*a-fm")"
check "apply after public: the public application is not" 0 "$(calls "^PUT.*a-pub")"
reset; FAIL_POST=1 pub
check "public: a Cloudflare error fails the run with its real message" 1 "$(grep -c 'HTTP 403: Authentication error' "$t/out")"
check "public: failure exit code" 1 "$(cat "$t/code")"
check "public: the error names the permission" 1 "$(grep -c 'Access: Apps and Policies' "$t/out")"
echo '{"nosuchapp": ["/x"]}' > "$t/public.json"; reset; pub
check "public: an app without Access application is reported" 1 "$(grep -c 'nosuchapp: no Access application' "$t/out")"
check "public: that fails the run" 1 "$(cat "$t/code")"
# An existing application for the path without a Bypass policy is reported, not reused.
echo '{"foreman": ["/api/usage"]}' > "$t/public.json"; reset
jq -c '. + [{"id":"a-x","name":"x","domain":"foreman.example.com/api/usage","policies":[{"id":"p","decision":"allow"}]}]' "$STATE/apps" > "$STATE/a.new" && mv "$STATE/a.new" "$STATE/apps"; pub
check "public: an application that does not bypass is an error" 1 "$(grep -c 'has no Bypass policy' "$t/out")"

# The real public-paths.json: both Foreman ingest routes get a Bypass application (KV-112).
unset PUBLIC_PATHS_FILE; reset; pub
check "real file: exit ok" 0 "$(cat "$t/code")"
check "real file: /api/usage is made public" 1 "$(grep -c 'foreman.example.com/api/usage: ' "$t/out")"
check "real file: /api/ticket-records is made public" 1 "$(grep -c 'foreman.example.com/api/ticket-records: ' "$t/out")"
check "real file: /api/ticket-records is listed for foreman" true "$(jq -r '.foreman | index("/api/ticket-records") != null' "$here/public-paths.json")"
# The Access workflow runs by itself when that file changes on main (a push trigger limited to that file), and a push is no dry run.
wf="$here/../../.github/workflows/access.yml"
check "workflow: push trigger on main" 1 "$(awk '/^on:/{o=1} o&&/^  push:/{p=1} p&&/branches: \[main\]/{print 1; exit}' "$wf" | head -1)"
check "workflow: push limited to public-paths.json" 1 "$(grep -c '^      - agents/access/public-paths.json$' "$wf")"
check "workflow: a push is not a dry run" 1 "$(grep -c "github.event_name == 'workflow_dispatch' && inputs.dry_run" "$wf")"
check "workflow: can still be started by hand" 1 "$(grep -c '^  workflow_dispatch:' "$wf")"

exit $fail
