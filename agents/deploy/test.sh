#!/usr/bin/env bash
# Tests for the deploy check (agents/deploy/check.sh) with a fake `gh` and `curl` (no network).
# Usage: bash agents/deploy/test.sh
set -eo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected '$2', got '$3'"; fail=1; fi; }
count() { grep -c -- "$1" "$2" || true; }
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
cat > "$tmp/apps.json" <<'J'
[{"project":"Backpack","repo":"backpack","worker":"backpack","cloudflare":{"required_check":"check"}},
 {"project":"Other","repo":"other","worker":"other"}]
J

cat > "$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
echo "$*" >> "$GH_LOG"
jqexpr=""; args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do [ "${args[$i]}" = --jq ] && jqexpr=${args[$((i + 1))]}; done
case "$*" in
  "api repos/o/backpack --jq .default_branch") echo main ;;
  "api -X POST repos/o/backpack/actions/runs/"*"/rerun-failed-jobs") [ -z "$RERUN_REFUSED" ] || exit 1 ;;
  "api repos/o/backpack/actions/workflows/deploy.yml/runs"*) jq -c "$jqexpr" "$RUNS" ;;
  "api repos/o/backpack/actions/runs/"*"/jobs"*) jq -r "$jqexpr" <<<'{"jobs":[{"name":"check","conclusion":"success","steps":[]},{"name":"test","conclusion":"failure","steps":[{"name":"Install","conclusion":"success"},{"name":"Run tests","conclusion":"failure"}]}]}' ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
GH
cat > "$tmp/bin/curl" <<'CU'
#!/usr/bin/env bash
data=""
while [ $# -gt 0 ]; do case "$1" in -d) data=$2; shift ;; esac; shift; done
echo "$data" >> "$CURL_LOG"
case "$data" in
  *"comments(first: 100)"*) cat "$COMMENTS" ;;
  *"issue(id"*) echo '{"data":{"issue":{"id":"uuid","identifier":"KV-5","state":{"name":"Done","type":"completed"},"team":{"id":"t1","states":{"nodes":[{"id":"s-nh","name":"Needs Human","type":"started"}]}}}}}' ;;
  *) echo '{"data":{"ok":true}}' ;;
esac
CU
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH" GH_LOG="$tmp/gh.log" CURL_LOG="$tmp/curl.log" RUNS="$tmp/runs.json" COMMENTS="$tmp/comments.json"
export GH_TOKEN=app-token-secret-value LINEAR_API_KEY=lin_api_SECRETSECRETSECRETSECRET1234 GITHUB_OWNER=o DEPLOY_APPS="$tmp/apps.json"
DEPLOY_NOW=$(date -u -d 2026-01-02T12:00:00Z +%s); export DEPLOY_NOW

run_obj() { # $1 = id, $2 = attempt, $3 = status, $4 = conclusion, $5 = created, $6 = subject, $7 = sha
  jq -nc --argjson id "$1" --argjson a "$2" --arg s "$3" --arg c "$4" --arg t "$5" --arg m "$6" --arg sha "${7:-abcdef1234567}" \
    '{id: $id, run_attempt: $a, status: $s, conclusion: (if $c == "" then null else $c end), head_sha: $sha, html_url: "https://github.com/o/backpack/actions/runs/\($id)", created_at: $t, head_commit: {message: ($m + "\n\nbody")}, display_title: $m}'; }
runs() { jq -sc '{workflow_runs: .}' > "$RUNS"; }
reset() { : > "$GH_LOG"; : > "$CURL_LOG"; echo '{"data":{"issue":{"comments":{"nodes":[]}}}}' > "$COMMENTS"; }
run() { bash "$here/check.sh" "$@" > "$tmp/out.txt" 2>&1 || echo "exit $?" >> "$tmp/out.txt"; }
reruns() { count 'rerun-failed-jobs' "$GH_LOG"; }
sent() { count "$1" "$CURL_LOG"; }
T=2026-01-02T11:00:00Z

reset; run_obj 1 1 completed failure "$T" "KV-5: Thing" | runs; run
check "first failure: the failed jobs are started again" 1 "$(reruns)"
check "first failure: no comment or state change yet" 0 "$(sent 'commentCreate\|issueUpdate')"

