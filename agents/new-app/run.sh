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
say() { echo "$*"; }
step_done() { created+=("- $*"); say "ok: $*"; }
step_fail() { failed+=("$*"); echo "::error::$*"; }
would() { created+=("- _(dry run)_ would $*"); say "dry run: would $*"; }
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
cf() { # $1 = method, $2 = path, $3 = optional JSON body. Prints the response body.
  curl -sS -X "$1" -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" -H "Content-Type: application/json" ${3:+-d "$3"} "$CF_API$2"
}
cf_missing='[]'; cf_note=""
if [ -z "$CLOUDFLARE_API_TOKEN" ] || [ -z "$CLOUDFLARE_ACCOUNT_ID" ]; then
  cf_missing=$(jq -c . "$here/permissions.json")
  cf_note="The factory repo can't see \`CLOUDFLARE_API_TOKEN\` / \`CLOUDFLARE_ACCOUNT_ID\` (organization secrets), so the token could not be checked."
else
  v=$(cf GET /user/tokens/verify 2>/dev/null) || v=""
  tid=$(jq -r '.result.id // empty' <<<"$v" 2>/dev/null) || tid=""; tpath=/user/tokens/$tid
  if [ -z "$tid" ]; then
    v=$(cf GET "/accounts/$CLOUDFLARE_ACCOUNT_ID/tokens/verify" 2>/dev/null) || v=""
    tid=$(jq -r '.result.id // empty' <<<"$v" 2>/dev/null) || tid=""; tpath=/accounts/$CLOUDFLARE_ACCOUNT_ID/tokens/$tid
  fi
  detail=""; [ -z "$tid" ] || detail=$(cf GET "$tpath" 2>/dev/null) || detail=""
  groups=$(jq -c '[.result.policies[]? | select(.effect == "allow") | .permission_groups[]?.name | ascii_downcase | sub(" edit$"; " write")] | unique' <<<"$detail" 2>/dev/null) || groups=""
  if [ -z "$groups" ] || [ "$groups" = "[]" ]; then
    cf_note="The token's permissions can't be read (the token is not allowed to look at itself), so only the login step proves them: it is created through the API below and fails loudly if the permission is missing."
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
repo_exists=0
gh api "repos/$repo" >/dev/null 2>&1 && repo_exists=1
if [ "$DRY" = 1 ]; then
  if [ "$repo_exists" = 1 ]; then say "repo $repo exists (reused)"; else would "create the repo \`$repo\` from the app starter"; fi
  would "set the repo up: auto-merge, ruleset on main requiring \`check\`, Actions may create pull requests, the factory's labels"
else
  if [ "$repo_exists" = 0 ]; then
    if gh api "orgs/$OWNER" >/dev/null 2>&1; then endpoint="orgs/$OWNER/repos"; else endpoint="user/repos"; fi
    if gh api -X POST "$endpoint" -f name="$name" -f description="$summary" -F private=true -F auto_init=false >/dev/null; then
      repo_exists=2; say "created repo $repo"
    else step_fail "Could not create the repo $repo (does the factory app have Administration permission on $OWNER?)."; fi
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
  apps=$(cf GET "/accounts/$CLOUDFLARE_ACCOUNT_ID/access/apps?per_page=100" 2>/dev/null) || apps=""
  aud=$(jq -r --arg d "$domain" '[.result[]? | select(.domain == $d)][0].aud // empty' <<<"$apps" 2>/dev/null) || aud=""
  if [ -z "$aud" ]; then
    body=$(jq -nc --arg d "$domain" --arg n "$name" --arg e "$ACCESS_EMAIL" '{name: $n, domain: $d, type: "self_hosted", session_duration: "24h",
      policies: [{name: "Koen", decision: "allow", include: [{email: {email: $e}}]}]}')
    res=$(cf POST "/accounts/$CLOUDFLARE_ACCOUNT_ID/access/apps" "$body" 2>/dev/null) || res=""
    aud=$(jq -r '.result.aud // empty' <<<"$res" 2>/dev/null) || aud=""
    if [ -n "$aud" ]; then access_note="created"; else step_fail "Could not create the Cloudflare Access application for $domain: $(jq -r '[.errors[]?.message] | join("; ")' <<<"$res" 2>/dev/null)"; fi
  else access_note="reused"; fi
  if [ -n "$aud" ]; then
    org=$(cf GET "/accounts/$CLOUDFLARE_ACCOUNT_ID/access/organizations" 2>/dev/null) || org=""
    team=$(jq -r '.result.auth_domain // empty' <<<"$org" 2>/dev/null) || team=""
    if [ -z "$team" ]; then step_fail "Could not read the Cloudflare Access team domain (permission: Access: Organizations, Identity Providers, and Groups Read)."; aud=""; fi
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
  if ( cd "$dir" && git init -q -b main && git add -A && git "${git_id[@]}" commit -q -m "Start $name from the factory app starter" \
       && git push -q "$GIT_BASE/$repo.git" main ); then
    step_done "Repo [\`$repo\`](https://github.com/$repo) from the app starter"
  else step_fail "Could not push the app starter to $repo."; fi
