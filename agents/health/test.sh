#!/usr/bin/env bash
# Tests for the daily health check with a fake `gh` and `curl` (no network). Usage: bash agents/health/test.sh
set -eo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../.." && pwd)
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected '$2', got '$3'"; fail=1; fi; }
count() { grep -c -- "$1" "$2" || true; }
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
tpl="$root/templates/app-repo/.github/workflows/factory.yml"

# The queries are found in the sources, and nothing else talks to Linear (a new place would need adding here).
# shellcheck source=checks.sh
export ROOT=$root; source "$here/checks.sh"
check "queries: found in linear.sh and the relay (at least 8)" 1 "$([ "$(extract_queries | tr -cd '\0' | wc -c)" -ge 8 ] && echo 1 || echo 0)"
check "queries: only linear.sh and the relay call the Linear API" "agents/lib/linear.sh relay/src/index.ts" \
  "$(cd "$root" && grep -rl 'api.linear.app' agents relay/src --include=*.sh --include=*.ts --include=*.jq | grep -v '/test' | sort | tr '\n' ' ' | sed 's/ $//')"

cat > "$tmp/wrangler.jsonc" <<'J'
{
  "name": "factory",
  "vars": { // c
    "PROJECT_REPOS": { "Factory": "factory", "Backpack": "backpack" } } }
J
echo '[{"project":"Backpack","repo":"backpack","worker":"backpack","cloudflare":{"required_check":"check"}}]' > "$tmp/apps.json"

cat > "$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
echo "$*" >> "$GH_LOG"
case "$*" in
  *"-X POST"*"/rerun") [ -z "$RERUN_REFUSED" ] || exit 1 ;;
  *"--jq .allow_auto_merge") if [ -n "$FLAKY" ] && [ "$(grep -c 'allow_auto_merge' "$GH_LOG")" -le 2 ]; then echo false; else echo "${AUTO_MERGE:-true}"; fi ;;
  *"/commits/main --jq .commit.committer.date"*) printf '%s\n' "${MAIN_DATE-2025-12-01T00:00:00Z}" ;;
  "pr view"*) printf '%s\n' "${PR_STATE-MERGED}" ;;
  *"/actions/runs?per_page=30"*) printf '%s' "${WARN_RUNS-}" ;;
  *"/actions/runs/"*"/jobs?"*) printf '{"jobs":[{"id":88,"name":"deploy-job"}]}' ;;
  *"/check-runs/88/annotations?"*) printf '%s' "${WARN_ANN-[]}" ;;
  *"/actions/jobs/88/logs"*) printf '%b' "${WARN_LOG-}" ;;
  "api --paginate installation/repositories"*) printf 'o/factory\no/backpack\n' ;;
  *"contents/.github/workflows/factory.yml"*) { echo "# header"; awk 'f || !/^#/ { f = 1; print }' "$TPL"; } | base64 -w0 ;;
  *"repos/o/backpack/contents/wrangler.toml"*) [ -z "$NO_TOML" ] || exit 1
    printf '[vars]\nACCESS_TEAM_DOMAIN = "%s"\nACCESS_AUD = "%s"\n\n[previews.vars]\nACCESS_TEAM_DOMAIN = ""\nACCESS_AUD = ""\n' "${TOML_TEAM-team.cloudflareaccess.com}" "${TOML_AUD-aud-backpack}" | base64 -w0 ;;
  *"repos/o/factory/rules/branches/main"*) printf 'build\nWorkers Builds: factory\n' ;;
  *"/rules/branches/main"*) printf '%s\n' "${BACKPACK_REQUIRED:-check}" ;;
  *"required_status_checks"*) exit 1 ;;
  *"--jq .allow_auto_merge") echo "${AUTO_MERGE:-true}" ;;
  *"/actions/workflows/factory.yml/runs"*) ;;
  *"/actions/workflows/daily.yml/runs"*) printf '%s' "${RUNS_DAILY-}" ;;
  *"/actions/workflows/freq.yml/runs"*) printf '%s' "${RUNS_FREQ-}" ;;
  *"/actions/workflows/weekly.yml/runs"*) printf '%s' "${RUNS_WEEKLY-}" ;;
  *"/actions/runs/"*"/jobs"*) printf '77\tbuild\tRun the thing\n' ;;
  *"/check-runs/77/annotations"*) printf '%s\n' "${ANNOTATION-Process completed with exit code 1.}" ;;
  "api repos/o/factory/actions/runs/"[0-9]*" --jq "*) printf 'completed\t%s\t2\n' "${RERUN_RESULT-failure}" ;;
  *"/actions/workflows/"*) ;;
  *"repos/o/factory/commits"*"/check-runs"*) echo "Workers Builds: factory" ;;
  *"/check-runs"*) printf '%b' "${CHECK_RUNS-check\nDeploy / check\n}" ;;
  *"/status"*) ;;
  "pr list"*) echo '[{"number":9,"headRefName":"kv-1-thing","mergedAt":"2020-01-01T00:00:00Z"}]' ;;
esac
GH
cat > "$tmp/bin/curl" <<'CU'
#!/usr/bin/env bash
out=""; data=""; url=""; EMPTY='{"data":{"issues":{"nodes":[]}}}'
while [ $# -gt 0 ]; do
  case "$1" in -o) out=$2; shift ;; -d) data=$2; shift ;; -w|-K|-H|--max-time) shift ;; -*) ;; *) url=$1 ;; esac
  shift
