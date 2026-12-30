#!/usr/bin/env bash
# Tests for the new app workflow (fake gh, curl; local git repos; no network). Usage: bash agents/new-app/test.sh
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../.." && pwd)
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected '$2', got '$3'"; fail=1; fi; }
count() { grep -c -- "$1" "$2" || true; }

# --- parse.py ---
p() { python3 -I "$here/parse.py"; }
LONG='A small shared notes app for two people: create, edit and delete notes, search them by title and text, pin the important ones to the top, and keep a short history of changes per note.'
out=$(printf '%s\n' '**Name:** my-notes' 'Domain: [notes.example.com](http://notes.example.com)' 'What it should do: Shared notes' "$LONG" 'Secrets: OPENAI_API_KEY, none' | p)
check "parse: name" my-notes "$(jq -r .name <<<"$out")"
check "parse: domain from a markdown link" notes.example.com "$(jq -r .domain <<<"$out")"
check "parse: summary is the first line" "Shared notes" "$(jq -r .summary <<<"$out")"
check "parse: details keep the next lines" "Shared notes
$LONG
Secrets: OPENAI_API_KEY, none" "$(jq -r .details <<<"$out")"
check "parse: secrets" '["OPENAI_API_KEY"]' "$(jq -c .secrets <<<"$out")"
check "parse: no problems" 0 "$(jq '.problems | length' <<<"$out")"
check "parse: missing fields are reported" 3 "$(echo 'Just build me an app' | p | jq '.problems | length')"
check "parse: a bad name is refused" 1 "$(printf 'Name: Bad_Name\nDomain: a.example.com\nWhat it should do: '"$LONG"'\n' | p | jq '.problems | length')"
check "parse: a bad domain is refused" 1 "$(printf 'Name: ok-name\nDomain: not a domain; rm -rf\nWhat it should do: '"$LONG"'\n' | p | jq '.problems | length')"
# full description: fields are dropped, sections, lists and links stay, Agent notes are left out
full=$(printf '%s\n' 'Name: foreman' 'Domain: foreman.example.com' 'Repo: foreman' 'Visibility: private' 'What it should do: app to monitor the software factory' '' '## What it should do' 'Show runs, see [KV-92](https://linear.app/koenv/issue/KV-92/new-app) and the weekly numbers for every app so Koen sees at once what the factory is doing and where it is stuck today.' '' '## Version 1' '- a list of recent runs per app' '- a page per ticket' '' '## Out of scope' 'Editing tickets.' '' '+++ Agent notes' 'Secret hint: read the starter first.' '+++' | p)
d=$(jq -r .details <<<"$full")
check "parse full: no problems" 0 "$(jq '.problems | length' <<<"$full")"
check "parse full: sections passed on" 3 "$(grep -c '^## ' <<<"$d")"
check "parse full: list passed on" 1 "$(grep -c '^- a page per ticket' <<<"$d")"
check "parse full: link stays a link" 1 "$(grep -c '\[KV-92\](https://linear.app/koenv/issue/KV-92/new-app)' <<<"$d")"
check "parse full: fields dropped" 0 "$(grep -ciE '^(name|domain|repo|visibility):' <<<"$d")"
check "parse full: agent notes left out" 0 "$(grep -c -i 'agent notes\|read the starter' <<<"$d")"
check "parse full: summary from the short line" "app to monitor the software factory" "$(jq -r .summary <<<"$full")"
short=$(printf 'Name: ok-name\nDomain: a.example.com\nWhat it should do: %s\n' "$LONG" | p)
check "parse short line only: used as is" "$LONG" "$(jq -r .details <<<"$short")"
thin=$(printf 'Name: ok-name\nDomain: a.example.com\nWhat it should do: app to monitor the software factory\n' | p)
check "parse thin: asks for more" 1 "$(jq '.problems | length' <<<"$thin")"
check "parse thin: says what to add" 1 "$(jq -r '.problems[0]' <<<"$thin" | grep -c 'more words')"
check "parse agent notes heading: left out" 0 "$(printf 'Name: ok-name\nDomain: a.example.com\n%s\n## Agent notes\nhidden\n## Out of scope\nnone\n' "$LONG" | p | jq -r .details | grep -c hidden)"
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
  "api repos/kmverburg/my-notes") if [ -f "$STATE/private" ]; then echo '{"private":true}'; elif [ -f "$STATE/repo" ]; then echo '{"private":false}'; else exit 1; fi ;;
  "api repos/kmverburg/my-notes/branches/main") git --git-dir="$BASE/kmverburg/my-notes.git" rev-parse -q --verify main >/dev/null 2>&1 || exit 1 ;;
  "api -X POST orgs/kmverburg/repos"*) if [ -n "$FAKE_GH_CREATE_FAIL" ]; then echo '{"message":"Resource not accessible by integration","status":"403"}'; echo "gh: Resource not accessible by integration (HTTP 403)" >&2; exit 1; fi
    git init -q --bare -b main "$BASE/kmverburg/my-notes.git"; touch "$STATE/repo"; case "$*" in *private=true*) touch "$STATE/private" ;; esac; echo '{}' ;;
  "api repos/kmverburg/my-notes/rulesets") if [ -f "$STATE/ruleset" ]; then echo '[{"name":"main","target":"branch"}]'; else echo '[]'; fi ;;
  "api -X POST repos/kmverburg/my-notes/rulesets"*) cat >> "$STATE/ruleset.json"; touch "$STATE/ruleset" ;;
  "pr list -R kmverburg/my-notes "*) [ -f "$STATE/pr-app" ] && echo "https://github.com/kmverburg/my-notes/pull/3" ;;
  "pr create -R kmverburg/my-notes "*) touch "$STATE/pr-app"; echo "https://github.com/kmverburg/my-notes/pull/3" ;;
  "pr list"*) if [ -f "$STATE/pr" ]; then jq -nc --arg h "$(cat "$STATE/pr")" '[{url: "https://github.com/kmverburg/factory/pull/7", headRefName: $h}]'; else echo '[]'; fi ;;
  "pr create"*) all="$*"; b=${all#*--head }; echo "${b%% *}" > "$STATE/pr"; echo "https://github.com/kmverburg/factory/pull/7" ;;
esac
exit 0
GH
cat > "$fake/curl" <<'CU'
#!/usr/bin/env bash
method=GET; data=""; url=""; want_status=0
while [ $# -gt 0 ]; do case "$1" in -X) method=$2; shift ;; -d) data=$2; shift ;; -w) want_status=1; shift ;; https://*) url=$1 ;; esac; shift; done
status=200
if [ "$method" = POST ] && [[ "$url" == *cloudflare*/access/apps* ]] && [ -n "$FAKE_ACCESS_POST_STATUS" ]; then
  echo "$method $url $(echo "$data" | jq -c . 2>/dev/null)" >> "$CURL_LOG"
  printf '%s' "$FAKE_ACCESS_POST_BODY"; [ "$want_status" = 0 ] || printf '\n%s' "$FAKE_ACCESS_POST_STATUS"; exit 0
fi
if [[ "$url" == *cloudflare*/user/tokens/tok1 ]] && [ -n "$FAKE_TOKEN_READ_FAIL" ]; then
  echo "$method $url" >> "$CURL_LOG"
  printf '%s' '{"success":false,"errors":[{"code":9109,"message":"Unauthorized to access requested resource"}]}'; [ "$want_status" = 0 ] || printf '\n403'; exit 0
fi
[ "$want_status" = 0 ] || trap 'printf "\n%s" "$status"' EXIT
echo "$method $url $(echo "$data" | jq -c . 2>/dev/null)" >> "$CURL_LOG"
ok() { echo "{\"success\":true,\"result\":$1}"; }
case "$url" in
  *cloudflare*/user/tokens/verify) ok '{"id":"tok1"}' ;;
  *cloudflare*/user/tokens/tok1) jq -nc --argjson g "$CF_GROUPS" '{success: true, result: {policies: [{effect: "allow", permission_groups: ($g | map({name: .}))}]}}' ;;
  *cloudflare*/access/policies*)
    [ -f "$STATE/policies" ] || echo '[]' > "$STATE/policies"
    if [ "$method" = POST ]; then jq -c --argjson d "$data" '. + [$d + {id: "pol1", reusable: true}]' "$STATE/policies" > "$STATE/policies.new" && mv "$STATE/policies.new" "$STATE/policies"; ok '{"id":"pol1"}'
    else ok "$(cat "$STATE/policies")"; fi ;;
  *cloudflare*/access/apps/*/policies/*) ok '{}' ;;
  *cloudflare*/access/apps/app-n) if [ "$method" = PUT ]; then echo "$data" > "$STATE/access"; fi; ok "$(cat "$STATE/access")" ;;
  *cloudflare*/access/apps*) if [ "$method" = POST ]; then jq -nc --argjson d "$data" '{id: "app-n", aud: "aud123", domain: $d.domain, policies: $d.policies}' > "$STATE/access"; fi
    BP='{"id":"app-bp","name":"Backpack","domain":"backpack.example.com","aud":"bpaud","policies":[{"id":"bp-pol","name":"Koen","decision":"allow","reusable":false,"include":[{"email_domain":{"domain":"example.com"}},{"email":{"email":"koen@example.com"}}],"exclude":[],"require":[]}]}'
    if [ "$method" = POST ]; then ok "$(cat "$STATE/access")"; elif [ -f "$STATE/access" ]; then ok "[$BP,$(cat "$STATE/access")]"; else ok "[$BP]"; fi ;;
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
      *"includeArchived: true"*) [ -f "$STATE/tickets" ] || echo '[]' > "$STATE/tickets"; m=$(jq -r .m <<<"$v")
        echo "{\"data\":{\"issues\":{\"nodes\":$(jq -c --arg m "$m" 'map(select(.description | contains($m)) | . + {state: {name: (.status // "Todo")}})' "$STATE/tickets")}}}" ;;
      *"issues(first: 250"*) [ -f "$STATE/tickets" ] || echo '[]' > "$STATE/tickets"; echo "{\"data\":{\"issues\":{\"nodes\":$(cat "$STATE/tickets")}}}" ;;
      *issueCreate*) n=$(( $(cat "$STATE/counter" 2>/dev/null || echo 99) + 1 )); echo $n > "$STATE/counter"
        [ -f "$STATE/tickets" ] || echo '[]' > "$STATE/tickets"
        jq -c --argjson n "$n" --argjson i "$(jq -c .input <<<"$v")" '. + [{id: "u\($n)", identifier: "KV-\($n)", url: "https://linear.app/KV-\($n)", title: $i.title, description: $i.description}]' "$STATE/tickets" > "$STATE/tickets.new" && mv "$STATE/tickets.new" "$STATE/tickets"
        echo "{\"data\":{\"issueCreate\":{\"issue\":{\"identifier\":\"KV-$n\",\"url\":\"https://linear.app/KV-$n\"}}}}" ;;
      *issueUpdate*) [ "$(jq -r '.s // empty' <<<"$v")" != s-nh ] || touch "$STATE/nh-$(jq -r .id <<<"$v")"; echo '{"data":{"issueUpdate":{"success":true}}}' ;;
      *issueLabelCreate*) echo '{"data":{"issueLabelCreate":{"issueLabel":{"id":"l-new"}}}}' ;;
      *"issue(id"*) id=$(jq -r .id <<<"$v")
        st="Agent Working"; [ ! -f "$STATE/nh-u-$id" ] || st="Needs Human"
        jq -nc --arg id "$id" --arg st "$st" '{data: {issue: {id: ("u-" + $id), identifier: $id, url: "https://linear.app/\($id)", description: "", state: {name: $st, type: "started"}, project: {id: "p-Factory"}, labels: {nodes: []},
          team: {id: "t1", states: {nodes: [{id: "s-done", name: "Done", type: "completed"}, {id: "s-nh", name: "Needs Human", type: "started"}, {id: "s-blocked", name: "Blocked", type: "unstarted"}, {id: "s-review", name: "In Review", type: "started"}]}, labels: {nodes: []}}}}}' ;;
      *) echo '{"data":{"ok":true}}' ;;
    esac ;;
  *) echo '{}' ;;