elif [ "$DRY" = 0 ] && [ "$repo_exists" = 1 ]; then
  step_done "Repo [\`$repo\`](https://github.com/$repo) (already existed, reused)"
fi

# Repo settings, ruleset and labels (all repeatable).
if [ "$DRY" = 0 ] && [ "$repo_exists" != 0 ]; then
  ok=1
  gh api -X PATCH "repos/$repo" -F allow_auto_merge=true -F delete_branch_on_merge=true >/dev/null || ok=0
  gh api -X PUT "repos/$repo/actions/permissions/workflow" -f default_workflow_permissions=read -F can_approve_pull_request_reviews=true >/dev/null || ok=0
  rules=$(gh api "repos/$repo/rulesets" 2>/dev/null) || rules="[]"
  if [ "$(jq '[.[]? | select(.target == "branch" and .name == "main")] | length' <<<"$rules" 2>/dev/null || echo 0)" = 0 ]; then
    gh api -X POST "repos/$repo/rulesets" --input - >/dev/null <<'JSON' || ok=0
{"name": "main", "target": "branch", "enforcement": "active",
 "conditions": {"ref_name": {"include": ["~DEFAULT_BRANCH"], "exclude": []}},
 "rules": [{"type": "deletion"}, {"type": "non_fast_forward"},
   {"type": "required_status_checks", "parameters": {"strict_required_status_checks_policy": false, "required_status_checks": [{"context": "check"}]}}]}
JSON
  fi
  while read -r l c d; do
    gh label create "$l" -R "$repo" --color "$c" --description "${d//_/ }" --force >/dev/null || ok=0
  done <<'LABELS'
agent-built 5319E7 Opened_by_the_factory_builder_agent
agent-approved 0E8A16 Factory_reviewer_found_nothing_risky
agent-fixing FBCA04 Builder_agent_is_applying_review_fixes
needs-human D93F0B Factory_wants_a_human_to_look
deploy-revert B60205 Revert_opened_by_the_deploy_watch
usage-reported C5DEF5 The_ticket_got_its_Claude_usage_comment
LABELS
  if [ "$ok" = 1 ]; then step_done "Repo set up: auto-merge allowed, ruleset on \`main\` requiring \`check\`, Actions may create pull requests, factory labels"
  else step_fail "Setting up $repo (auto-merge, ruleset, Actions permission or labels) did not fully work; run again after checking the factory app's permissions."; fi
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
if ! git clone -q "$GIT_BASE/$OWNER/$FACTORY.git" "$wire_tmp" 2>/dev/null; then
  step_fail "Could not clone the factory repo $OWNER/$FACTORY."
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
      if git "${git_id[@]}" commit -q -m "$wire_ident: Add $project to the factory" && git push -q -f origin "$branch"; then
        url=$(gh pr create -R "$OWNER/$FACTORY" --head "$branch" --base main --title "$wire_ident: Add $project to the factory" --label agent-built --body "$(printf '## Summary\nAdds the new app **%s** (`%s`) to the relay'"'"'s `PROJECT_REPOS` and to the log scout'"'"'s `agents/scout/apps.json`. Opened by the new app workflow for %s.\n\n## How I tested it\nNot run: a two-line config change; the relay and scout tests run in CI.\n\n## Risks\nChanges `PROJECT_REPOS`, so Koen approves it. Once merged, the "Build version 1 of %s" ticket starts building.\n\n🤖 Generated with [Claude Code](https://claude.com/claude-code)' "$project" "$repo" "$IDENTIFIER" "$name")") || url=""
        if [ -n "$url" ]; then
          step_done "Factory wiring PR [$wire_ident]($url): adds $project to the relay and the scout (Koen approves it)"
          linear_comment "$wire_ident" "🏭 Pull request: $url. It changes \`PROJECT_REPOS\`, so it waits for Koen's approval."
          linear_set_state "$wire_ident" "In Review"
        else step_fail "Could not open the wiring PR for $project."; fi
      else step_fail "Could not push the wiring branch to $OWNER/$FACTORY."; fi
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
  if [ ${#failed[@]} != 0 ]; then printf '\nWhat failed:\n'; printf -- '- %s\n' "${failed[@]}"; printf '\nMove this ticket back to **Agent Ready** to run it again; what exists is reused.\n'; fi
  [ -z "$cf_note" ] || printf '\nNote: %s\n' "$cf_note"
  [ -z "$RUN_URL" ] || printf '\nRun: %s\n' "$RUN_URL"
} > "$work/report.md"
linear_comment "$IDENTIFIER" "$(cat "$work/report.md")"
if [ ${#failed[@]} = 0 ]; then linear_set_state "$IDENTIFIER" Done
else linear_set_state "$IDENTIFIER" "Needs Human"; exit 1; fi
