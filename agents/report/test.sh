#!/usr/bin/env bash
# Tests for the weekly factory report with recorded tickets (no network, no Claude). Usage: bash agents/report/test.sh
set -eo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected '$2', got '$3'"; fail=1; fi; }
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
now=$(date -u -d 2026-11-23T08:00:00Z +%s)   # a Monday; this week = 16 to 23 Nov, the week before = 9 to 16 Nov
unset GH_TOKEN GITHUB_REPOSITORY FACTORY_REPO   # the report only asks GitHub when a test sets them

L() { jq -nc --arg g "$1" --arg n "$2" '{group: $g, name: $n}'; }
cat > "$tmp/issues.json" <<J
[
 {"identifier":"KV-1","createdAt":"2026-11-17T08:00:00.000Z","completedAt":"2026-11-18T08:00:00.000Z",
  "labels":[$(L Delivery Autonomous),$(L Origin Agent)],"history":[{"createdAt":"2026-11-18T02:00:00.000Z","to":"Agent Ready"}],
  "comments":[{"createdAt":"2026-11-18T03:00:00.000Z","body":"🔧 Reviewer asked for fixes on https://x/pull/1 (round 1 of 2). The builder is on it:\n\n- a"}]},
 {"identifier":"KV-2","createdAt":"2026-11-10T08:00:00.000Z","completedAt":"2026-11-20T08:00:00.000Z",
  "labels":[$(L Delivery "Human involved"),$(L Origin Human)],"history":[{"createdAt":"2026-11-19T08:00:00.000Z","to":"Agent Ready"},{"createdAt":"2026-11-10T08:00:00.000Z","to":"Agent Ready"}],
  "comments":[
   {"createdAt":"2026-11-18T09:00:00.000Z","body":"🙋 Reviewer agent wants you to look at https://x/pull/2\n\n- Dev-only dependency update, 3 files\n- Still needs fixes after 2 automatic rounds.\n"},
   {"createdAt":"2026-11-18T10:00:00.000Z","body":"💥 The factory build failed. Logs: https://x/runs/9\n\nClaude reported:\n\`\`\`\nRate limit hit at 12:00\n\`\`\`"}]},
 {"identifier":"KV-3","createdAt":"2026-11-11T08:00:00.000Z","completedAt":"2026-11-12T08:00:00.000Z",
  "labels":[$(L Delivery Autonomous),$(L Origin Agent)],"history":[{"createdAt":"2026-11-11T20:00:00.000Z","to":"Agent Ready"}],"comments":[]},
 {"identifier":"KV-4","createdAt":"2026-11-01T08:00:00.000Z","completedAt":null,"labels":[],"history":[],"comments":[]}
]
J
out=$(REPORT_ISSUES_FILE="$tmp/issues.json" REPORT_NOW=$now REPORT_NO_LLM=1 bash "$here/report.sh" --dry-run 2>/dev/null)
rep=$(jq -nc --argjson n "$now" --slurpfile i "$tmp/issues.json" '{now: $n, issues: $i[0]}' | jq -c -L "$here/../insights" -f "$here/compute.jq")
q() { jq -r "$1" <<<"$rep"; }
check "finished this week" 2 "$(q .this.finished)"
check "autonomous share" 50 "$(q .this.autonomous_pct)"
check "autonomous share last week" 100 "$(q .prev.autonomous_pct)"
check "fix rounds in total" 1 "$(q .this.fix_rounds_total)"
check "tickets that needed fixes" 1 "$(q .this.tickets_with_fixes)"
check "round limit hit" 1 "$(q .this.round_limit_hit)"
check "escalation reason (text only: bullets, numbers normalised)" "Dev-only dependency update, N files" "$(q '.this.escalation_reasons[0].reason')"
check "failure cause" "Rate limit hit at N:N" "$(q '.this.failure_causes[0].reason')"
check "health: failed runs up and autonomous down" atRisk "$(q .health)"
check "previous week has no failures" 0 "$(q .prev.failed_runs)"
grep -q '^\*\*Health: at risk\|^\*\*Health: off track' <<<"$out" && ok=1 || ok=0
check "dry run prints the update" 1 "$ok"
grep -q '^### Suggestions' <<<"$out" && ok=1 || ok=0
check "dry run has suggestions" 1 "$ok"
# The update is a short note: headline numbers, suggestions and the link; no tables or detail lists.
check "short note: tickets finished" 1 "$(grep -c '^- Tickets finished: 2 (week before: 1)' <<<"$out" || true)"
check "short note: autonomous share" 1 "$(grep -c '^- Autonomous share: 50% (week before: 100%)' <<<"$out" || true)"
check "short note: failed runs" 1 "$(grep -c '^- Failed runs: 1 (week before: 0)' <<<"$out" || true)"
check "short note: no table" 0 "$(grep -c '^|' <<<"$out" || true)"
check "short note: no detail lists" 0 "$(grep -c 'Most common escalation reasons\|Failed runs and their causes' <<<"$out" || true)"
check "short note: at most 20 lines" 1 "$([ "$(wc -l <<<"$out")" -le 20 ] && echo 1 || echo 0)"
check "short note: no Foreman link without FOREMAN_URL" 1 "$(grep -c "^Details, trends and lists are in Foreman's Performance screen" <<<"$out" || true)"
out2=$(FOREMAN_URL=https://foreman.test/ REPORT_ISSUES_FILE="$tmp/issues.json" REPORT_NOW=$now REPORT_NO_LLM=1 bash "$here/report.sh" --dry-run 2>/dev/null)
check "short note: link to Foreman" 1 "$(grep -c '\[Foreman, Performance screen\](https://foreman.test)' <<<"$out2" || true)"
mkdir -p "$tmp/bin"; printf '#!/usr/bin/env bash\necho "$*" >> "$GH_LOG"\necho 3\n' > "$tmp/bin/gh"; chmod +x "$tmp/bin/gh"
out3=$(PATH="$tmp/bin:$PATH" GH_LOG="$tmp/gh.log" GH_TOKEN=x GITHUB_REPOSITORY=o/factory REPORT_ISSUES_FILE="$tmp/issues.json" REPORT_NOW=$now REPORT_NO_LLM=1 bash "$here/report.sh" --dry-run 2>/dev/null)
check "scheduled runs: the failed ones of the week are counted" 1 "$(grep -c '^- Scheduled runs failed this week: 3' <<<"$out3" || true)"
check "scheduled runs: asks GitHub for failed scheduled runs of the last 7 days" 1 "$(grep -c 'event=schedule&status=failure&created=>=2026-11-16' "$tmp/gh.log" || true)"
check "scheduled runs: left out without a token" 0 "$(grep -c 'Scheduled runs failed' <<<"$out" || true)"
check "dry run posts nothing" 0 "$(grep -c 'Posted' <<<"$out" || true)"

empty=$(jq -nc --argjson n "$now" '{now: $n, issues: []}' | jq -c -L "$here/../insights" -f "$here/compute.jq")
check "empty: on track" onTrack "$(jq -r .health <<<"$empty")"
check "empty: no division by zero" null "$(jq -c .this.autonomous_pct <<<"$empty")"
# ---- Big data: Linux refuses one command-line argument over ~128 KB ("Argument list too long"), so tickets only travel
# through files and stdin. 300 tickets with 20 long comments each (well over 1 MB), the whole report with Linear and Claude faked.
jq -nc '[range(0; 300) as $i | {identifier: "KV-\($i + 1)", createdAt: "2026-11-17T08:00:00.000Z", completedAt: (if $i % 2 == 0 then "2026-11-18T08:00:00.000Z" else null end),
  labels: [{group: "Delivery", name: (if $i % 3 == 0 then "Autonomous" else "Human involved" end)}, {group: "Origin", name: "Agent"}],
  history: [{createdAt: "2026-11-18T02:00:00.000Z", to: "Agent Ready"}],
  comments: [range(0; 20) as $c | {createdAt: "2026-11-18T03:00:00.000Z", body: (if $c == 0 then "🔧 Reviewer asked for fixes on https://x/pull/\($i) (round 1 of 2). The builder is on it:\n\n- a" else ("Long comment \($c): " + ("lorem ipsum " * 300)) end)}]}]' > "$tmp/big-issues.json"