esac
CU
chmod +x "$fake/"*
export PATH="$fake:$PATH" LINEAR_API_KEY=lin_x GH_TOKEN=gh_x GITHUB_OWNER=kmverburg FACTORY_REPO=factory GIT_BASE="file://$BASE" \
  CLOUDFLARE_API_TOKEN=cfut_secretvalueXYZ1 CLOUDFLARE_ACCOUNT_ID=acc IDENTIFIER=KV-90 RUN_URL=https://example/run
export CF_GROUPS='["Workers Scripts Write","DNS Write","Zone Read","Workers KV Storage Write","Access: Apps and Policies Edit","Access: Organizations, Identity Providers, and Groups Read"]'
export TICKET_DESCRIPTION='Name: my-notes
Domain: notes.example.com
What it should do: Shared notes for two people.

## Version 1
Create, edit and delete notes, search them by title and text, pin the important ones to the top, and keep a short history of changes per note, as described in [KV-92](https://linear.app/koenv/issue/KV-92/x).
Secrets: OPENAI_API_KEY'
run() { : > "$CURL_LOG"; : > "$GH_LOG"; bash "$here/run.sh" "$@" > "$t/out.txt" 2>&1 || echo "exit $?" >> "$t/out.txt"; [ -z "$SHOW" ] || cat "$t/out.txt"; }
mutations() { grep -c 'POST https://api.linear.app' "$CURL_LOG" || true; }
last_comment() { grep commentCreate "$CURL_LOG" | sed 's/^[A-Z]* [^ ]* //' | jq -rs 'map(.variables.b | select(test("The new app|Setting up|stopped"))) | last // ""'; }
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
check "dry run: no files in the factory remote" 0 "$(git --git-dir="$BASE/kmverburg/factory.git" branch --list '*new-app*' | wc -l)"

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
check "full: repo created public by default" 1 "$(count 'api -X POST orgs/kmverburg/repos.*private=false' "$GH_LOG")"
check "full: starter pushed" my-notes "$(git --git-dir="$BASE/kmverburg/my-notes.git" show main:package.json | jq -r .name)"
check "full: login values in wrangler.toml ([vars] and [previews.vars])" 4 "$(git --git-dir="$BASE/kmverburg/my-notes.git" show main:wrangler.toml | grep -c 'ACCESS_AUD = "aud123"\|ACCESS_TEAM_DOMAIN = "team.cloudflareaccess.com"')"
check "full: ruleset requires check" 1 "$(grep -c '"context": "check"' "$STATE/ruleset.json")"
check "full: auto-merge allowed" 1 "$(count 'allow_auto_merge=true' "$GH_LOG")"
check "full: Actions may create PRs" 1 "$(count 'can_approve_pull_request_reviews=true' "$GH_LOG")"
check "full: labels" 6 "$(count 'label create' "$GH_LOG")"
check "full: Linear project" 1 "$(count 'projectCreate' "$CURL_LOG")"
check "full: reusable policy created from Backpack's rules" 1 "$(grep -c '^POST https://api.cloudflare.*access/policies.*"name":"Factory apps".*"decision":"allow".*"email":"koen@example.com"' "$CURL_LOG")"
check "full: policy is created before the app" 1 "$(grep '^POST https://api.cloudflare' "$CURL_LOG" | head -1 | grep -c 'access/policies')"
check "full: Access app created with the standard policy, no app-specific one" 1 "$(grep -c '^POST https://api.cloudflare.*access/apps.*"domain":"notes.example.com".*"policies":\["pol1"\]' "$CURL_LOG")"
check "full: nobody is let in by an app-specific email" 0 "$(grep '^POST https://api.cloudflare.*access/apps' "$CURL_LOG" | grep -c 'linear@kmverburg.nl')"
check "full: OWNER_EMAIL not used for Access" 0 "$(grep -c 'ACCESS_EMAIL' "$here/run.sh" || true)"
check "full: wiring branch pushed" 1 "$(git --git-dir="$BASE/kmverburg/factory.git" branch --list 'kv-100-new-app-my-notes' | wc -l)"
check "full: wiring branch edits the relay" 1 "$(git --git-dir="$BASE/kmverburg/factory.git" show kv-100-new-app-my-notes:relay/wrangler.jsonc | grep -c '"My Notes": "my-notes"')"
check "full: wiring branch edits the scout list" "My Notes" "$(git --git-dir="$BASE/kmverburg/factory.git" show kv-100-new-app-my-notes:agents/scout/apps.json | jq -r '.[-1].project')"
check "full: wiring branch starts with the ticket number" 1 "$(grep 'pr create' "$GH_LOG" | grep -c -- '--head kv-100-new-app-my-notes ')"
check "full: wiring ticket goes to Needs Human" 1 "$(grep issueUpdate "$CURL_LOG" | grep '"u-KV-100"' | grep -c s-nh)"
check "full: wiring ticket is assigned to Koen" 1 "$(grep issueUpdate "$CURL_LOG" | grep -c '"a":"u-koen"')"
check "full: wiring ticket is never put in In Review" 0 "$(grep issueUpdate "$CURL_LOG" | grep -c s-review)"
check "full: wiring ticket comment says what to decide and to approve" 1 "$(comments | grep -c 'Koen, decide: should My Notes be added to the factory.*Comment `approve`')"
check "full: PR opened with the agent-built label" 1 "$(grep 'pr create' "$GH_LOG" | grep -c 'agent-built')"
check "full: PR title has the wiring ticket" 1 "$(grep 'pr create' "$GH_LOG" | grep -c 'KV-100: Add My Notes to the factory')"
check "full: first ticket" 1 "$(inputs | jq -r .title | grep -c '^Build version 1 of my-notes$')"
check "full: first ticket is Blocked by the wiring ticket" 1 "$(count '"t":"blocks"' "$CURL_LOG")"
check "full: first ticket state Blocked" 1 "$(inputs | jq -r 'select(.title | startswith("Build version 1")) | .stateId' | grep -c s-blocked)"
check "full: first ticket has Origin Human and Auto-start" '["l-auto","o-human"]' "$(inputs | jq -c 'select(.title | startswith("Build version 1")) | .labelIds | sort')"
check "full: first ticket holds the description" 1 "$(inputs | jq -r 'select(.title | startswith("Build version 1")) | .description' | grep -c 'Shared notes for two people.')"
check "full: first ticket keeps the whole description and its links" 2 "$(inputs | jq -r 'select(.title | startswith("Build version 1")) | .description' | grep -c '^## Version 1\|(https://linear.app/koenv/issue/KV-92/x)')"
check "full: manual ticket for the runtime secret" 1 "$(inputs | jq -r .title | grep -c '^Runtime secrets for the new app my-notes$')"
check "full: comment lists what was created" 1 "$(comments | grep -c 'The new app \*\*my-notes\*\* is set up')"
check "full: first run writes the values before the first push, no repair PR" 0 "$(count 'pr create.*kmverburg/my-notes' "$GH_LOG")"
check "full: comment says the values were written in the first push" 1 "$(comments | grep -c ': written in the first push')"
check "full: New app ticket is Done" 1 "$(count '"s-done"' "$CURL_LOG")"

# Second run: nothing is created twice.
before_repo=$(git --git-dir="$BASE/kmverburg/my-notes.git" rev-parse main)
run
check "again: exit ok" 0 "$(count '^exit' "$t/out.txt")"
check "again: no second repo" 0 "$(count 'api -X POST orgs/kmverburg/repos' "$GH_LOG")"
check "again: repo untouched" "$before_repo" "$(git --git-dir="$BASE/kmverburg/my-notes.git" rev-parse main)"
check "again: no second ruleset" 0 "$(count 'api -X POST repos/kmverburg/my-notes/rulesets' "$GH_LOG")"
check "again: no second project" 0 "$(count 'projectCreate' "$CURL_LOG")"
check "again: no second Access app or policy" 0 "$(grep -c '^POST https://api.cloudflare' "$CURL_LOG" || true)"
check "again: Access app not changed" 0 "$(grep -c '^PUT https://api.cloudflare' "$CURL_LOG" || true)"
check "again: no second wiring PR" 0 "$(count 'pr create' "$GH_LOG")"
check "again: wiring ticket not asked about twice" 0 "$(comments | grep -c 'Koen, decide' || true)"
check "again: no tickets created" 0 "$(count 'issueCreate' "$CURL_LOG")"
check "again: still Done" 1 "$(count '"s-done"' "$CURL_LOG")"
check "again: comment says Build version 1 already exists" 1 "$(last_comment | grep -c 'Build version 1 already exists: \[KV-[0-9]*\](https://linear.app/KV-[0-9]*) (Todo)')"

# Closed tickets are reused too: Done, Canceled, Duplicate; nothing is created and no status changes.
for st in Done Canceled Duplicate; do
  jq -c --arg st "$st" 'map(if (.description | contains("new-app-v1:")) then .status = $st else . end)' "$STATE/tickets" > "$STATE/tickets.new" && mv "$STATE/tickets.new" "$STATE/tickets"
  run
  check "again with Build version 1 $st: nothing created" 0 "$(count 'issueCreate' "$CURL_LOG")"
  check "again with Build version 1 $st: comment names the status" 1 "$(last_comment | grep -c "Build version 1 already exists: .* ($st)")"
  v1_uuid=$(jq -r '.[] | select(.description | contains("new-app-v1:")) | .id' "$STATE/tickets")
  check "again with Build version 1 $st: its status is not changed" 0 "$(grep issueUpdate "$CURL_LOG" | grep -c "\"$v1_uuid\"" || true)"
