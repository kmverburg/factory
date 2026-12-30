#!/usr/bin/env bash
# Weekly factory report: a short note (finished tickets, autonomous share, failed runs, health, suggestions and a link to Foreman)
# counted from the ticket records (agents/insights/record.jq) and posted as a project update on the Factory project.
# Claude only words the suggestions.
# Usage: report.sh [--dry-run]   (or DRY_RUN=1: prints the update, posts nothing)
# Env: LINEAR_API_KEY. Optional: REPORT_PROJECT (default "Factory"), REPORT_NOW (epoch seconds), REPORT_NO_LLM=1,
#      REPORT_ISSUES_FILE (recorded issues JSON instead of Linear, for tests; no key needed), FOREMAN_URL (for the link to
#      Foreman's Performance screen; left out when unset). GH_TOKEN + FACTORY_REPO (or GITHUB_REPOSITORY): the notices section
#      (workflow warnings of the last 7 days in every repo in PROJECT_REPOS, grouped by cause; left out without a token).
#      Optional: WRANGLER_CONFIG, APPS_FILE, REPORT_PREV_UPDATE_FILE (the previous update's body, for tests).
set -eo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../lib/linear.sh
source "$here/../lib/linear.sh"
# shellcheck source=../usage/lib.sh
source "$here/../usage/lib.sh"
# shellcheck source=../lib/issue-writer.sh
source "$here/../lib/issue-writer.sh"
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

# Notices (KV-174): the daily health check only files tickets for what is broken. The workflow warnings of the last 7 days of every
# repo are listed here, grouped by cause across repos. A deprecation that was in two reports in a row gets one ticket per repo.
# The warning texts are untrusted log text (masked by mask_warning) and only shown in code spans. Never fails the report.
notices_md=""; notices_marker=""; notices_json='{"repeated": [], "texts": {}}'
if [ -n "$GH_TOKEN" ] && [ -n "${FACTORY_REPO:-$GITHUB_REPOSITORY}" ] && command -v gh >/dev/null; then
  FACTORY_REPO=${FACTORY_REPO:-$GITHUB_REPOSITORY}
  ROOT=$(cd "$here/../.." && pwd); export TMP=$tmp; RESULTS=$tmp/notice-results.jsonl; NOTICES_FILE=$tmp/notices.jsonl
  WRANGLER_CONFIG=${WRANGLER_CONFIG:-$ROOT/relay/wrangler.jsonc}; APPS_FILE=${APPS_FILE:-$ROOT/agents/scout/apps.json}
  : > "$RESULTS"; : > "$NOTICES_FILE"; export HEALTH_WARN_WINDOW=604800 NOTICES_FILE
  # shellcheck source=../health/checks.sh
  source "$here/../health/checks.sh"
  n_repos=0
  while IFS=$'\t' read -r repo _ _; do
    [ -n "$repo" ] || continue
    check_workflow_warnings "$repo" 2>/dev/null || true; n_repos=$((n_repos + 1))
  done < <(list_repos 2>/dev/null)
  if [ "$n_repos" -gt 0 ] && [ "$(jq -s 'map(select(.id | startswith("warnings-"))) | length' "$RESULTS")" -gt 0 ]; then
    prev=""
    if [ -n "$REPORT_PREV_UPDATE_FILE" ]; then prev=$(<"$REPORT_PREV_UPDATE_FILE")
    elif [ -n "$ctx" ]; then prev=$(linear_last_project_update "$(jq -r '.id // empty' <<<"$ctx")" 2>/dev/null) || prev=""; fi
    notices_json=$(jq -s -c --arg prev "$prev" -f "$here/notices.jq" "$NOTICES_FILE")  # small: $prev is one project update
    notices_md=$(jq -r .markdown <<<"$notices_json"); notices_marker=$(jq -r .marker <<<"$notices_json")
  fi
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

body=$(jq -nr --argjson r "$report" --arg s "$suggestions" --arg d "$today" --arg l "${FOREMAN_URL%/}" --arg f "$sched_failed" --arg n "$notices_md" --arg k "$notices_marker" '{report: $r, suggestions: $s, date: $d, link: $l, scheduled_failed: $f, notices: $n, marker: $k}' | jq -r -f "$here/render.jq")  # small: the report has a few numbers
health=$(jq -r .health <<<"$report")
if [ -n "$DRY_RUN" ]; then
  echo "--- would post as a project update on $PROJECT (health: $health)"; echo "$body"; exit 0
fi
project_id=$(jq -r .id <<<"$ctx")

# One ticket per repo for a deprecation that was in two reports in a row, found again by its marker (never a second one).
file_deprecation_tickets() {
  local repo team_id tickets spec texts label_id out
  [ "$(jq -r '.repeated | length' <<<"$notices_json")" -gt 0 ] || return 0
  team_id=$(jq -r '.team.id // empty' <<<"$ctx"); [ -n "$team_id" ] || return 0
  tickets=$(linear_health_issues "$team_id") || { echo "::warning::Could not read the health tickets; no deprecation tickets filed" >&2; return 0; }
  label_id=$(linear_ensure_label "$team_id" "factory:health" "$(jq -c '.team.labels.nodes // []' <<<"$ctx")")
  if [ -n "$label_id" ] && [ -z "$(jq -r '[.team.labels.nodes[] | select(.name == "factory:health")][0].id // empty' <<<"$ctx")" ]; then
    ctx=$(jq -c --arg id "$label_id" '.team.labels.nodes += [{id: $id, name: "factory:health", parent: null}]' <<<"$ctx")
  fi
  while IFS= read -r repo; do
    if jq -e --arg m "Health check: \`deprecation-$repo\`" 'any(.[]; .description | contains($m))' <<<"$tickets" >/dev/null; then echo "$repo: a deprecation ticket exists already"; continue; fi
    texts=$(jq -r --arg r "$repo" '.texts[$r][]? | "- `\(.text)` (\(.workflow)): \(.url)"' <<<"$notices_json")
    spec=$(jq -nc --arg r "$repo" --arg t "$texts" -f "$here/deprecation-ticket.jq")  # small: at most 3 warning lines
    out=$(issue_write "$spec" "$ctx" 2>/dev/null | sed -n 's/^created //p') || out=""
    if [ -n "$out" ]; then echo "created $out for the deprecation in $repo"; else echo "::error::Could not create the deprecation ticket for $repo" >&2; ticket_failed=1; fi
  done < <(jq -r '.repeated[]' <<<"$notices_json")
}
ticket_failed=""
file_deprecation_tickets
url=$(linear_project_update_create "$project_id" "$body" "$health") || url=""
if [ -n "$url" ]; then echo "Posted the weekly factory report: $url"
else echo "::error::Could not post the weekly factory report" >&2; exit 1; fi
[ -z "$ticket_failed" ] || exit 1
