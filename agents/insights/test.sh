#!/usr/bin/env bash
# Tests for the ticket records and their collector (docs/insights.md): deriving a record, the source mapping, batching, a dry run,
# a failing send. No network: Linear tickets come from a file and curl is faked. Usage: bash agents/insights/test.sh
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected '$2', got '$3'"; fail=1; fi; }
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"

L() { jq -nc --arg g "$1" --arg n "$2" '{group: (if $g == "" then null else $g end), name: $n}'; }
cat > "$tmp/issues.json" <<J
[
 {"identifier":"KV-1","title":"Autonomous one","url":"https://linear.app/koenv/issue/KV-1","createdAt":"2026-11-17T08:00:00.000Z","updatedAt":"2026-11-18T09:00:00.000Z","completedAt":"2026-11-18T08:00:00.000Z",
  "state":"Done","project":"Backpack","prs":["https://github.com/kmverburg/backpack/pull/5"],
  "labels":[$(L Delivery Autonomous),$(L Origin Agent),$(L "" "source:logs")],"history":[{"createdAt":"2026-11-18T02:00:00.000Z","to":"Agent Ready"}],"comments":[]},
 {"identifier":"KV-2","title":"Human involved","createdAt":"2026-11-10T08:00:00.000Z","updatedAt":"2026-11-20T09:00:00.000Z","completedAt":"2026-11-20T08:00:00.000Z",
  "state":"Done","project":"Feast","prs":[],
  "labels":[$(L Delivery "Human involved"),$(L Origin Human)],"history":[{"createdAt":"2026-11-10T08:00:00.000Z","to":"Agent Ready"},{"createdAt":"2026-11-19T08:00:00.000Z","to":"Agent Ready"},{"createdAt":"2026-11-21T08:00:00.000Z","to":"Agent Ready"}],
  "comments":[
   {"createdAt":"2026-11-18T09:00:00.000Z","body":"🙋 **What you need to decide:** ok?\n\nReviewer agent wants you to look at https://x/pull/2\n\n- Dev-only dependency update, 3 files\n\n<!-- factory-escalation: dependency-dev,schema -->"},
   {"createdAt":"2026-11-18T09:30:00.000Z","body":"🙋 **What you need to decide:** ok?\n\nReviewer agent wants you to look at https://x/pull/2\n\n- Still needs fixes after 2 automatic rounds.\n\n<!-- factory-escalation: fix-cap -->"},
   {"createdAt":"2026-11-18T09:40:00.000Z","body":"🙋 Reviewer agent wants you to look at https://x/pull/2\n\n- Old comment, 12 files\n"},
   {"createdAt":"2026-11-18T08:00:00.000Z","body":"🔧 Reviewer asked for fixes on https://x/pull/2 (round 1 of 2). The builder is on it:\n\n- a"},
   {"createdAt":"2026-11-18T08:30:00.000Z","body":"🔧 Reviewer asked for fixes on https://x/pull/2 (round 2 of 2). The builder is on it:\n\n- b"},
   {"createdAt":"2026-11-18T10:00:00.000Z","body":"💥 The factory build failed. Logs: https://x/runs/9\n\nClaude reported:\n\`\`\`\nRate limit hit at 12:00\n\`\`\`"},
   {"createdAt":"2026-11-18T11:00:00.000Z","body":"💥 The factory build failed. Logs: https://x/runs/10"}]},
 {"identifier":"KV-3","title":"Canceled","createdAt":"2026-11-11T08:00:00.000Z","updatedAt":"2026-11-12T08:00:00.000Z","completedAt":null,
  "state":"Canceled","labels":[$(L Origin Agent),$(L "" "factory:dependencies")],"history":[{"createdAt":"2026-11-11T20:00:00.000Z","to":"Agent Ready"}],"comments":[]},
 {"identifier":"KV-4","title":"$(printf 'x%.0s' $(seq 1 300))","createdAt":"2026-11-01T08:00:00.000Z","updatedAt":"2026-11-02T08:00:00.000Z","completedAt":"2026-11-05T08:00:00.000Z",
  "state":"Done","labels":[$(L Origin Human),$(L "" "factory:manual")],"history":[{"createdAt":"2026-11-01T08:00:00.000Z","to":"Todo"}],"comments":[]}
]
J
recs() { jq -c -L "$here" 'include "record"; [.[] | ticket_record]' "$1"; }
recs "$tmp/issues.json" > "$tmp/recs.json"
q() { jq -r "$1" "$tmp/recs.json"; }