check "big fixture: over 1 MB" 1 "$([ "$(wc -c < "$tmp/big-issues.json")" -gt 1000000 ] && echo 1 || echo 0)"
check "big fixture: 300 tickets, 20 comments each" "300 20" "$(jq -r '"\(length) \(.[0].comments | length)"' "$tmp/big-issues.json")"
echo '[]' > "$tmp/no-usage.json"
out=$(REPORT_ISSUES_FILE="$tmp/big-issues.json" REPORT_USAGE_FILE="$tmp/no-usage.json" REPORT_NOW=$now REPORT_NO_LLM=1 bash "$here/report.sh" --dry-run 2>&1) && rc=0 || rc=$?
check "big report: exit code" 0 "$rc"
check "big report: no argument-list error" 0 "$(grep -c 'Argument list too long' <<<"$out" || true)"
check "big report: reads all tickets" 1 "$(grep -c '^300 ticket(s) updated' <<<"$out" || true)"
check "big report: prints the update" 1 "$(grep -c '^\*\*Health:' <<<"$out" || true)"
check "big report: counts the finished tickets" 150 "$(jq -nc --argjson n "$now" --slurpfile i "$tmp/big-issues.json" '{now: $n, issues: $i[0]}' | jq -c -L "$here/../insights" -f "$here/compute.jq" | jq -r .this.finished)"
# A big usage list (1000 records, ~1 MB) too.
jq -nc '[range(0; 1000) | {run_url: "https://github.com/o/a/actions/runs/\(.)", run_id: "\(.)", agent: "build", time: "2026-11-20T10:00:00Z", ticket: "KV-1", cost_usd: 1, output_tokens: ., note: ("n" * 1000)}]' > "$tmp/big-usage.json"
out=$(REPORT_ISSUES_FILE="$tmp/big-issues.json" REPORT_USAGE_FILE="$tmp/big-usage.json" REPORT_NOW=$now REPORT_NO_LLM=1 bash "$here/report.sh" --dry-run 2>&1) && rc=0 || rc=$?
check "big usage list: exit code" 0 "$rc"
check "big usage list: no argument-list error" 0 "$(grep -c 'Argument list too long' <<<"$out" || true)"