done

# An open setup PR on the old branch name (new-app/<name>) is reused too: no second PR.
echo "new-app/my-notes" > "$STATE/pr"
run
check "old branch: no second wiring PR" 0 "$(count 'pr create' "$GH_LOG")"
check "old branch: the open PR is reused" 1 "$(grep -c 'already open, reused' "$t/out.txt")"
echo "kv-100-new-app-my-notes" > "$STATE/pr"
run
check "new branch: no second wiring PR" 0 "$(count 'pr create' "$GH_LOG")"
echo "kv-100-something-else" > "$STATE/pr"
run
check "unrelated open PR: not mistaken for the setup PR" 0 "$(grep -c 'already open, reused' "$t/out.txt")"
echo "kv-100-new-app-my-notes" > "$STATE/pr"

# Public by default.
check "full: no private warning" 0 "$(last_comment | grep -c 'is \*\*private\*\*' || true)"

# A fresh world for each scenario below: nothing created yet (the factory remote keeps its wiring branch, which is reused).
reset() { rm -rf "$STATE" "$BASE/kmverburg/my-notes.git"; mkdir -p "$STATE"; }

# Private repo: warns, skips the ruleset and auto-merge, does not fail.
reset
TICKET_DESCRIPTION="$TICKET_DESCRIPTION
Visibility: private" run
check "private: exit ok" 0 "$(count '^exit' "$t/out.txt")"
check "private: repo created private" 1 "$(count 'api -X POST orgs/kmverburg/repos.*private=true' "$GH_LOG")"
check "private: no ruleset" 0 "$(count 'rulesets' "$GH_LOG")"
check "private: auto-merge not asked for" 0 "$(count 'allow_auto_merge' "$GH_LOG")"
check "private: other settings and labels still done" 1 "$(count 'can_approve_pull_request_reviews=true' "$GH_LOG")"
check "private: labels" 6 "$(count 'label create' "$GH_LOG")"
check "private: comment warns about rulesets and auto-merge" 1 "$(last_comment | grep -c "is \*\*private\*\*.*rulesets.*auto-merge don't work")"
check "private: New app ticket is Done" 1 "$(count '"s-done"' "$CURL_LOG")"
TICKET_DESCRIPTION="$TICKET_DESCRIPTION
Visibility: private" run --dry-run
check "private dry run: says it skips the ruleset" 1 "$(grep -c 'skipping auto-merge and the ruleset' "$t/out.txt")"
check "bad visibility is refused" 1 "$(TICKET_DESCRIPTION="$TICKET_DESCRIPTION
Visibility: secret" run; count 'Visibility: ' "$CURL_LOG")"

