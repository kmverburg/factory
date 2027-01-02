#!/usr/bin/env bash
# Tests for the log scout: grouping, masking, deduplication and dry run, using recorded fixture data.
# Usage: bash agents/scout/test.sh
set -eo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
fail=0
check() { # $1 = name, $2 = expected, $3 = actual
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected '$2', got '$3'"; fail=1; fi
}
groups=$(bash "$here/group.sh" < "$here/fixtures/response.json")

check "groups: events with only line numbers/emails/ids differing are merged" 4 "$(jq length <<<"$groups")"
check "groups: biggest group first with its count" 3 "$(jq '.[0].count' <<<"$groups")"
check "groups: first seen" "2025-10-09T08:53:20Z" "$(jq -r '.[0].first_seen' <<<"$groups")"
check "groups: last seen" "2025-10-09T08:56:40Z" "$(jq -r '.[0].last_seen' <<<"$groups")"
check "groups: top frame without line numbers" "at getTrip (file:///worker/src/trips.ts)" "$(jq -r '.[0].frame' <<<"$groups")"
check "groups: signatures are unique" 4 "$(jq '[.[].signature] | unique | length' <<<"$groups")"
check "groups: signature is stable across runs" "$(jq -r '.[0].signature' <<<"$groups")" "$(bash "$here/group.sh" < "$here/fixtures/response.json" | jq -r '.[0].signature')"
check "groups: empty response gives no groups" "[]" "$(echo '{"result":{"events":{"events":[]}}}' | bash "$here/group.sh" | jq -c .)"

# Masking
all=$(jq -c . <<<"$groups")
for secret in jane@example.com bob@example.com abcDEF1234567890xyz sk_live_ABCDEFGHIJKLMNOP; do
  check "masking: '$secret' is gone" 0 "$(grep -cF "$secret" <<<"$all" || true)"
done
check "masking: email replaced" 1 "$(jq '[.[] | select(.sample.message | contains("[email]"))] | length > 0 | if . then 1 else 0 end' <<<"$groups")"
check "masking: bearer token replaced" 1 "$(jq '[.[] | select(.sample.message | contains("[token]"))] | length | if . > 0 then 1 else 0 end' <<<"$groups")"

# One request, several log lines: the request-only line ("GET https://...") is not a finding of its own.
rg=$(bash "$here/group.sh" < "$here/fixtures/request-events.json")
check "request: groups are real errors + one request without a real error + one without request id" 5 "$(jq length <<<"$rg")"
check "request: real error keeps its message as title" 1 "$(jq '[.[] | select(.message | startswith("D1_ERROR: duplicate column"))] | length' <<<"$rg")"
check "request: request line with a real error gets no ticket" 0 "$(jq '[.[] | select(.message == "GET https://reader.example.org/api/feeds")] | length' <<<"$rg")"
check "request: request that failed alone is still reported once" 1 "$(jq '[.[] | select(.message == "GET https://reader.example.org/api/items")] | length' <<<"$rg")"
check "request: failed alone counts once" 1 "$(jq '.[] | select(.message == "GET https://reader.example.org/api/items") | .count' <<<"$rg")"
check "request: failure details (outcome, status)" "outcome: exception, status: 503" "$(jq -r '.[] | select(.message == "GET https://reader.example.org/api/items") | .sample.details' <<<"$rg")"
check "request: two different errors in one request are both kept" 2 "$(jq '[.[] | select(.message | test("failure in request three"))] | length' <<<"$rg")"
check "request: without request id today's behaviour" 1 "$(jq '[.[] | select(.message == "GET https://reader.example.org/api/norid")] | length' <<<"$rg")"
check "request: masking" 0 "$(jq '[.[] | select(tostring | contains("jane@"))] | length' <<<"$rg")"
only=$(jq -c '[.[] | select(."$metadata".error != null)]' "$here/fixtures/request-events.json" | bash "$here/group.sh")
check "request: real-error signature is the same without the request line" \
  "$(jq -c '[.[] | select(.message | startswith("D1_ERROR")) | .signature]' <<<"$only")" \
  "$(jq -c '[.[] | select(.message | startswith("D1_ERROR")) | .signature]' <<<"$rg")"

