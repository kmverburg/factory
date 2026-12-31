#!/usr/bin/env bash
# Daily factory health check (docs/health-check.md): runs the checks in checks.sh, then makes one Linear ticket
# per failed check in the Factory project ("Factory health: …", Todo, Origin › Agent, label factory:health).
# A failure that already has an open ticket (in any project of the team) updates that ticket; one closed in the last 14 days is reopened.
# A check that passed on real evidence closes its ticket (Done, one comment) unless the ticket has an open PR; a check that had
# nothing to look at ("unknown") changes nothing.
# Who fixes it (KV-176): each check says whether the builder can ("builder": code, config, workflow) or only Koen can ("koen": a secret, an
# account, a setting). A builder problem is created in Todo and moved to Agent Ready by itself; a Koen problem goes to Needs Human, assigned
# to Koen, with numbered steps. Limits: one automatic start per problem per 14 days (a problem that fails again after its closed, started
# ticket goes to Needs Human with links to both attempts) and at most HEALTH_MAX_STARTS (2) automatic starts per day; the rest wait in Todo
# (footer line "Auto-start: waiting") and start on a later day.
# Usage: health.sh [--dry-run]   (or DRY_RUN=1): prints the results and touches nothing in Linear.
# Env: GH_TOKEN (factory app token), FACTORY_REPO ("owner/repo"), LINEAR_API_KEY, RELAY_URL, HEALTH_CHECK_SECRET,
#      FOREMAN_URL, FOREMAN_INGEST_SECRET, the secrets listed in checks.sh (CLAUDE_CODE_OAUTH_TOKEN, CLOUDFLARE_*, FACTORY_APP_*), APP_TOKEN_OUTCOME.
# Optional: HEALTH_PROJECT (default "Factory"), WRANGLER_CONFIG, APPS_FILE, HEALTH_TODAY (YYYY-MM-DD), for tests.
# Every result has a level (docs/health-check.md): "broken" results that fail are looked at a second time HEALTH_RETRY_DELAY seconds
# (default 300) later in the same run and become a ticket only if they fail twice; "notice" results (workflow warnings) never become a
# ticket here: the weekly factory report lists them (agents/report/).
# Exits 1 only when the results could not be reported (Linear unreachable); failed checks themselves become tickets.
set -eo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$here/../.." && pwd)
# shellcheck source=../lib/linear.sh
source "$here/../lib/linear.sh"
# shellcheck source=../lib/issue-writer.sh
source "$here/../lib/issue-writer.sh"
# shellcheck source=checks.sh
source "$here/checks.sh"
[ "$1" = "--dry-run" ] && DRY_RUN=1
: "${FACTORY_REPO:?FACTORY_REPO is required}"
RELAY_URL=${RELAY_URL:-https://relay.kmverburg.nl}
HEALTH_PROJECT=${HEALTH_PROJECT:-Factory}
WRANGLER_CONFIG=${WRANGLER_CONFIG:-$ROOT/relay/wrangler.jsonc}
APPS_FILE=${APPS_FILE:-$ROOT/agents/scout/apps.json}
TODAY=${HEALTH_TODAY:-$(date -u +%F)}
LABEL="factory:health"
MAX_STARTS=${HEALTH_MAX_STARTS:-2}
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
RESULTS="$TMP/results.jsonl"; : > "$RESULTS"

# ---------- Run the checks ----------
run_checks() { # $1 = "recheck": only the checks that can be broken (not the notices)
  check_secrets
  check_relay
  check_foreman_settings
  check_public_paths
  if [ -n "$GH_TOKEN" ]; then
    export INSTALLED_REPOS; INSTALLED_REPOS=$(gh api --paginate installation/repositories --jq '.repositories[].full_name' 2>/dev/null) || INSTALLED_REPOS=""
    local repo project worker
    while IFS=$'\t' read -r repo project worker; do
      check_github "$repo"
      check_cloudflare "$repo" "$worker"
      check_access "$repo"
      check_access_settings "$repo"
      check_linear_links "$repo" "$project"
      [ "$1" = recheck ] || check_workflow_warnings "$repo"
    done < <(list_repos)
  else
    echo "No GitHub token: skipped the GitHub, Cloudflare and Linear link checks (the FACTORY_APP secrets check reports why)." >&2
  fi
  [ -z "$GH_TOKEN" ] || check_scheduled_workflows
  if [ -n "$LINEAR_API_KEY" ]; then check_linear_queries; else echo "No LINEAR_API_KEY: skipped the Linear query checks." >&2; fi
}

# The second look at what is broken: a broken result that failed is checked again after a pause. It stays a failure only if it
# fails again; a pass the second time means it was a blip: nothing is filed and an open ticket is left alone (unknown).
second_look() {
  local first=$RESULTS second="$TMP/second.jsonl" merged="$TMP/merged.jsonl"
  jq -e 'select((.level // "broken") == "broken" and (.ok | not))' "$first" >/dev/null || return 0
  echo "Broken: $(jq -r 'select((.level // "broken") == "broken" and (.ok | not)) | .id' "$first" | tr '\n' ' ')- checking again in ${HEALTH_RETRY_DELAY:-300} seconds."
  sleep "${HEALTH_RETRY_DELAY:-300}"
  : > "$second"; RESULTS=$second; run_checks recheck; RESULTS=$first
  jq -c --slurpfile b "$second" '($b | map({key: .id, value: .}) | from_entries) as $s
    | if (.level // "broken") == "broken" and (.ok | not) then
        ($s[.id] // null) as $n
        | if $n != null and ($n.ok | not) then $n
          else {id, title, level, ok: true, unknown: true} end
      else . end' "$first" > "$merged"
  mv "$merged" "$first"
}

# ---------- Report ----------
print_results() {
  jq -r 'if .unknown then "unknown \(.id)" elif .ok then "ok    \(.id)" elif .level == "notice" then "NOTICE \(.id): \(.title)\n\(.message)" else "FAIL  \(.id): \(.title)\n\(.message)" end' "$RESULTS"
}

# $1 = result JSON, $2 = the footer's auto-start line ("Auto-start: <date>", "Auto-start: waiting" or empty). Prints the issue writer's spec for
# the ticket. The footer holds the marker the check finds the ticket by.
ticket_spec() {
  jq -c --arg d "$TODAY" --arg l "$LABEL" --arg a "$2" '
    ("Health check: `\(.id)`\nHealth status: failing (checked \($d))" + (if $a != "" then "\n" + $a else "" end)) as $footer
    | if (.fixer // "koen") == "builder" then
        {title: "Factory health: \(.title)", origin: "Agent", state: "todo", labels: [$l],
         goal: "The daily factory health check (`agents/health/`, see `docs/health-check.md`) found a problem. Fixing it is up to this ticket; the check only reports.\n\n### What is wrong\n\(.message)",
         acceptance: ["\(.fix)", "The daily health check passes again."],
         out_of_scope: ["Other failing checks (they have their own tickets)."],
         footer: $footer}
      else
        {title: "Factory health: \(.title)", origin: "Agent", state: "needs human", assign_owner: true, labels: [$l],
         goal: "The daily factory health check (`agents/health/`, see `docs/health-check.md`) found a problem that only Koen can fix (a secret, an account or a setting outside the repos). The builder does not start on it.\n\n### What is wrong\n\(.message)",
         steps: ["\(.fix)", "Start the *Factory health check* workflow (Actions) or wait for the next daily run: it closes this ticket when the problem is gone."],
         acceptance: ["The daily health check passes again."],
         out_of_scope: ["Other failing checks (they have their own tickets)."],
         footer: $footer}
      end' <<<"$1"
}

# Sets label_id to the id of the health label, creating it once if the team has none; ctx (what issue_write reads) learns about it.
# Called without a subshell, so the variables of report() are updated.
ensure_health_label() {
  label_id=$(linear_ensure_label "$team_id" "$LABEL" "$(jq -c '.team.labels.nodes // []' <<<"$ctx")")
  if [ -n "$label_id" ] && [ -z "$(jq -r --arg l "$LABEL" '[.team.labels.nodes[] | select(.name == $l)][0].id // empty' <<<"$ctx")" ]; then
    ctx=$(jq -c --arg id "$label_id" --arg l "$LABEL" '.team.labels.nodes += [{id: $id, name: $l, parent: null}]' <<<"$ctx")
  fi
}

# $1 = ticket JSON. Succeeds when one of its linked pull requests is open, or when that can't be read (then it is safer not to close it).
has_open_pr() {
  local url state
  while IFS= read -r url; do
    [ -n "$url" ] || continue
    state=$(gh pr view "$url" --json state --jq .state 2>/dev/null) || return 0
    [ "$state" != OPEN ] || return 0
  done < <(jq -r '.attachments[]? | select(test("^https://github\\.com/[^/]+/[^/]+/pull/[0-9]+"))' <<<"$1")
  return 1
}

# $1 = issue uuid, $2 = state id. Warns instead of failing.
set_state_id() {
  linear_gql 'mutation($id: String!, $s: String!) { issueUpdate(id: $id, input: { stateId: $s }) { success } }' \
    "$(jq -n --arg id "$1" --arg s "$2" '{id: $id, s: $s}')" >/dev/null || { echo "::warning::Could not change the state of $1"; return 1; }
}

report() {
  local ctx project_id team_id tickets res id existing closed uuid ident spec body lid label_id todo_id done_id needs_id cutoff count=0 started route state_name auto owner_id run_url prs
  ctx=$(linear_project_context "$HEALTH_PROJECT" 2>/dev/null) || ctx=""
  project_id=$(jq -r '.id // empty' <<<"$ctx" 2>/dev/null); team_id=$(jq -r '.team.id // empty' <<<"$ctx" 2>/dev/null)
  if [ -z "$project_id" ] || [ -z "$team_id" ]; then
    echo "::error::Linear project '$HEALTH_PROJECT' not found or Linear unreachable; the results could not be reported."
    print_results; return 1
  fi
  # Tickets are looked up in the whole team: the builder may have moved one to an app's project.
  tickets=$(linear_health_issues "$team_id") || { echo "::error::Could not read the health tickets"; return 1; }
  todo_id=$(jq -r '[.team.states.nodes[] | select(.type == "unstarted")] | (map(select(.name | ascii_downcase == "todo")) + .)[0].id // empty' <<<"$ctx")
  done_id=$(jq -r '[.team.states.nodes[] | select(.type == "completed")] | (map(select(.name | ascii_downcase == "done")) + .)[0].id // empty' <<<"$ctx")
  needs_id=$(jq -r '[.team.states.nodes[] | select(.name | ascii_downcase == "needs human")][0].id // empty' <<<"$ctx")
  cutoff=$(date -u -d "$TODAY -14 days" +%Y-%m-%d)
  # Automatic starts so far today (earlier runs of today count too).
  started=$(jq --arg m "Auto-start: $TODAY" '[.[] | select(.description | contains($m))] | length' <<<"$tickets")
  run_url=""; [ -z "$GITHUB_RUN_ID" ] || run_url="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-$FACTORY_REPO}/actions/runs/$GITHUB_RUN_ID"

  while IFS= read -r res; do
    id=$(jq -r .id <<<"$res")
    # A notice that is not fine never becomes a ticket (the weekly report lists it); a passing one still closes an old ticket.
    if [ "$(jq -r 'if (.level // "broken") == "notice" and (.ok | not) then 1 else 0 end' <<<"$res")" = 1 ]; then echo "notice '$id': no ticket (listed in the weekly factory report)"; continue; fi
    # An open ticket with the marker, else the latest one closed in the last 14 days.
    existing=$(jq -c --arg m "Health check: \`$id\`" '[.[] | select(.description | contains($m)) | select((.state.type // "") | IN("completed", "canceled") | not)][0] // empty' <<<"$tickets")
    closed=""
    if [ -z "$existing" ]; then
      closed=$(jq -c --arg m "Health check: \`$id\`" --arg c "$cutoff" '[.[] | select(.description | contains($m)) | select(.state.type == "completed" and (.completedAt // "") >= $c)] | sort_by(.completedAt) | last // empty' <<<"$tickets")
      existing=$closed
    fi
    uuid=$(jq -r '.id // empty' <<<"$existing"); ident=$(jq -r '.identifier // empty' <<<"$existing")
    if [ "$(jq -r .ok <<<"$res")" = true ]; then
      # Nothing to look at: no evidence either way, change nothing.
      [ "$(jq -r '.unknown // false' <<<"$res")" != true ] || continue
      # Passed on real evidence: close an open ticket (never one with an open PR: the fix is still on its way).
      [ -n "$uuid" ] && [ -z "$closed" ] || continue
      if has_open_pr "$existing"; then echo "$ident: problem '$id' is gone, but it has an open PR; left open"; continue; fi
      if [ -z "$done_id" ]; then echo "::warning::No Done state found; could not close $ident"; continue; fi
      linear_comment_on_id "$uuid" "✅ The daily health check passed on $TODAY: this problem is gone, so I closed the ticket. If it fails again within 14 days, this ticket is reopened."
      linear_set_description "$uuid" "$(jq -r '.description | sub("Health status: failing[^\n]*"; "Health status: resolved (checked '"$TODAY"')")' <<<"$existing")"
      set_state_id "$uuid" "$done_id" && echo "$ident: problem '$id' is gone, closed"
      continue
    fi
    route=$(jq -r '.fixer // "koen"' <<<"$res")
    spec=$(ticket_spec "$res" ""); body=$(issue_format "$spec")
    if [ -n "$uuid" ]; then
      # Keep the ticket's auto-start line: it is what the 14-day and daily limits are counted from.
      auto=$(jq -r '.description | split("\n") | map(select(startswith("Auto-start: "))) | .[0] // ""' <<<"$existing")
      state_name=$(jq -r '(.state.name // "") | ascii_downcase' <<<"$existing")
      if [ "$route" = builder ] && [ "$auto" = "Auto-start: waiting" ] && [ -z "$closed" ] && [ "$state_name" = todo ] && [ "$started" -lt "$MAX_STARTS" ]; then
        # Waited for a free start: start it now.
        auto="Auto-start: $TODAY"; started=$((started + 1))
        linear_set_state "$ident" "Agent Ready" && echo "$ident: started by itself (it was waiting for a free start today)"
      fi
      [ -z "$auto" ] || body="$body"$'\n'"$auto"
      linear_set_description "$uuid" "$body"
      if [ -n "$closed" ]; then
        # Failing again within 14 days of the closing. A problem the builder already got one automatic start for does not get a second:
        # Needs Human, with both attempts. Problems for Koen go back to Needs Human; anything else back to Todo.
        prs=$(jq -r '(.attachments // []) | map(select(test("/pull/"))) | map("- " + .) | join("\n")' <<<"$existing")
        if { [ "$route" = builder ] && [[ "$auto" == "Auto-start: 20"* ]]; } || [ "$route" != builder ]; then
          if [ -n "$needs_id" ] && set_state_id "$uuid" "$needs_id"; then
            owner_id=$(issue_owner_id 2>/dev/null) || owner_id=""
            if [ -n "$owner_id" ]; then linear_gql 'mutation($id: String!, $a: String!) { issueUpdate(id: $id, input: { assigneeId: $a }) { success } }' \
              "$(jq -n --arg id "$uuid" --arg a "$owner_id" '{id: $id, a: $a}')" >/dev/null || echo "::warning::Could not assign $ident to Koen"; fi
            if [ "$route" = builder ]; then
              linear_comment_on_id "$uuid" "🔁 The daily health check fails again on $TODAY, after the fix of this ticket was merged ($ident, closed less than 14 days ago). One automatic start per problem per 14 days: this needs Koen.
- Attempt 1: $ident, started by itself on ${auto#Auto-start: }${prs:+
$prs}
- Attempt 2: the failing check${run_url:+: $run_url}"
            else
              linear_comment_on_id "$uuid" "🔁 The daily health check fails again on $TODAY (closed less than 14 days ago): reopened instead of a new ticket. This one needs Koen."
            fi
            echo "$ident: failing again '$id', reopened as Needs Human"
          fi
        elif [ -n "$todo_id" ] && set_state_id "$uuid" "$todo_id"; then
          linear_comment_on_id "$uuid" "🔁 The daily health check fails again on $TODAY (closed less than 14 days ago): reopened instead of a new ticket."
          echo "$ident: failing again '$id', reopened"
        fi
      else
        echo "$ident: still failing '$id', updated"
      fi
      # Found by its marker, with or without the label: add the label when it is missing.
      if ! jq -e --arg l "$LABEL" '.labels | index($l)' <<<"$existing" >/dev/null; then
        ensure_health_label; lid=$label_id
        if [ -n "$lid" ]; then
          linear_gql 'mutation($id: String!, $l: String!) { issueAddLabel(id: $id, labelId: $l) { success } }' \
            "$(jq -n --arg id "$uuid" --arg l "$lid" '{id: $id, l: $l}')" >/dev/null || echo "::warning::Could not add label $LABEL to $ident"
        else echo "::warning::Could not find or create label $LABEL"; fi
      fi
      continue
    fi
    local created
    ensure_health_label   # before the ticket, so the first ticket of a new kind gets the label too
    auto=""
    if [ "$route" = builder ]; then
      if [ "$started" -lt "$MAX_STARTS" ]; then auto="Auto-start: $TODAY"; else auto="Auto-start: waiting"; fi
      spec=$(ticket_spec "$res" "$auto")
    fi
    created=$(issue_write "$spec" "$ctx" 2>/dev/null | sed -n 's/^created //p') || created=""
    if [ -n "$created" ]; then
      echo "created $created for '$id'"; count=$((count + 1))
      if [ "$auto" = "Auto-start: $TODAY" ]; then
        read -r ident _ <<<"$created"
        started=$((started + 1))
        linear_set_state "$ident" "Agent Ready" && echo "$ident: started by itself ($started of $MAX_STARTS today)"
      elif [ -n "$auto" ]; then echo "$created: waits for a free start (already $started of $MAX_STARTS today)"; fi
    else echo "::error::Could not create the ticket for '$id'"; FAILED=1; fi
  done < <(jq -c . "$RESULTS")
  return "${FAILED:-0}"
}

run_checks
second_look
print_results
failures=$(jq -s '[.[] | select(.ok | not)] | length' "$RESULTS")
echo "$failures of $(jq -s length "$RESULTS") checks failed."
if [ -n "$DRY_RUN" ]; then echo "Dry run: no tickets created or updated."; exit 0; fi
report