reset; run_obj 1 1 completed failure "$T" "KV-5: Thing" | runs; run --dry-run
check "dry run: nothing is started" 0 "$(reruns)"

reset; run_obj 1 1 in_progress "" "$T" "KV-5: Thing" | runs; run
check "still running: left alone" 0 "$(reruns)"
reset; run_obj 1 2 in_progress "" "$T" "KV-5: Thing" | runs; run
check "second try running: left alone" 0 "$(( $(reruns) + $(sent 'commentCreate') ))"

reset; run_obj 1 1 completed success "$T" "KV-5: Thing" | runs; run
check "deployed on the first try: silent" 0 "$(( $(reruns) + $(sent 'commentCreate') ))"

reset; run_obj 1 2 completed success "$T" "KV-5: Thing" | runs; run
check "second try succeeded: one comment that it is live" 1 "$(sent 'commentCreate')"
check "second try succeeded: the comment says live" 1 "$(sent 'The change is live')"
check "second try succeeded: the ticket is not moved" 0 "$(sent 'issueUpdate')"
echo '{"data":{"issue":{"comments":{"nodes":[{"body":"✅ Deploy check (`abcdef1`): the first deploy ..."}]}}}}' > "$COMMENTS"; : > "$CURL_LOG"; run
check "second try succeeded, reported before: nothing again" 0 "$(sent 'commentCreate')"

reset; run_obj 1 2 completed failure "$T" "KV-5: Thing" | runs; run
check "failed again: Needs Human" 1 "$(sent '"s": "s-nh"')"
check "failed again: the comment says merged but not live" 1 "$(sent 'merged but not live')"
check "failed again: the failed step is named" 1 "$(sent 'job `test` at step `Run tests`')"
check "failed again: links the run" 1 "$(sent 'actions/runs/1')"
check "failed again: no third try" 0 "$(reruns)"
echo '{"data":{"issue":{"comments":{"nodes":[{"body":"⚠️ Deploy check (`abcdef1`): this change is merged but not live."}]}}}}' > "$COMMENTS"; : > "$CURL_LOG"; run
check "failed again, reported before: nothing twice" 0 "$(sent 'commentCreate')"

# A newer commit on main: only the newest run counts.
reset; { run_obj 1 1 completed failure 2026-01-02T10:00:00Z "KV-5: Thing"; run_obj 2 1 completed success "$T" "KV-6: Newer" 1234567abcdef; } | runs; run
check "newer commit deployed: the old failure is not reported" 0 "$(( $(reruns) + $(sent 'commentCreate') ))"
reset; { run_obj 1 1 completed failure 2026-01-02T10:00:00Z "KV-5: Thing"; run_obj 2 1 in_progress "" "$T" "KV-6: Newer" 1234567abcdef; } | runs; run
check "newer commit still running: the old run is not started again" 0 "$(reruns)"
reset; { run_obj 1 1 completed failure 2026-01-02T10:00:00Z "KV-5: Thing"; run_obj 2 1 completed cancelled "$T" "KV-6: Newer" 1234567abcdef; } | runs; run
check "a cancelled newer run does not hide the failure" 1 "$(reruns)"

reset; run_obj 1 1 completed failure "$T" "Update README" | runs; run
check "no ticket id in the commit title: left alone" 0 "$(reruns)"
reset; run_obj 1 1 completed failure 2026-01-01T10:00:00Z "KV-5: Thing" | runs; run
check "a run older than the lookback is left alone" 0 "$(reruns)"
reset; run_obj 1 1 completed cancelled "$T" "KV-5: Thing" | runs; run
check "a cancelled run is not a failure" 0 "$(reruns)"

reset; run_obj 1 1 completed failure "$T" "KV-5: Thing" | runs; RERUN_REFUSED=1 run
check "rerun refused: Needs Human with the reason" 1 "$(sent 'starting it again was refused')"
check "rerun refused: the ticket moves" 1 "$(sent '"s": "s-nh"')"

check "the other app (no GitHub Actions deploy) is never looked at" 0 "$(count 'repos/o/other' "$GH_LOG")"
check "no secret in the output" 0 "$(count 'SECRETSECRET\|app-token-secret' "$tmp/out.txt")"
exit $fail
