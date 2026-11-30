#!/usr/bin/env bash
# Weekly factory report: counts last week's tickets (autonomy, origin, lead time, fix rounds, escalations, failed runs)
# from Linear and posts it as a project update on the Factory project, with a health. Claude only words the suggestions.
# Usage: report.sh [--dry-run]   (or DRY_RUN=1: prints the update, posts nothing)
# Env: LINEAR_API_KEY. Optional: REPORT_PROJECT (default "Factory"), REPORT_NOW (epoch seconds), REPORT_NO_LLM=1,
#      REPORT_ISSUES_FILE (recorded issues JSON instead of Linear, for tests; no key needed), REPORT_USAGE_FILE (recorded
#      usage records JSON instead of the Actions artifacts, for tests). The usage section needs GH_TOKEN (actions: read) and
#      GITHUB_REPOSITORY; without records it is left out.
set -eo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../lib/linear.sh
source "$here/../lib/linear.sh"
# shellcheck source=../usage/lib.sh
source "$here/../usage/lib.sh"
[ "$1" = "--dry-run" ] && DRY_RUN=1
PROJECT=${REPORT_PROJECT:-Factory}
now=${REPORT_NOW:-$(date -u +%s)}
today=$(date -u -d "@$now" +%F)
since=$(date -u -d "@$((now - 14 * 86400))" +%Y-%m-%dT%H:%M:%SZ)

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
# Ticket data is big (every ticket with every comment) and a single argument over ~128 KB is refused by Linux, so it only
# travels through files and stdin, never as a jq --arg/--argjson value.

# $1 = team id, $2 = start (ISO), $3 = output file. Writes every issue of the team updated since then, in the shape compute.jq reads.
fetch_issues() {
  local after="null" i=0 out=$3
  echo '[]' > "$out"
  while [ "$i" -lt 40 ]; do
    jq -n --arg t "$1" --arg s "$2" --argjson a "$after" '{t: $t, s: $s, a: $a}' > "$tmp/vars.json" || return 1
    linear_gql 'query($t: ID!, $s: DateTimeOrDuration!, $a: String) { issues(first: 25, after: $a, filter: { team: { id: { eq: $t } }, updatedAt: { gte: $s } }) { pageInfo { hasNextPage endCursor } nodes { identifier createdAt completedAt labels(first: 50) { nodes { name parent { name } } } history(first: 100) { nodes { createdAt toState { name } } } comments(first: 100) { nodes { createdAt body } } } } }' \
      "$(<"$tmp/vars.json")" > "$tmp/page.json" || return 1
    jq -e '.data.issues.nodes' "$tmp/page.json" >/dev/null 2>&1 || return 1
    jq -c --slurpfile all "$out" '$all[0] + [.data.issues.nodes[] | {identifier, createdAt, completedAt,
      labels: [.labels.nodes[] | {name, group: .parent.name}], history: [.history.nodes[] | {createdAt, to: .toState.name}], comments: .comments.nodes}]' "$tmp/page.json" > "$tmp/merged.json" || return 1
    mv "$tmp/merged.json" "$out"
    [ "$(jq -r '.data.issues.pageInfo.hasNextPage' "$tmp/page.json")" = true ] || return 0
    after=$(jq -c '.data.issues.pageInfo.endCursor' "$tmp/page.json"); i=$((i + 1))
  done
  echo "::warning::More than 1000 tickets in two weeks; the report covers only the first 1000" >&2
}

issues_file=$tmp/issues.json
if [ -n "$REPORT_ISSUES_FILE" ]; then issues_file=$REPORT_ISSUES_FILE; ctx=""
else
  : "${LINEAR_API_KEY:?LINEAR_API_KEY is required}"
  ctx=$(linear_project_context "$PROJECT") || ctx=""
  team_id=$(jq -r '.team.id // empty' <<<"$ctx" 2>/dev/null) || team_id=""
  [ -n "$team_id" ] || { echo "::error::Linear project '$PROJECT' not found" >&2; exit 1; }
  fetch_issues "$team_id" "$since" "$issues_file" || { echo "::error::Could not read the tickets from Linear" >&2; exit 1; }
fi
echo "$(jq length "$issues_file") ticket(s) updated in the last 14 days" >&2

report=$(jq -nc --argjson n "$now" --slurpfile i "$issues_file" '{now: $n, issues: $i[0]}' | jq -c -f "$here/compute.jq")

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

# Claude usage (agents/usage/): from the records stored as artifacts of the factory repo and every app repo. Never fails the report.
echo '[]' > "$tmp/usage.json"
if [ -n "$REPORT_USAGE_FILE" ]; then cp "$REPORT_USAGE_FILE" "$tmp/usage.json"
elif [ -n "$GH_TOKEN" ] && [ -n "$GITHUB_REPOSITORY" ]; then
  owner=${GITHUB_REPOSITORY%%/*}
  for repo in "$GITHUB_REPOSITORY" $(jq -r --arg o "$owner" '.[].repo | "\($o)/\(.)"' "$here/../scout/apps.json" 2>/dev/null); do
    bash "$here/../usage/collect.sh" "$repo" "$((now - 14 * 86400))" > "$tmp/got.json" 2>/dev/null || echo '[]' > "$tmp/got.json"
    jq -c --slurpfile g "$tmp/got.json" '. + $g[0]' "$tmp/usage.json" > "$tmp/usage.new" 2>/dev/null && mv "$tmp/usage.new" "$tmp/usage.json" || true
  done
fi
usage_section=$(jq -nc --argjson n "$now" --slurpfile r "$tmp/usage.json" '{now: $n, records: $r[0]}' | jq -c -f "$here/../usage/report.jq" | jq -r -f "$here/../usage/render.jq") \
  || { echo "::warning::Could not build the usage section" >&2; usage_section=""; }

body=$(jq -nr --argjson r "$report" --arg s "$suggestions" --arg d "$today" '{report: $r, suggestions: $s, date: $d}' | jq -r -f "$here/render.jq")
[ -z "$usage_section" ] || body=$(printf '%s\n\n%s' "$body" "$usage_section")
health=$(jq -r .health <<<"$report")
if [ -n "$DRY_RUN" ]; then
  echo "--- would post as a project update on $PROJECT (health: $health)"; echo "$body"; exit 0
fi
project_id=$(jq -r .id <<<"$ctx")
url=$(linear_project_update_create "$project_id" "$body" "$health") || url=""
if [ -n "$url" ]; then echo "Posted the weekly factory report: $url"
else echo "::error::Could not post the weekly factory report" >&2; exit 1; fi