# An autonomous ticket
check "autonomous: ticket" KV-1 "$(q '.[0].ticket')"
check "autonomous: url, project, repo" "https://linear.app/koenv/issue/KV-1 Backpack kmverburg/backpack" "$(q '.[0] | "\(.url) \(.project) \(.repo)"')"
check "autonomous: status" Done "$(q '.[0].status')"
check "autonomous: origin and delivery" "agent autonomous" "$(q '.[0] | "\(.origin) \(.delivery)"')"
check "autonomous: not manual" false "$(q '.[0].manual')"
check "autonomous: dates are ISO" "2026-11-17T08:00:00Z 2026-11-18T08:00:00Z" "$(q '.[0] | "\(.created_at) \(.completed_at)"')"
check "autonomous: agent ready and lead time" "2026-11-18T02:00:00Z 21600" "$(q '.[0] | "\(.agent_ready_at) \(.lead_time_seconds)"')"
check "autonomous: no rounds, escalations or failures" "0 false [] []" "$(q '.[0] | "\(.fix_rounds) \(.limit_hit) \(.escalations | tojson) \(.failures | tojson)"')"
check "autonomous: updated_at is the ticket's updatedAt" 2026-11-18T09:00:00Z "$(q '.[0].updated_at')"
# A human-involved ticket with reasons, rounds, failures
check "human involved: delivery" human_involved "$(q '.[1].delivery')"
check "human involved: lead time from the last move to Agent Ready before completion" 86400 "$(q '.[1].lead_time_seconds')"
check "human involved: fix rounds" 2 "$(q '.[1].fix_rounds')"
check "human involved: limit hit" true "$(q '.[1].limit_hit')"
check "human involved: escalation categories from the marker, counted per ticket" \
  '[{"category":"Old comment, N files","count":1},{"category":"dependency-dev","count":1},{"category":"fix-cap","count":1},{"category":"schema","count":1}]' "$(jq -c '.[1].escalations' "$tmp/recs.json")"
check "human involved: failure causes, normalised" '[{"cause":"Rate limit hit at N:N","count":1},{"cause":"no cause reported","count":1}]' "$(jq -c '.[1].failures' "$tmp/recs.json")"
check "human involved: origin human, source linear" "human linear" "$(q '.[1] | "\(.origin) \(.source)"')"
# A canceled ticket
check "canceled: status" Canceled "$(q '.[2].status')"
check "canceled: no completion, no lead time" "null null" "$(q '.[2] | "\(.completed_at) \(.lead_time_seconds)"')"
check "canceled: source from the dependencies label" deps "$(q '.[2].source')"
check "canceled: no delivery, no repo" "null null" "$(q '.[2] | "\(.delivery) \(.repo)"')"
# Never in Agent Ready, manual, long title
check "never Agent Ready: no lead time, no agent_ready_at" "null null" "$(q '.[3] | "\(.lead_time_seconds) \(.agent_ready_at)"')"
check "never Agent Ready: completed" 2026-11-05T08:00:00Z "$(q '.[3].completed_at')"
check "manual ticket" true "$(q '.[3].manual')"
check "title cut to 200 characters" 200 "$(q '.[3].title | length')"

# Source mapping
src() { jq -nc --argjson l "$1" '{identifier: "KV-9", createdAt: "2026-11-01T08:00:00.000Z", labels: $l, history: [], comments: []}' | jq -c -L "$here" 'include "record"; ticket_record | .source'; }
check "source: source:logs" '"scout"' "$(src "[$(L "" source:logs),$(L Origin Agent)]")"
check "source: factory:health" '"health"' "$(src "[$(L "" factory:health),$(L Origin Agent)]")"
check "source: factory:follow-up" '"reviewer_follow_up"' "$(src "[$(L "" factory:follow-up),$(L Origin Agent)]")"
check "source: factory:rule-proposal" '"rule_proposal"' "$(src "[$(L "" factory:rule-proposal),$(L Origin Agent)]")"
check "source: factory:dependencies" '"deps"' "$(src "[$(L "" factory:dependencies),$(L Origin Agent)]")"
check "source: New app" '"new_app"' "$(src "[$(L "" 'New app'),$(L Origin Agent)]")"
check "source: other Origin Agent" '"other"' "$(src "[$(L Origin Agent)]")"
check "source: Origin Human" '"linear"' "$(src "[$(L Origin Human)]")"
check "source: no Origin" 'null' "$(src "[]")"
check "source: label case does not matter" '"scout"' "$(src "[$(L "" Source:Logs)]")"

