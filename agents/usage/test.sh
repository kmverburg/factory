#!/usr/bin/env bash
# Tests for the usage recording (extracting a run summary, the cost fallback, the per-ticket sum, the report numbers, sending being
# skipped without settings, merged-ticket comments, collecting artifacts). No network: curl, gh and Linear are faked.
# Usage: bash agents/usage/test.sh
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected '$2', got '$3'"; fail=1; fi; }
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
export RUNNER_TEMP="$tmp/rt" USAGE_DIR="$tmp/usage" GITHUB_REPOSITORY=o/app GITHUB_RUN_ID=42 GITHUB_SERVER_URL=https://github.com
mkdir -p "$RUNNER_TEMP"
# curl fake: records its arguments
cat > "$tmp/bin/curl" <<'C'
#!/usr/bin/env bash
echo "$*" >> "$CURL_LOG"
case " $* " in *" -K - "*) cat >> "$CURL_LOG" ;; esac
[ -z "$CURL_FAIL" ] || exit 7
case " $* " in *" -w "*) printf '%s' "${CURL_CODE:-200}" ;; esac
C
chmod +x "$tmp/bin/curl"
export CURL_LOG="$tmp/curl.log"; : > "$CURL_LOG"
export PATH="$tmp/bin:$PATH"
source "$here/lib.sh"

# 1. Extracting the numbers from a run summary (Claude's own cost is used when present)
USAGE_TICKET=KV-1 usage_record build "PR opened" "$here/fixtures/summary.json"
rec=$(jq -c '.[0]' "$USAGE_DIR/records.json")
check "input tokens" 1000 "$(jq .input_tokens <<<"$rec")"
check "output tokens" 2000 "$(jq .output_tokens <<<"$rec")"
check "cache read tokens" 300000 "$(jq .cache_read_tokens <<<"$rec")"
check "cache write tokens" 40000 "$(jq .cache_write_tokens <<<"$rec")"
check "turns" 12 "$(jq .turns <<<"$rec")"
check "duration" 125000 "$(jq .duration_ms <<<"$rec")"
check "model" claude-opus-4-1 "$(jq -r .model <<<"$rec")"
check "cost from Claude" 1.234568 "$(jq .cost_usd <<<"$rec")"
check "cost source" claude "$(jq -r .cost_source <<<"$rec")"
check "ticket tag" KV-1 "$(jq -r .ticket <<<"$rec")"
check "agent tag" build "$(jq -r .agent <<<"$rec")"
check "repo tag" o/app "$(jq -r .repo <<<"$rec")"
check "run link" https://github.com/o/app/actions/runs/42 "$(jq -r .run_url <<<"$rec")"
check "outcome tag" "PR opened" "$(jq -r .outcome <<<"$rec")"

# 2. Cost fallback from the price table (sonnet: 3 + 1.5 + 0.6 + 1.5 = 6.6 dollars)
USAGE_TICKET=KV-1 usage_record review approved "$here/fixtures/summary-nocost.json"
check "fallback cost" 6.6 "$(jq '.[1].cost_usd' "$USAGE_DIR/records.json")"
check "fallback cost source" "price table" "$(jq -r '.[1].cost_source' "$USAGE_DIR/records.json")"
check "two records in one file" 2 "$(jq length "$USAGE_DIR/records.json")"

