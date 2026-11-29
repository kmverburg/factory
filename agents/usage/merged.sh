#!/usr/bin/env bash
# When an agent PR was merged, comments on its ticket what the ticket's Claude runs used (runs per agent, tokens, estimated
# cost). Run from the update workflow on a push to the base branch. Each PR is handled once (label `usage-reported`).
# Env: GH_TOKEN (needs actions: read), GITHUB_REPOSITORY, LINEAR_API_KEY (without it nothing happens).
# Optional: USAGE_MERGED_DAYS (how far back merged PRs are looked at, default 3). Never fails the run.
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../lib/linear.sh
source "$here/../lib/linear.sh"
{ [ -n "$LINEAR_API_KEY" ] || { echo "No LINEAR_API_KEY; usage comments skipped."; exit 0; }
  cutoff=$(( $(date +%s) - ${USAGE_MERGED_DAYS:-3} * 86400 ))
  prs=$(gh pr list --state merged --label agent-built --limit 30 --json number,headRefName,mergedAt,labels) || prs='[]'
  todo=$(jq -c --argjson c "$cutoff" '[.[] | select((.mergedAt | fromdateiso8601) >= $c and ((.labels | map(.name)) | index("usage-reported") | not))]' <<<"$prs") || todo='[]'
  [ "$(jq length <<<"$todo")" != 0 ] || { echo "No merged agent PRs to report usage for."; exit 0; }
  gh label create usage-reported --color C5DEF5 --description "The ticket got its Claude usage comment" --force >/dev/null 2>&1 || true
  records=$(bash "$here/collect.sh" "$GITHUB_REPOSITORY" "$((cutoff - 30 * 86400))") || records='[]'
  while IFS= read -r pr; do
    n=$(jq -r .number <<<"$pr")
    id=$(jq -r '.headRefName' <<<"$pr" | grep -oiE '^([a-z]+/)?[a-z0-9]+-[0-9]+' | sed -E 's#^.*/##' | tr '[:lower:]' '[:upper:]') || id=""
    if [ -n "$id" ]; then
      mine=$(jq -c --arg t "$id" '[.[] | select(.ticket == $t)]' <<<"$records")
      if [ "$(jq length <<<"$mine")" != 0 ]; then linear_comment "$id" "$(jq -r -f "$here/ticket.jq" <<<"$mine")"; echo "$id: usage comment posted."
      else echo "$id: no usage records."; fi
    fi
    gh pr edit "$n" --add-label usage-reported >/dev/null 2>&1 || echo "::warning::Could not label PR #$n usage-reported"
  done < <(jq -c '.[]' <<<"$todo")
} || echo "::warning::Reporting usage of merged tickets failed"
exit 0