# ---- Paging: fetch_issues merges pages from Linear. A fake curl serves 4 pages of 100 large tickets each (each page over
# 300 KB, the merged list over 1.2 MB); the update goes to a fake project-update call.
mkdir -p "$tmp/bin"
jq -c '.[0:100] | map(. + {labels: {nodes: (.labels | map({name, parent: {name: .group}}))}, history: {nodes: (.history | map({createdAt, toState: {name: .to}}))}, comments: {nodes: .comments}})' "$tmp/big-issues.json" > "$tmp/nodes.json"
cat > "$tmp/bin/curl" <<'CU'
#!/usr/bin/env bash
q=$(tr '\n' ' ' <<<"$*")
n=$(cat "$PAGE_FILE" 2>/dev/null || echo 0)
case "$q" in
  *projects\(first*) echo '{"data":{"projects":{"nodes":[{"id":"p1","name":"Factory","teams":{"nodes":[{"id":"t1","states":{"nodes":[]},"labels":{"nodes":[]}}]}}]}}}' ;;
  *"issues(first"*)
    echo $((n + 1)) > "$PAGE_FILE"
    jq -nc --argjson more "$([ "$n" -lt 3 ] && echo true || echo false)" --arg c "cursor$n" --slurpfile nodes "$NODES_FILE" '{data: {issues: {pageInfo: {hasNextPage: $more, endCursor: $c}, nodes: $nodes[0]}}}' ;;
  *projectUpdateCreate*) echo "$q" >> "$POSTED"; echo '{"data":{"projectUpdateCreate":{"projectUpdate":{"url":"https://linear.app/update/1"}}}}' ;;
  *) echo '{"data":{}}' ;;