# An existing policy "Factory apps" is reused and never changed.
reset
echo '[{"id":"pol-existing","name":"Factory apps","decision":"allow","include":[{"email":{"email":"x@example.com"}}],"reusable":true}]' > "$STATE/policies"
run
check "existing policy: exit ok" 0 "$(count '^exit' "$t/out.txt")"
check "existing policy: none created" 0 "$(grep -c '^POST https://api.cloudflare.*access/policies' "$CURL_LOG" || true)"
check "existing policy: never written" 0 "$(grep -c '^\(PUT\|DELETE\) https://api.cloudflare.*access/policies' "$CURL_LOG" || true)"
check "existing policy: the new app uses it" 1 "$(grep -c '^POST https://api.cloudflare.*access/apps.*"policies":\["pol-existing"\]' "$CURL_LOG")"
check "existing policy: its rules are untouched" "x@example.com" "$(jq -r '.[0].include[0].email.email' "$STATE/policies")"

# The policy name is a setting.
reset
ACCESS_POLICY_NAME="Everyone I know" run
check "policy name: a setting" 1 "$(grep -c '^POST https://api.cloudflare.*access/policies.*"name":"Everyone I know"' "$CURL_LOG")"

# An app that already has an app-specific policy (like Foreman): the standard one is attached, then the old one goes.
reset
echo '{"id":"app-n","aud":"aud123","domain":"notes.example.com","policies":[{"id":"kp","name":"Koen","decision":"allow","reusable":false,"include":[{"email":{"email":"linear@kmverburg.nl"}}]}]}' > "$STATE/access"
run
check "replace: exit ok" 0 "$(count '^exit' "$t/out.txt")"
check "replace: no second Access app" 0 "$(grep -c '^POST https://api.cloudflare.*access/apps' "$CURL_LOG" || true)"
check "replace: app now lists only the standard policy" 1 "$(grep -c '^PUT https://api.cloudflare.*access/apps/app-n.*"policies":\["pol1"\]' "$CURL_LOG")"
check "replace: the app-specific policy is deleted" 1 "$(grep -c '^DELETE https://api.cloudflare.*access/apps/app-n/policies/kp' "$CURL_LOG")"
check "replace: attached first, deleted after" "PUT DELETE" "$(grep '^\(PUT\|DELETE\) https://api.cloudflare' "$CURL_LOG" | cut -d' ' -f1 | tr '\n' ' ' | sed 's/ $//')"

