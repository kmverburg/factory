#!/usr/bin/env bash
# Weekly factory report: a short note (finished tickets, autonomous share, failed runs, health, suggestions and a link to Foreman)
# counted from the ticket records (agents/insights/record.jq) and posted as a project update on the Factory project.
# Claude only words the suggestions.
# Usage: report.sh [--dry-run]   (or DRY_RUN=1: prints the update, posts nothing)
# Env: LINEAR_API_KEY. Optional: REPORT_PROJECT (default "Factory"), REPORT_NOW (epoch seconds), REPORT_NO_LLM=1,
#      REPORT_ISSUES_FILE (recorded issues JSON instead of Linear, for tests; no key needed), FOREMAN_URL (for the link to
#      Foreman's Performance screen; left out when unset).
set -eo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../lib/linear.sh
source "$here/../lib/linear.sh"
# shellcheck source=../usage/lib.sh
source "$here/../usage/lib.sh"
# shellcheck source=../insights/lib.sh
source "$here/../insights/lib.sh"
[ "$1" = "--dry-run" ] && DRY_RUN=1
PROJECT=${REPORT_PROJECT:-Factory}
now=${REPORT_NOW:-$(date -u +%s)}
today=$(date -u -d "@$now" +%F)
since=$(date -u -d "@$((now - 14 * 86400))" +%Y-%m-%dT%H:%M:%SZ)

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
# Ticket data is big (every ticket with every comment) and a single argument over ~128 KB is refused by Linux, so it only
# travels through files and stdin, never as a jq --arg/--argjson value.

issues_file=$tmp/issues.json
if [ -n "$REPORT_ISSUES_FILE" ]; then issues_file=$REPORT_ISSUES_FILE; ctx=""
else
  : "${LINEAR_API_KEY:?LINEAR_API_KEY is required}"
  ctx=$(linear_project_context "$PROJECT") || ctx=""
  team_id=$(jq -r '.team.id // empty' <<<"$ctx" 2>/dev/null) || team_id=""
  [ -n "$team_id" ] || { echo "::error::Linear project '$PROJECT' not found" >&2; exit 1; }
  insights_fetch_issues "$team_id" "$since" "$issues_file" 40 || { echo "::error::Could not read the tickets from Linear" >&2; exit 1; }
fi
echo "$(jq length "$issues_file") ticket(s) updated in the last 14 days" >&2

report=$(jq -nc --argjson n "$now" --slurpfile i "$issues_file" '{now: $n, issues: $i[0]}' | jq -c -L "$here/../insights" -f "$here/compute.jq")

# Scheduled factory runs that failed in the week (the health check can't report its own failure, docs/health-check.md).
# Counted from GitHub when a token and repo are known; left out of the note otherwise. Never fails the report.
sched_failed=""
if [ -n "$GH_TOKEN" ] && [ -n "${FACTORY_REPO:-$GITHUB_REPOSITORY}" ] && command -v gh >/dev/null; then
  sched_failed=$(gh api "repos/${FACTORY_REPO:-$GITHUB_REPOSITORY}/actions/runs?event=schedule&status=failure&created=>=$(date -u -d "@$((now - 7 * 86400))" +%F)&per_page=1" --jq .total_count 2>/dev/null) || sched_failed=""
  case "$sched_failed" in ''|*[!0-9]*) sched_failed="" ;; esac
fi

suggestions=""
if [ -z "$REPORT_NO_LLM" ] && command -v claude >/dev/null; then
  p=$(<"$here/prompt.md"); numbers=$(jq -c '{autonomous_pct: .this.autonomous_pct, previous_autonomous_pct: .prev.autonomous_pct, finished: .this.finished,
    escalations: .this.escalations, escalation_reasons: .this.escalation_reasons, round_limit_hit: .this.round_limit_hit,
    failed_runs: .this.failed_runs, failure_causes: .this.failure_causes}' <<<"$report")
  p=${p//\{\{NUMBERS\}\}/$numbers}
  out=$(usage_run report env -u LINEAR_API_KEY claude -p --max-turns 3 --allowedTools "" <<<"$p" 2>/dev/null) || out=""
  grep -q '^### Suggestions' <<<"$out" && suggestions=$out
  [ -n "$suggestions" ] || echo "::warning::Claude gave no usable suggestions; using the plain ones" >&2
fi
if [ -z "$suggestions" ]; then
  suggestions=$(jq -r '.this as $t | "### Suggestions\n" + (if $t.escalations == 0 then "- No escalations this week, so there is nothing to base a suggestion on."
    else ($t.escalation_reasons[0:3] | map("- \(.count) of \($t.escalations) escalations: \(.reason). Check whether this can be handled without a human.") | join("\n")) end)' <<<"$report")
fi

body=$(jq -nr --argjson r "$report" --arg s "$suggestions" --arg d "$today" --arg l "${FOREMAN_URL%/}" --arg f "$sched_failed" '{report: $r, suggestions: $s, date: $d, link: $l, scheduled_failed: $f}' | jq -r -f "$here/render.jq")  # small: the report has a few numbers
health=$(jq -r .health <<<"$report")
if [ -n "$DRY_RUN" ]; then
  echo "--- would post as a project update on $PROJECT (health: $health)"; echo "$body"; exit 0
fi
project_id=$(jq -r .id <<<"$ctx")
url=$(linear_project_update_create "$project_id" "$body" "$health") || url=""
if [ -n "$url" ]; then echo "Posted the weekly factory report: $url"
else echo "::error::Could not post the weekly factory report" >&2; exit 1; fi