done
echo "$url $data" >> "$CURL_LOG"
reply() { if [ -n "$out" ]; then echo "$2" > "$out"; printf '%s' "$1"; else echo "$2"; fi; }
case "$url" in
  https://foreman.test/api/usage) reply "${PUBLIC_CODE:-401}" '{"error":"unauthorized"}' ;;
  https://foreman.test/api/ticket-records) reply "${TICKETS_CODE:-${PUBLIC_CODE:-401}}" '{"error":"unauthorized"}' ;;
  */health) reply 200 '{"ok":true}' ;;
  *"/health?deep=1") if [ -n "$RELAY_BAD" ]; then reply 503 '{"ok":false,"github":401,"linear":200,"repos":{}}'; else reply 200 '{"ok":true}'; fi ;;
  *tokens/verify) reply 200 '{"result":{"status":"active"}}' ;;
  */access/apps*) if [ -n "$ACCESS_APP_NONE" ]; then reply 200 '{"result":[]}'; else reply 200 "{\"result\":[{\"id\":\"a1\",\"name\":\"Backpack\",\"domain\":\"backpack.example.com\",\"aud\":\"aud-backpack\",\"policies\":[${ACCESS_APP_POLICY:-\"pol-std\"}]}]}"; fi ;;
  */access/organizations*) reply 200 '{"result":{"auth_domain":"team.cloudflareaccess.com"}}' ;;
  */access/policies*) if [ -n "$ACCESS_POLICY_NONE" ]; then reply 200 '{"result":[]}'; else reply 200 '{"result":[{"id":"pol-std","name":"Factory apps"},{"id":"pol-x","name":"Koen"}]}'; fi ;;
  */workers/scripts*) reply 200 '{"result":[{"id":"backpack","tag":"tb"},{"id":"factory","tag":"tf"}]}' ;;
  */triggers) reply 200 '{"result":[{"id":"t"}]}' ;;
  https://api.linear.app/graphql)
    case "$data" in
      *viewer*) echo '{"data":{"viewer":{"id":"u"}}}' ;;
      *"projects(first"*)
        HL=',{"id":"l-health","name":"factory:health","parent":null}'; [ -z "$NO_HEALTH_LABEL" ] || HL=""
        echo '{"data":{"projects":{"nodes":[{"id":"p1","name":"Factory","teams":{"nodes":[{"id":"t1","states":{"nodes":[{"id":"s-todo","name":"Todo","type":"unstarted"},{"id":"s-done","name":"Done","type":"completed"},{"id":"s-needs","name":"Needs Human","type":"started"},{"id":"s-ready","name":"Agent Ready","type":"unstarted"}]},"labels":{"nodes":[{"id":"o-agent","name":"Agent","parent":{"name":"Origin"}}'"$HL"']}}]}}]}}}' ;;
      *"users(first: 1"*) echo '{"data":{"users":{"nodes":[{"id":"koen"}]}}}' ;;
      *'issue(id: $id) { id identifier title'*) echo '{"data":{"issue":{"id":"i77","identifier":"KV-77","state":{"name":"Todo","type":"unstarted"},"team":{"states":{"nodes":[{"id":"s-todo","name":"Todo"},{"id":"s-ready","name":"Agent Ready"}]}}}}}' ;;
      *issueLabelCreate*) echo '{"data":{"issueLabelCreate":{"issueLabel":{"id":"l-new"}}}}' ;;
      *"issues(first: 1"*) echo '{"data":{"issues":{"nodes":[{"id":"i1"}]}}}' ;;
      *"issues(first: 250"*) echo "${OPEN_ISSUES:-$EMPTY}" ;;
      *"identifier state"*) echo '{"data":{"issue":{"identifier":"KV-1","state":{"name":"Done","type":"completed"},"attachments":{"nodes":[{"url":"https://github.com/o/backpack/pull/9"},{"url":"https://github.com/o/factory/pull/9"}]}}}}' ;;
      *issueCreate*) echo '{"data":{"issueCreate":{"issue":{"identifier":"KV-77","url":"https://linear.app/x/KV-77"}}}}' ;;
      *) echo '{"data":{"ok":true}}' ;;
    esac ;;
  *) reply 404 '{}' ;;
esac
CU
chmod +x "$tmp/bin/"*

export PATH="$tmp/bin:$PATH" GH_LOG="$tmp/gh.log" CURL_LOG="$tmp/curl.log" TPL="$tpl" GH_TOKEN=app-token-secret-value
export FACTORY_REPO=o/factory WRANGLER_CONFIG="$tmp/wrangler.jsonc" APPS_FILE="$tmp/apps.json" RELAY_URL=https://relay.test HEALTH_TODAY=2026-01-02
export LINEAR_API_KEY=lin_api_SECRETSECRETSECRETSECRET1234 CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-SECRETSECRETSECRETSECRETSECRETSECRET
export CLOUDFLARE_ACCOUNT_ID=0123456789abcdef0123456789abcdef CLOUDFLARE_API_TOKEN=cfsecretcfsecretcfsecretcfsecret1 CLOUDFLARE_BUILDS_TOKEN=cfsecretcfsecretcfsecretcfsecret2 CLOUDFLARE_OBSERVABILITY_TOKEN=cfsecretcfsecretcfsecretcfsecret3
export FOREMAN_URL=https://foreman.test FOREMAN_INGEST_SECRET=foremansecretforemansecret
export HEALTH_CHECK_SECRET=healthsecrethealthsecret FACTORY_APP_CLIENT_ID=Iv23abc FACTORY_APP_PRIVATE_KEY="-----BEGIN RSA PRIVATE KEY-----" APP_TOKEN_OUTCOME=success
run() { : > "$GH_LOG"; : > "$CURL_LOG"; bash "$here/health.sh" "$@" > "$tmp/out.txt" 2>&1 || echo "exit $?" >> "$tmp/out.txt"; }

fcount() { tr '\n' ' ' < "$CURL_LOG" | grep -oP -- "$1" | wc -l | tr -d ' '; }
mutations() { count "$1" "$CURL_LOG"; }

# Scheduled workflows (KV-121): read from the workflow files in SCHEDULE_DIR; their runs come from the fake gh.
mkdir -p "$tmp/wf"
for w in "daily:Daily job:0 5 * * *" "freq:Frequent job:*/15 * * * *" "weekly:Weekly job:0 7 * * 1"; do
  IFS=: read -r f n c <<<"$w"; printf 'name: %s\non:\n  schedule:\n    - cron: "%s"\n  workflow_dispatch:\n' "$n" "${w#*:*:}" > "$tmp/wf/$f.yml"
done
printf 'name: Not scheduled\non:\n  push:\n' > "$tmp/wf/push.yml"
printf 'name: Factory health check\non:\n  schedule:\n    - cron: "30 4 * * *"\n' > "$tmp/wf/health.yml"
HEALTH_NOW=$(date -u -d 2026-01-02T12:00:00Z +%s)
export SCHEDULE_DIR="$tmp/wf" HEALTH_NOW HEALTH_RETRY_DELAY=0 HEALTH_POLL=0 HEALTH_RERUN_WAIT=0
# runs "conclusion@date ..." (newest first); "inprogress" and "cancelled" are statuses/conclusions that must be ignored.
runs() {
  local out="" r id=100
  for r in "$@"; do
    id=$((id + 1))
    case "${r%@*}" in
      inprogress) out="$out,{\"id\":$id,\"status\":\"in_progress\",\"conclusion\":null,\"created_at\":\"${r#*@}\",\"html_url\":\"https://gh/run/$id\"}" ;;
      *) out="$out,{\"id\":$id,\"status\":\"completed\",\"conclusion\":\"${r%@*}\",\"created_at\":\"${r#*@}\",\"html_url\":\"https://gh/run/$id\"}" ;;
    esac
  done
  printf '{"workflow_runs":[%s]}' "${out#,}"
}
OKD=$(runs success@2026-01-02T05:00:10Z success@2026-01-01T05:00:10Z)
OKF=$(runs success@2026-01-02T11:45:00Z success@2026-01-02T11:30:00Z)
OKW=$(runs success@2025-12-29T07:00:10Z)
sched() { RUNS_DAILY=${RUNS_DAILY-$OKD} RUNS_FREQ=${RUNS_FREQ-$OKF} RUNS_WEEKLY=${RUNS_WEEKLY-$OKW} run "$@"; }

