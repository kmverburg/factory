# shellcheck shell=bash
# Re-routing a ticket that sits in the wrong project (KV-122). Sourced after lib/linear.sh.
# When the builder finds that the change belongs in another app repo, it writes the repo name to .factory/MOVE_TO.md.
# linear_reroute moves the ticket to that repo's project (PROJECT_REPOS), comments and sets Agent Ready, so the relay starts
# the build in the right repo. Once per ticket: the "🔁 Moved to" comment is the record. Nobody needed Koen, so no Human involved label.
REROUTE_COMMENT_PREFIX="🔁 Moved to "

# $1 = ticket, $2 = repo name. Prints one word and a detail:
#   "moved <project>"  the ticket is in the other project and Agent Ready again
#   "again"            it was moved before; the caller sends it to Needs Human
#   "same"             the repo is the one this ticket's project already builds in
#   "unknown"          the repo has no project in PROJECT_REPOS (or the project wasn't found)
#   "failed"           Linear refused the move
linear_reroute() {
  local issue=$1 repo=$2 project data ctx bodies
  project=$(factory_project_for_repo "$repo")
  [ -n "$project" ] || { echo "unknown"; return 0; }
  ctx=$(linear_project_context "$project" 2>/dev/null) || ctx=""
  [ -n "$ctx" ] || { echo "unknown"; return 0; }
  data=$(linear_issue "$issue" 2>/dev/null) || { echo "failed"; return 0; }
  if [ "$(jq -r '.data.issue.project.id // ""' <<<"$data")" = "$(jq -r '.id' <<<"$ctx")" ]; then echo "same"; return 0; fi
  bodies=$(linear_issue_comment_bodies "$issue" 2>/dev/null) || bodies='[]'
  if jq -e --arg p "$REROUTE_COMMENT_PREFIX" 'any(.[]?; startswith($p))' <<<"${bodies:-[]}" >/dev/null 2>&1; then echo "again"; return 0; fi
  linear_gql 'mutation($id: String!, $p: String!) { issueUpdate(id: $id, input: { projectId: $p }) { success } }' \
    "$(jq -n --arg id "$(jq -r '.data.issue.id' <<<"$data")" --arg p "$(jq -r '.id' <<<"$ctx")" '{id: $id, p: $p}')" >/dev/null \
    || { echo "failed"; return 0; }
  linear_comment "$issue" "${REROUTE_COMMENT_PREFIX}$project: the change belongs in $repo. The builder starts again there."
  linear_set_state "$issue" "Agent Ready"
  echo "moved $project"
}