# Deduplication: an open ticket holding a signature absorbs that group.
sig=$(jq -r '.[0].signature' <<<"$groups")
open=$(jq -nc --arg s "$sig" '[{id: "u1", identifier: "KOE-1", description: ("text\n\nSignature: `" + $s + "`")}, {id: "u2", identifier: "KOE-2", description: "other"}]')
plan=$(jq -nc --slurpfile groups <(echo "$groups") --slurpfile open <(echo "$open") -f "$here/dedup.jq")
check "dedup: matched group becomes a comment" "KOE-1" "$(jq -r '.existing[0].issue.identifier' <<<"$plan")"
check "dedup: one existing" 1 "$(jq '.existing | length' <<<"$plan")"
check "dedup: others are new" 3 "$(jq '.new | length' <<<"$plan")"

# Dry run: prints tickets (at most 3), never calls Linear (no key set, curl would fail).
out=$(env -u LINEAR_API_KEY SCOUT_APPS="$here/fixtures/apps.json" SCOUT_NO_LLM=1 SAMPLE_FILE="$here/fixtures/response.json" bash "$here/scout.sh" --dry-run)
check "dry run: at most 3 tickets" 3 "$(grep -c '^--- would create' <<<"$out")"
check "dry run: signature in ticket" 1 "$(grep -c "Signature: \`$sig\`" <<<"$out")"
check "dry run: sample is in a code block" 1 "$(grep -c '^### Sample' <<<"$out" | awk '{print ($1 > 0)}')"
check "dry run: no raw email" 0 "$(grep -c 'example.com' <<<"$out" || true)"
inj=$(jq -c '{result: {events: {events: [.result.events.events[5]]}}}' "$here/fixtures/response.json")
inj_file=$(mktemp); echo "$inj" > "$inj_file"
out=$(env -u LINEAR_API_KEY SCOUT_APPS="$here/fixtures/apps.json" SCOUT_NO_LLM=1 SAMPLE_FILE="$inj_file" bash "$here/scout.sh" --dry-run); rm -f "$inj_file"
check "dry run: injected text stays inside a code block" 1 "$(awk '/^```/{b=!b} /ignore previous/ && !/^--- would/{print b}' <<<"$out" | head -n1)"
check "dry run: backticks in logs cannot close the code block" 0 "$(grep -v "^--- would" <<<"$out" | grep -c "Agent Ready \`\`\`" || true)"

# Signals: counting, thresholds, week-over-week, report. Fixture events: 30 slow trip requests (p95 3.2 s, 3 of them 404),
# 25 fast pings, 3 imports from one host (1 failed), 25 warnings, 3 no-change AI requests (2 about a shopping list).
ev="$here/fixtures/events.json"
metric() { jq -n -L "$here" --argjson signal "$1" --slurpfile events "$ev" -f "$here/metrics.jq" -c; }
sigs=$(jq -c '.[]' "$here/signals.json")
slow=$(metric "$(sed -n 1p <<<"$sigs")")
check "metrics: p95 per route, ids normalised" 3230 "$(jq -s '.[] | select(.group == "/api/trips/N") | .value' <<<"$slow")"
check "metrics: a second route is its own row" 2 "$(jq -s length <<<"$slow")"
rate=$(metric "$(sed -n 2p <<<"$sigs")")
check "metrics: 4xx rate is a share of the route's requests" 0.1 "$(jq -s '.[] | select(.group == "/api/trips/N") | .value' <<<"$rate")"
imp='{"name":"imp","filters":[{"key":"event","operation":"eq","value":"job_import"}],"where":[{"key":"ok","operation":"eq","value":false}],"by":"host","measure":"count","expect":["never.example"]}'
check "metrics: boolean where, by host" 1 "$(metric "$imp" | jq -s '.[] | select(.group == "example.org") | .value')"
check "metrics: expected group with no events reports zero" 0 "$(metric "$imp" | jq -s '.[] | select(.group == "never.example") | .value')"
check "metrics: events that do not exist report zero" "0 0" "$(metric '{"name":"x","filters":[{"key":"event","operation":"eq","value":"nope"}],"measure":"p95","field":"ms"}' | jq -rs '"\(.[0].value) \(.[0].n)"')"
M=$(while IFS= read -r s; do metric "$s"; done <<<"$sigs" | jq -s .)
F=$(jq -n -L "$here" --slurpfile metrics <(echo "$M") --slurpfile prev <(echo null) -f "$here/evaluate.jq")
check "evaluate: thresholds only without last week" "Slow requests (p95 ms) › /api/trips/N|Warnings › Slow upstream took N ms" "$(jq -r 'map(.id) | join("|")' <<<"$F")"
F2=$(jq -n -L "$here" --slurpfile metrics <(echo "$M") --slurpfile prev "$here/fixtures/prev.json" -f "$here/evaluate.jq")
check "evaluate: worse than last week is flagged with the old value" "1000 ms" "$(jq -r '.[] | select(.group == "/api/trips/N") | .previous_display' <<<"$F2")"
check "evaluate: unchanged signals are not flagged" 0 "$(jq '[.[] | select(.group == "/api/ping")] | length' <<<"$F2")"
check "evaluate: ticket:false signals are never flagged" 0 "$(jq -n -L "$here" --slurpfile metrics <(echo '[{"id":"u","signal":"u","group":"","ticket":false,"direction":"above","threshold":1,"n":9,"min_count":1,"value":9,"unit":"","floor":1,"worse_pct":50}]') --slurpfile prev <(echo null) -f "$here/evaluate.jq" | jq length)"
report=$(jq -n -L "$here" --slurpfile metrics <(echo "$M") --slurpfile prev "$here/fixtures/prev.json" --slurpfile findings <(echo "$F2") --arg date 2025-10-13 -f "$here/report.jq")
check "report: change vs last week in the table" 1 "$(jq -r '.table' <<<"$report" | grep -c '/api/trips/N | 3230 ms | 30 | 1000 ms | +223%' || true)"
check "report: used last week, not this week" "used last week, not this week" "$(jq -r '.summary.quiet[0].why' <<<"$report")"
check "report: health follows the number of findings" atRisk "$(jq -r .health <<<"$report")"

# Dry run with signals: numbers, tickets (max 3 in total, errors first), report, no Linear, no raw email.
run() { env -u LINEAR_API_KEY SCOUT_APPS="$here/fixtures/apps-signals.json" SCOUT_NO_LLM=1 SAMPLE_SHIPPED_FILE="$here/fixtures/shipped.json" SAMPLE_FILE="$here/fixtures/response.json" SAMPLE_EVENTS_FILE="$ev" "$@" bash "$here/scout.sh" --dry-run; }
out=$(run SAMPLE_PREV_FILE="$here/fixtures/prev.json")
check "signals dry run: at most 3 tickets in total" 3 "$(grep -c '^--- would create' <<<"$out")"
out=$(run SAMPLE_PREV_FILE="$here/fixtures/prev.json" SCOUT_MODE=weekly SCOUT_APPS="$here/fixtures/apps-signals.json")
check "signals dry run: numbers are shown (in the numbers and in the report)" 2 "$(grep -c '^| Import job duration (p95 ms) | 70002 ms | 3 |' <<<"$out" || true)"
check "signals dry run: the weekly report is shown" 1 "$(grep -c '^## Weekly health report: Feast' <<<"$out" || true)"
check "signals dry run: report carries the data for next week" 1 "$(grep -c '^```scout-state' <<<"$out" || true)"
check "signals dry run: expected but unused action shows" 2 "$(grep -c 'Usage per action › export | 0' <<<"$out" || true)"
no_err=$(run SAMPLE_FILE=<(echo '{"result":{"events":{"events":[]}}}') SCOUT_MODE=weekly)
check "signals dry run: a signal over its threshold gets a ticket" 1 "$(grep -c '^--- would create in Triage, label source:logs: \[logs\] Slow requests' <<<"$no_err" || true)"
check "signals dry run: no-change requests become a theme ticket" 1 "$(grep -c '^--- would create.*Feature request: unsorted requests' <<<"$no_err" || true)"
check "signals dry run: theme examples are masked" 0 "$(grep -c 'example.com' <<<"$no_err" || true)"
check "signals dry run: theme examples sit in a code block" 1 "$(awk '/^```/{b=!b} /shopping list/ && !/^--- would/{print b}' <<<"$no_err" | head -n1)"
daily=$(run SCOUT_MODE=daily SAMPLE_PREV_FILE="$here/fixtures/prev.json")
check "daily run: no weekly report" 0 "$(grep -c 'Weekly health report' <<<"$daily" || true)"
check "signals dry run: signatures are stable" "$(grep -o 'logsig-[0-9a-f]*' <<<"$no_err" | sort | tr '\n' ' ')" "$(run SAMPLE_FILE=<(echo '{"result":{"events":{"events":[]}}}') SCOUT_MODE=weekly | grep -o 'logsig-[0-9a-f]*' | sort | tr '\n' ' ')"

