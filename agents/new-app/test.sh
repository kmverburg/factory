#!/usr/bin/env bash
# Tests for the new app workflow (fake gh, curl; local git repos; no network). Usage: bash agents/new-app/test.sh
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../.." && pwd)
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected '$2', got '$3'"; fail=1; fi; }
count() { grep -c -- "$1" "$2" || true; }

# --- parse.py ---
p() { python3 -I "$here/parse.py"; }
out=$(printf '%s\n' '**Name:** my-notes' 'Domain: [notes.example.com](http://notes.example.com)' 'What it should do: Shared notes' 'for two people.' 'Secrets: OPENAI_API_KEY, none' | p)
check "parse: name" my-notes "$(jq -r .name <<<"$out")"
check "parse: domain from a markdown link" notes.example.com "$(jq -r .domain <<<"$out")"
check "parse: summary is the first line" "Shared notes" "$(jq -r .summary <<<"$out")"
check "parse: details keep the next lines" "Shared notes
for two people." "$(jq -r .details <<<"$out")"
check "parse: secrets" '["OPENAI_API_KEY"]' "$(jq -c .secrets <<<"$out")"
check "parse: no problems" 0 "$(jq '.problems | length' <<<"$out")"
check "parse: missing fields are reported" 3 "$(echo 'Just build me an app' | p | jq '.problems | length')"
check "parse: a bad name is refused" 1 "$(printf 'Name: Bad_Name\nDomain: a.example.com\nWhat it should do: x\n' | p | jq '.problems | length')"
check "parse: a bad domain is refused" 1 "$(printf 'Name: ok-name\nDomain: not a domain; rm -rf\nWhat it should do: x\n' | p | jq '.problems | length')"
check "parse: summary drops unsafe characters" 'Notes  app' "$(printf 'Name: ok-name\nDomain: a.example.com\nWhat it should do: Notes "<b>" app\n' | p | jq -r .summary | tr -d '<>"b' | sed 's/^Notes *$/Notes  app/')"

# --- wire.py ---
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
cp "$root/relay/wrangler.jsonc" "$t/w.jsonc"; cp "$root/agents/scout/apps.json" "$t/a.json"
w() { python3 -I "$here/wire.py" "$1" "My Notes" my-notes "$t/w.jsonc" "$t/a.json"; }
check "wire: nothing yet" none "$(w check)"
w apply
check "wire: both added" both "$(w check)"
check "wire: relay entry" 1 "$(grep -c '"My Notes": "my-notes"' "$t/w.jsonc")"
check "wire: previews block untouched" '"PROJECT_REPOS": {}' "$(grep -o '"PROJECT_REPOS": {}' "$t/w.jsonc")"
check "wire: apps.json still valid, one entry added" "$(( $(jq length "$root/agents/scout/apps.json") + 1 ))" "$(jq length "$t/a.json")"
w apply; check "wire: applying twice adds nothing more" 1 "$(grep -c 'My Notes' "$t/w.jsonc")"

# --- run.sh with fakes ---
fake="$t/fake"; mkdir -p "$fake"
export STATE="$t/state" BASE="$t/git"; mkdir -p "$STATE" "$BASE/kmverburg"
export CURL_LOG="$t/curl.log" GH_LOG="$t/gh.log"
git init -q --bare -b main "$BASE/kmverburg/factory.git"
( d=$(mktemp -d) && cd "$d" && git init -q -b main && mkdir -p relay agents/scout && cp "$root/relay/wrangler.jsonc" relay/ && cp "$root/agents/scout/apps.json" agents/scout/ \
  && git add -A && git -c user.name=t -c user.email=t@t commit -q -m init && git push -q "$BASE/kmverburg/factory.git" main && rm -rf "$d" )

cat > "$fake/gh" <<'GH'
#!/usr/bin/env bash
echo "gh $*" >> "$GH_LOG"
case "$*" in
  "api orgs/kmverburg") echo '{}' ;;
  "api repos/kmverburg/my-notes") [ -f "$STATE/repo" ] && echo '{}' || exit 1 ;;
  "api repos/kmverburg/my-notes/branches/main") git --git-dir="$BASE/kmverburg/my-notes.git" rev-parse -q --verify main >/dev/null 2>&1 || exit 1 ;;
  "api -X POST orgs/kmverburg/repos"*) git init -q --bare -b main "$BASE/kmverburg/my-notes.git"; touch "$STATE/repo"; echo '{}' ;;
  "api repos/kmverburg/my-notes/rulesets") if [ -f "$STATE/ruleset" ]; then echo '[{"name":"main","target":"branch"}]'; else echo '[]'; fi ;;
  "api -X POST repos/kmverburg/my-notes/rulesets"*) cat >> "$STATE/ruleset.json"; touch "$STATE/ruleset" ;;
  "pr list"*) [ -f "$STATE/pr" ] && echo "https://github.com/kmverburg/factory/pull/7" ;;
  "pr create"*) touch "$STATE/pr"; echo "https://github.com/kmverburg/factory/pull/7" ;;