# Cloudflare answers with an error message: it is shown, with the permission.
reset
FAKE_ACCESS_POST_STATUS=403 FAKE_ACCESS_POST_BODY='{"success":false,"errors":[{"code":10000,"message":"Authentication error"}]}' run
check "cf error: ticket not Done" 0 "$(count '"s-done"' "$CURL_LOG")"
check "cf error: Needs Human" 1 "$(grep issueUpdate "$CURL_LOG" | grep '"u-KV-90"' | grep -c s-nh)"
check "cf error: shows status and Cloudflare's message" 1 "$(last_comment | grep -c 'Could not create the Cloudflare Access application for notes.example.com: HTTP 403: Authentication error\.')"
check "cf error: names the user token and its last 4 characters" 1 "$(last_comment | grep -c 'Token used: user token (cfut_…XYZ1)')"
check "cf error: names the permission" 1 "$(last_comment | grep -c 'Permission needed: Cloudflare token: Account → Access: Apps and Policies → Edit')"

# Cloudflare fails without a response body: the status is shown, not an empty string.
reset
FAKE_ACCESS_POST_STATUS=502 FAKE_ACCESS_POST_BODY='' run
check "cf no body: shows the status" 1 "$(last_comment | grep -c 'for notes.example.com: HTTP 502: no error text in the response\.')"

