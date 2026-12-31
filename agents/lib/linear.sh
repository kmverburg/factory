# shellcheck shell=bash
# Linear helpers, sourced by the agent scripts.
# Every function warns instead of failing, so Linear problems never break a build.
linear_gql() {
  [ -n "$LINEAR_API_KEY" ] || return 1
  curl -sS --fail-with-body https://api.linear.app/graphql \
    -H "Content-Type: application/json" -H "Authorization: $LINEAR_API_KEY" \
    -d "$(jq -n --arg q "$1" --argjson v "$2" '{query: $q, variables: $v}')"
}
# $1 = issue identifier (KOE-6) or id. Prints the issue as JSON.
linear_issue() {
  linear_gql 'query($id: String!) { issue(id: $id) { id identifier title description url state { name type } project { id } labels(first: 250) { nodes { id name parent { name } } } team { id states { nodes { id name type } } labels(first: 250) { nodes { id name parent { name } } } } } }' \
    "$(jq -n --arg id "$1" '{id: $id}')"
}
# $1 = issue, $2 = state name (case-insensitive). Done, Canceled and Blocked issues are never moved
# (LINEAR_ALLOW_REOPEN=1 lets a Done ticket move again: the deploy check, when a merged change turns out not to be live).
linear_set_state() {
  local data uuid state_id
  data=$(linear_issue "$1") || { echo "::warning::Linear lookup failed"; return 0; }
  uuid=$(jq -r '.data.issue.id // empty' <<<"$data")
  # Never reopen a finished issue: a run that ends after the PR was merged must not undo "Done".
  case "$(jq -r '.data.issue.state.type // empty' <<<"$data")" in
    completed) if [ -z "$LINEAR_ALLOW_REOPEN" ]; then echo "::notice::Linear issue $1 is already $(jq -r '.data.issue.state.name' <<<"$data"); not moving it to '$2'"; return 0; fi ;;
    canceled) echo "::notice::Linear issue $1 is already $(jq -r '.data.issue.state.name' <<<"$data"); not moving it to '$2'"; return 0 ;;
  esac
  # Blocked tickets wait on other tickets (or on Koen's manual work); only the relay's unblock step moves them on.
  if [ "$(jq -r '.data.issue.state.name // "" | ascii_downcase' <<<"$data")" = "blocked" ] && [ "$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')" != "blocked" ]; then
    echo "::notice::Linear issue $1 is Blocked; not moving it to '$2'"; return 0
  fi
  state_id=$(jq -r --arg n "$2" '.data.issue.team.states.nodes[] | select((.name | ascii_downcase) == ($n | ascii_downcase)) | .id' <<<"$data" | head -n1)
  if [ -z "$uuid" ] || [ -z "$state_id" ]; then echo "::warning::Linear issue $1 or state '$2' not found"; return 0; fi
  linear_gql 'mutation($id: String!, $s: String!) { issueUpdate(id: $id, input: { stateId: $s }) { success } }' \
    "$(jq -n --arg id "$uuid" --arg s "$state_id" '{id: $id, s: $s}')" >/dev/null \
    || echo "::warning::Linear state update failed"
}
# Every comment the factory writes starts with one of these; the relay never reads such a comment as Koen's command.
# Keep in sync with FACTORY_MARKERS in relay/src/index.ts.
FACTORY_COMMENT_MARKERS=("🏭" "🔧" "✅" "🙋" "💥" "🤔" "⏳" "🔁" "ℹ️" "⚠️")
# $1 = comment body. Prints it, with "🏭 " in front when it doesn't start with a marker.
linear_mark() {
  local m
  for m in "${FACTORY_COMMENT_MARKERS[@]}"; do
    case "$1" in "$m"*) printf '%s' "$1"; return 0 ;; esac
  done
  printf '🏭 %s' "$1"
}
# $1 = issue, $2 = markdown body
linear_comment() {
  local uuid
  uuid=$(linear_issue "$1" | jq -r '.data.issue.id // empty') || true
  [ -n "$uuid" ] || { echo "::warning::Linear issue $1 not found"; return 0; }
  linear_gql 'mutation($i: String!, $b: String!) { commentCreate(input: { issueId: $i, body: $b }) { success } }' \
    "$(jq -n --arg i "$uuid" --arg b "$(linear_mark "$2")" '{i: $i, b: $b}')" >/dev/null \
    || echo "::warning::Linear comment failed"
}
# $1 = labels JSON [{id, name, parent: {name}}], $2 = group, $3 = label. Prints the id of that label inside that group, or nothing.
linear_group_label_id() {
  jq -r --arg g "$2" --arg l "$3" '[.[] | select(((.parent.name // "") | ascii_downcase) == ($g | ascii_downcase) and (.name | ascii_downcase) == ($l | ascii_downcase))][0].id // empty' <<<"$1"
}
# $1 = issue, $2 = label group (Delivery), $3 = label (Autonomous). Makes it the only label of that group on the issue and keeps all other labels.
# "Human involved" in group Delivery is never replaced by "Autonomous". Warns instead of failing.
linear_set_group_label() {
  local data uuid target others other
  data=$(linear_issue "$1") || { echo "::warning::Linear lookup failed"; return 0; }
  uuid=$(jq -r '.data.issue.id // empty' <<<"$data")
  target=$(linear_group_label_id "$(jq -c '.data.issue.team.labels.nodes // []' <<<"$data")" "$2" "$3")
  if [ -z "$uuid" ] || [ -z "$target" ]; then echo "::warning::Linear issue $1 or label '$2 › $3' not found"; return 0; fi
  # Labels of the same group already on the issue (other than the target).
  others=$(jq -r --arg g "$2" --arg t "$target" '.data.issue.labels.nodes[] | select(((.parent.name // "") | ascii_downcase) == ($g | ascii_downcase) and .id != $t) | "\(.id)\t\(.name)"' <<<"$data")
  if [ "$(tr '[:upper:]' '[:lower:]' <<<"$3")" = "autonomous" ] && grep -qiP '\tHuman involved$' <<<"$others"; then
    echo "::notice::Linear issue $1 already has Human involved; not setting Autonomous"; return 0
  fi
  while IFS=$'\t' read -r other _; do
    [ -n "$other" ] || continue
    linear_gql 'mutation($id: String!, $l: String!) { issueRemoveLabel(id: $id, labelId: $l) { success } }' \
      "$(jq -n --arg id "$uuid" --arg l "$other" '{id: $id, l: $l}')" >/dev/null \
      || echo "::warning::Linear label removal failed"
  done <<<"$others"
  if jq -e --arg t "$target" '.data.issue.labels.nodes | any(.id == $t)' <<<"$data" >/dev/null; then return 0; fi
  linear_gql 'mutation($id: String!, $l: String!) { issueAddLabel(id: $id, labelId: $l) { success } }' \
    "$(jq -n --arg id "$uuid" --arg l "$target" '{id: $id, l: $l}')" >/dev/null \
    || echo "::warning::Linear label update failed"
}
FOLLOW_UP_LABEL="factory:follow-up"
# $1 = team id. Prints titles of open follow-up issues, one per line.
linear_open_follow_ups() {
  linear_gql 'query($t: ID!, $l: String!) { issues(first: 100, filter: { team: { id: { eq: $t } }, labels: { some: { name: { eq: $l } } }, state: { type: { nin: ["completed", "canceled"] } } }) { nodes { identifier title } } }' \
    "$(jq -n --arg t "$1" --arg l "$FOLLOW_UP_LABEL" '{t: $t, l: $l}')" \
    | jq -r '.data.issues.nodes[] | "\(.identifier): \(.title)"'
}
# $1 = project name (case-insensitive). Prints {id, name, team: {id, states, labels}} for its first team, or nothing.
linear_project_context() {
  linear_gql 'query($n: String!) { projects(first: 1, filter: { name: { eqIgnoreCase: $n } }) { nodes { id name teams(first: 1) { nodes { id states { nodes { id name type } } labels(first: 250) { nodes { id name parent { name } } } } } } } }' \
    "$(jq -n --arg n "$1" '{n: $n}')" \
    | jq -c '.data.projects.nodes[0] // empty | {id, name, team: .teams.nodes[0]}'
}
# $1 = team id, $2 = project id, $3 = label name. Prints open issues with that label as a JSON array [{id, identifier, description}].
linear_open_issues_with_label() {
  linear_gql 'query($t: ID!, $p: ID!, $l: String!) { issues(first: 250, filter: { team: { id: { eq: $t } }, project: { id: { eq: $p } }, labels: { some: { name: { eq: $l } } }, state: { type: { nin: ["completed", "canceled"] } } }) { nodes { id identifier description } } }' \
    "$(jq -n --arg t "$1" --arg p "$2" --arg l "$3" '{t: $t, p: $p, l: $l}')" \
    | jq -c '.data.issues.nodes'
}
# $1 = team id, $2 = project id. Prints all open issues of the project as a JSON array [{id, identifier, description, labels: [name]}], with or without labels.
linear_open_issues_in_project() {
  linear_gql 'query($t: ID!, $p: ID!) { issues(first: 250, filter: { team: { id: { eq: $t } }, project: { id: { eq: $p } }, state: { type: { nin: ["completed", "canceled"] } } }) { nodes { id identifier description labels(first: 50) { nodes { name } } } } }' \
    "$(jq -n --arg t "$1" --arg p "$2" '{t: $t, p: $p}')" \
    | jq -c '.data.issues.nodes | map(.labels = [.labels.nodes[]?.name])'
}
# $1 = team id. Prints the health-check tickets (description holds "Health check:") of the whole team, whatever their project:
# every open one, and those closed (Done) in the last 14 days, as a JSON array
# [{id, identifier, description, completedAt, state: {name, type}, project: {name}, labels: [name], attachments: [url]}].
linear_health_issues() {
  linear_gql 'query($t: ID!) { issues(first: 250, filter: { team: { id: { eq: $t } }, description: { contains: "Health check:" }, or: [{ state: { type: { nin: ["completed", "canceled"] } } }, { completedAt: { gt: "-P14D" } }] }) { nodes { id identifier description completedAt state { name type } project { name } labels(first: 50) { nodes { name } } attachments(first: 20) { nodes { url } } } } }' \
    "$(jq -n --arg t "$1" '{t: $t}')" \
    | jq -c '.data.issues.nodes | map(.labels = [.labels.nodes[]?.name] | .attachments = [.attachments.nodes[]?.url])'
}
# $1 = team id, $2 = label name, $3 = the team's labels as JSON [{id, name}]. Prints the label id, creating the label if needed.
linear_ensure_label() {
  local id
  id=$(jq -r --arg l "$2" '[.[] | select(.name == $l)][0].id // empty' <<<"$3")
  if [ -z "$id" ]; then
    id=$(linear_gql 'mutation($n: String!, $t: String!) { issueLabelCreate(input: { name: $n, teamId: $t, color: "#F2994A" }) { issueLabel { id } } }' \
      "$(jq -n --arg n "$2" --arg t "$1" '{n: $n, t: $t}')" | jq -r '.data.issueLabelCreate.issueLabel.id // empty') || true
  fi
  if [ -z "$id" ]; then
    # Creating failed, often because the label exists after all (the caller's list was stale): look it up instead of leaving it off.
    id=$(linear_gql 'query($t: String!, $n: String!) { team(id: $t) { labels(first: 50, filter: { name: { eq: $n } }) { nodes { id } } } }' \
      "$(jq -n --arg n "$2" --arg t "$1" '{n: $n, t: $t}')" | jq -r '.data.team.labels.nodes[0].id // empty') || true
  fi
  echo "$id"
}
# $1 = issue input JSON (IssueCreateInput). Prints "IDENTIFIER url" or nothing. Never moves an issue to Agent Ready: callers choose the state.
linear_create_issue() {
  linear_gql 'mutation($input: IssueCreateInput!) { issueCreate(input: $input) { issue { identifier url } } }' \
    "$(jq -n --argjson i "$1" '{input: $i}')" | jq -r '.data.issueCreate.issue // empty | "\(.identifier) \(.url)"'
}
# $1 = issue uuid, $2 = markdown body
linear_comment_on_id() {
  linear_gql 'mutation($i: String!, $b: String!) { commentCreate(input: { issueId: $i, body: $b }) { success } }' \
    "$(jq -n --arg i "$1" --arg b "$(linear_mark "$2")" '{i: $i, b: $b}')" >/dev/null \
    || echo "::warning::Linear comment failed"
}
# $1 = project id. Prints the project's latest updates as a JSON array [{createdAt, body}] (newest first).
linear_project_updates() {
  linear_gql 'query($p: String!) { project(id: $p) { projectUpdates(first: 10) { nodes { createdAt body } } } }' \
    "$(jq -n --arg p "$1" '{p: $p}')" | jq -c '.data.project.projectUpdates.nodes // empty'
}
# $1 = project id, $2 = markdown body, $3 = health (onTrack, atRisk or offTrack). Prints the update url, or nothing.
linear_project_update_create() {
  linear_gql 'mutation($p: String!, $b: String!, $h: ProjectUpdateHealthType) { projectUpdateCreate(input: { projectId: $p, body: $b, health: $h }) { projectUpdate { url } } }' \
    "$(jq -n --arg p "$1" --arg b "$2" --arg h "$3" '{p: $p, b: $b, h: $h}')" \
    | jq -r '.data.projectUpdateCreate.projectUpdate.url // empty'
}
# $1 = project id. Prints the body of the project's latest update, or nothing.
linear_last_project_update() {
  linear_gql 'query($p: String!) { project(id: $p) { projectUpdates(first: 1) { nodes { body } } } }' \
    "$(jq -n --arg p "$1" '{p: $p}')" \
    | jq -r '.data.project.projectUpdates.nodes[0].body // empty'
}
# $1 = PNG file. Uploads it to Linear and prints the asset URL (usable as a markdown image), or nothing.
# Warns instead of failing.
linear_upload_image() {
  local size resp url asset args=() k v
  size=$(wc -c < "$1" | tr -d ' ')
  resp=$(linear_gql 'mutation($t: String!, $f: String!, $s: Int!) { fileUpload(contentType: $t, filename: $f, size: $s) { uploadFile { uploadUrl assetUrl headers { key value } } } }' \
    "$(jq -n --arg f "$(basename "$1")" --argjson s "$size" '{t: "image/png", f: $f, s: $s}')") || { echo "::warning::Linear upload request failed" >&2; return 0; }
  url=$(jq -r '.data.fileUpload.uploadFile.uploadUrl // empty' <<<"$resp")
  asset=$(jq -r '.data.fileUpload.uploadFile.assetUrl // empty' <<<"$resp")
  [ -n "$url" ] && [ -n "$asset" ] || { echo "::warning::Linear gave no upload URL" >&2; return 0; }
  args=(-H "Content-Type: image/png" -H "Cache-Control: public, max-age=31536000")
  while IFS=$'\t' read -r k v; do [ -n "$k" ] && args+=(-H "$k: $v"); done < <(jq -r '.data.fileUpload.uploadFile.headers[]? | "\(.key)\t\(.value)"' <<<"$resp")
  if curl -sS --fail -X PUT "${args[@]}" --data-binary @"$1" "$url" >/dev/null; then echo "$asset"
  else echo "::warning::Uploading $1 to Linear failed" >&2; fi
}
# $1 = issue uuid, $2 = new description (markdown). Warns instead of failing.
linear_set_description() {
  linear_gql 'mutation($id: String!, $d: String!) { issueUpdate(id: $id, input: { description: $d }) { success } }' \
    "$(jq -n --arg id "$1" --arg d "$2" '{id: $id, d: $d}')" >/dev/null \
    || echo "::warning::Linear description update failed"
}
# $1 = issue identifier or id. Prints the issue's comment bodies as a JSON array of strings (the first 100), or nothing.
linear_issue_comment_bodies() {
  linear_gql 'query($id: String!) { issue(id: $id) { comments(first: 100) { nodes { body } } } }' \
    "$(jq -n --arg id "$1" '{id: $id}')" | jq -c '.data.issue.comments.nodes | map(.body)'
}
# $1 = team id, $2 = project id, $3 = state name (case-insensitive). Prints the project's issues in that state as a JSON array [{id, identifier, updatedAt}].
linear_issues_in_state() {
  linear_gql 'query($t: ID!, $p: ID!, $s: String!) { issues(first: 100, filter: { team: { id: { eq: $t } }, project: { id: { eq: $p } }, state: { name: { eqIgnoreCase: $s } } }) { nodes { id identifier updatedAt } } }' \
    "$(jq -n --arg t "$1" --arg p "$2" --arg s "$3" '{t: $t, p: $p, s: $s}')" | jq -c '.data.issues.nodes'
}
# $1 = issue identifier or id. Prints the issue's comments as a JSON array [{body, createdAt}] (the first 100), or nothing.
linear_issue_comments() {
  linear_gql 'query($id: String!) { issue(id: $id) { comments(first: 100) { nodes { body createdAt } } } }' \
    "$(jq -n --arg id "$1" '{id: $id}')" | jq -c '.data.issue.comments.nodes'
}
# $1 = issue identifier or id. Prints "<state name><TAB><state type>", or nothing when the lookup fails.
linear_state_of() {
  linear_issue "$1" 2>/dev/null | jq -r '.data.issue.state | select(. != null) | "\(.name)\t\(.type)"' 2>/dev/null || true
}
# $1 = repo name ("repo" or "owner/repo", case-insensitive). Prints the Linear project the relay's PROJECT_REPOS maps it to, or nothing.
# The one list is relay/wrangler.jsonc (JSONC, so no jq); WRANGLER_CONFIG overrides the path.
factory_project_for_repo() {
  local here cfg
  here=$(dirname "${BASH_SOURCE[0]}")
  cfg=${WRANGLER_CONFIG:-$here/../../relay/wrangler.jsonc}
  [ -f "$cfg" ] || return 0
  awk '/"PROJECT_REPOS"/ { on = 1 } on { print } on && /}/ { exit }' "$cfg" \
    | grep -oE '"[^"]+"[[:space:]]*:[[:space:]]*"[^"]+"' \
    | sed -E 's/^"([^"]+)"[[:space:]]*:[[:space:]]*"([^"]+)"$/\2\t\1/' \
    | awk -F'\t' -v want="$1" 'BEGIN { sub(/^.*\//, "", want); want = tolower(want) } { r = $1; sub(/^.*\//, "", r); if (tolower(r) == want) { print $2; exit } }'
}