sched --dry-run
check "scheduled: only workflows with a cron are checked (not push, not health.yml itself)" 3 "$(count '^ok    scheduled-' "$tmp/out.txt")"
check "scheduled: healthy jobs pass" 0 "$(count 'FAIL  scheduled-' "$tmp/out.txt")"
RUNS_DAILY=$(runs failure@2026-01-02T05:00:10Z failure@2026-01-01T05:00:10Z success@2025-12-31T05:00:10Z) sched --dry-run
check "scheduled: a failed daily job is flagged after one failure" 1 "$(count 'FAIL  scheduled-daily: Daily job failed' "$tmp/out.txt")"
check "scheduled: the message has the run link" 1 "$(count 'Run: https://gh/run/101' "$tmp/out.txt")"
check "scheduled: the message has the first annotation line" 1 "$(count 'failed: .Process completed with exit code 1\.' "$tmp/out.txt")"
check "scheduled: the message says since when" 1 "$(count 'Failing since 2026-01-01' "$tmp/out.txt")"
RUNS_DAILY=$(runs timed_out@2026-01-02T05:00:10Z success@2026-01-01T05:00:10Z) sched --dry-run
check "scheduled: a timed out run counts as failed" 1 "$(count 'FAIL  scheduled-daily' "$tmp/out.txt")"
ANNOTATION='' RUNS_DAILY=$(runs failure@2026-01-02T05:00:10Z) sched --dry-run
check "scheduled: no annotation says so" 1 "$(count 'no error line in the run' "$tmp/out.txt")"
RUNS_FREQ=$(runs failure@2026-01-02T11:45:00Z success@2026-01-02T11:30:00Z) sched --dry-run
check "scheduled: one failed run of a frequent job: nothing" 0 "$(count 'FAIL  scheduled-' "$tmp/out.txt")"
RUNS_FREQ=$(runs failure@2026-01-02T11:45:00Z failure@2026-01-02T11:30:00Z success@2026-01-02T11:15:00Z) sched --dry-run
check "scheduled: two in a row of a frequent job: flagged" 1 "$(count 'FAIL  scheduled-freq: Frequent job failed' "$tmp/out.txt")"
RUNS_FREQ=$(runs failure@2026-01-02T11:45:00Z cancelled@2026-01-02T11:30:00Z success@2026-01-02T11:15:00Z) sched --dry-run
check "scheduled: a cancelled run is skipped, not counted as a second failure" 0 "$(count 'FAIL  scheduled-' "$tmp/out.txt")"
RUNS_FREQ=$(runs inprogress@2026-01-02T11:55:00Z failure@2026-01-02T11:45:00Z failure@2026-01-02T11:30:00Z) sched --dry-run
check "scheduled: a run in progress is ignored (two finished failures still flag)" 1 "$(count 'FAIL  scheduled-freq' "$tmp/out.txt")"
RUNS_DAILY=$(runs cancelled@2026-01-02T05:00:10Z success@2026-01-01T05:00:10Z) sched --dry-run
check "scheduled: a cancelled daily run is ignored" 0 "$(count 'FAIL  scheduled-' "$tmp/out.txt")"
RUNS_DAILY=$(runs inprogress@2026-01-02T11:00:00Z success@2026-01-02T05:00:10Z) sched --dry-run
check "scheduled: an in-progress run is ignored" 0 "$(count 'FAIL  scheduled-' "$tmp/out.txt")"
RUNS_DAILY=$(runs success@2025-12-30T05:00:10Z) sched --dry-run
check "scheduled: a daily job silent for more than 2 days: flagged" 1 "$(count 'hasn.t run since 2025-12-30' "$tmp/out.txt")"
check "scheduled: titled as not run" 1 "$(count "FAIL  scheduled-daily: Daily job hasn't run" "$tmp/out.txt")"
RUNS_DAILY=$(runs success@2026-01-01T05:00:10Z) sched --dry-run
check "scheduled: a daily job 31 hours ago is fine" 0 "$(count 'FAIL  scheduled-' "$tmp/out.txt")"
RUNS_WEEKLY=$(runs success@2025-12-15T07:00:10Z) sched --dry-run
check "scheduled: a weekly job silent for 18 days: flagged" 1 "$(count 'FAIL  scheduled-weekly' "$tmp/out.txt")"
RUNS_FREQ=$(runs success@2026-01-02T08:00:00Z) sched --dry-run
check "scheduled: a 15-minute job silent for 4 hours: not flagged (GitHub throttles schedules, KV-141)" 0 "$(count 'FAIL  scheduled-freq' "$tmp/out.txt")"
RUNS_FREQ=$(runs success@2026-01-02T10:45:00Z) sched --dry-run
check "scheduled: a 15-minute job 75 minutes late (delayed GitHub start) is not flagged (KV-124)" 0 "$(count 'FAIL  scheduled-' "$tmp/out.txt")"
RUNS_FREQ=$(runs inprogress@2026-01-02T11:58:00Z success@2026-01-02T10:45:00Z) sched --dry-run
check "scheduled: a run just started counts as a run" 0 "$(count 'FAIL  scheduled-' "$tmp/out.txt")"
RUNS_FREQ=$(runs success@2026-01-02T10:20:00Z) sched --dry-run
check "scheduled: a 15-minute job silent for 100 minutes: not flagged" 0 "$(count 'FAIL  scheduled-' "$tmp/out.txt")"
RUNS_FREQ=$(runs success@2026-01-01T21:00:00Z) sched --dry-run
check "scheduled: a job silent for 15 hours (KV-141, KV-142, KV-143) is not flagged" 0 "$(count 'FAIL  scheduled-' "$tmp/out.txt")"
RUNS_FREQ=$(runs success@2025-12-30T11:00:00Z) sched --dry-run
check "scheduled: a 15-minute job silent for 3 days: still flagged" 1 "$(count "FAIL  scheduled-freq: Frequent job hasn't run" "$tmp/out.txt")"
RUNS_DAILY='' sched --dry-run
check "scheduled: runs that can't be read are skipped, not failed" 0 "$(count '^ok    scheduled-daily\|FAIL  scheduled-daily' "$tmp/out.txt")"
RUNS_DAILY=$(runs failure@2026-01-02T05:00:10Z) sched
check "scheduled: a failure becomes a ticket in the Factory project" 1 "$(count 'Factory health: Daily job failed' "$CURL_LOG")"
check "scheduled: the ticket carries the marker" 1 "$(fcount 'Health check: `scheduled-daily`' | sed 's/^[0-9]*$/1/')"
SCHED_OPEN='{"data":{"issues":{"nodes":[{"id":"u8","identifier":"KV-60","labels":{"nodes":[{"name":"factory:health"}]},"description":"x\n\nHealth check: `scheduled-daily`\nHealth status: failing (checked 2026-01-01)"}]}}}'
OPEN_ISSUES=$SCHED_OPEN RUNS_DAILY=$(runs failure@2026-01-02T05:00:10Z) sched
check "scheduled: a still failing job updates its ticket, no new one" 0 "$(mutations issueCreate)"
OPEN_ISSUES=$SCHED_OPEN sched
check "scheduled: a recovered job gets one comment" 1 "$(count 'commentCreate' "$CURL_LOG")"
check "scheduled: the ticket says resolved" 1 "$(count 'Health status: resolved (checked 2026-01-02)' "$CURL_LOG")"
# KV-174: a failed job that isn't a daily one is started again once; only a second failure is a problem.
WF=$(runs failure@2026-01-02T07:00:10Z success@2025-12-26T07:00:10Z)
RUNS_WEEKLY=$WF RERUN_RESULT=success sched
check "rerun: a weekly job that failed is started again once" 1 "$(count '\-X POST repos/o/factory/actions/runs/101/rerun' "$GH_LOG")"
check "rerun: it passes the second time, so no ticket" 0 "$(mutations issueCreate)"
RUNS_WEEKLY=$WF RERUN_RESULT=failure sched
check "rerun: it fails the second time, so a ticket" 1 "$(count 'Factory health: Weekly job failed' "$CURL_LOG")"
check "rerun: the ticket says it was started again" 1 "$(count 'started again once and failed again' "$CURL_LOG")"
RUNS_WEEKLY=$WF RERUN_REFUSED=1 sched
check "rerun: a refused start is a ticket that says why" 1 "$(count 'could not be started again' "$CURL_LOG")"
RUNS_WEEKLY=$(printf '{"workflow_runs":[{"id":101,"run_attempt":2,"status":"completed","conclusion":"failure","created_at":"2026-01-02T07:00:10Z","html_url":"https://gh/run/101"}]}') sched
check "rerun: a run that already is a second attempt is never started again" 0 "$(count '\-X POST' "$GH_LOG")"
check "rerun: and it is a ticket" 1 "$(count 'Factory health: Weekly job failed' "$CURL_LOG")"
RUNS_DAILY=$(runs failure@2026-01-02T05:00:10Z success@2026-01-01T05:00:10Z) sched
check "rerun: a daily job is not started again" 0 "$(count '\-X POST' "$GH_LOG")"
check "rerun: a daily job that failed is a ticket" 1 "$(count 'Factory health: Daily job failed' "$CURL_LOG")"
RUNS_WEEKLY=$WF sched --dry-run
check "rerun: a dry run starts nothing" 0 "$(count '\-X POST' "$GH_LOG")"

