#!/usr/bin/env bash
# Tests for re-routing a ticket to another project (agents/lib/reroute.sh, KV-122). linear_gql is faked, no network.
# Usage: bash agents/lib/test-reroute.sh
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$here/linear.sh"
source "$here/reroute.sh"
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected '$2', got '$3'"; fail=1; fi; }
CALLS=$(mktemp); WR=$(mktemp); trap 'rm -f "$CALLS" "$WR"' EXIT
printf '%s\n' '{' '  "vars": { "PROJECT_REPOS": { "Factory": "factory", "Foreman": "foreman" } }' '}' > "$WR"
export WRANGLER_CONFIG=$WR
TEAM='{"id":"t1","states":{"nodes":[{"id":"s-ar","name":"Agent Ready","type":"unstarted"},{"id":"s-wk","name":"Agent Working","type":"started"}]},"labels":{"nodes":[{"id":"d-human","name":"Human involved","parent":{"name":"Delivery"}}]}}'
# The ticket sits in the Factory project (p-factory); COMMENTS = the comment bodies it already has.
linear_gql() {
  case "$1" in
    *"projects(first"*) jq -nc --arg n "$(jq -r .n <<<"$2")" '{data: {projects: {nodes: [{id: ("p-" + ($n | ascii_downcase)), name: $n, teams: {nodes: ['"$TEAM"']}}]}}}' ;;
    *"comments(first"*) jq -nc --argjson c "${COMMENTS:-[]}" '{data: {issue: {comments: {nodes: ($c | map({body: .}))}}}}' ;;
    *"issue(id"*) echo '{"data":{"issue":{"id":"uuid-KV-5","identifier":"KV-5","state":{"name":"Agent Working","type":"started"},"project":{"id":"p-factory"},"labels":{"nodes":[]},"team":'"$TEAM"'}}}' ;;
    *issueUpdate*) echo "update	$(jq -c . <<<"$2")" >> "$CALLS"; echo '{"data":{}}' ;;
    *commentCreate*) echo "comment	$(jq -c . <<<"$2")" >> "$CALLS"; echo '{"data":{}}' ;;
    *issueAddLabel*) echo "label	$(jq -c . <<<"$2")" >> "$CALLS"; echo '{"data":{}}' ;;
  esac
}
run() { : > "$CALLS"; RES=$(linear_reroute KV-5 "$1" 2>/dev/null); }

COMMENTS='[]'; run foreman
check "re-route: result" "moved Foreman" "$RES"
check "re-route: moved to the project of the repo" "uuid-KV-5 p-foreman" "$(grep '^update' "$CALLS" | grep '"p"' | cut -f2- | jq -r '"\(.id) \(.p)"')"
check "re-route: comment says where and why" "🔁 Moved to Foreman: the change belongs in foreman. The builder starts again there." "$(grep '^comment' "$CALLS" | cut -f2- | jq -r .b)"
check "re-route: Agent Ready again" 1 "$(grep '^update' "$CALLS" | grep -c 's-ar')"
check "re-route: no Human involved label" 0 "$(grep -c '^label' "$CALLS")"
check "re-route: project change comes before Agent Ready" '"p"' "$(grep '^update' "$CALLS" | head -1 | grep -o '"p"\|"s"' | head -1)"

COMMENTS='["🔁 Moved to Foreman: the change belongs in foreman."]'; run foreman
check "second wrong-repo answer: not moved again" again "$RES"
check "second wrong-repo answer: nothing changed" 0 "$(wc -l < "$CALLS" | tr -d ' ')"

COMMENTS='[]'; run mystery
check "unknown repo: not moved" unknown "$RES"
check "unknown repo: nothing changed" 0 "$(wc -l < "$CALLS" | tr -d ' ')"

run factory
check "the repo the ticket is already in: same" same "$RES"
exit $fail