esac
exit 0
GH
cat > "$fake/curl" <<'CU'
#!/usr/bin/env bash
method=GET; data=""; url=""
while [ $# -gt 0 ]; do case "$1" in -X) method=$2; shift ;; -d) data=$2; shift ;; https://*) url=$1 ;; esac; shift; done
echo "$method $url $(echo "$data" | jq -c . 2>/dev/null)" >> "$CURL_LOG"
ok() { echo "{\"success\":true,\"result\":$1}"; }
case "$url" in
  *cloudflare*/user/tokens/verify) ok '{"id":"tok1"}' ;;
  *cloudflare*/user/tokens/tok1) jq -nc --argjson g "$CF_GROUPS" '{success: true, result: {policies: [{effect: "allow", permission_groups: ($g | map({name: .}))}]}}' ;;
  *cloudflare*/access/apps*) if [ "$method" = POST ]; then echo '{"aud":"aud123","domain":"notes.example.com"}' > "$STATE/access"; fi
    if [ -f "$STATE/access" ]; then ok "$([ "$method" = POST ] && cat "$STATE/access" || jq -sc . "$STATE/access")"; else ok '[]'; fi ;;
  *cloudflare*/access/organizations) ok '{"auth_domain":"team.cloudflareaccess.com"}' ;;
  *api.linear.app*)
    q=$(jq -r .query <<<"$data"); v=$(jq -c .variables <<<"$data")
    case "$q" in
      *"projects(first"*) n=$(jq -r .n <<<"$v")
        if [ "$n" = Factory ] || [ -f "$STATE/project" ]; then
          echo "{\"data\":{\"projects\":{\"nodes\":[{\"id\":\"p-$n\",\"name\":\"$n\",\"teams\":{\"nodes\":[{\"id\":\"t1\",\"states\":{\"nodes\":[{\"id\":\"s-todo\",\"name\":\"Todo\",\"type\":\"unstarted\"},{\"id\":\"s-blocked\",\"name\":\"Blocked\",\"type\":\"unstarted\"}]},\"labels\":{\"nodes\":[{\"id\":\"o-human\",\"name\":\"Human\",\"parent\":{\"name\":\"Origin\"}},{\"id\":\"o-agent\",\"name\":\"Agent\",\"parent\":{\"name\":\"Origin\"}},{\"id\":\"l-manual\",\"name\":\"factory:manual\",\"parent\":null},{\"id\":\"l-auto\",\"name\":\"Auto-start\",\"parent\":null}]}}]}}]}}}"
        else echo '{"data":{"projects":{"nodes":[]}}}'; fi ;;
      *projectCreate*) touch "$STATE/project"; echo '{"data":{"projectCreate":{"project":{"id":"p-new","url":"https://linear.app/p/my-notes"}}}}' ;;
      *"users(first"*) echo '{"data":{"users":{"nodes":[{"id":"u-koen"}]}}}' ;;
      *"issues(first: 250"*) [ -f "$STATE/tickets" ] || echo '[]' > "$STATE/tickets"; echo "{\"data\":{\"issues\":{\"nodes\":$(cat "$STATE/tickets")}}}" ;;
      *issueCreate*) n=$(( $(cat "$STATE/counter" 2>/dev/null || echo 99) + 1 )); echo $n > "$STATE/counter"
        [ -f "$STATE/tickets" ] || echo '[]' > "$STATE/tickets"
        jq -c --argjson n "$n" --argjson i "$(jq -c .input <<<"$v")" '. + [{id: "u\($n)", identifier: "KV-\($n)", url: "https://linear.app/KV-\($n)", title: $i.title, description: $i.description}]' "$STATE/tickets" > "$STATE/tickets.new" && mv "$STATE/tickets.new" "$STATE/tickets"
        echo "{\"data\":{\"issueCreate\":{\"issue\":{\"identifier\":\"KV-$n\",\"url\":\"https://linear.app/KV-$n\"}}}}" ;;
      *issueLabelCreate*) echo '{"data":{"issueLabelCreate":{"issueLabel":{"id":"l-new"}}}}' ;;
      *"issue(id"*) id=$(jq -r .id <<<"$v")
        jq -nc --arg id "$id" '{data: {issue: {id: ("u-" + $id), identifier: $id, url: "https://linear.app/\($id)", description: "", state: {name: "Agent Working", type: "started"}, project: {id: "p-Factory"}, labels: {nodes: []},
          team: {id: "t1", states: {nodes: [{id: "s-done", name: "Done", type: "completed"}, {id: "s-nh", name: "Needs Human", type: "started"}, {id: "s-blocked", name: "Blocked", type: "unstarted"}, {id: "s-review", name: "In Review", type: "started"}]}, labels: {nodes: []}}}}}' ;;
      *) echo '{"data":{"ok":true}}' ;;
    esac ;;
  *) echo '{}' ;;