# KV-174: levels and the second look. Broken results are checked again in the same run; only two failures are a ticket.
FLAKY=1 run
check "second look: fails once, passes the second time: no ticket" 0 "$(mutations issueCreate)"
check "second look: it said it looked again" 1 "$(count 'checking again' "$tmp/out.txt")"
check "second look: the flaky result is unknown, not a failure" 2 "$(count '^unknown github-' "$tmp/out.txt")"
FLAKY=1 OPEN_ISSUES=$OPEN run
check "second look: a blip leaves an open ticket alone" 0 "$(count 'issueUpdate\|commentCreate' "$CURL_LOG")"
AUTO_MERGE=false run
check "second look: failing twice is a ticket (per repo)" 2 "$(mutations issueCreate)"
check "second look: the checks ran twice" 4 "$(count 'allow_auto_merge' "$GH_LOG")"
run
check "second look: nothing broken: no second round" 2 "$(count 'allow_auto_merge' "$GH_LOG")"

unset SCHEDULE_DIR
# With no workflows dir override the real workflows are read; unreadable runs are skipped.
run --dry-run
check "scheduled: the real workflow files give no result when their runs can't be read" 0 "$(count '^ok    scheduled-\|FAIL  scheduled-' "$tmp/out.txt")"
export SCHEDULE_DIR="$tmp/empty-wf"; mkdir -p "$SCHEDULE_DIR"

# Workflow warnings (KV-138): annotations and log lines of the last 24 hours, per repo.
wr() { printf '{"workflow_runs":[{"id":5,"name":"%s","created_at":"%s","html_url":"https://gh/run/5"}]}' "$1" "$2"; }
wa() { jq -nc --arg m "$1" '[{annotation_level:"warning",message:$m},{annotation_level:"failure",message:"exit code 1"},{annotation_level:"notice",message:"just a notice"}]'; }
WARN_RUNS=$(wr Deploy 2026-01-02T08:00:00Z) run --dry-run
check "warnings: a run without warnings passes" 2 "$(count '^ok    warnings-' "$tmp/out.txt")"
NODE20='Node.js 20 is deprecated. The following actions target Node.js 20: actions/create-github-app-token@v2. Mail me at a@b.nl token ghp_abcdefghijklmnop `rm -rf`'
WARN_ANN=$(wa "$NODE20") WARN_RUNS=$(wr Deploy 2026-01-02T08:00:00Z) run --dry-run
check "warnings: a warning is a notice for each repo" 2 "$(count 'NOTICE warnings-' "$tmp/out.txt")"
check "warnings: names workflow, job and text" 2 "$(count '\*Deploy\* (job .deploy-job., 1 time in the last 24 hours): .Node.js 20 is deprecated' "$tmp/out.txt")"
check "warnings: has the run link" 2 "$(count 'Run: https://gh/run/5' "$tmp/out.txt")"
check "warnings: failure and notice annotations are not reported" 0 "$(count 'exit code 1\|just a notice' "$tmp/out.txt")"
check "warnings: emails and tokens are masked, backticks dropped" 0 "$(count 'a@b.nl\|ghp_abcdef' "$tmp/out.txt")"
check "warnings: the title names the repo" 1 "$(count 'NOTICE warnings-backpack: warnings in the workflow runs of backpack' "$tmp/out.txt")"
WARN_LOG='2026-01-02T08:00:01.0000000Z ##[warning]Node.js 20 is deprecated\n2026-01-02T08:00:02.0000000Z npm warn deprecated left-pad@1.0.0: gone\n2026-01-02T08:00:03.0000000Z (node:7) DeprecationWarning: Buffer()\n2026-01-02T08:00:04.0000000Z normal line mentioning deprecated code\n' \
  WARN_ANN='[]' WARN_RUNS=$(wr Factory 2026-01-02T08:00:00Z) run --dry-run