esac
CU
chmod +x "$tmp/bin/curl"; : > "$tmp/posted"; rm -f "$tmp/page"
out=$(PATH="$tmp/bin:$PATH" PAGE_FILE="$tmp/page" NODES_FILE="$tmp/nodes.json" POSTED="$tmp/posted" LINEAR_API_KEY=k REPORT_USAGE_FILE="$tmp/no-usage.json" REPORT_NOW=$now REPORT_NO_LLM=1 bash "$here/report.sh" 2>&1) && rc=0 || rc=$?
check "paging: exit code" 0 "$rc"
check "paging: no argument-list error" 0 "$(grep -c 'Argument list too long' <<<"$out" || true)"
check "paging: 4 pages of 100 tickets are merged" 1 "$(grep -c '^400 ticket(s) updated' <<<"$out" || true)"
check "paging: all 4 pages were asked for" 4 "$(cat "$tmp/page")"
check "paging: the update is posted" 1 "$(grep -c 'Posted the weekly factory report' <<<"$out" || true)"

# ---- Notices (KV-174): the workflow warnings of the last 7 days of every repo, grouped by cause; a deprecation that was in two
# reports in a row gets one ticket per repo.
cat > "$tmp/wrangler.jsonc" <<'J'
{
  "name": "factory",
  "vars": {
    "PROJECT_REPOS": { "Factory": "factory", "Backpack": "backpack" } } }
J
echo '[]' > "$tmp/apps.json"
cat > "$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
case "$*" in
  *"/commits/main --jq"*) echo 2026-11-01T00:00:00Z ;;
  *"/actions/runs?per_page=30"*) printf '{"workflow_runs":[{"id":5,"name":"Deploy","created_at":"2026-11-20T08:00:00Z","html_url":"https://gh/run/5"}]}' ;;
  *"/actions/runs/5/jobs"*) printf '{"jobs":[{"id":88,"name":"deploy-job"}]}' ;;
  *"/check-runs/88/annotations"*) printf '[{"annotation_level":"warning","message":"Node.js 20 is deprecated (v%s)"},{"annotation_level":"warning","message":"apps/web has no package-lock.json; skipped"}]' "$RANDOM" ;;
  *"/actions/jobs/88/logs"*) ;;
  *"actions/runs?event=schedule"*) echo 0 ;;