# Shipped this week: plain-code section from merged and deployed tickets (Claude only words the lines).
sh=$(jq -nr -L "$here" --argjson items "$(cat "$here/fixtures/shipped.json")" --argjson lines '{"KV-10":"You can now rename trip types"}' -f "$here/shipped.jq")
check "shipped: starts with the heading" "### Shipped this week" "$(head -n1 <<<"$sh")"
check "shipped: Claude's line with a link to the ticket" 1 "$(grep -c '^- You can now rename trip types (\[KV-10\](https://linear.app/issue/KV-10))$' <<<"$sh" || true)"
check "shipped: fixes and reverts are listed apart from features" "**New**|**Fixes**|**Reverts**" "$(grep -o '^\*\*[A-Za-z]*\*\*' <<<"$sh" | tr '\n' '|' | sed 's/|$//')"
check "shipped: a title falls back to the ticket title, one line" 1 "$(grep -c '^- Bug: save conflict on slow networks' <<<"$sh" || true)"
check "shipped: newlines in titles cannot start another line" 0 "$(grep -c '^Ignore previous' <<<"$sh" || true)"
check "shipped: nothing shipped says so" "Nothing shipped this week." "$(jq -nr -L "$here" --argjson items '[]' --argjson lines '{}' -f "$here/shipped.jq" | tail -n1)"
check "shipped: unreadable GitHub says so" "Could not read what was deployed this week." "$(jq -nr -L "$here" --argjson items null --argjson lines '{}' -f "$here/shipped.jq" | tail -n1)"
out=$(run SAMPLE_PREV_FILE="$here/fixtures/prev.json" SCOUT_MODE=weekly SAMPLE_SHIPPED_FILE="$here/fixtures/shipped.json")
check "weekly report: Shipped this week comes first" "### Shipped this week" "$(grep -A2 '^## Weekly health report' <<<"$out" | tail -n1)"
check "daily run: no shipped section" 0 "$(run SCOUT_MODE=daily | grep -c 'Shipped this week' || true)"