check "warnings: npm warn deprecated log lines are found" 2 "$(count 'npm warn deprecated left-pad' "$tmp/out.txt")"
check "warnings: ##[warning] log lines are found" 2 "$(count 'Node.js 20 is deprecated`' "$tmp/out.txt")"
check "warnings: DeprecationWarning is found" 2 "$(count 'DeprecationWarning: Buffer' "$tmp/out.txt")"
check "warnings: an ordinary log line is not" 0 "$(count 'normal line' "$tmp/out.txt")"
WARN_ANN=$(wa "$NODE20") WARN_RUNS=$(wr Deploy 2025-12-30T08:00:00Z) run --dry-run
check "warnings: runs older than 24 hours are ignored (nothing to look at: unknown)" 2 "$(count '^unknown warnings-' "$tmp/out.txt")"
WARN_ANN=$(wa "$NODE20") WARN_RUNS=$(wr Deploy 2026-01-02T08:00:00Z) MAIN_DATE=2026-01-02T09:00:00Z run --dry-run
check "warnings: runs older than the latest merge to main are ignored" 2 "$(count '^unknown warnings-' "$tmp/out.txt")"
WARN_ANN=$(wa "$NODE20") WARN_RUNS=$(wr Deploy 2026-01-02T08:00:00Z) MAIN_DATE=2026-01-02T07:00:00Z run --dry-run
check "warnings: runs after the latest merge are looked at" 2 "$(count 'NOTICE warnings-' "$tmp/out.txt")"
WARN_ANN=$(wa "$NODE20") WARN_RUNS=$(wr Deploy 2026-01-02T08:00:00Z) run
check "warnings: a notice never becomes a ticket" 0 "$(mutations issueCreate)"
check "warnings: the daily check says it is left to the weekly report" 2 "$(count "no ticket (listed in the weekly factory report)" "$tmp/out.txt")"
check "warnings: the level is notice in the results" 2 "$(count 'NOTICE warnings-' "$tmp/out.txt")"
OPEN_ISSUES=$(jq -nc '{data:{issues:{nodes:[{id:"u7",identifier:"KV-70",labels:{nodes:[{name:"factory:health"}]},description:"x\n\nHealth check: `warnings-backpack`\nHealth status: failing (checked 2026-01-01)"}]}}}') \
  WARN_ANN=$(wa "$NODE20") WARN_RUNS=$(wr Deploy 2026-01-02T08:00:00Z) run
check "warnings: an old ticket is left alone while the notice is still there" 0 "$(count 'issueUpdate\|commentCreate' "$CURL_LOG")"
# The factory's own best-effort warnings and lost-work errors are not notices.
WARN_LOG='2026-01-02T08:00:01.0000000Z ##[warning]apps/web has no package-lock.json; skipped\n2026-01-02T08:00:02.0000000Z ##[warning]Linear lookup failed\n2026-01-02T08:00:03.0000000Z ##[warning]Claude gave no usable text; using the plain ticket text\n' \
  WARN_ANN='[]' WARN_RUNS=$(wr Factory 2026-01-02T08:00:00Z) run --dry-run
check "warnings: best-effort warnings of the factory itself are not notices" 0 "$(count 'NOTICE warnings-' "$tmp/out.txt")"
check "warnings: a directory without a lockfile is not a notice" 0 "$(count 'package-lock' "$tmp/out.txt")"
WARN_RUNS='' run --dry-run
check "warnings: unreadable runs are skipped, not failed" 0 "$(count '^ok    warnings-\|FAIL  warnings-' "$tmp/out.txt")"

run
check "healthy: no failures" "0 of 20 checks failed." "$(grep 'checks failed' "$tmp/out.txt" | sed 's/^.*\(0 of [0-9]* checks failed\.\)$/\1/')"
check "healthy: no tickets" 0 "$(mutations issueCreate)"
check "healthy: exit code 0" 0 "$(count '^exit' "$tmp/out.txt")"

AUTO_MERGE=false run
check "failure: one ticket per failing repo (auto-merge is off for both)" 2 "$(mutations issueCreate)"
check "failure: names the problem" 1 "$(count 'Auto-merge is not allowed' "$tmp/out.txt" | sed 's/^[0-9]*$/1/')"
check "failure: ticket title" 1 "$(count 'Factory health: GitHub setup of backpack is incomplete' "$CURL_LOG")"
check "failure: in Todo with Origin and health labels" 1 "$(count 's-todo.*o-agent\|labelIds' "$CURL_LOG" | sed 's/^[0-9]*$/1/')"
check "failure: never Agent Ready" 0 "$(count 'Agent Ready' "$CURL_LOG")"

AUTO_MERGE=false run --dry-run
check "dry run: prints the failure" 1 "$(count 'FAIL  github-backpack' "$tmp/out.txt")"
check "dry run: creates and updates nothing" 0 "$(mutations 'issueCreate\|issueUpdate\|commentCreate')"

OPEN='{"data":{"issues":{"nodes":[{"id":"u9","identifier":"KV-50","labels":{"nodes":[{"name":"factory:health"}]},"description":"x\n\nHealth check: `github-backpack`\nHealth status: failing (checked 2026-01-01)"}]}}}'
OPEN_ISSUES=$OPEN AUTO_MERGE=false run
check "repeat: only the repo without a ticket gets a new one" 1 "$(mutations issueCreate)"
check "repeat: updates the existing ticket" 1 "$(count 'issueUpdate' "$CURL_LOG")"

OPEN_ISSUES=$OPEN run
check "resolved: closes the ticket (Done)" 1 "$(fcount '"s": "s-done"')"
check "resolved: comments once on the ticket" 1 "$(count 'commentCreate' "$CURL_LOG")"
check "resolved: marks the ticket resolved" 1 "$(count 'Health status: resolved (checked 2026-01-02)' "$CURL_LOG")"
RESOLVED='{"data":{"issues":{"nodes":[{"id":"u9","identifier":"KV-50","labels":{"nodes":[{"name":"factory:health"}]},"description":"Health check: `github-backpack`\nHealth status: resolved (checked 2026-01-01)"}]}}}'
OPEN_ISSUES=$RESOLVED run
check "resolved: a ticket that is still open is closed too" 1 "$(fcount '"s": "s-done"')"