esac
GH
chmod +x "$tmp/bin/gh"
notice_env() { PATH="$tmp/bin:$PATH" GH_TOKEN=x FACTORY_REPO=o/factory WRANGLER_CONFIG="$tmp/wrangler.jsonc" APPS_FILE="$tmp/apps.json" HEALTH_NOW=$now REPORT_ISSUES_FILE="$tmp/issues.json" REPORT_NOW=$now REPORT_NO_LLM=1 "$@"; }
out=$(notice_env bash "$here/report.sh" --dry-run 2>/dev/null)
check "notices: one short section" 1 "$(grep -c '^### Notices' <<<"$out" || true)"
check "notices: grouped by cause across repos (numbers ignored)" 1 "$(grep -c 'Node.js 20 is deprecated (v[0-9]*)`: 2 times in backpack, factory' <<<"$out" || true)"
check "notices: the factory's own best-effort warning is not a notice" 0 "$(grep -c 'package-lock' <<<"$out" || true)"
check "notices: the update carries a hidden marker for the next report" 1 "$(grep -c '^<!-- factory-notices: deprecation:backpack deprecation:factory -->' <<<"$out" || true)"
check "notices: left out without a token" 0 "$(REPORT_ISSUES_FILE="$tmp/issues.json" REPORT_NOW=$now REPORT_NO_LLM=1 bash "$here/report.sh" --dry-run 2>/dev/null | grep -c '^### Notices' || true)"
# Filing: a fake Linear. The previous report listed a deprecation for backpack only, so only backpack gets a ticket.
cat > "$tmp/bin/curl" <<'CU'
#!/usr/bin/env bash
q=$(tr '\n' ' ' <<<"$*"); NONE='{"data":{"issues":{"nodes":[]}}}'
echo "$q" >> "$LINEAR_LOG"
case "$q" in
  *issueCreate*) echo '{"data":{"issueCreate":{"issue":{"identifier":"KV-90","url":"https://linear.app/x/KV-90"}}}}' ;;
  *projects\(first*) echo '{"data":{"projects":{"nodes":[{"id":"p1","name":"Factory","teams":{"nodes":[{"id":"t1","states":{"nodes":[{"id":"s1","name":"Todo","type":"unstarted"}]},"labels":{"nodes":[{"id":"o1","name":"Agent","parent":{"name":"Origin"}},{"id":"l1","name":"factory:health","parent":null}]}}]}}]}}}' ;;
  *"Health check:"*) echo "${HEALTH_ISSUES:-$NONE}" ;;
  *projectUpdates*) printf '{"data":{"project":{"projectUpdates":{"nodes":[{"body":"old\\n\\n<!-- factory-notices: deprecation:backpack -->"}]}}}}\n' ;;
  *"issues(first"*) echo '{"data":{"issues":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}' ;;
  *projectUpdateCreate*) echo '{"data":{"projectUpdateCreate":{"projectUpdate":{"url":"https://linear.app/update/1"}}}}' ;;
  *) echo '{"data":{}}' ;;
esac
CU
chmod +x "$tmp/bin/curl"
: > "$tmp/linear.log"
out=$(LINEAR_API_KEY=k LINEAR_LOG="$tmp/linear.log" REPORT_USAGE_FILE="$tmp/no-usage.json" notice_env env -u REPORT_ISSUES_FILE bash "$here/report.sh" 2>&1) && rc=0 || rc=$?
check "deprecation: exit code" 0 "$rc"
check "deprecation: one ticket, for the repo that had it twice in a row" 1 "$(grep -c 'issueCreate' "$tmp/linear.log" || true)"
check "deprecation: the ticket names backpack and carries its marker" 1 "$(grep -c 'deprecation-backpack' "$tmp/linear.log" | sed 's/^[0-9]*$/1/')"
check "deprecation: not for the other repo" 0 "$(grep 'issueCreate' "$tmp/linear.log" | grep -c 'deprecation-factory' || true)"
check "deprecation: the report is posted" 1 "$(grep -c 'Posted the weekly factory report' <<<"$out" || true)"
: > "$tmp/linear.log"
HEALTH_ISSUES='{"data":{"issues":{"nodes":[{"id":"u","identifier":"KV-80","description":"Health check: `deprecation-backpack`","labels":{"nodes":[]},"attachments":{"nodes":[]},"state":{"name":"Todo","type":"unstarted"}}]}}}' \
  LINEAR_API_KEY=k LINEAR_LOG="$tmp/linear.log" REPORT_USAGE_FILE="$tmp/no-usage.json" notice_env env -u REPORT_ISSUES_FILE bash "$here/report.sh" >/dev/null 2>&1 || true
check "deprecation: at most one ticket per repo (an existing one is found by its marker)" 0 "$(grep -c 'issueCreate' "$tmp/linear.log" || true)"

exit $fail