# 3. Sending: missing settings are said once, every non-2xx answer warns (curl does not follow redirects, so a 302 stays a 302)
rm -f "$USAGE_DIR/.send-skipped"
out=$(usage_send '{"a":1}' 2>&1); rc=$?
check "missing settings: says so" 1 "$(grep -c 'Usage is not sent to Foreman: FOREMAN_URL / FOREMAN_INGEST_SECRET not set' <<<"$out")"
check "missing settings: returns 0" 0 "$rc"
out=$(usage_send '{"a":1}' 2>&1)
check "missing settings: says so only once" 0 "$(grep -c 'not sent to Foreman' <<<"$out")"
check "nothing sent without settings" 0 "$(wc -l < "$CURL_LOG" | tr -d ' ')"
rm -f "$USAGE_DIR/.send-skipped"; : > "$CURL_LOG"; out=$(FOREMAN_URL=https://f.example usage_send '{"a":1}' 2>&1)
check "only one setting: skipped, and said" 1 "$(grep -c 'not sent to Foreman' <<<"$out")"
check "only one setting: nothing sent" 0 "$(wc -l < "$CURL_LOG" | tr -d ' ')"
: > "$CURL_LOG"
out=$(FOREMAN_URL=https://f.example FOREMAN_INGEST_SECRET=s3 usage_send '{"a":1}'); rc=$?
check "2xx: no warning" 0 "$(grep -c '::warning::' <<<"$out")"
check "2xx: returns 0" 0 "$rc"
check "send posts to /api/usage" 1 "$(grep -c 'https://f.example/api/usage' "$CURL_LOG")"
check "send uses the bearer token" 1 "$(grep -c 'Bearer s3' "$CURL_LOG")"
check "send never follows redirects" 0 "$(grep -c -- ' -L\| --location' "$CURL_LOG")"
check "the secret is not on the command line" 0 "$(grep -v 'header = ' "$CURL_LOG" | grep -c s3)"
for c in 302 401 403 500; do
  out=$(CURL_CODE=$c FOREMAN_URL=https://f.example FOREMAN_INGEST_SECRET=s3 usage_send '{"a":1}'); rc=$?
  check "HTTP $c: warns with the status" 1 "$(grep -c "::warning::Foreman answered HTTP $c" <<<"$out")"
  check "HTTP $c: returns 0" 0 "$rc"
  check "HTTP $c: doesn't leak the secret" 0 "$(grep -c s3 <<<"$out")"
done
out=$(CURL_FAIL=1 FOREMAN_URL=https://f.example FOREMAN_INGEST_SECRET=s3 usage_send '{"a":1}'); rc=$?
check "no answer: returns 0" 0 "$rc"
check "no answer: warns without the secret" 1 "$(grep -c '::warning::Could not send' <<<"$out")"
check "no answer: doesn't leak the secret" 0 "$(grep -c s3 <<<"$out")"

# 4. Recording never fails: a missing or broken summary is only a notice or warning
echo 'not json' > "$tmp/bad.json"
usage_record build x "$tmp/missing.json" >/dev/null; check "missing summary returns 0" 0 $?
usage_record build x "$tmp/bad.json" >/dev/null; check "broken summary returns 0" 0 $?
check "still two records" 2 "$(jq length "$USAGE_DIR/records.json")"

# 5. usage_run: the answer text comes back, usage is recorded, a plain-text answer passes through
cat > "$tmp/bin/claude" <<'C'
#!/usr/bin/env bash
cat > /dev/null
if [ -n "$PLAIN" ]; then echo "plain answer"; else cat "$FIXTURE"; fi
C
chmod +x "$tmp/bin/claude"
rm -rf "$USAGE_DIR"
ans=$(FIXTURE=<(jq '.[2]' "$here/fixtures/summary.json") USAGE_TICKET=KV-3 usage_run scout claude -p <<<"hi")
check "usage_run prints the result text" "done" "$ans"
check "usage_run records the run" scout "$(jq -r '.[0].agent' "$USAGE_DIR/records.json")"
check "usage_run outcome" ok "$(jq -r '.[0].outcome' "$USAGE_DIR/records.json")"
check "usage_run plain output passes through" "plain answer" "$(PLAIN=1 usage_run scout claude -p <<<"hi")"

# 6. record.sh outcome words
rm -rf "$USAGE_DIR"; cp "$here/fixtures/summary.json" "$RUNNER_TEMP/claude-execution-output.json"
outcome() { rm -rf "$USAGE_DIR"; ( cd "$tmp" && "$@" bash "$here/record.sh" "${AGENT:-build}" ) >/dev/null; jq -r '.[0].outcome' "$USAGE_DIR/records.json"; }
check "build outcome: PR opened" "PR opened" "$(outcome env EVENT_TYPE=factory-build PR_NUMBER_OUT=5 ISSUE_IDENTIFIER=KV-1)"
check "build outcome: fix with no changes" "fix round with no changes" "$(outcome env EVENT_TYPE=factory-fix ISSUE_IDENTIFIER=KV-1)"
check "build outcome: failed" failed "$(outcome env EVENT_TYPE=factory-build CLAUDE_OUTCOME=failure ISSUE_IDENTIFIER=KV-1)"
mkdir -p "$tmp/.factory-review"; echo '{"decision":"escalate"}' > "$tmp/.factory-review/verdict.json"
check "review outcome: escalated" escalated "$(AGENT=review outcome env IDENTIFIER=KV-1)"

# 7. The per-ticket sum
records=$(jq -nc '[
  {agent:"build",ticket:"KV-1",repo:"o/app",time:"2026-11-27T10:00:00Z",outcome:"PR opened",input_tokens:1000,output_tokens:2000,cache_read_tokens:3000,cache_write_tokens:4000,cost_usd:1.5},
  {agent:"build",ticket:"KV-1",repo:"o/app",time:"2026-11-27T12:00:00Z",outcome:"fix round with no changes",input_tokens:100,output_tokens:200,cache_read_tokens:0,cache_write_tokens:0,cost_usd:0.25},
  {agent:"review",ticket:"KV-1",repo:"o/app",time:"2026-11-27T11:00:00Z",outcome:"approved",input_tokens:10,output_tokens:20,cache_read_tokens:30,cache_write_tokens:40,cost_usd:0.1}]')
comment=$(jq -r -f "$here/ticket.jq" <<<"$records")
check "ticket sum: runs and cost" 1 "$(grep -c '3 run(s), 10,400 tokens, about \$1.85 ' <<<"$comment")"
check "ticket sum: marked as estimate" 1 "$(grep -c 'API-equivalent estimate' <<<"$comment")"
check "ticket sum: build row" 1 "$(grep -c '^| build | 2 | 10,300 | \$1.75 |' <<<"$comment")"
check "ticket sum: review row" 1 "$(grep -c '^| review | 1 | 100 | \$0.10 |' <<<"$comment")"

# 8. The weekly report numbers (now = 2026-11-30)
now=$(date -u -d 2026-11-30T00:00:00Z +%s)
more=$(jq -nc '[
  {agent:"build",ticket:"KV-2",repo:"o/other",time:"2026-11-26T10:00:00Z",outcome:"PR opened",input_tokens:1,output_tokens:1,cache_read_tokens:0,cache_write_tokens:0,cost_usd:5},
  {agent:"build",ticket:"KV-3",repo:"o/app",time:"2026-11-20T10:00:00Z",outcome:"PR opened",input_tokens:1,output_tokens:1,cache_read_tokens:0,cache_write_tokens:0,cost_usd:2}]')
stats=$(jq -nc --argjson n "$now" --argjson a "$records" --argjson b "$more" '{now: $n, records: ($a + $b)}' | jq -c -f "$here/report.jq")
check "report: runs this week" 4 "$(jq .this.runs <<<"$stats")"
check "report: cost this week" 6.85 "$(jq .this.cost <<<"$stats")"
check "report: cost last week" 2 "$(jq .prev.cost <<<"$stats")"
check "report: wasted cost" 0.25 "$(jq .this.wasted_cost <<<"$stats")"
check "report: most expensive ticket" KV-2 "$(jq -r '.top_tickets[0].name' <<<"$stats")"
check "report: per agent, most expensive first" build "$(jq -r '.per_agent[0].name' <<<"$stats")"
check "report: per app" o/other "$(jq -r '.per_app[0].name' <<<"$stats")"
section=$(jq -r -f "$here/render.jq" <<<"$stats")
check "report section renders" 1 "$(grep -c '^### Claude usage' <<<"$section")"
check "report section: nothing without records" "" "$(jq -nc --argjson n "$now" '{now: $n, records: []}' | jq -c -f "$here/report.jq" | jq -r -f "$here/render.jq")"

# 9. Collecting artifacts and the merged-ticket comment (gh and Linear faked)
(cd "$tmp" && mkdir z && cd z && jq -c '.' <<<"$records" > records.json && zip -q ../a.zip records.json)
cat > "$tmp/bin/gh" <<'G'
#!/usr/bin/env bash
echo "$*" >> "$GH_LOG"
case "$*" in
  "api --paginate repos/o/app/actions/artifacts"*) printf '1\t2026-11-28T10:00:00Z\n2\t2020-01-01T00:00:00Z\n' ;;
  "api repos/o/app/actions/artifacts/1/zip") cat "$ZIP" ;;
  "pr list"*) echo '[{"number":9,"headRefName":"kv-1-thing","mergedAt":"2026-11-29T10:00:00Z","labels":[{"name":"agent-built"}]},{"number":8,"headRefName":"kv-7-done","mergedAt":"2026-11-29T09:00:00Z","labels":[{"name":"agent-built"},{"name":"usage-reported"}]}]' ;;
esac
G
chmod +x "$tmp/bin/gh"
export GH_LOG="$tmp/gh.log" ZIP="$tmp/a.zip"; : > "$GH_LOG"
got=$(bash "$here/collect.sh" o/app "$(date -u -d 2026-01-01 +%s)")
check "collect: records from the artifact in range" 3 "$(jq length <<<"$got")"
check "collect: expired-by-date artifact not downloaded" 0 "$(grep -c 'artifacts/2/zip' "$GH_LOG")"
# merged.sh with a fake linear helper dir
mkdir -p "$tmp/f/agents/usage" "$tmp/f/agents/lib"; cp "$here"/{merged.sh,collect.sh,ticket.jq} "$tmp/f/agents/usage/"
cat > "$tmp/f/agents/lib/linear.sh" <<'L'
linear_comment() { echo "linear_comment $1 $2" >> "$LINEAR_LOG"; }
L
export LINEAR_LOG="$tmp/linear.log"; : > "$LINEAR_LOG"; : > "$GH_LOG"
env LINEAR_API_KEY=x USAGE_MERGED_DAYS=36500 bash "$tmp/f/agents/usage/merged.sh" >/dev/null
check "merged: one comment for the unreported PR" 1 "$(grep -c '^linear_comment KV-1 ' "$LINEAR_LOG")"
check "merged: none for the reported PR" 0 "$(grep -c 'KV-7' "$LINEAR_LOG")"
check "merged: PR labelled usage-reported" 1 "$(grep -c 'pr edit 9 --add-label usage-reported' "$GH_LOG")"
: > "$LINEAR_LOG"; env -u LINEAR_API_KEY bash "$tmp/f/agents/usage/merged.sh" >/dev/null
check "merged: without a Linear key nothing is posted" 0 "$(wc -l < "$LINEAR_LOG" | tr -d ' ')"

# 10. The backfill: batching, dry run, repeating, a failing send, a repo without artifacts (gh and curl faked)
cat > "$tmp/bin/curl" <<'C'
#!/usr/bin/env bash
out=/dev/null; body=""
while [ $# -gt 0 ]; do case "$1" in -o) out=$2; shift ;; --data-binary) case "$2" in @*) body=$(cat "${2#@}") ;; *) body=$2 ;; esac; shift ;; esac; shift; done
cat > /dev/null
printf '%s\n' "$body" >> "$CURL_BODIES"
[ "$out" = /dev/null ] || printf '{"ok":true,"received":%s}' "$(jq length <<<"$body")" > "$out"
printf '%s' "${CURL_CODE:-200}"
C
chmod +x "$tmp/bin/curl"
export CURL_BODIES="$tmp/bodies"; : > "$CURL_BODIES"
cat > "$tmp/bin/gh" <<'G'
#!/usr/bin/env bash
case "$*" in
  "api --paginate repos/o/app/actions/artifacts"*) printf '1\t2026-11-28T10:00:00Z\n' ;;
  "api repos/o/app/actions/artifacts/1/zip") cat "$ZIP" ;;