# GitHub permission error: GitHub's answer and the permission name are shown.
reset
FAKE_GH_CREATE_FAIL=1 run
check "gh error: exit failed" 1 "$(count '^exit 1' "$t/out.txt")"
check "gh error: shows status and GitHub's message" 1 "$(last_comment | grep -c 'Could not create the repo kmverburg/my-notes: HTTP 403: Resource not accessible by integration\.')"
check "gh error: names the permission" 1 "$(last_comment | grep -c 'Permission needed: GitHub App: Repository permissions → Administration')"
check "gh error: no guess about the cause" 0 "$(last_comment | grep -c 'does the factory app have')"

# The token can't read its own permissions: one note says which steps were not checked in advance.
reset
FAKE_TOKEN_READ_FAIL=1 run
check "token unreadable: run still succeeds" 0 "$(count '^exit' "$t/out.txt")"
check "token unreadable: note names the real error and the permission" 1 "$(last_comment | grep -c 'reading the token.s permissions: HTTP 403: Unauthorized to access requested resource\. Token used: user token .cfut_…XYZ1.\. Permission needed: Cloudflare token: User → API Tokens → Read')"
check "token unreadable: note lists steps not checked" 1 "$(last_comment | grep -c 'could not be checked in advance: .*Access application')"
check "token unreadable: user token hint" 1 "$(last_comment | grep -c 'give the token \*\*User → API Tokens → Read\*\*')"
check "token unreadable: says it once" 1 "$(last_comment | grep -c 'could not be checked in advance')"