# The collector. A fake curl records the requests and answers with a status of our choice.
cat > "$tmp/bin/curl" <<'C'
#!/usr/bin/env bash
echo "$*" >> "$CURL_LOG"
body=""; out=""; prev=""
for a in "$@"; do
  case "$prev" in --data-binary) body=${a#@} ;; -o) out=$a ;; esac
  prev=$a
done
case " $* " in *" -K - "*) cat >> "$CURL_LOG" ;; esac
[ -z "$CURL_FAIL" ] || exit 7
n=$(jq length "$body" 2>/dev/null || echo 0)
[ -z "$out" ] || jq -nc --argjson n "$n" --argjson ign "${IGNORE_PER_BATCH:-0}" '{ok: true, received: $n, stored: ($n - $ign), ignored: $ign}' > "$out"
printf '%s' "${CURL_CODE:-200}"
C
chmod +x "$tmp/bin/curl"
export CURL_LOG="$tmp/curl.log" PATH="$tmp/bin:$PATH" FOREMAN_URL=https://foreman.test FOREMAN_INGEST_SECRET=s3cret-value INSIGHTS_ISSUES_FILE="$tmp/issues.json"
unset DRY_RUN ALL
run() { bash "$here/collect.sh" "$@" > "$tmp/out.txt" 2>&1; echo $? > "$tmp/code"; }
code() { cat "$tmp/code"; }
cnt() { grep -c "$1" "$2" || true; }

: > "$CURL_LOG"; run
check "send: exit ok" 0 "$(code)"
check "send: posts to /api/ticket-records" 1 "$(cnt 'POST https://foreman.test/api/ticket-records' "$CURL_LOG")"
check "send: the secret is the bearer token, sent through stdin" 1 "$(cnt 'Authorization: Bearer s3cret-value' "$CURL_LOG")"
check "send: the secret is not printed" 0 "$(cnt 's3cret-value' "$tmp/out.txt")"
check "send: redirects are not followed" 0 "$(cnt ' -L \|--location' "$CURL_LOG")"
check "send: says how many were sent" 1 "$(cnt 'Sent 4 ticket record(s) to Foreman.*4 stored, 0 ignored as older' "$tmp/out.txt")"
IGNORE_PER_BATCH=3 run
check "send: says how many Foreman ignored as older" 1 "$(cnt 'Sent 4 ticket record(s).*1 stored, 3 ignored as older' "$tmp/out.txt")"

# Dry run
: > "$CURL_LOG"; DRY_RUN=true FOREMAN_URL='' FOREMAN_INGEST_SECRET='' run
check "dry run: exit ok" 0 "$(code)"
check "dry run: counts the records" 1 "$(cnt 'Dry run: would send 4 ticket record(s).*in 1 request' "$tmp/out.txt")"
check "dry run: sends nothing" 0 "$(wc -l < "$CURL_LOG" | tr -d ' ')"
: > "$CURL_LOG"; run --dry-run
check "dry run flag: sends nothing" "0 1" "$(wc -l < "$CURL_LOG" | tr -d ' ') $(cnt 'Dry run' "$tmp/out.txt")"
run --nonsense
check "unknown argument fails" 1 "$(code)"
FOREMAN_URL='' run
check "no Foreman settings: fails" 1 "$(code)"

# A failing send: any status but 2xx fails with the status shown
for c in 301 302 401 403 500; do
  CURL_CODE=$c run
  check "failing send: HTTP $c fails" 1 "$(code)"
  check "failing send: HTTP $c is named" 1 "$(cnt "Foreman answered HTTP $c instead of 2xx" "$tmp/out.txt")"
  check "failing send: HTTP $c does not print the secret" 0 "$(cnt 's3cret-value' "$tmp/out.txt")"
done
CURL_FAIL=1 run
check "failing send: no answer fails" 1 "$(code)"
check "failing send: no answer says so" 1 "$(cnt 'no answer' "$tmp/out.txt")"

# Batching: at most N records and M bytes per request
jq -c '[range(0; 25) as $i | .[0] + {identifier: "KV-\($i + 100)"}]' "$tmp/issues.json" > "$tmp/many.json"
: > "$CURL_LOG"; INSIGHTS_ISSUES_FILE="$tmp/many.json" INSIGHTS_BATCH_RECORDS=10 run
check "batching by count: 3 requests for 25 records" 3 "$(cnt '^-sS\|POST' "$CURL_LOG")"
check "batching by count: summary" 1 "$(cnt 'Sent 25 ticket record(s)' "$tmp/out.txt")"
INSIGHTS_ISSUES_FILE="$tmp/many.json" INSIGHTS_BATCH_BYTES=3000 run --dry-run
check "batching by size: more than one request" 1 "$([ "$(grep -o 'in [0-9]* request' "$tmp/out.txt" | grep -o '[0-9]*')" -gt 1 ] && echo 1 || echo 0)"
# Every batch body stays within the limits (1000 records, 1 MB) at the defaults
jq -c '[range(0; 2500) as $i | .[0] + {identifier: "KV-\($i + 1000)", title: ("t" * 150)}]' "$tmp/issues.json" > "$tmp/huge.json"
INSIGHTS_ISSUES_FILE="$tmp/huge.json" run --dry-run
check "defaults: 2500 records in 3 requests of at most 1000" "1" "$(cnt 'would send 2500 ticket record(s).*in 3 request' "$tmp/out.txt")"
exit $fail
