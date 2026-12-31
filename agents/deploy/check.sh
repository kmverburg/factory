#!/usr/bin/env bash
# Deploy check (docs/deploy-watch.md, "A merge that doesn't go live"): an app that deploys through GitHub Actions (an
# entry with "cloudflare": {"required_check": …} in scout/apps.json) can merge a change whose deploy then fails
# (a flaky test). This looks at the newest deploy run on the default branch:
#   - still running, cancelled (a newer one replaced it) or successful on the first try: nothing to do;
#   - failed on the first try: the failed jobs are started again once (nothing is said);
#   - succeeded on a later try: one comment on the ticket that the change is live;
#   - failed again: the ticket goes to Needs Human (even when it is Done) with which step failed and a link to the run.
# Only the newest run counts: a newer commit that was deployed meanwhile means nothing is started or reported for an
# older one (starting an old run again could put old code over new). Every report carries a marker comment with the
# commit, so nothing is started or reported twice. Only commits whose title starts with a ticket id are looked at.
# Usage: check.sh [--dry-run]   (or DRY_RUN=1): only prints what it would do.
# Env: GH_TOKEN (factory app token; starting a run again needs Actions: write on the app repos), GITHUB_OWNER, LINEAR_API_KEY.
# Optional: DEPLOY_APPS (apps file), DEPLOY_NOW (epoch seconds), DEPLOY_LOOKBACK_HOURS (default 12) for tests.
set -eo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../.." && pwd)
# shellcheck source=../lib/linear.sh
source "$root/agents/lib/linear.sh"
[ "$1" = "--dry-run" ] && DRY_RUN=1
apps_file=${DEPLOY_APPS:-$root/agents/scout/apps.json}
now=${DEPLOY_NOW:-$(date +%s)}
lookback=${DEPLOY_LOOKBACK_HOURS:-12}
FAILED=0
: "${GITHUB_OWNER:?GITHUB_OWNER is required}"
act() { [ -z "$DRY_RUN" ]; }