# An account token (cfat_): errors name it, and the hints say Account → API Tokens → Read.
reset
CLOUDFLARE_API_TOKEN=cfat_secretvalueWXYZ FAKE_ACCESS_POST_STATUS=403 FAKE_ACCESS_POST_BODY='{"success":false,"errors":[{"code":10000,"message":"Authentication error"}]}' run
check "account token: error names the type and last 4" 1 "$(last_comment | grep -c 'Token used: account token (cfat_…WXYZ)')"
check "account token: the token itself is never printed" 0 "$(grep -c 'secretvalue' "$t/out.txt" || true)"
reset
FAKE_TOKEN_READ_FAIL=1 CLOUDFLARE_API_TOKEN=cfat_secretvalueWXYZ run
check "account token: unreadable-permissions hint says Account" 1 "$(last_comment | grep -c 'give the token \*\*Account → API Tokens → Read\*\*')"
check "account token: error hint says Account, not User" 1 "$(last_comment | grep -c 'Token used: account token .cfat_…WXYZ.\. Permission needed: Cloudflare token: Account → API Tokens → Read')"

# Repair path (KV-105): the repo already exists (an earlier run failed at the Access step), so its Access settings are compared.
bare="$BASE/kmverburg/my-notes.git"
seed_repo() { # $1 = team domain, $2 = aud (top-level [vars] only)
  reset; git init -q --bare -b main "$bare"; touch "$STATE/repo"
  d=$(mktemp -d); APP_NAME=my-notes APP_DOMAIN=notes.example.com APP_DESCRIPTION=x bash "$here/../app-starter/fill.sh" "$d/app" >/dev/null
  python3 -I - "$d/app/wrangler.toml" "$1" "$2" <<'PY'
import sys
f, team, aud = sys.argv[1:]
out, v = [], False
for l in open(f).read().split("\n"):
    if l.startswith("["): v = l == "[vars]"
    if v and l.startswith("ACCESS_TEAM_DOMAIN"): l = 'ACCESS_TEAM_DOMAIN = "%s"' % team
    if v and l.startswith("ACCESS_AUD"): l = 'ACCESS_AUD = "%s"' % aud
    out.append(l)
open(f, "w").write("\n".join(out))
PY
  ( cd "$d/app" && git init -q -b main && git add -A && git -c user.name=t -c user.email=t@t commit -q -m seed && git push -q "$bare" main ); rm -rf "$d"
}
fix_branch() { git --git-dir="$bare" branch --list '*fill-in-access-settings' | tr -d ' *'; }
seed_repo "" ""
run
check "repair, empty: exit ok" 0 "$(count '^exit' "$t/out.txt")"
check "repair, empty: a ticket in the app's project" 1 "$(inputs | jq -r 'select(.title == "Fill in the Access settings in wrangler.toml") | .projectId' | grep -c 'p-My Notes')"
check "repair, empty: PR opened in the app repo with the agent-built label" 1 "$(grep 'pr create -R kmverburg/my-notes' "$GH_LOG" | grep -c 'agent-built')"
check "repair, empty: PR title and branch carry the ticket" 1 "$(grep 'pr create -R kmverburg/my-notes' "$GH_LOG" | grep -c 'KV-[0-9]*: Fill in the Access settings.*--head kv-[0-9]*-fill-in-access-settings\|--head kv-[0-9]*-fill-in-access-settings.*KV-[0-9]*: Fill in the Access settings')"
check "repair, empty: main is untouched" "seed" "$(git --git-dir="$bare" log -1 --format=%s main)"
check "repair, empty: top-level values filled in" 2 "$(git --git-dir="$bare" show "$(fix_branch):wrangler.toml" | head -30 | grep -c 'ACCESS_AUD = "aud123"\|ACCESS_TEAM_DOMAIN = "team.cloudflareaccess.com"')"
check "repair, empty: only those two lines change" "2	2" "$(git --git-dir="$bare" diff --numstat main "$(fix_branch)" | cut -f1,2)"
check "repair, empty: previews.vars is not touched" 2 "$(git --git-dir="$bare" show "$(fix_branch):wrangler.toml" | sed -n '/previews.vars/,$p' | grep -c '= ""')"
check "repair, empty: comment links the PR" 1 "$(comments | grep -c 'were empty or different: PR \[KV-[0-9]*\](https://github.com/kmverburg/my-notes/pull/3)')"
check "repair, empty: New app ticket is Done" 1 "$(count '"s-done"' "$CURL_LOG")"
# Run again: the open PR is reused, no second ticket, PR or branch.
run
check "repair again: no second PR" 0 "$(count 'pr create' "$GH_LOG")"
check "repair again: no second ticket" 0 "$(inputs | grep -c 'Fill in the Access settings' || true)"
check "repair again: comment says the PR is already open" 1 "$(comments | grep -c 'already open (reused)')"

seed_repo "team.cloudflareaccess.com" "aud123"
before=$(git --git-dir="$bare" rev-parse main)
run
check "repair, correct: exit ok" 0 "$(count '^exit' "$t/out.txt")"
check "repair, correct: nothing happens" 0 "$(count 'pr create.*kmverburg/my-notes' "$GH_LOG")"
check "repair, correct: no branch" "" "$(fix_branch)"
check "repair, correct: no ticket" 0 "$(inputs | grep -c 'Fill in the Access settings' || true)"
check "repair, correct: repo untouched" "$before" "$(git --git-dir="$bare" rev-parse main)"
check "repair, correct: comment says they were already right" 1 "$(comments | grep -c 'already match the Access application')"