# KV-170: one ticket per problem, closed when solved.
ticket() { # $1 = state type, $2 = completedAt or "", $3 = project, $4 = attachment url or ""
  jq -nc --arg t "$1" --arg c "$2" --arg p "$3" --arg a "$4" '{data:{issues:{nodes:[{id:"u9",identifier:"KV-50",completedAt:(if $c == "" then null else $c end),state:{name:"x",type:$t},project:{name:$p},labels:{nodes:[{name:"factory:health"}]},attachments:{nodes:(if $a == "" then [] else [{url:$a}] end)},description:"Health check: `github-backpack`\nHealth status: failing (checked 2026-01-01)"}]}}}'
}
MOVED=$(ticket started "" Backpack "")
OPEN_ISSUES=$MOVED AUTO_MERGE=false run
check "moved: a ticket in another project is found (no new ticket for that problem)" 1 "$(mutations issueCreate)"
OPEN_ISSUES=$MOVED run
check "moved: closed when the check passes" 1 "$(fcount '"s": "s-done"')"
check "moved: one short comment" 1 "$(count 'commentCreate' "$CURL_LOG")"
PRT=$(ticket started "" Backpack "https://github.com/o/backpack/pull/9")
PR_STATE=OPEN OPEN_ISSUES=$PRT run
check "open PR: the ticket is not closed" 0 "$(fcount '"s": "s-done"')"
check "open PR: no comment either" 0 "$(count 'commentCreate' "$CURL_LOG")"
PR_STATE=MERGED OPEN_ISSUES=$PRT run
check "merged PR: the ticket is closed" 1 "$(fcount '"s": "s-done"')"
PR_STATE=OPEN OPEN_ISSUES=$PRT AUTO_MERGE=false run
check "open PR: a failing check still updates the ticket" 1 "$(mutations issueCreate)"
# No runs: unknown, changes nothing (the ticket stays open, no comment, no new ticket).
UNK=$(ticket started "" Backpack "")
OPEN_ISSUES=$(jq -c '.data.issues.nodes[0].description |= sub("github-backpack"; "warnings-backpack")' <<<"$UNK") WARN_RUNS=$(wr Deploy 2025-12-30T08:00:00Z) run
check "unknown: no state change and no comment for a check with nothing to look at" 0 "$(fcount '"s": "s-done"')"
check "unknown: no comment" 0 "$(count 'commentCreate' "$CURL_LOG")"
check "unknown: no new ticket" 0 "$(mutations issueCreate)"
# Closed in the last 14 days: reopened instead of a new ticket; older: a new ticket.
CLOSED=$(ticket completed 2025-12-28T10:00:00Z Backpack "")
OPEN_ISSUES=$CLOSED AUTO_MERGE=false run
check "reopen: failing again within 14 days reopens the ticket (a Koen problem: Needs Human)" 1 "$(fcount '"s": "s-needs"')"
check "reopen: no new ticket for that problem" 1 "$(mutations issueCreate)"
check "reopen: says so in a comment" 1 "$(count 'commentCreate' "$CURL_LOG")"
OLD=$(ticket completed 2025-12-01T10:00:00Z Backpack "")
OPEN_ISSUES=$OLD AUTO_MERGE=false run
check "reopen: closed more than 14 days ago gets a new ticket" 2 "$(mutations issueCreate)"
OPEN_ISSUES=$CLOSED run
check "closed: a passing check leaves a closed ticket alone" 0 "$(mutations 'commentCreate\|issueUpdate')"

check "repeat: a labelled ticket is not labelled again" 0 "$(count 'issueAddLabel' "$CURL_LOG")"

# An existing ticket without the label (the first run created them without it): found by its marker, updated, label added.
UNLABELLED='{"data":{"issues":{"nodes":[{"id":"u9","identifier":"KV-64","labels":{"nodes":[]},"description":"x\n\nHealth check: `github-backpack`\nHealth status: failing (checked 2026-01-01)"}]}}}'
OPEN_ISSUES=$UNLABELLED AUTO_MERGE=false run
check "unlabelled: no duplicate ticket for the same problem" 1 "$(mutations issueCreate)"
check "unlabelled: the existing ticket is updated" 1 "$(count 'issueUpdate' "$CURL_LOG")"
check "unlabelled: the label is added to it" 1 "$(fcount 'issueAddLabel.{0,300}?"id": "u9",\s+"l": "l-health"')"
# The label does not exist yet: it is created, then added.
NO_HEALTH_LABEL=1 OPEN_ISSUES=$UNLABELLED AUTO_MERGE=false run
check "missing label: created once" 1 "$(count 'issueLabelCreate' "$CURL_LOG")"
check "missing label: then added to the existing ticket" 1 "$(fcount 'issueAddLabel.{0,300}?"id": "u9",\s+"l": "l-new"')"
# A new ticket of a new kind gets its label too (created before the ticket).
NO_HEALTH_LABEL=1 AUTO_MERGE=false run
check "new kind: the label is created once, not per ticket" 1 "$(count 'issueLabelCreate' "$CURL_LOG")"
check "new kind: both tickets are created with the new label" 2 "$(fcount 'issueCreate.{0,3000}?"labelIds": \[[^]]*"l-new"')"

# Per-app Cloudflare checks: Backpack deploys through GitHub Actions (its \`check\` job), the factory through Workers Builds.
run --dry-run
check "apps: Backpack's check job and the factory's Workers Builds both pass" 0 "$(count 'FAIL  cloudflare-' "$tmp/out.txt")"
check "apps: no Workers Builds needed for Backpack (never asks for it)" 0 "$(count 'Workers Builds: …' "$tmp/out.txt")"
BACKPACK_REQUIRED=build run --dry-run
check "apps: Backpack without the check job required fails" 1 "$(count 'FAIL  cloudflare-backpack' "$tmp/out.txt")"
check "apps: the factory is not affected by that" 0 "$(count 'FAIL  cloudflare-factory' "$tmp/out.txt")"
BACKPACK_REQUIRED='Deploy / check' run --dry-run
check "apps: a workflow-prefixed check job counts" 0 "$(count 'FAIL  cloudflare-' "$tmp/out.txt")"
CHECK_RUNS='check\tfailure\nDeploy / check\tfailure\n' run --dry-run
check "apps: a failed deploy of the latest commit on main is broken" 1 "$(count 'FAIL  cloudflare-backpack' "$tmp/out.txt")"
check "apps: the failed deploy is named" 1 "$(count 'deploy of the latest commit on `main` failed' "$tmp/out.txt")"
CHECK_RUNS='check\tsuccess\nDeploy / check\tsuccess\n' run --dry-run
check "apps: a successful deploy is fine" 0 "$(count 'FAIL  cloudflare-backpack' "$tmp/out.txt")"
CHECK_RUNS='check\tcancelled\nDeploy / check\t\n' run --dry-run
check "apps: a cancelled or running deploy is not a failure" 0 "$(count 'FAIL  cloudflare-backpack' "$tmp/out.txt")"
echo '[{"project":"Backpack","repo":"backpack","worker":"backpack"}]' > "$tmp/apps-nocf.json"
APPS_FILE="$tmp/apps-nocf.json" run --dry-run
check "apps: without a cloudflare setting an app needs Workers Builds" 1 "$(count 'FAIL  cloudflare-backpack' "$tmp/out.txt")"