# $1 = repo, $2 = run id. Prints what failed: "job `x` at step `y`", or "the run failed" when GitHub doesn't say.
failed_step() {
  local out
  out=$(gh api "repos/$1/actions/runs/$2/jobs?per_page=100" --jq '[.jobs[] | select(.conclusion == "failure" or .conclusion == "timed_out")][0] // empty
    | "job `\(.name)`" + (([.steps[]? | select(.conclusion == "failure" or .conclusion == "timed_out")][0].name // "") | if . == "" then "" else " at step `\(.)`" end)' 2>/dev/null) || out=""
  echo "${out:-the run failed (GitHub did not say which job)}"
}

check_app() {
  local app=$1 project repo branch workflow runs run id attempt status conclusion sha short subject ticket url comments why since
  project=$(jq -r .project <<<"$app"); repo=$(jq -r .repo <<<"$app")
  case "$repo" in */*) ;; *) repo="$GITHUB_OWNER/$repo" ;; esac
  workflow=$(jq -r '.cloudflare.deploy_workflow // "deploy.yml"' <<<"$app")
  echo "== $project ($repo)"
  branch=$(gh api "repos/$repo" --jq .default_branch) || { echo "::warning::Could not read $repo"; FAILED=1; return 0; }
  since=$(date -u -d "@$((now - lookback * 3600))" +%Y-%m-%dT%H:%M:%SZ)
  runs=$(gh api "repos/$repo/actions/workflows/$workflow/runs?branch=$branch&event=push&per_page=20" \
    --jq '[.workflow_runs[] | select(.conclusion != "cancelled" and .conclusion != "skipped") | {id, attempt: .run_attempt, status, conclusion, sha: .head_sha, url: .html_url, created: .created_at,
      subject: ((.head_commit.message // .display_title) | split("\n")[0])}] | sort_by(.created) | reverse') \
    || { echo "::warning::Could not read the deploy runs of $repo"; FAILED=1; return 0; }
  run=$(jq -c --arg s "$since" '.[0] // empty | select(.created >= $s)' <<<"$runs")
  [ -n "$run" ] || { echo "No deploy run in the last $lookback hours."; return 0; }
  id=$(jq -r .id <<<"$run"); attempt=$(jq -r .attempt <<<"$run"); status=$(jq -r .status <<<"$run"); conclusion=$(jq -r '.conclusion // ""' <<<"$run")
  sha=$(jq -r .sha <<<"$run"); short=${sha:0:7}; subject=$(jq -r .subject <<<"$run"); url=$(jq -r .url <<<"$run")
  ticket=$(grep -oE '^[A-Za-z][A-Za-z0-9]*-[0-9]+' <<<"$subject" | tr '[:lower:]' '[:upper:]' || true)
  echo "-- $short \"$subject\": run $id, attempt $attempt, $status ${conclusion:-}"
  [ -n "$ticket" ] || { echo "No ticket id in the commit title: not looked at."; return 0; }
  [ "$status" = completed ] || { echo "Still running."; return 0; }
  if [ "$conclusion" = success ] && [ "$attempt" -le 1 ]; then echo "Deployed on the first try."; return 0; fi
  if [ "$conclusion" != success ] && [ "$conclusion" != failure ] && [ "$conclusion" != timed_out ]; then echo "Ended as $conclusion: not judged."; return 0; fi

  # Already reported? (Linear unreachable: skip, so nothing is started or reported twice.)
  comments=$(linear_issue_comment_bodies "$ticket" 2>/dev/null) || comments=""
  if [ -z "$comments" ] || [ "$comments" = null ]; then echo "::warning::Could not read $ticket in Linear; skipping $short"; FAILED=1; return 0; fi
  if jq -e --arg m "Deploy check (\`$short\`)" 'any(.[]; contains($m))' <<<"$comments" >/dev/null; then echo "Already reported."; return 0; fi

  if [ "$conclusion" = success ]; then
    echo "Live after a second try. $(act || echo '[dry run] ')Comment."
    act && linear_comment "$ticket" "✅ Deploy check (\`$short\`): the first deploy of this change failed, the second try succeeded. The change is live. [Run]($url)"
    return 0
  fi
  why=$(failed_step "$repo" "$id")
  if [ "$attempt" -le 1 ]; then
    echo "Failed ($why). $(act || echo '[dry run] ')Starting the failed jobs again."
    act || return 0
    if gh api -X POST "repos/$repo/actions/runs/$id/rerun-failed-jobs" >/dev/null 2>&1; then return 0; fi
    echo "::warning::Could not start the failed jobs of run $id again"
    LINEAR_ALLOW_REOPEN=1 handoff "$ticket" "⚠️ Deploy check (\`$short\`): this change is merged but not live. The deploy failed ($why) and starting it again was refused (the factory app may lack the Actions: write permission on $repo). [Run]($url)"
    return 0
  fi
  echo "Failed again ($why). $(act || echo '[dry run] ')Needs Human."
  act || return 0
  LINEAR_ALLOW_REOPEN=1 handoff "$ticket" "⚠️ Deploy check (\`$short\`): this change is merged but not live. The deploy failed twice on \`$branch\`: $why. The factory won't try a third time; the app is still on an older version. [Run]($url)"
}

# $1 = ticket, $2 = comment. Comments (the comment carries the marker) and moves the ticket to Needs Human, also from Done.
handoff() {
  linear_comment "$1" "$2"
  linear_set_state "$1" "Needs Human"
}

while IFS= read -r app; do
  check_app "$app" || { echo "::warning::Checking $(jq -r .project <<<"$app") failed"; FAILED=1; }
done < <(jq -c '.[] | select(.cloudflare.required_check and .watch != false)' "$apps_file")
[ "$FAILED" = 0 ] || { echo "::error::The deploy check could not finish for every app (see warnings above)"; exit 1; }