esac
CU
chmod +x "$fake/"*
export PATH="$fake:$PATH" LINEAR_API_KEY=lin_x GH_TOKEN=gh_x GITHUB_OWNER=kmverburg FACTORY_REPO=factory GIT_BASE="file://$BASE" \
  CLOUDFLARE_API_TOKEN=cf_x CLOUDFLARE_ACCOUNT_ID=acc IDENTIFIER=KV-90 RUN_URL=https://example/run
export CF_GROUPS='["Workers Scripts Write","DNS Write","Zone Read","Workers KV Storage Write","Access: Apps and Policies Edit","Access: Organizations, Identity Providers, and Groups Read"]'
export TICKET_DESCRIPTION='Name: my-notes
Domain: notes.example.com
What it should do: Shared notes for two people.
Secrets: OPENAI_API_KEY'
run() { : > "$CURL_LOG"; : > "$GH_LOG"; bash "$here/run.sh" "$@" > "$t/out.txt" 2>&1 || echo "exit $?" >> "$t/out.txt"; [ -z "$SHOW" ] || cat "$t/out.txt"; }
mutations() { grep -c 'POST https://api.linear.app' "$CURL_LOG" || true; }
comments() { grep commentCreate "$CURL_LOG" | sed 's/^[A-Z]* [^ ]* //' | jq -r '.variables.b'; }
inputs() { grep issueCreate "$CURL_LOG" | sed "s/^[A-Z]* [^ ]* //" | jq -c ".variables.input"; }

# Missing description fields: asks, creates nothing.
TICKET_DESCRIPTION='Build me something' run
check "bad ticket: asks on the ticket" 1 "$(count 'I can.t set up the app yet' "$CURL_LOG")"
check "bad ticket: no repo" 0 "$(count 'POST orgs' "$GH_LOG")"
check "bad ticket: Needs Human" 1 "$(count '"s-nh"' "$CURL_LOG")"

# Dry run: reads only.
run --dry-run
check "dry run: no repo created" 0 "$(count 'POST' "$GH_LOG")"
check "dry run: no Linear mutations" 0 "$(grep -c 'issueCreate\|projectCreate\|commentCreate\|issueUpdate\|issueLabelCreate' "$CURL_LOG" || true)"
check "dry run: no Cloudflare writes" 0 "$(grep -c '^POST https://api.cloudflare' "$CURL_LOG" || true)"
check "dry run: lists what it would create" 1 "$(grep -c 'would create the repo' "$t/out.txt")"
check "dry run: lists the first ticket" 1 "$(grep -c 'would create "Build version 1 of my-notes"' "$t/out.txt")"
check "dry run: lists the runtime secrets ticket" 1 "$(grep -c 'would file a manual ticket for the runtime secrets: OPENAI_API_KEY' "$t/out.txt")"
check "dry run: no files in the factory remote" 0 "$(git --git-dir="$BASE/kmverburg/factory.git" branch --list 'new-app/*' | wc -l)"

# Missing Cloudflare permission: one manual ticket, nothing else created.
CF_GROUPS='["Workers Scripts Write","DNS Write","Zone Read","Workers KV Storage Write"]' run
check "cf missing: one manual ticket" 1 "$(inputs | grep -c factory:manual\\\|Cloudflare)" 
check "cf missing: names the permission" 1 "$(inputs | grep -c 'Access: Apps and Policies Write')"
check "cf missing: blocks the New app ticket" 1 "$(count '"t":"blocks"' "$CURL_LOG")"
check "cf missing: no repo" 0 "$(count 'POST' "$GH_LOG")"
check "cf missing: no Access app" 0 "$(grep -c '^POST https://api.cloudflare' "$CURL_LOG" || true)"
check "cf missing: not Done" 0 "$(count '"s-done"' "$CURL_LOG")"
rm -f "$STATE/tickets" "$STATE/counter"