esac
G
chmod +x "$tmp/bin/gh"
# 25 records, distinct runs
(cd "$tmp/z" && jq -nc '[range(25) | {run_url: "https://github.com/o/app/actions/runs/\(.)", run_id: "\(.)", agent: "build", time: "2026-11-28T10:00:00Z", ticket: "KV-1", cost_usd: 1, output_tokens: .}]' > records.json && rm -f ../a.zip && zip -q ../a.zip records.json)
bf() { env GITHUB_REPOSITORY=o/factory FOREMAN_URL=https://foreman.test FOREMAN_INGEST_SECRET=s3cret bash "$here/backfill.sh" "$@"; }
out=$(DRY_RUN=true env -u FOREMAN_URL -u FOREMAN_INGEST_SECRET GITHUB_REPOSITORY=o/factory USAGE_DAYS=36500 bash "$here/backfill.sh" o/app o/none)
check "dry run: counts the records" 1 "$(grep -c 'would send 25 usage record(s) to Foreman in 1 request(s)' <<<"$out")"
check "dry run: sends nothing" 0 "$(wc -l < "$CURL_BODIES" | tr -d ' ')"
check "no artifacts: the repo shows 0 records" 1 "$(grep -c '^o/none: 0 usage record' <<<"$out")"
out=$(USAGE_DAYS=36500 USAGE_BATCH_RECORDS=10 bf o/app o/none); rc=$?
check "batching by record count: exit code" 0 "$rc"
check "batching by record count: 3 requests" 3 "$(wc -l < "$CURL_BODIES" | tr -d ' ')"
check "batching by record count: sizes" "10 10 5" "$(jq -r length "$CURL_BODIES" | tr '\n' ' ' | sed 's/ $//')"
check "batching: the summary" 1 "$(grep -c 'Sent 25 usage record' <<<"$out")"
: > "$CURL_BODIES"; USAGE_DAYS=36500 USAGE_BATCH_BYTES=1000 bf o/app >/dev/null
check "batching by size: each body within the limit" 0 "$(awk '{ if (length($0) > 1000) n++ } END { print n + 0 }' "$CURL_BODIES")"
check "batching by size: more than one request" 1 "$([ "$(wc -l < "$CURL_BODIES")" -gt 1 ] && echo 1 || echo 0)"
check "batching by size: every record sent once" 25 "$(jq -s 'map(length) | add' "$CURL_BODIES")"
: > "$CURL_BODIES"; USAGE_DAYS=36500 bf o/app >/dev/null; first=$(cat "$CURL_BODIES"); : > "$CURL_BODIES"; USAGE_DAYS=36500 bf o/app >/dev/null
check "repeated run: the same records again" "$first" "$(cat "$CURL_BODIES")"
: > "$CURL_BODIES"; out=$(USAGE_DAYS=36500 CURL_CODE=403 bf o/app); rc=$?
check "failing send: the run fails" 1 "$rc"
check "failing send: the status is shown" 1 "$(grep -c 'Foreman answered HTTP 403' <<<"$out")"
check "failing send: stops after the first batch" 1 "$(wc -l < "$CURL_BODIES" | tr -d ' ')"
out=$(USAGE_DAYS=36500 CURL_CODE=302 bf o/app); check "redirect is an error too" 1 "$(grep -c 'HTTP 302' <<<"$out")"
# 1000 records of ~1 KB each: Foreman gets them in bodies of up to 900 KB, far over the 128 KB limit for one command-line argument.
(cd "$tmp/z" && jq -nc '[range(1000) | {run_url: "https://github.com/o/app/actions/runs/b\(.)", run_id: "b\(.)", agent: "build", time: "2026-11-28T10:00:00Z", ticket: "KV-1", cost_usd: 1, output_tokens: ., note: ("n" * 1000)}]' > records.json && rm -f ../a.zip && zip -q ../a.zip records.json)
: > "$CURL_BODIES"; out=$(USAGE_DAYS=36500 bf o/app); rc=$?
check "1000 big records: exit code" 0 "$rc"
check "1000 big records: bodies are over 128 KB" 1 "$([ "$(wc -c < "$CURL_BODIES" | tr -d ' ')" -gt 900000 ] && echo 1 || echo 0)"
check "1000 big records: every record sent once" 1000 "$(jq -s 'map(length) | add' "$CURL_BODIES")"
check "1000 big records: no argument-list error" 0 "$(grep -c 'Argument list too long' <<<"$out")"
out=$(env -u FOREMAN_URL GITHUB_REPOSITORY=o/factory bash "$here/backfill.sh" o/app); rc=$?
check "no Foreman settings: fails without a dry run" 1 "$rc"
out=$(bf 'bad repo!'); rc=$?; check "bad repo name is refused" 1 "$rc"
out=$(USAGE_DAYS=36500 bf o/none); rc=$?; check "only a repo without artifacts: ok, nothing sent" "0 No usage records to send." "$rc $(grep -c . <<<"$out" >/dev/null; grep 'No usage records' <<<"$out")"
exit $fail