seed_repo "old.cloudflareaccess.com" "oldaud"
run
check "repair, different: PR opened" 1 "$(count 'pr create -R kmverburg/my-notes' "$GH_LOG")"
check "repair, different: values replaced" 2 "$(git --git-dir="$bare" show "$(fix_branch):wrangler.toml" | head -30 | grep -c 'ACCESS_AUD = "aud123"\|ACCESS_TEAM_DOMAIN = "team.cloudflareaccess.com"')"
check "repair, different: old values gone from [vars]" 0 "$(git --git-dir="$bare" show "$(fix_branch):wrangler.toml" | head -30 | grep -c 'oldaud\|old.cloudflareaccess')"

# A repo without these settings (an older app): nothing to compare, no PR.
seed_repo "" ""
git clone -q "$bare" "$t/nosettings" && ( cd "$t/nosettings" && grep -v '^ACCESS_' wrangler.toml > w && mv w wrangler.toml && git add -A && git -c user.name=t -c user.email=t@t commit -q -m nosettings && git push -q origin main ) && rm -rf "$t/nosettings"
run
check "repair, no settings in the repo: no PR" 0 "$(count 'pr create.*kmverburg/my-notes' "$GH_LOG")"

# Missing Access application (it can't be created): clear error, no PR.
seed_repo "" ""
FAKE_ACCESS_POST_STATUS=403 FAKE_ACCESS_POST_BODY='{"success":false,"errors":[{"code":10000,"message":"Authentication error"}]}' run
check "repair, no Access app: no PR" 0 "$(count 'pr create.*kmverburg/my-notes' "$GH_LOG")"
check "repair, no Access app: clear error" 1 "$(last_comment | grep -c 'Could not check the Access settings of kmverburg/my-notes: there is no Cloudflare Access application for notes.example.com')"
check "repair, no Access app: Needs Human" 1 "$(grep issueUpdate "$CURL_LOG" | grep '"u-KV-90"' | grep -c s-nh)"

# access_vars.py on its own: only [vars] is read and written.
printf '[vars]\nA = "1"\nACCESS_TEAM_DOMAIN = "x" # c\nACCESS_AUD = ""\n\n[previews.vars]\nACCESS_TEAM_DOMAIN = "p"\nACCESS_AUD = "p"\n' > "$t/v.toml"
check "access_vars: get reads [vars]" "x	" "$(python3 -I "$here/access_vars.py" get "$t/v.toml")"
check "access_vars: set changes only [vars]" "changed" "$(python3 -I "$here/access_vars.py" set "$t/v.toml" y z)"
check "access_vars: result" 'ACCESS_TEAM_DOMAIN = "y" # c|ACCESS_AUD = "z"|ACCESS_TEAM_DOMAIN = "p"|ACCESS_AUD = "p"' "$(grep ACCESS_ "$t/v.toml" | tr '\n' '|' | sed 's/|$//')"
check "access_vars: same values change nothing" same "$(python3 -I "$here/access_vars.py" set "$t/v.toml" y z)"
printf '[previews.vars]\nACCESS_AUD = "p"\nACCESS_TEAM_DOMAIN = "p"\n' > "$t/n.toml"
check "access_vars: only previews.vars means none" none "$(python3 -I "$here/access_vars.py" get "$t/n.toml")"

# Public routes (agents/access/public-paths.json): a path-scoped Bypass application next to the login one.
echo '{"notes":["/api/hook"]}' > "$t/public.json"
reset
PUBLIC_PATHS_FILE="$t/public.json" run --dry-run
check "public route: dry run says what it would make public" 1 "$(grep -cF 'would make `notes.example.com/api/hook` public' "$t/out.txt")"
check "public route: dry run creates nothing in Cloudflare" 0 "$(grep -c '^POST https://api.cloudflare' "$CURL_LOG" || true)"
reset
PUBLIC_PATHS_FILE="$t/public.json" run
check "public route: a Bypass application for the path is created" 1 "$(grep -c '^POST https://api.cloudflare.*access/apps.*"domain":"notes.example.com/api/hook".*"decision":"bypass".*"everyone":{}' "$CURL_LOG")"
check "public route: reported in the comment" 1 "$(last_comment | grep -cF 'Public route `notes.example.com/api/hook`')"

# The workflow file and the docs exist.
grep -q 'factory-new-app' "$root/.github/workflows/new-app.yml" && echo "ok   workflow listens for factory-new-app" || { echo "FAIL workflow does not listen for factory-new-app"; fail=1; }
[ -f "$root/docs/new-app.md" ] && echo "ok   docs/new-app.md exists" || { echo "FAIL docs/new-app.md missing"; fail=1; }
exit $fail
