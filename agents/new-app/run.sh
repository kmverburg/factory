#!/usr/bin/env bash
# New app workflow (KV-90): one "New app" ticket in the Factory project creates and wires up a whole app:
# GitHub repo (from the app starter), Linear project, Cloudflare Access login, the factory wiring PR, and the
# ticket "Build version 1 of <name>". Every step reuses what exists, so the run can be repeated safely.
# Usage: bash agents/new-app/run.sh [--dry-run]   (a dry run only reads, and prints what it would create)
# Env: IDENTIFIER (the New app ticket), TICKET_DESCRIPTION, LINEAR_API_KEY, GH_TOKEN (factory app token),
#   GITHUB_OWNER, FACTORY_REPO (name), CLOUDFLARE_API_TOKEN, CLOUDFLARE_ACCOUNT_ID.
# Optional: ACCESS_EMAIL (who may log in, default FACTORY_OWNER_EMAIL), RUN_URL, GIT_BASE (where repos are cloned from
#   and pushed to, default https://x-access-token:$GH_TOKEN@github.com), CF_API (default the Cloudflare API).
set -eo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$here/../lib/linear.sh"
source "$here/../lib/issue-writer.sh"

DRY=0; [ "$1" = "--dry-run" ] && DRY=1
OWNER=${GITHUB_OWNER:?GITHUB_OWNER is not set}
FACTORY=${FACTORY_REPO:-factory}; FACTORY=${FACTORY##*/}
CF_API=${CF_API:-https://api.cloudflare.com/client/v4}
GIT_BASE=${GIT_BASE:-https://x-access-token:${GH_TOKEN}@github.com}
ACCESS_EMAIL=${ACCESS_EMAIL:-$FACTORY_OWNER_EMAIL}
RUN_URL=${RUN_URL:-}
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
git_id=(-c user.name="factory-bot" -c user.email="factory-bot@users.noreply.github.com")

created=()   # markdown lines for the final comment
failed=()    # what failed
warnings=()  # things that were skipped on purpose, shown in the final comment
say() { echo "$*"; }
step_done() { created+=("- $*"); say "ok: $*"; }
step_fail() { failed+=("$*"); echo "::error::$*"; }
would() { created+=("- _(dry run)_ would $*"); say "dry run: would $*"; }
# Hides the token in text that goes into a comment (git may print the push URL).
scrub() { if [ -n "$GH_TOKEN" ]; then sed "s|$GH_TOKEN|***|g"; else cat; fi; }
# Runs gh and keeps what it answered (stdout and stderr) in GH_OUT; fails like gh does. Never aborts the script.
GH_OUT=""
gh_run() { local rc=0; GH_OUT=$(gh "$@" 2>&1) || rc=$?; return $rc; }
# GitHub's real answer from GH_OUT: "HTTP 403: <message>." plus, for permission errors, $1 (the permission).
gh_err() {
  local msg status hint=""
  msg=$(printf '%s\n' "$GH_OUT" | sed -n 's/.*"message": *"\([^"]*\)".*/\1/p' | head -1)
  status=$(printf '%s\n' "$GH_OUT" | grep -o 'HTTP [0-9]\{3\}' | tail -1 || true)
  [ -n "$msg" ] || msg=$(printf '%s' "$GH_OUT" | tr '\n' ' ' | head -c 300 | scrub)
  [ -n "$msg" ] || msg="no error text in the response"
  case "$status $msg" in
    *401*|*403*|*"not accessible"*|*"Must have admin"*) [ -z "$1" ] || hint=" Permission needed: $1." ;;
    *404*) [ -z "$1" ] || hint=" (GitHub also answers 404 when the app lacks a permission or isn't installed on the repo: $1.)" ;;
  esac
  echo "${status:+$status: }$msg.$hint"
}
# $1 = what, $2 = permission, rest = a gh command. Reports GitHub's own answer when it fails.
gh_step() {
  local what=$1 perm=$2; shift 2
  if gh_run "$@"; then return 0; fi
  step_fail "Could not $what on $repo: $(gh_err "$perm")"; return 1
}
perm_admin="GitHub App: Repository permissions → Administration (Read and write)"
perm_labels="GitHub App: Repository permissions → Issues (Read and write)"
# $1 = JSON spec for issue_write. Prints "created|duplicate IDENT URL" or nothing.
file_ticket() { issue_write "$1" 2>/dev/null || true; }

[ -n "$IDENTIFIER" ] || { echo "::error::IDENTIFIER is not set"; exit 1; }

# --- 1. Read the ticket ---------------------------------------------------------------------------------------
ticket=$(linear_issue "$IDENTIFIER") || { echo "::error::Cannot read $IDENTIFIER"; exit 1; }
description=${TICKET_DESCRIPTION:-$(jq -r '.data.issue.description // ""' <<<"$ticket")}
spec=$(python3 -I "$here/parse.py" <<<"$description")
if [ "$(jq '.problems | length' <<<"$spec")" != 0 ]; then
  msg=$(printf '🤔 I can'"'"'t set up the app yet. The description needs these (one per line, as `Field: value`):\n\n%s\n\nFix the ticket, then move it back to **Agent Ready**.' "$(jq -r '.problems[] | "- " + .' <<<"$spec")")
  if [ "$DRY" = 1 ]; then echo "$msg"; else linear_comment "$IDENTIFIER" "$msg"; linear_set_state "$IDENTIFIER" "Needs Human"; fi
  exit 0
fi
name=$(jq -r .name <<<"$spec"); domain=$(jq -r .domain <<<"$spec"); summary=$(jq -r .summary <<<"$spec")
[ -n "$summary" ] || summary="A new app"
details=$(jq -r .details <<<"$spec")
# Project name: "my-notes" -> "My Notes".
project=$(awk -F- '{for (i = 1; i <= NF; i++) printf "%s%s%s", (i > 1 ? " " : ""), toupper(substr($i, 1, 1)), substr($i, 2)}' <<<"$name")
repo="$OWNER/$name"
say "New app: $name ($domain), project \"$project\", repo $repo"

# --- 2. Cloudflare: can the token do what the starter's first deploy and the login need? -------------------------
# Keeps the answer: CF_STATUS (HTTP status, 000 when there was no response), CF_BODY, CF_CURL_ERR. Succeeds on a 2xx
# answer that does not say success:false. Never aborts the script; call it as `if cf ...`.
CF_STATUS=000; CF_BODY=""; CF_CURL_ERR=""
cf() { # $1 = method, $2 = path, $3 = optional JSON body.
  local out; CF_STATUS=000; CF_BODY=""; CF_CURL_ERR=""
  if ! out=$(curl -sS -X "$1" -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" -H "Content-Type: application/json" ${3:+-d "$3"} \
       -w '\n%{http_code}' "$CF_API$2" 2>"$work/curl.err"); then
    CF_CURL_ERR=$(tr '\n' ' ' < "$work/curl.err" | head -c 300); return 1
  fi
  CF_STATUS=${out##*$'\n'}; CF_BODY=${out%$'\n'*}
  [[ $CF_STATUS =~ ^2 ]] || return 1
  [ "$(jq -r 'if .success == false then "false" else "true" end' <<<"$CF_BODY" 2>/dev/null)" != false ]
}
# Cloudflare's real answer: "HTTP 403: <errors[].message>." plus, for permission errors, $1 (the permission).
cf_err() {
  local msg hint=""
  msg=$(jq -r '[.errors[]? | (.message // empty)] | join("; ")' <<<"$CF_BODY" 2>/dev/null) || msg=""
  if [ -z "$msg" ] && ! jq -e . >/dev/null 2>&1 <<<"$CF_BODY"; then msg=$(printf '%s' "$CF_BODY" | tr '\n' ' ' | head -c 200); fi
  if [ "$CF_STATUS" = 000 ]; then echo "no response from Cloudflare (${CF_CURL_ERR:-curl gave no error text})."; return; fi
  [ -n "$msg" ] || msg="no error text in the response"
  case "$CF_STATUS" in 401|403) [ -z "$1" ] || hint=" Permission needed: $1." ;; esac
  echo "HTTP $CF_STATUS: $msg.$hint"
}
perm_cf_apps="Cloudflare token: Account → Access: Apps and Policies → Edit"
perm_cf_org="Cloudflare token: Account → Access: Organizations, Identity Providers, and Groups → Read"
perm_cf_self="Cloudflare token: User → API Tokens → Read"
cf_missing='[]'; cf_note=""
if [ -z "$CLOUDFLARE_API_TOKEN" ] || [ -z "$CLOUDFLARE_ACCOUNT_ID" ]; then
  cf_missing=$(jq -c . "$here/permissions.json")
  cf_note="The factory repo can't see \`CLOUDFLARE_API_TOKEN\` / \`CLOUDFLARE_ACCOUNT_ID\` (organization secrets), so the token could not be checked."
else
  v=""; read_err=""
  if cf GET /user/tokens/verify; then v=$CF_BODY; else read_err="verifying the token: $(cf_err "")"; fi
  tid=$(jq -r '.result.id // empty' <<<"$v" 2>/dev/null) || tid=""; tpath=/user/tokens/$tid
  if [ -z "$tid" ]; then
    v=""
    if cf GET "/accounts/$CLOUDFLARE_ACCOUNT_ID/tokens/verify"; then v=$CF_BODY; else read_err="${read_err:+$read_err; }verifying the token as an account token: $(cf_err "")"; fi
    tid=$(jq -r '.result.id // empty' <<<"$v" 2>/dev/null) || tid=""; tpath=/accounts/$CLOUDFLARE_ACCOUNT_ID/tokens/$tid
  fi
  detail=""
  if [ -n "$tid" ]; then
    if cf GET "$tpath"; then detail=$CF_BODY; else read_err="reading the token's permissions: $(cf_err "$perm_cf_self")"; fi
  fi
  groups=$(jq -c '[.result.policies[]? | select(.effect == "allow") | .permission_groups[]?.name | ascii_downcase | sub(" edit$"; " write")] | unique' <<<"$detail" 2>/dev/null) || groups=""
  if [ -z "$groups" ] || [ "$groups" = "[]" ]; then
    steps_list=$(jq -r '[.[] | .for] | unique | join("; ")' "$here/permissions.json")
    cf_note="The token's permissions can't be read (${read_err:-the answer listed no permissions}), so these steps could not be checked in advance: $steps_list. Each is proven when it runs, and a failure names the permission. To check them up front, give the token **User → API Tokens → Read**."
  else
    cf_missing=$(jq -c --argjson g "$groups" '[.[] | select((.permission | ascii_downcase | sub(" edit$"; " write")) as $p | ($g | index($p)) == null)]' "$here/permissions.json")
  fi
fi

if [ "$(jq length <<<"$cf_missing")" != 0 ]; then
  say "Cloudflare token is missing: $(jq -r 'map(.permission) | join(", ")' <<<"$cf_missing")"
  if [ "$DRY" = 1 ]; then
    would "file one manual ticket for the missing Cloudflare permissions ($(jq -r 'map(.permission) | join(", ")' <<<"$cf_missing")), blocking $IDENTIFIER, and stop before creating anything"
    exit 0
  fi
  steps=$(jq -c --arg id "$IDENTIFIER" '
    ["Open the Cloudflare dashboard → My Profile → API Tokens (or the account-owned token) and edit the token stored as the organization secret CLOUDFLARE_API_TOKEN."]
    + (map("Add the permission **\(.permission)** (\(.scope)) so the factory can \(.for).") | unique)
    + ["Save the token. If you made a new token, update the organization secret CLOUDFLARE_API_TOKEN with its value (in Infisical /shared, which syncs it)."
       , "Move \($id) back to Agent Ready: the workflow runs again and nothing is created twice."]' <<<"$cf_missing")
  out=$(file_ticket "$(jq -nc --arg id "$IDENTIFIER" --arg n "$name" --arg note "$cf_note" --argjson steps "$steps" --argjson miss "$cf_missing" '
    {project: "Factory", title: "Cloudflare token permissions for the new app \($n)",
     goal: ("The new app workflow for \($n) needs a Cloudflare token that can create the Worker'"'"'s custom domain and storage and a Cloudflare Access application. Missing permissions: " + ($miss | map("**\(.permission)** (\(.scope))") | join(", ")) + "."),
     steps: $steps, manual: true, state: "todo", blocks: [$id], dedup: true, dedup_marker: ("new-app-cloudflare:" + $n),
     checked: ("Read the token'"'"'s permissions through the Cloudflare API. " + (if $note != "" then $note else "These were not in its permission groups." end)),
     agent_notes: ("new-app-cloudflare:" + $n), related: [$id]}')")
  say "$out"
  linear_comment "$IDENTIFIER" "🏭 The new app workflow for **$name** stopped before creating anything: the Cloudflare token lacks permissions (${out:-manual ticket could not be created}). Fix them as described, then move this ticket back to **Agent Ready**; nothing is created twice."
  exit 0
fi
[ -z "$cf_note" ] || say "note: $cf_note"

# --- 3. GitHub repo -------------------------------------------------------------------------------------------
visibility=$(jq -r '.visibility // "public"' <<<"$spec")
repo_exists=0; is_private=0; [ "$visibility" != private ] || is_private=1
if gh_run api "repos/$repo"; then
  repo_exists=1  # an existing repo keeps its visibility: what it really is decides what can work
  if [ "$(jq -r '.private // false' <<<"$GH_OUT" 2>/dev/null)" = true ]; then is_private=1; else is_private=0; fi
fi
private_warning="$repo is **private**. On GitHub's free plan rulesets (required checks) and auto-merge don't work on private repos, so those two steps were skipped: pull requests there are not gated by \`check\` and are not auto-merged. To get them, make the repo public (or upgrade the plan) and run this ticket again."
if [ "$DRY" = 1 ]; then
  if [ "$repo_exists" = 1 ]; then say "repo $repo exists (reused)"; else would "create the repo \`$repo\` ($visibility) from the app starter"; fi
  if [ "$is_private" = 1 ]; then say "warning: $private_warning"; would "set the repo up: Actions may create pull requests, the factory's labels (skipping auto-merge and the ruleset: private repo)"
  else would "set the repo up: auto-merge, ruleset on main requiring \`check\`, Actions may create pull requests, the factory's labels"; fi
else
  if [ "$repo_exists" = 0 ]; then
    if gh_run api "orgs/$OWNER"; then endpoint="orgs/$OWNER/repos"; else endpoint="user/repos"; fi
    if gh_run api -X POST "$endpoint" -f name="$name" -f description="$summary" -F private="$([ "$is_private" = 1 ] && echo true || echo false)" -F auto_init=false; then
      repo_exists=2; say "created repo $repo ($visibility)"
    else step_fail "Could not create the repo $repo: $(gh_err "$perm_admin, and the app installed on all repositories")"; fi
  fi
  if [ "$repo_exists" != 0 ]; then
    # Push the filled-in starter, unless the repo already has a main branch.
    if ! gh api "repos/$repo/branches/main" >/dev/null 2>&1; then
      export APP_NAME=$name APP_DOMAIN=$domain APP_DESCRIPTION=$summary
      dir="$work/app"
      if bash "$here/../app-starter/fill.sh" "$dir" >/dev/null; then
        # Login settings, when the Access application exists (step 4 sets them in $dir before the push).
        echo "$dir" > "$work/appdir"
      else step_fail "The app starter could not be filled in for $name."; fi
    fi
  fi
fi

# --- 4. Cloudflare Access --------------------------------------------------------------------------------------
access_note=""
if [ "$DRY" = 1 ]; then
  would "create a Cloudflare Access application for \`$domain\` that lets $ACCESS_EMAIL in (or reuse the existing one)"
elif [ -f "$work/appdir" ] || [ "$repo_exists" != 0 ]; then
  apps=""; aud=""; list_failed=0
  if cf GET "/accounts/$CLOUDFLARE_ACCOUNT_ID/access/apps?per_page=100"; then apps=$CF_BODY
  else list_failed=1; step_fail "Could not list the Cloudflare Access applications: $(cf_err "$perm_cf_apps")"; fi
  aud=$(jq -r --arg d "$domain" '[.result[]? | select(.domain == $d)][0].aud // empty' <<<"$apps" 2>/dev/null) || aud=""
  if [ -z "$aud" ] && [ "$list_failed" = 0 ]; then
    body=$(jq -nc --arg d "$domain" --arg n "$name" --arg e "$ACCESS_EMAIL" '{name: $n, domain: $d, type: "self_hosted", session_duration: "24h",
      policies: [{name: "Koen", decision: "allow", include: [{email: {email: $e}}]}]}')
    res=""; cf POST "/accounts/$CLOUDFLARE_ACCOUNT_ID/access/apps" "$body" && res=$CF_BODY || true
    aud=$(jq -r '.result.aud // empty' <<<"$res" 2>/dev/null) || aud=""
    if [ -n "$aud" ]; then access_note="created"
    else
      step_fail "Could not create the Cloudflare Access application for $domain: $([ -n "$res" ] && echo "HTTP $CF_STATUS: the answer had no audience tag." || cf_err "$perm_cf_apps")"
    fi
  elif [ -n "$aud" ]; then access_note="reused"; fi
  if [ -n "$aud" ]; then
    org=""; team=""
    if cf GET "/accounts/$CLOUDFLARE_ACCOUNT_ID/access/organizations"; then org=$CF_BODY
      team=$(jq -r '.result.auth_domain // empty' <<<"$org" 2>/dev/null) || team=""
      [ -n "$team" ] || step_fail "Could not read the Cloudflare Access team domain: HTTP $CF_STATUS: the answer had no auth_domain."
    else step_fail "Could not read the Cloudflare Access team domain: $(cf_err "$perm_cf_org")"; fi
    [ -n "$team" ] || aud=""
  fi
  if [ -n "$aud" ]; then
    step_done "Cloudflare Access application for \`$domain\` ($access_note), login for $ACCESS_EMAIL"
    if [ -f "$work/appdir" ]; then
      # Fill the two values into wrangler.toml, [vars] and [previews.vars] (the preview hostname needs its own Access app later).
      sed -i -e "s|^ACCESS_TEAM_DOMAIN = \"\"|ACCESS_TEAM_DOMAIN = \"$team\"|" -e "s|^ACCESS_AUD = \"\"|ACCESS_AUD = \"$aud\"|" "$(cat "$work/appdir")/wrangler.toml"
    fi
  fi
fi

# Push the starter now that it has its login values.
if [ "$DRY" = 0 ] && [ -f "$work/appdir" ]; then
  dir=$(cat "$work/appdir")
  if push_out=$( cd "$dir" && git init -q -b main && git add -A && git "${git_id[@]}" commit -q -m "Start $name from the factory app starter" \
       && git push -q "$GIT_BASE/$repo.git" main 2>&1 ); then
    step_done "Repo [\`$repo\`](https://github.com/$repo) from the app starter"
  else step_fail "Could not push the app starter to $repo: $(printf '%s' "$push_out" | tr '\n' ' ' | head -c 300 | scrub)"; fi
elif [ "$DRY" = 0 ] && [ "$repo_exists" = 1 ]; then
  step_done "Repo [\`$repo\`](https://github.com/$repo) (already existed, reused)"
fi

# Repo settings, ruleset and labels (all repeatable). Each part reports GitHub's own answer when it fails.
if [ "$DRY" = 0 ] && [ "$repo_exists" != 0 ]; then
  ok=1
  if [ "$is_private" = 1 ]; then
    warnings+=("$private_warning")
    gh_step "update the repo settings (delete branches on merge)" "$perm_admin" api -X PATCH "repos/$repo" -F delete_branch_on_merge=true || ok=0
  else
    gh_step "update the repo settings (auto-merge, delete branches on merge)" "$perm_admin" api -X PATCH "repos/$repo" -F allow_auto_merge=true -F delete_branch_on_merge=true || ok=0
  fi
  gh_step "allow Actions to create pull requests" "$perm_admin" api -X PUT "repos/$repo/actions/permissions/workflow" -f default_workflow_permissions=read -F can_approve_pull_request_reviews=true || ok=0
  if [ "$is_private" = 0 ]; then
    if gh_run api "repos/$repo/rulesets"; then rules=$GH_OUT; else ok=0; step_fail "Could not read the rulesets of $repo: $(gh_err "$perm_admin")"; rules="skip"; fi
    if [ "$rules" != skip ] && [ "$(jq '[.[]? | select(.target == "branch" and .name == "main")] | length' <<<"$rules" 2>/dev/null || echo 0)" = 0 ]; then
      gh_step "create the ruleset on main" "$perm_admin" api -X POST "repos/$repo/rulesets" --input - <<'JSON' || ok=0
{"name": "main", "target": "branch", "enforcement": "active",
 "conditions": {"ref_name": {"include": ["~DEFAULT_BRANCH"], "exclude": []}},
 "rules": [{"type": "deletion"}, {"type": "non_fast_forward"},
   {"type": "required_status_checks", "parameters": {"strict_required_status_checks_policy": false, "required_status_checks": [{"context": "check"}]}}]}
JSON
    fi
  fi
  label_err=""
  while read -r l c d; do
    gh_run label create "$l" -R "$repo" --color "$c" --description "${d//_/ }" --force || { [ -n "$label_err" ] || label_err="label $l: $(gh_err "$perm_labels")"; }
  done <<'LABELS'
agent-built 5319E7 Opened_by_the_factory_builder_agent
agent-approved 0E8A16 Factory_reviewer_found_nothing_risky
agent-fixing FBCA04 Builder_agent_is_applying_review_fixes
needs-human D93F0B Factory_wants_a_human_to_look
deploy-revert B60205 Revert_opened_by_the_deploy_watch
usage-reported C5DEF5 The_ticket_got_its_Claude_usage_comment
LABELS
  if [ -n "$label_err" ]; then ok=0; step_fail "Could not create the factory labels on $repo ($label_err)"; fi
  if [ "$ok" = 1 ]; then
    if [ "$is_private" = 1 ]; then step_done "Repo set up (private: auto-merge and the ruleset were skipped, see the warning): Actions may create pull requests, factory labels"
    else step_done "Repo set up: auto-merge allowed, ruleset on \`main\` requiring \`check\`, Actions may create pull requests, factory labels"; fi
  fi
fi

# --- 5. Linear project and label ---------------------------------------------------------------------------------
team_id=$(jq -r '.data.issue.team.id' <<<"$ticket")
team_labels=$(jq -c '.data.issue.team.labels.nodes // []' <<<"$ticket")
pctx=$(linear_project_context "$project" 2>/dev/null) || pctx=""
if [ -n "$pctx" ]; then
  [ "$DRY" = 1 ] && say "Linear project \"$project\" exists (reused)" || step_done "Linear project **$project** (already existed, reused)"
elif [ "$DRY" = 1 ]; then would "create the Linear project \"$project\" in the same team as $IDENTIFIER"
else
  pid=$(linear_gql 'mutation($n: String!, $t: [String!]!) { projectCreate(input: { name: $n, teamIds: $t }) { project { id url } } }' \
    "$(jq -nc --arg n "$project" --arg t "$team_id" '{n: $n, t: [$t]}')" 2>/dev/null | jq -r '.data.projectCreate.project.url // empty') || pid=""
  if [ -n "$pid" ]; then step_done "Linear project [**$project**]($pid)"; else step_fail "Could not create the Linear project $project."; fi
fi
[ "$DRY" = 1 ] || linear_ensure_label "$team_id" "New app" "$team_labels" >/dev/null || true

# --- 6. Factory wiring PR and its ticket -----------------------------------------------------------------------
wire_ident=""
wire_tmp="$work/factory"
if ! clone_out=$(git clone -q "$GIT_BASE/$OWNER/$FACTORY.git" "$wire_tmp" 2>&1); then
  step_fail "Could not clone the factory repo $OWNER/$FACTORY: $(printf '%s' "$clone_out" | tr '\n' ' ' | head -c 300 | scrub)"
else
  cd "$wire_tmp"
  branch="new-app/$name"
  already=$(python3 -I "$here/wire.py" check "$project" "$name" relay/wrangler.jsonc agents/scout/apps.json)
  existing_pr=$(gh pr list -R "$OWNER/$FACTORY" --head "$branch" --state open --json number,url --jq '.[0].url // empty' 2>/dev/null) || existing_pr=""
  marker="new-app-wiring:$IDENTIFIER"
  if [ "$already" = both ]; then
    [ "$DRY" = 1 ] && say "$project is already in the relay and the scout list" || step_done "Factory wiring: $project was already in \`PROJECT_REPOS\` and \`agents/scout/apps.json\`"
  elif [ "$DRY" = 1 ]; then
    if [ -n "$existing_pr" ]; then say "wiring PR exists: $existing_pr"
    else would "open a PR in \`$OWNER/$FACTORY\` adding $project to the relay's \`PROJECT_REPOS\` and \`agents/scout/apps.json\`, with its own ticket in the Factory project"; fi
  else
    # The ticket is found again (dedup on its marker) when an earlier run already made it.
    out=$(file_ticket "$(jq -nc --arg id "$IDENTIFIER" --arg p "$project" --arg r "$repo" --arg m "$marker" '
      {project: "Factory", title: "Add \($p) to the factory", goal: "Wire the new app \($p) (`\($r)`) into the factory: the relay'"'"'s PROJECT_REPOS and the log scout'"'"'s app list. Opened by the new app workflow for \($id).",
       acceptance: ["\($p) is in `PROJECT_REPOS` in `relay/wrangler.jsonc`", "\($p) is in `agents/scout/apps.json`"], agent_notes: $m,
       state: "todo", dedup: true, dedup_marker: $m, related: [$id]}')")
    wire_ident=$(awk '{print $2}' <<<"$out")
    if [ -z "$wire_ident" ]; then step_fail "Could not create the ticket for the factory wiring PR."
    elif [ -n "$existing_pr" ]; then step_done "Factory wiring PR [$wire_ident]($existing_pr) (already open, reused)"
    else
      git checkout -q -b "$branch"
      python3 -I "$here/wire.py" apply "$project" "$name" relay/wrangler.jsonc agents/scout/apps.json
      git add -A
      if push_out=$(git "${git_id[@]}" commit -q -m "$wire_ident: Add $project to the factory" 2>&1 && git push -q -f origin "$branch" 2>&1); then
        if gh_run pr create -R "$OWNER/$FACTORY" --head "$branch" --base main --title "$wire_ident: Add $project to the factory" --label agent-built --body "$(printf '## Summary\nAdds the new app **%s** (`%s`) to the relay'"'"'s `PROJECT_REPOS` and to the log scout'"'"'s `agents/scout/apps.json`. Opened by the new app workflow for %s.\n\n## How I tested it\nNot run: a two-line config change; the relay and scout tests run in CI.\n\n## Risks\nChanges `PROJECT_REPOS`, so Koen approves it. Once merged, the "Build version 1 of %s" ticket starts building.\n\n🤖 Generated with [Claude Code](https://claude.com/claude-code)' "$project" "$repo" "$IDENTIFIER" "$name")"; then url=$(tail -n 1 <<<"$GH_OUT"); else url=""; fi
        if [ -n "$url" ]; then
          step_done "Factory wiring PR [$wire_ident]($url): adds $project to the relay and the scout (Koen approves it)"
          linear_comment "$wire_ident" "🏭 Pull request: $url. It changes \`PROJECT_REPOS\`, so it waits for Koen's approval."
          linear_set_state "$wire_ident" "In Review"
        else step_fail "Could not open the wiring PR for $project: $(gh_err "GitHub App: Repository permissions → Pull requests (Read and write), on $OWNER/$FACTORY")"; fi
      else step_fail "Could not push the wiring branch to $OWNER/$FACTORY: $(printf '%s' "$push_out" | tr '\n' ' ' | head -c 300 | scrub)"; fi
    fi
  fi
  cd "$here"
fi

# --- 7. First ticket -------------------------------------------------------------------------------------------------
build_title="Build version 1 of $name"
marker="new-app-v1:$IDENTIFIER"
if [ "$DRY" = 1 ]; then
  would "create \"$build_title\" in project $project (Origin › Human, Auto-start), Blocked by the wiring PR's ticket"
else
  blockers=$(jq -nc --arg w "$wire_ident" '[$w | select(. != "")]')
  out=$(file_ticket "$(jq -nc --arg p "$project" --arg t "$build_title" --arg d "$details" --arg dom "$domain" --arg n "$name" --arg id "$IDENTIFIER" --arg m "$marker" --argjson b "$blockers" '
    {project: $p, title: $t, origin: "Human", labels: ["Auto-start"], dedup: true, dedup_marker: $m, related: [$id],
     goal: ("Build the first working version of **\($n)** (served on `\($dom)`). Starting point, from the New app ticket \($id):\n\n" + $d),
     acceptance: ["The app does what the description above asks.", "The start page and API of the app starter are replaced or extended accordingly, with tests.", "The login stays on every `/api` route."],
     out_of_scope: ["Changing the factory itself."],
     agent_notes: ("The repo comes from the app starter: read its `CLAUDE.md` first. " + $m),
     state: (if ($b | length) > 0 then "blocked" else "todo" end), blocked_by: $b}')")
  case "$out" in
    created*|duplicate*) step_done "First ticket [$(awk '{print $2}' <<<"$out")]($(awk '{print $3}' <<<"$out")): $build_title$([ -n "$wire_ident" ] && echo ", Blocked by $wire_ident (starts when the wiring PR is merged)")" ;;
    *) step_fail "Could not create the ticket \"$build_title\"." ;;
  esac
fi

# --- 8. App-specific runtime secrets ---------------------------------------------------------------------------------
secrets=$(jq -c .secrets <<<"$spec")
if [ "$secrets" != "[]" ]; then
  if [ "$DRY" = 1 ]; then would "file a manual ticket for the runtime secrets: $(jq -r 'join(", ")' <<<"$secrets")"
  else
    sjson=$(jq -nc --arg n "$name" --arg id "$IDENTIFIER" --arg r "$repo" --argjson s "$secrets" '
      {project: "Factory", title: "Runtime secrets for the new app \($n)", manual: true, state: "todo", related: [$id], dedup: true, dedup_marker: ("new-app-secrets:" + $n),
       goal: ("The description of \($id) mentions secrets that only \($n) needs at runtime. The factory has no access to their values: " + ($s | map("`\(.)`") | join(", ")) + "."),
       steps: (["Get the value of each secret: " + ($s | join(", ")) + "."] + ($s | map("In the Cloudflare dashboard open Workers & Pages → \($n) → Settings → Variables and Secrets and add `\(.)` as a Secret (the Worker exists after the first deploy).")) ),
       checked: "Listed from the Secrets line of the ticket. Organization secrets (Cloudflare, Claude, Linear) already reach every repo, so shared secrets need nothing.", agent_notes: ("new-app-secrets:" + $n)}')
    out=$(file_ticket "$sjson")
    case "$out" in created*|duplicate*) step_done "Manual ticket for the runtime secrets ([$(awk '{print $2}' <<<"$out")]($(awk '{print $3}' <<<"$out"))): $(jq -r 'join(", ")' <<<"$secrets")" ;;
      *) step_fail "Could not create the manual ticket for the runtime secrets." ;; esac
  fi
fi

# --- 9. Report ------------------------------------------------------------------------------------------------------
if [ "$DRY" = 1 ]; then
  echo; echo "Dry run for $IDENTIFIER: nothing was created."
  exit 0
fi
{
  if [ ${#failed[@]} = 0 ]; then printf '🏭 The new app **%s** is set up:\n\n' "$name"; else printf '🏭 Setting up **%s** is not finished:\n\n' "$name"; fi
  printf '%s\n' "${created[@]}"
  if [ ${#warnings[@]} != 0 ]; then printf '\n⚠️ Warnings:\n'; printf -- '- %s\n' "${warnings[@]}"; fi
  if [ ${#failed[@]} != 0 ]; then printf '\nWhat failed:\n'; printf -- '- %s\n' "${failed[@]}"; printf '\nMove this ticket back to **Agent Ready** to run it again; what exists is reused.\n'; fi
  [ -z "$cf_note" ] || printf '\nNote: %s\n' "$cf_note"
  [ -z "$RUN_URL" ] || printf '\nRun: %s\n' "$RUN_URL"
} > "$work/report.md"
linear_comment "$IDENTIFIER" "$(cat "$work/report.md")"
if [ ${#failed[@]} = 0 ]; then linear_set_state "$IDENTIFIER" Done
else linear_set_state "$IDENTIFIER" "Needs Human"; exit 1; fi