# Access: every app's Access application must use the standard policy.
CLOUDFLARE_API_TOKEN=cfat_tokentokentokentoken1234 run --dry-run
check "access: the standard policy is attached: passes" 1 "$(count 'ok    access-backpack' "$tmp/out.txt")"
check "access: the factory itself has no login check" 0 "$(count 'access-factory' "$tmp/out.txt")"
ACCESS_APP_POLICY='"pol-x"' CLOUDFLARE_API_TOKEN=cfat_tokentokentokentoken1234 run --dry-run
check "access: an app-specific policy only: fails" 1 "$(count 'FAIL  access-backpack' "$tmp/out.txt")"
check "access: the message names the policy" 1 "$(count 'does not use the policy "Factory apps"' "$tmp/out.txt")"
ACCESS_POLICY_NONE=1 CLOUDFLARE_API_TOKEN=cfat_tokentokentokentoken1234 run --dry-run
check "access: no standard policy at all: fails" 1 "$(count 'reusable Access policy "Factory apps" does not exist' "$tmp/out.txt")"
ACCESS_POLICY_NAME="Everyone" CLOUDFLARE_API_TOKEN=cfat_tokentokentokentoken1234 run --dry-run
check "access: the policy name is a setting" 1 "$(count 'reusable Access policy "Everyone" does not exist' "$tmp/out.txt")"
ACCESS_APP_NONE=1 CLOUDFLARE_API_TOKEN=cfat_tokentokentokentoken1234 run --dry-run
check "access: no application for the app: nothing to judge" 0 "$(count 'FAIL  access-' "$tmp/out.txt")"
# Access settings in the app repo (KV-105): wrangler.toml must hold the application's audience tag and the team domain.
CLOUDFLARE_API_TOKEN=cfat_tokentokentokentoken1234 run --dry-run
check "access settings: matching values pass" 1 "$(count 'ok    access-settings-backpack' "$tmp/out.txt")"
TOML_AUD="" TOML_TEAM="" CLOUDFLARE_API_TOKEN=cfat_tokentokentokentoken1234 run --dry-run
check "access settings: empty values fail" 1 "$(count "FAIL  access-settings-backpack: Backpack's API answers 503 because Access isn't configured" "$tmp/out.txt")"
check "access settings: the message says empty" 1 "$(count 'is empty, so every `/api` route answers 503' "$tmp/out.txt")"
TOML_AUD=other-aud CLOUDFLARE_API_TOKEN=cfat_tokentokentokentoken1234 run --dry-run
check "access settings: a different audience tag fails" 1 "$(count 'FAIL  access-settings-backpack' "$tmp/out.txt")"
check "access settings: the message names both tags" 1 "$(count 'is `other-aud`, but the Access application.s audience tag is `aud-backpack`' "$tmp/out.txt")"
TOML_TEAM=other.cloudflareaccess.com CLOUDFLARE_API_TOKEN=cfat_tokentokentokentoken1234 run --dry-run
check "access settings: a different team domain fails" 1 "$(count 'is `other.cloudflareaccess.com`, but the team domain is `team.cloudflareaccess.com`' "$tmp/out.txt")"
TOML_AUD="" CLOUDFLARE_API_TOKEN=cfat_tokentokentokentoken1234 run
check "access settings: a failure becomes a ticket" 1 "$(count "Factory health: Backpack's API answers 503 because Access isn't configured" "$CURL_LOG")"
NO_TOML=1 CLOUDFLARE_API_TOKEN=cfat_tokentokentokentoken1234 run --dry-run
check "access settings: no wrangler.toml: nothing to judge" 0 "$(count 'access-settings-' "$tmp/out.txt")"
ACCESS_APP_NONE=1 TOML_AUD="" CLOUDFLARE_API_TOKEN=cfat_tokentokentokentoken1234 run --dry-run
check "access settings: no Access application: nothing to judge" 0 "$(count 'FAIL  access-settings' "$tmp/out.txt")"
CLOUDFLARE_API_TOKEN='' TOML_AUD="" run --dry-run
check "access settings: no token: skipped" 0 "$(count 'access-settings' "$tmp/out.txt")"
CLOUDFLARE_API_TOKEN='' run --dry-run
check "access: no token: skipped" 0 "$(count 'access-backpack' "$tmp/out.txt")"

# Foreman: the public route must answer 401 from the Worker (a wrong secret), never redirect or 403 (Access).
run --dry-run
check "public route: 401 from the Worker passes" 1 "$(count 'ok    public-foreman' "$tmp/out.txt")"
check "public route: a POST goes to /api/usage" 1 "$(count 'foreman.test/api/usage' "$CURL_LOG")"
check "public route: a POST goes to /api/ticket-records too (KV-112)" 1 "$(count 'foreman.test/api/ticket-records' "$CURL_LOG")"
check "public paths file lists /api/ticket-records for foreman" true "$(jq -r '.foreman | index("/api/ticket-records") != null' "$here/../access/public-paths.json")"
TICKETS_CODE=302 run --dry-run
check "public route: /api/ticket-records behind Access fails the check" 1 "$(count 'FAIL  public-foreman' "$tmp/out.txt")"
check "public route: the message names /api/ticket-records" 1 "$(count 'POST /api/ticket-records. with a wrong secret answered HTTP 302' "$tmp/out.txt")"
run --dry-run
check "public route: the settings pass" 1 "$(count 'ok    secret-foreman' "$tmp/out.txt")"
for c in 302 403; do
  PUBLIC_CODE=$c run --dry-run
  check "public route: HTTP $c fails" 1 "$(count 'FAIL  public-foreman' "$tmp/out.txt")"
  check "public route: HTTP $c is called behind Access" 1 "$(count "Foreman's ingest route is behind Access" "$tmp/out.txt")"
  check "public route: HTTP $c names the status (both routes)" 2 "$(count "answered HTTP $c instead of 401" "$tmp/out.txt")"
done
PUBLIC_CODE=500 run --dry-run
check "public route: HTTP 500 fails, but not as Access" 1 "$(count "Foreman's ingest route does not answer as expected" "$tmp/out.txt")"
PUBLIC_CODE=302 run
check "public route: a failure becomes a ticket" 1 "$(count "Factory health: Foreman's ingest route is behind Access" "$CURL_LOG")"
FOREMAN_URL='' run --dry-run
check "settings: a missing FOREMAN_URL is reported by name" 1 "$(count 'FOREMAN_URL. is not set' "$tmp/out.txt")"
check "settings: without the URL the route is not judged" 0 "$(count 'public-foreman' "$tmp/out.txt")"
FOREMAN_INGEST_SECRET='' run --dry-run
check "settings: a missing FOREMAN_INGEST_SECRET is reported by name" 1 "$(count 'FOREMAN_INGEST_SECRET. is not set' "$tmp/out.txt")"

RELAY_BAD=1 run
check "relay: invalid GitHub token becomes a ticket" 1 "$(count 'Factory health: the relay is not healthy' "$CURL_LOG")"
LINEAR_API_KEY=short run --dry-run
check "secret: a malformed key is reported" 1 "$(count 'FAIL  secret-LINEAR_API_KEY' "$tmp/out.txt")"
CLOUDFLARE_BUILDS_TOKEN='' run --dry-run
check "secret: a missing token is reported by name" 1 "$(count 'CLOUDFLARE_BUILDS_TOKEN. is not set' "$tmp/out.txt")"
APP_TOKEN_OUTCOME=failure run --dry-run
check "secret: a failed app token is reported" 1 "$(count 'FAIL  secret-factory-app' "$tmp/out.txt")"
GH_TOKEN='' run --dry-run
check "no GitHub token: GitHub checks are skipped, not failed" 0 "$(count 'FAIL  github-' "$tmp/out.txt")"