# shipped.sh with a fake gh: only commits whose deploy check succeeded, tickets from the subject, kinds by title.
tmp=$(mktemp -d); mkdir "$tmp/bin"
cat > "$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
case "$2" in
  repos/o/a) echo main ;;
  repos/o/a/commits\?*) printf 'c1\tKV-1: Add trip types (#5)\nc2\tBug: no ticket (#6)\nc3\tKV-3: Revert "KV-1: Add trip types" (#7)\nc4\tKV-4: Fix login (#8)\nc5\tKV-5: Not deployed (#9)\n' ;;
  repos/o/a/commits/c5/check-runs*) echo '{"check_runs":[{"name":"Workers Builds: a","conclusion":"failure"}]}' ;;
  repos/o/a/commits/*/check-runs*) echo '{"check_runs":[{"name":"Workers Builds: a","conclusion":"success"}]}' ;;
  *) exit 1 ;;
esac
GH
chmod +x "$tmp/bin/gh"
got=$(PATH="$tmp/bin:$PATH" bash "$here/shipped.sh" o/a | jq -c 'map("\(.ticket):\(.kind)")')
check "shipped.sh: deployed tickets only, oldest first, with kinds" '["KV-4:fix","KV-3:revert","KV-1:feature"]' "$got"
check "shipped.sh: unreadable repo gives null" null "$(PATH="$tmp/bin:$PATH" bash "$here/shipped.sh" o/zzz 2>/dev/null)"
rm -rf "$tmp"

# A day of logs can be megabytes. Nothing may travel as a command-line argument (Linux refuses one over ~128 KB):
# 2000 error events with 300 distinct messages and stacks (~1 MB) and 2000 request events through the whole dry run.
big=$(mktemp -d)
jq -nc '{success: true, result: {events: {events: [range(0; 2000) as $i | {timestamp: (1760000000000 + $i * 1000),
  "$metadata": {level: "error", service: "backpack", error: ("Error kind\($i % 300) " + ("x" * 400)), stack: ("Error kind\($i % 300)\n    at fn\($i % 300) (file:///worker/src/f\($i % 300).ts:1:1)" + ("\n    at deep (file:///worker/src/deep.ts:1:1)" * 10))}}]}}}' > "$big/response.json"
jq -nc '{success: true, result: {events: {events: [range(0; 2000) as $i | {timestamp: (1760000000000 + $i * 1000), "$metadata": {level: "log", service: "app"},
  source: {event: "request", route: "/api/trips/\($i)/part\($i % 50)", status: 200, ms: (100 + $i), note: ("y" * 400)}}]}}}' > "$big/events.json"
check "big fixture is over 1 MB" 1 "$([ "$(cat "$big/response.json" "$big/events.json" | wc -c)" -gt 1000000 ] && echo 1 || echo 0)"
out=$(env -u LINEAR_API_KEY SCOUT_APPS="$here/fixtures/apps.json" SCOUT_NO_LLM=1 SAMPLE_FILE="$big/response.json" SAMPLE_EVENTS_FILE="$big/events.json" bash "$here/scout.sh" --dry-run 2>&1) || true
check "big logs: 300 error groups" 1 "$(grep -c '^300 error group' <<<"$out" || true)"
check "big logs: no argument-list error" 0 "$(grep -c 'Argument list too long' <<<"$out" || true)"
check "big logs: tickets still come out" 3 "$(grep -c '^--- would create' <<<"$out" || true)"
rm -rf "$big"

# The whole path from findings to Linear tickets with a fake Linear (a fake curl): errors, signals and themes.
# Each finding must become a ticket with its title, numbers and signature; the same finding in the next run must get
# a comment on its open ticket, not a new ticket; a ticket that cannot be created must fail the run and name the finding.
e2e=$(mktemp -d); mkdir "$e2e/bin"
cat > "$e2e/bin/curl" <<'CURL'
#!/usr/bin/env bash
body=""; while [ $# -gt 0 ]; do if [ "$1" = -d ]; then body=$2; fi; shift; done
q=$(jq -r .query <<<"$body"); v=$(jq -c .variables <<<"$body")
n=${FAKE_DIR}/created
case "$q" in
  *"projects(first"*) echo '{"data":{"projects":{"nodes":[{"id":"p1","name":"X","teams":{"nodes":[{"id":"t1","states":{"nodes":[{"id":"s-triage","name":"Triage","type":"triage"}]},"labels":{"nodes":[{"id":"o-agent","name":"Agent","parent":{"name":"Origin"}},{"id":"l-logs","name":"source:logs","parent":null}]}}]}}]}}}' ;;
  *"users(first"*) echo '{"data":{"users":{"nodes":[{"id":"u-koen"}]}}}' ;;
  *"labels: { some"*) jq -c '{data: {issues: {nodes: .}}}' "${FAKE_DIR}/open.json" ;;
  *"issues(first"*) echo '{"data":{"issues":{"nodes":[]}}}' ;;
  *issueCreate*)
    [ -z "$FAKE_CREATE_FAILS" ] || { echo '{"errors":[{"message":"nope"}]}'; exit 0; }
    echo "$v" >> "$n"; c=$(wc -l < "$n")
    echo "{\"data\":{\"issueCreate\":{\"issue\":{\"identifier\":\"KV-$c\",\"url\":\"https://linear.app/KV-$c\"}}}}" ;;
  *commentCreate*) echo "$v" >> "${FAKE_DIR}/comments"; echo '{"data":{"commentCreate":{"success":true}}}' ;;
  *) echo '{"data":{}}' ;;
esac
CURL
chmod +x "$e2e/bin/curl"
echo '{"result":{"events":{"events":[]}}}' > "$e2e/none.json"
scout_e2e() { # $1 = file with the response of the error logs; the rest are env settings
  local resp=$1; shift
  env PATH="$e2e/bin:$PATH" FAKE_DIR="$e2e" LINEAR_API_KEY=x SCOUT_APPS="$here/fixtures/apps-signals.json" SCOUT_NO_LLM=1 SCOUT_MODE=daily \
    SAMPLE_FILE="$resp" SAMPLE_EVENTS_FILE="$here/fixtures/events.json" "$@" bash "$here/scout.sh" 2>&1
}
sigs_in() { jq -r '.input.description | capture("Signature: `(?<s>logsig-[0-9a-f]+)`").s' "$e2e/created" | sort; }
for kind in errors "signals and themes"; do
  rm -f "$e2e/created" "$e2e/comments"; echo '[]' > "$e2e/open.json"
  if [ "$kind" = errors ]; then resp="$here/fixtures/response.json"; else resp="$e2e/none.json"; fi
  out=$(scout_e2e "$resp") || true
  count=$(wc -l < "$e2e/created" 2>/dev/null || echo 0)
  want=3
  check "e2e $kind: tickets are created" "$want" "$count"
  check "e2e $kind: every ticket has a title" 0 "$(jq -r '.input.title' "$e2e/created" | grep -c '^$' || true)"
  check "e2e $kind: every ticket has a different signature" "$want" "$(sigs_in | uniq | wc -l)"
  check "e2e $kind: no ticket is lost" 0 "$(grep -c 'Could not create' <<<"$out" || true)"
  first_sigs=$(sigs_in)
  # Second run: the created tickets are open now.
  jq -sc 'to_entries | map({id: "u\(.key)", identifier: "KV-\(.key + 1)", description: .value.input.description})' "$e2e/created" > "$e2e/open.json"
  cp "$e2e/created" "$e2e/created.1"; rm -f "$e2e/created"
  scout_e2e "$resp" >/dev/null || true
  check "e2e $kind: a repeated finding gets a comment" "$want" "$(wc -l < "$e2e/comments")"
  check "e2e $kind: a repeated finding keeps its signature, so no duplicate of those" "" "$(comm -12 <(echo "$first_sigs") <(sigs_in 2>/dev/null || true))"
done
check "e2e: signals are in the tickets" 1 "$(jq -r '.input.title' "$e2e/created.1" | grep -c "Slow requests" || true)"
check "e2e: a theme is a ticket" 1 "$(jq -r '.input.title' "$e2e/created.1" | grep -c 'Feature request' || true)"
# A ticket that can't be created fails the run and names the finding.
rm -f "$e2e/created"; echo '[]' > "$e2e/open.json"
if out=$(scout_e2e "$here/fixtures/response.json" FAKE_CREATE_FAILS=1); then rc=0; else rc=$?; fi
check "e2e: a finding that can't be filed fails the run" 1 "$rc"
check "e2e: the failure names the finding" 1 "$(grep -c 'Could not create a ticket for \[logs\] .\+' <<<"$out" | awk '{print ($1 > 0)}')"
rm -rf "$e2e"
# Cloudflare's rate limit: fetch.sh retries a 429/5xx with a growing pause; a 429 that never ends fails; the report names what is missing.
rl=$(mktemp -d); mkdir "$rl/bin"
cat > "$rl/bin/curl" <<'CURL'
#!/usr/bin/env bash
# Answers HTTP 429 (Retry-After 7 on the first) for the first $FAKE_429 calls, then 200.
out=""; hdr=""; while [ $# -gt 0 ]; do case "$1" in -o) out=$2;; -D) hdr=$2;; esac; shift; done
n=$(( $(cat "$FAKE_DIR/calls" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$FAKE_DIR/calls"
if [ "$n" -le "${FAKE_429:-0}" ]; then
  { echo "HTTP/2 429"; [ "$n" -ne 1 ] || printf 'Retry-After: 7\r\n'; } > "$hdr"; echo '{"errors":[{"message":"rate limited"}]}' > "$out"; printf 429
else echo '{"result":{"events":{"events":[]}}}' > "$out"; : > "$hdr"; printf 200; fi
CURL
printf '#!/usr/bin/env bash\necho "$1" >> "$FAKE_DIR/sleeps"\n' > "$rl/bin/sleep"
chmod +x "$rl/bin/curl" "$rl/bin/sleep"
rl_fetch() { rm -f "$rl/calls" "$rl/sleeps"; env PATH="$rl/bin:$PATH" FAKE_DIR="$rl" CLOUDFLARE_ACCOUNT_ID=a CLOUDFLARE_OBSERVABILITY_TOKEN=t "$@" bash "$here/fetch.sh" w 2>"$rl/err"; }
if out=$(rl_fetch FAKE_429=2); then rc=0; else rc=$?; fi
check "429 that recovers: succeeds" 0 "$rc"
check "429 that recovers: returns the events" 1 "$(grep -c '"events"' <<<"$out" || true)"
check "429 that recovers: three calls" 3 "$(cat "$rl/calls")"
check "429 that recovers: Retry-After first, then a doubled pause" "7 10" "$(paste -sd' ' "$rl/sleeps")"
if out=$(rl_fetch FAKE_429=99 FETCH_MAX_ATTEMPTS=3); then rc=0; else rc=$?; fi
check "429 that never ends: fails" 1 "$([ "$rc" -ne 0 ] && echo 1 || echo 0)"
check "429 that never ends: stops at the maximum" 3 "$(cat "$rl/calls")"
check "429 that never ends: says why" 1 "$(grep -c 'HTTP 429 after 3 tries' "$rl/err" || true)"
printf '#!/usr/bin/env bash\nout=""; while [ $# -gt 0 ]; do [ "$1" != -o ] || out=$2; shift; done; echo nope > "$out"; printf 403\n' > "$rl/bin/curl"
if rl_fetch >/dev/null; then rc=0; else rc=$?; fi
check "a 403 is not retried" 1 "$([ "$rc" -ne 0 ] && [ ! -e "$rl/sleeps" ] && echo 1 || echo 0)"
# Whole scout: every signal query fails, the weekly report lists what is missing and the query count is printed.
cp "$rl/bin/curl" "$rl/bin/curl403"
cat > "$rl/bin/curl" <<'CURL'
#!/usr/bin/env bash
out=""; while [ $# -gt 0 ]; do [ "$1" != -o ] || out=$2; shift; done
echo '{}' > "$out"; printf 429
CURL
out=$(env -u LINEAR_API_KEY PATH="$rl/bin:$PATH" FAKE_DIR="$rl" CLOUDFLARE_ACCOUNT_ID=a CLOUDFLARE_OBSERVABILITY_TOKEN=t FETCH_MAX_ATTEMPTS=2 SCOUT_QUERY_GAP=0 \
  SCOUT_APPS="$here/fixtures/apps-signals.json" SCOUT_NO_LLM=1 bash "$here/scout.sh" --dry-run 2>&1) || true
check "rate limited: the error query fails, so the app says so" 1 "$(grep -c 'Could not read logs' <<<"$out" || true)"
out=$(env -u LINEAR_API_KEY SCOUT_APPS="$here/fixtures/apps-signals.json" SCOUT_NO_LLM=1 SAMPLE_FILE="$here/fixtures/response.json" SAMPLE_EVENTS_FAIL=1 bash "$here/scout.sh" --dry-run 2>&1) || true
check "missing numbers: the report has a section" 1 "$(grep -c '^### Numbers missing from this report' <<<"$out" || true)"
check "missing numbers: it names a signal" 1 "$(sed -n '/^### Numbers missing/,/^$/p' <<<"$out" | grep -c '^- ' | awk '{print ($1 > 0)}')"
check "missing numbers: the query count is printed" 1 "$(grep -c 'Workers Logs queries for' <<<"$out" || true)"
rm -rf "$rl"

exit $fail