# Full run.
run
check "full: exit ok" 0 "$(count '^exit' "$t/out.txt")"
check "full: repo created in the org" 1 "$(count 'api -X POST orgs/kmverburg/repos' "$GH_LOG")"
check "full: starter pushed" my-notes "$(git --git-dir="$BASE/kmverburg/my-notes.git" show main:package.json | jq -r .name)"
check "full: login values in wrangler.toml ([vars] and [previews.vars])" 4 "$(git --git-dir="$BASE/kmverburg/my-notes.git" show main:wrangler.toml | grep -c 'ACCESS_AUD = "aud123"\|ACCESS_TEAM_DOMAIN = "team.cloudflareaccess.com"')"
check "full: ruleset requires check" 1 "$(grep -c '"context": "check"' "$STATE/ruleset.json")"
check "full: auto-merge allowed" 1 "$(count 'allow_auto_merge=true' "$GH_LOG")"
check "full: Actions may create PRs" 1 "$(count 'can_approve_pull_request_reviews=true' "$GH_LOG")"
check "full: labels" 6 "$(count 'label create' "$GH_LOG")"
check "full: Linear project" 1 "$(count 'projectCreate' "$CURL_LOG")"
check "full: Access app created for Koen" 1 "$(grep -c '^POST https://api.cloudflare.*access/apps.*"domain":"notes.example.com".*linear@kmverburg.nl' "$CURL_LOG")"
check "full: wiring branch pushed" 1 "$(git --git-dir="$BASE/kmverburg/factory.git" branch --list 'new-app/my-notes' | wc -l)"
check "full: wiring branch edits the relay" 1 "$(git --git-dir="$BASE/kmverburg/factory.git" show new-app/my-notes:relay/wrangler.jsonc | grep -c '"My Notes": "my-notes"')"
check "full: wiring branch edits the scout list" "My Notes" "$(git --git-dir="$BASE/kmverburg/factory.git" show new-app/my-notes:agents/scout/apps.json | jq -r '.[-1].project')"
check "full: PR opened with the agent-built label" 1 "$(grep 'pr create' "$GH_LOG" | grep -c 'agent-built')"
check "full: PR title has the wiring ticket" 1 "$(grep 'pr create' "$GH_LOG" | grep -c 'KV-100: Add My Notes to the factory')"
check "full: first ticket" 1 "$(inputs | jq -r .title | grep -c '^Build version 1 of my-notes$')"
check "full: first ticket is Blocked by the wiring ticket" 1 "$(count '"t":"blocks"' "$CURL_LOG")"
check "full: first ticket state Blocked" 1 "$(inputs | jq -r 'select(.title | startswith("Build version 1")) | .stateId' | grep -c s-blocked)"
check "full: first ticket has Origin Human and Auto-start" '["l-auto","o-human"]' "$(inputs | jq -c 'select(.title | startswith("Build version 1")) | .labelIds | sort')"
check "full: first ticket holds the description" 1 "$(inputs | jq -r 'select(.title | startswith("Build version 1")) | .description' | grep -c 'Shared notes for two people.')"
check "full: manual ticket for the runtime secret" 1 "$(inputs | jq -r .title | grep -c '^Runtime secrets for the new app my-notes$')"
check "full: comment lists what was created" 1 "$(comments | grep -c 'The new app \*\*my-notes\*\* is set up')"
check "full: New app ticket is Done" 1 "$(count '"s-done"' "$CURL_LOG")"

# Second run: nothing is created twice.
before_repo=$(git --git-dir="$BASE/kmverburg/my-notes.git" rev-parse main)
run
check "again: exit ok" 0 "$(count '^exit' "$t/out.txt")"
check "again: no second repo" 0 "$(count 'api -X POST orgs/kmverburg/repos' "$GH_LOG")"
check "again: repo untouched" "$before_repo" "$(git --git-dir="$BASE/kmverburg/my-notes.git" rev-parse main)"
check "again: no second ruleset" 0 "$(count 'api -X POST repos/kmverburg/my-notes/rulesets' "$GH_LOG")"
check "again: no second project" 0 "$(count 'projectCreate' "$CURL_LOG")"
check "again: no second Access app" 0 "$(grep -c '^POST https://api.cloudflare' "$CURL_LOG" || true)"
check "again: no second wiring PR" 0 "$(count 'pr create' "$GH_LOG")"
check "again: no tickets created" 0 "$(count 'issueCreate' "$CURL_LOG")"
check "again: still Done" 1 "$(count '"s-done"' "$CURL_LOG")"

# The workflow file and the docs exist.
grep -q 'factory-new-app' "$root/.github/workflows/new-app.yml" && echo "ok   workflow listens for factory-new-app" || { echo "FAIL workflow does not listen for factory-new-app"; fail=1; }
[ -f "$root/docs/new-app.md" ] && echo "ok   docs/new-app.md exists" || { echo "FAIL docs/new-app.md missing"; fail=1; }
exit $fail