# No secret value is ever printed.
run --dry-run
secrets_found=0
for v in "$LINEAR_API_KEY" "$CLAUDE_CODE_OAUTH_TOKEN" "$CLOUDFLARE_API_TOKEN" "$CLOUDFLARE_BUILDS_TOKEN" "$HEALTH_CHECK_SECRET" "$GH_TOKEN" "$FOREMAN_INGEST_SECRET"; do
  secrets_found=$((secrets_found + $({ grep -cF "$v" "$tmp/out.txt" "$CURL_LOG" "$GH_LOG" || true; } | awk -F: '{s += $2} END {print s + 0}')))
done
check "secrets: no value appears in output or in the recorded requests" 0 "$secrets_found"

# KV-176: health tickets start by themselves (builder problems) or go to Koen (the rest).
export SCHEDULE_DIR="$tmp/wf"   # the scheduled workflows again (an earlier test emptied it)
rm_ready() { fcount '"s": "s-ready"'; }
# Koen route: a Needs Human ticket for Koen with numbered steps, never started.
AUTO_MERGE=false run
check "who: a problem only Koen can fix is created in Needs Human" 2 "$(fcount '"stateId": "s-needs"')"
check "who: ... assigned to Koen" 2 "$(fcount '"assigneeId": "koen"')"
check "who: ... with numbered steps" 2 "$(count '## Steps' "$CURL_LOG" | sed 's/^[1-9][0-9]*$/2/')"
check "who: ... and never moved to Agent Ready" 0 "$(rm_ready)"
# Builder route: created in Todo, then moved to Agent Ready, not assigned.
RUNS_DAILY=$(runs failure@2026-01-02T05:00:10Z failure@2026-01-01T05:00:10Z success@2025-12-31T05:00:10Z) sched
check "builder: one ticket for the failing scheduled workflow" 1 "$(mutations issueCreate)"
check "builder: created in Todo" 1 "$(fcount '"stateId": "s-todo"')"
check "builder: not assigned" 0 "$(fcount '"assigneeId"')"
check "builder: moved to Agent Ready" 1 "$(rm_ready)"
check "builder: the ticket records the automatic start" 1 "$(count 'Auto-start: 2026-01-02' "$CURL_LOG" | sed 's/^[1-9][0-9]*$/1/')"
# Daily limit: at most 2 starts a day. Four failing builder problems: 2 start, 2 wait.
BAD=$(runs failure@2026-01-02T05:00:10Z failure@2026-01-01T05:00:10Z success@2025-12-31T05:00:10Z)
RUNS_DAILY=$BAD RUNS_FREQ=$(runs failure@2026-01-02T11:45:00Z failure@2026-01-02T11:30:00Z success@2026-01-02T11:15:00Z) RUNS_WEEKLY=$(runs failure@2025-12-29T07:00:10Z failure@2025-12-22T07:00:10Z success@2025-12-15T07:00:10Z) sched
check "limit: three builder problems create three tickets" 3 "$(mutations issueCreate)"
check "limit: only 2 start" 2 "$(rm_ready)"
check "limit: the third waits" 1 "$(count 'Auto-start: waiting' "$CURL_LOG" | sed 's/^[1-9][0-9]*$/1/')"
check "limit: says so" 1 "$(count 'waits for a free start' "$tmp/out.txt")"
# The cap counts starts of earlier runs today, and a waiting ticket starts on a later day.
STARTED=$(jq -nc '{data:{issues:{nodes:[range(2) | {id:"x\(.)",identifier:"KV-\(60+.)",state:{name:"Agent Ready",type:"unstarted"},labels:{nodes:[]},description:"Health check: `other-\(.)`\nAuto-start: 2026-01-02"}]}}}')
OPEN_ISSUES=$STARTED RUNS_DAILY=$BAD sched
check "limit: starts earlier today count" 0 "$(rm_ready)"
WAITING=$(jq -nc '{data:{issues:{nodes:[{id:"u9",identifier:"KV-50",state:{name:"Todo",type:"unstarted"},labels:{nodes:[{name:"factory:health"}]},description:"Health check: `scheduled-daily`\nHealth status: failing (checked 2026-01-01)\nAuto-start: waiting"}]}}}')
OPEN_ISSUES=$WAITING RUNS_DAILY=$BAD sched
check "limit: a waiting ticket starts when a start is free" 1 "$(rm_ready)"
check "limit: ... and is marked with the day" 1 "$(count 'Auto-start: 2026-01-02' "$CURL_LOG" | sed 's/^[1-9][0-9]*$/1/')"
check "limit: ... without a new ticket" 0 "$(mutations issueCreate)"
OPEN_ISSUES=$STARTED sched --dry-run >/dev/null
# 14 days: failing again after the merged, started fix goes to Needs Human with both attempts.
AGAIN=$(jq -nc '{data:{issues:{nodes:[{id:"u9",identifier:"KV-50",completedAt:"2025-12-28T10:00:00Z",state:{name:"Done",type:"completed"},labels:{nodes:[{name:"factory:health"}]},attachments:{nodes:[{url:"https://github.com/o/factory/pull/12"}]},description:"Health check: `scheduled-daily`\nHealth status: failing (checked 2025-12-20)\nAuto-start: 2025-12-20"}]}}}')
GITHUB_REPOSITORY=o/factory GITHUB_RUN_ID=555 OPEN_ISSUES=$AGAIN RUNS_DAILY=$BAD sched
check "again: no new ticket and no second automatic start" 0 "$(($(mutations issueCreate) + $(rm_ready)))"
check "again: the ticket goes to Needs Human" 1 "$(fcount '"s": "s-needs"')"
check "again: assigned to Koen" 1 "$(fcount '"assigneeId": "koen"|"a": "koen"')"
check "again: links the first attempt's pull request" 1 "$(count 'Attempt 1: KV-50.*pull/12' "$CURL_LOG" | sed 's/^[1-9][0-9]*$/1/')"
check "again: links the second attempt (this run)" 1 "$(count 'Attempt 2: the failing check: https://github.com/o/factory/actions/runs/555' "$CURL_LOG" | sed 's/^[1-9][0-9]*$/1/')"
# Closed long ago: a new problem, a new automatic start.
LONG=$(jq -c '.data.issues.nodes[0].completedAt = "2025-12-01T10:00:00Z"' <<<"$AGAIN" | jq -c '{data:{issues:{nodes:.data.issues.nodes}}}')
OPEN_ISSUES=$LONG RUNS_DAILY=$BAD sched
check "again: after 14 days it is a new ticket that starts" 2 "$(($(mutations issueCreate) + $(rm_ready)))"
exit "$fail"
