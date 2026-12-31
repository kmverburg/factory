# shellcheck shell=bash disable=SC2016,SC2034
# The checks of the daily factory health check, sourced by health.sh (docs/health-check.md).
# Each check collects problems with `problem` and ends with `finish ID TITLE FIX [WHO]`, which records one result line
# in $RESULTS: {id, title, ok, message, fix, fixer}. WHO says who can fix it: "builder" (a change in the repo: code, config,
# workflow; the ticket starts by itself) or "koen" (default: a secret, an account, a Cloudflare, GitHub or Linear setting). A check that can't run because something it depends on is already
# reported (a missing token) calls `skip`, so one root cause makes one ticket, not ten.
# No check ever prints or logs a secret: tokens only reach curl through stdin, and messages hold status codes only.

# Every result has a level (docs/health-check.md): "broken" (default; something that stops the factory or an app: becomes a ticket,
# after a second look) or "notice" (set CHECK_LEVEL=notice before `finish`: never a ticket in the daily check).
PROBLEMS=()
CHECK_LEVEL=broken
problem() { PROBLEMS+=("$1"); }
finish() { # $1 = id, $2 = title, $3 = how to fix, $4 = who can fix it: builder | koen (default)
  if [ "${#PROBLEMS[@]}" -eq 0 ]; then
    jq -nc --arg id "$1" --arg t "$2" --arg l "$CHECK_LEVEL" '{id: $id, title: $t, level: $l, ok: true}' >> "$RESULTS"
  else
    jq -nc --arg id "$1" --arg t "$2" --arg f "$3" --arg w "${4:-koen}" --arg l "$CHECK_LEVEL" --arg m "$(printf -- '- %s\n' "${PROBLEMS[@]}")" '{id: $id, title: $t, level: $l, ok: false, message: $m, fix: $f, fixer: $w}' >> "$RESULTS"
  fi
  PROBLEMS=(); CHECK_LEVEL=broken
}
# A check that had nothing to look at: not a failure and not a pass, so an open ticket is left alone.
unknown() { # $1 = id, $2 = title, $3 = why
  echo "nothing to look at for $1: $3" >&2; PROBLEMS=()
  jq -nc --arg id "$1" --arg t "$2" --arg l "$CHECK_LEVEL" '{id: $id, title: $t, level: $l, ok: true, unknown: true}' >> "$RESULTS"
  CHECK_LEVEL=broken
}
skip() { echo "skipped $1: $2" >&2; PROBLEMS=(); CHECK_LEVEL=broken; }

# $1 = token, $2 = URL. Prints "HTTP-status<TAB>body-file"; the token goes to curl through stdin only.
bearer_get() {
  local out; out=$(mktemp -p "$TMP")
  local code
  code=$(printf 'header = "Authorization: Bearer %s"\n' "$1" | curl -sS --max-time 30 -K - -o "$out" -w '%{http_code}' "$2" 2>/dev/null) || code=0
  printf '%s\t%s' "$code" "$out"
}

# ---------- Repos ----------

# "owner/repo<TAB>project<TAB>worker" per repo in the relay's PROJECT_REPOS (JSONC, so no jq). The worker comes from
# the scout's apps.json, or the relay's own name for the factory repo; it may be empty.
list_repos() {
  local repo project worker
  awk '/"PROJECT_REPOS"/ { on = 1 } on { print } on && /}/ { exit }' "$WRANGLER_CONFIG" \
    | grep -oE '"[^"]+"[[:space:]]*:[[:space:]]*"[^"/]+(/[^"/]+)?"' \
    | sed -E 's/^"([^"]+)"[[:space:]]*:[[:space:]]*"([^"]+)"$/\2\t\1/' | sort -u \
    | while IFS=$'\t' read -r repo project; do
        case "$repo" in */*) ;; *) repo="${FACTORY_REPO%%/*}/$repo" ;; esac
        worker=$(jq -r --arg r "${repo##*/}" '[.[] | select(.repo == $r) | .worker][0] // empty' "$APPS_FILE")
        [ "${repo##*/}" = "${FACTORY_REPO##*/}" ] && worker=$(sed -nE 's/^[[:space:]]*"name":[[:space:]]*"([^"]+)".*/\1/p' "$WRANGLER_CONFIG" | head -n1)
        printf '%s\t%s\t%s\n' "$repo" "$project" "$worker"
      done
}

# ---------- Secrets ----------

# $1 = name, $2 = value, $3 = extended regex it must match (or "-" for just "long enough, no whitespace").
secret_format() {
  local name=$1 value=$2 pattern=$3
  if [ -z "$value" ]; then problem "\`$name\` is not set in this repository's secrets."; return 1; fi
  if [ "$pattern" = "-" ]; then
    if [ "${#value}" -lt 20 ] || [[ "$value" =~ [[:space:]] ]]; then problem "\`$name\` has an unexpected format (length ${#value}, expected 20+ characters without whitespace)."; return 1; fi
  elif ! [[ "$value" =~ $pattern ]]; then
    problem "\`$name\` has an unexpected format (length ${#value})."; return 1
  fi
}

# $1 = secret name, $2 = value. Verifies a Cloudflare API token (account-owned or user-owned) is active.
cloudflare_token_active() {
  local res code file account=${CLOUDFLARE_ACCOUNT_ID:-}
  for url in "https://api.cloudflare.com/client/v4/accounts/$account/tokens/verify" "https://api.cloudflare.com/client/v4/user/tokens/verify"; do
    [ -n "$account" ] || [[ "$url" == */user/* ]] || continue
    res=$(bearer_get "$2" "$url"); code=${res%%$'\t'*}; file=${res#*$'\t'}
    if [ "$code" = 200 ] && [ "$(jq -r '.result.status // empty' "$file" 2>/dev/null)" = active ]; then return 0; fi
  done
  problem "\`$1\` is rejected by Cloudflare's token verify (HTTP $code). Create a new token and update it in Infisical."
  return 1
}

check_secret() { # $1 = name, $2 = value, $3 = pattern, $4 = kind (linear|cloudflare|none)
  local name=$1 value=$2 res code
  if secret_format "$name" "$value" "$3"; then
    case "$4" in
      linear)
        res=$(linear_gql 'query { viewer { id } }' '{}' 2>/dev/null) || res=""
        [ -n "$(jq -r '.data.viewer.id // empty' <<<"$res" 2>/dev/null)" ] || problem "Linear rejected \`$name\` (the \`viewer\` query failed)." ;;
      cloudflare) cloudflare_token_active "$name" "$value" || true ;;
    esac
  fi
  finish "secret-$name" "secret $name is missing or invalid" \
    "Fix it in Infisical (project \`factory\`, environment \`prod\`; the README's *Secrets* table says which folder), and let the sync copy it to GitHub. Never edit it in GitHub directly."
}

check_secrets() {
  check_secret CLAUDE_CODE_OAUTH_TOKEN "$CLAUDE_CODE_OAUTH_TOKEN" '^sk-ant-[A-Za-z0-9_-]{30,}$' none
  check_secret LINEAR_API_KEY "$LINEAR_API_KEY" '^lin_api_[A-Za-z0-9]{20,}$' linear
  check_secret CLOUDFLARE_ACCOUNT_ID "$CLOUDFLARE_ACCOUNT_ID" '^[0-9a-f]{32}$' none
  check_secret CLOUDFLARE_API_TOKEN "$CLOUDFLARE_API_TOKEN" - cloudflare
  check_secret CLOUDFLARE_BUILDS_TOKEN "$CLOUDFLARE_BUILDS_TOKEN" - cloudflare
  check_secret CLOUDFLARE_OBSERVABILITY_TOKEN "$CLOUDFLARE_OBSERVABILITY_TOKEN" - cloudflare
  check_secret HEALTH_CHECK_SECRET "$HEALTH_CHECK_SECRET" '^.{16,}$' none
  # The GitHub App: the workflow tries to create a token with the id and key (create-github-app-token) and passes the outcome.
  secret_format FACTORY_APP_CLIENT_ID "$FACTORY_APP_CLIENT_ID" '^[A-Za-z0-9._-]+$' || true
  secret_format FACTORY_APP_PRIVATE_KEY "$FACTORY_APP_PRIVATE_KEY" 'BEGIN [A-Z ]*PRIVATE KEY' || true
  [ "${APP_TOKEN_OUTCOME:-}" = success ] || problem "The workflow could not create a GitHub App token from \`FACTORY_APP_CLIENT_ID\` and \`FACTORY_APP_PRIVATE_KEY\` (step outcome: ${APP_TOKEN_OUTCOME:-unknown}); see the \`Factory app token\` step of the run."
  finish secret-factory-app "secret FACTORY_APP_CLIENT_ID / FACTORY_APP_PRIVATE_KEY is missing or invalid" \
    "Check the GitHub App's id and private key in Infisical (\`/shared\`); generate a new private key in the app's settings if needed."
}

# ---------- Relay ----------

check_relay() {
  local res code file
  res=$(curl -sS --max-time 30 -o /dev/null -w '%{http_code}' "$RELAY_URL/health" 2>/dev/null) || res=0
  if [ "$res" != 200 ]; then
    problem "\`$RELAY_URL/health\` answered HTTP $res; the relay is not reachable (or not deployed with the health route)."
  elif [ -z "$HEALTH_CHECK_SECRET" ]; then
    skip relay "no HEALTH_CHECK_SECRET"; return 0
  else
    res=$(bearer_get "$HEALTH_CHECK_SECRET" "$RELAY_URL/health?deep=1"); code=${res%%$'\t'*}; file=${res#*$'\t'}
    case "$code" in
      200) ;;
      401) problem "The relay refused \`HEALTH_CHECK_SECRET\` (HTTP 401): the relay's copy differs or is missing." ;;
      503)
        [ "$(jq -r '.github // 0' "$file" 2>/dev/null)" = 200 ] || problem "The relay's GitHub $([ "$(jq -r '.auth // "token"' "$file" 2>/dev/null)" = app ] && echo 'app credentials (FACTORY_APP_ID / FACTORY_APP_PRIVATE_KEY) are' || echo 'token is') invalid or expired (GitHub answered HTTP $(jq -r '.github // 0' "$file" 2>/dev/null))."
        [ "$(jq -r '.linear // 0' "$file" 2>/dev/null)" = 200 ] || problem "The relay's Linear key was rejected (Linear answered HTTP $(jq -r '.linear // 0' "$file" 2>/dev/null))."
        while IFS= read -r m; do problem "$m"; done < <(jq -r '(.repos // {}) | to_entries[] | select(.value != 200) | "The relay'"'"'s GitHub access cannot read \(.key) (HTTP \(.value))."' "$file" 2>/dev/null)
        [ "${#PROBLEMS[@]}" -gt 0 ] || problem "The relay's deep health check answered HTTP 503." ;;
      *) problem "The relay's deep health check answered HTTP $code." ;;
    esac
  fi
  finish relay "the relay is not healthy" \
    "Look at the relay's logs in Cloudflare. For invalid GitHub credentials, check \`FACTORY_APP_ID\` and \`FACTORY_APP_PRIVATE_KEY\` (or, before the switch, \`GITHUB_TOKEN\`) in Infisical (\`/cloudflare/factory-relay\`); \`HEALTH_CHECK_SECRET\` must be the same value in \`/cloudflare/factory-relay\` and in this repo's secrets."
}

# ---------- GitHub ----------

# $1 = repo. Prints the names of its required status checks on main (rulesets first, then classic branch protection).
required_checks() {
  {
    gh api "repos/$1/rules/branches/main" --jq '.[] | select(.type == "required_status_checks") | .parameters.required_status_checks[].context' 2>/dev/null
    gh api "repos/$1/branches/main/protection/required_status_checks" --jq '.contexts[]?, .checks[]?.context' 2>/dev/null
  } | sort -u || true
}

check_github() { # $1 = repo
  local repo=$1 required last file template existing auto
  if ! printf '%s\n' "$INSTALLED_REPOS" | grep -qixF "$repo"; then
    problem "The factory GitHub App is not installed on \`$repo\` (or its token can't see it)."
    finish "github-${repo##*/}" "GitHub setup of ${repo##*/} is incomplete" "Install the factory app on the repo (GitHub → Settings → Applications), then fix the other points."
    return 0
  fi
  # The caller workflow.
  file=$(gh api "repos/$repo/contents/.github/workflows/factory.yml" --jq .content 2>/dev/null | base64 -d 2>/dev/null) || file=""
  if [ -z "$file" ]; then
    problem "\`.github/workflows/factory.yml\` (the factory caller) is missing on the default branch."
  elif [ "$repo" != "$FACTORY_REPO" ]; then
    template="$ROOT/templates/app-repo/.github/workflows/factory.yml"
    existing=$(awk 'f || !/^#/ { f = 1; print }' <<<"$file")
    [ "$existing" = "$(awk 'f || !/^#/ { f = 1; print }' "$template")" ] || problem "The factory caller workflow differs from \`templates/app-repo/.github/workflows/factory.yml\` (run *Sync caller workflow*)."
  fi
  # Required checks and auto-merge.
  required=$(required_checks "$repo")
  [ -n "$required" ] || problem "\`main\` has no required status checks (rulesets or branch protection), so auto-merge would merge without waiting."
  auto=$(gh api "repos/$repo" --jq .allow_auto_merge 2>/dev/null) || auto=""
  [ "$auto" = true ] || problem "Auto-merge is not allowed on the repo (Settings → General → Allow auto-merge)."
  # The factory ran lately without failing at the start (a missing Claude app or token fails every run).
  last=$(gh api "repos/$repo/actions/workflows/factory.yml/runs?status=completed&per_page=1" --jq '.workflow_runs[0] | select(.event == "repository_dispatch") | .conclusion' 2>/dev/null) || last=""
  [ "$last" != failure ] || problem "The latest completed *Factory* run started by a ticket failed. That also happens when the Claude GitHub App is not installed on the repo (the factory app can't see that itself): check the run's logs."
  finish "github-${repo##*/}" "GitHub setup of ${repo##*/} is incomplete" \
    "Fix the points above: install the factory app and the Claude GitHub App on the repo, add the caller workflow (README step 5), set required checks on \`main\` and allow auto-merge."
}

# ---------- Cloudflare ----------

# The Cloudflare setup depends on how the app deploys, set per app in the scout's apps.json (next to "worker"):
#   "cloudflare": {"required_check": "check"}   deploys through GitHub Actions; that job must be required on main and report
#   no "cloudflare" key (the factory's relay)    deploys through Workers Builds: the *Workers Builds* check and the Git connection
# $1 = repo. Prints the app's required deploy check name, or nothing for Workers Builds.
app_required_check() { jq -r --arg r "${1##*/}" '[.[] | select(.repo == $r) | .cloudflare.required_check // empty][0] // empty' "$APPS_FILE" 2>/dev/null; }

# $1 = repo, $2 = worker
check_cloudflare() {
  local repo=$1 worker=$2 want required cf names runs_tsv res code file tag
  want=$(app_required_check "$repo")
  required=$(required_checks "$repo")
  # One line per check run: "name<TAB>conclusion" (the conclusion is empty while it runs); statuses have no conclusion here.
  runs_tsv=$(gh api "repos/$repo/commits/main/check-runs?per_page=100" --jq '.check_runs[] | [.name, (.conclusion // "")] | @tsv' 2>/dev/null || true)
  names=$({ cut -f1 <<<"$runs_tsv"
            gh api "repos/$repo/commits/main/status" --jq '.statuses[].context' 2>/dev/null; } || true)
  if [ -n "$want" ]; then
    # Deploys through GitHub Actions: the deploy workflow's job (e.g. "check", or "Deploy / check") must be required and report.
    cf=$(grep -ixE "(.* / )?$(sed 's/[][\\.^$*+?(){}|]/\\&/g' <<<"$want")" <<<"$required" || true)
    if [ -z "$cf" ]; then
      problem "The deploy workflow's \`$want\` check is not a required check on \`main\`, so a broken change could merge without it."
    else
      while IFS= read -r c; do
        [ -n "$c" ] || continue
        grep -qxF "$c" <<<"$names" || problem "The required check \`$c\` did not report on the latest commit of \`main\`."
        # The deploy of the latest commit failed (a deploy that stays failed after the deploy check's retry, agents/deploy/): the app is not live.
        if awk -F'\t' -v c="$c" '$1 == c && ($2 == "failure" || $2 == "timed_out") { f = 1 } END { exit !f }' <<<"$runs_tsv"; then
          problem "The deploy of the latest commit on \`main\` failed (\`$c\`), so the app is still on an older version."
        fi
      done <<<"$cf"
    fi
    finish "cloudflare-${repo##*/}" "Deploy check of ${repo##*/} is incomplete" \
      "Make the \`$want\` job of the deploy workflow (\`.github/workflows/deploy.yml\`) a required check on \`main\` and check that it runs on every push."
    return 0
  fi
  cf=$(grep -iE 'workers builds|cloudflare' <<<"$required" || true)
  if [ -z "$cf" ]; then
    problem "No required Cloudflare check (*Workers Builds: …*) on \`main\`, so a broken deploy would not block a merge."
  else
    while IFS= read -r c; do
      [ -n "$c" ] || continue
      grep -qxF "$c" <<<"$names" || problem "The required check \`$c\` did not report on the latest commit of \`main\` (the Workers Builds connection may be gone)."
    done <<<"$cf"
  fi
  if [ -z "$worker" ]; then
    echo "no worker known for $repo; skipping the Workers Builds connection check" >&2
  elif [ -z "$CLOUDFLARE_BUILDS_TOKEN" ] || [ -z "$CLOUDFLARE_ACCOUNT_ID" ]; then
    echo "skipped the Workers Builds connection of $repo: no Cloudflare token" >&2
  else
    # The build triggers are listed by the Worker's tag. If the token can't look the Worker up, or doesn't see it, the
    # connection can't be judged: say so on stderr instead of filing a ticket for something that may be fine.
    res=$(bearer_get "$CLOUDFLARE_BUILDS_TOKEN" "https://api.cloudflare.com/client/v4/accounts/$CLOUDFLARE_ACCOUNT_ID/workers/scripts?per_page=100"); code=${res%%$'\t'*}; file=${res#*$'\t'}
    tag=$(jq -r --arg w "$worker" '[.result[]? | select(.id == $w) | .tag][0] // empty' "$file" 2>/dev/null)
    if [ "$code" != 200 ]; then
      echo "skipped the Workers Builds connection of $repo: Cloudflare did not list the Workers (HTTP $code; the token may lack Workers Scripts: Read)" >&2
    elif [ -z "$tag" ]; then
      echo "skipped the Workers Builds connection of $repo: the Worker $worker is not in the list this token can see" >&2
    else
      res=$(bearer_get "$CLOUDFLARE_BUILDS_TOKEN" "https://api.cloudflare.com/client/v4/accounts/$CLOUDFLARE_ACCOUNT_ID/builds/workers/$tag/triggers"); code=${res%%$'\t'*}; file=${res#*$'\t'}
      if [ "$code" != 200 ]; then echo "skipped the Workers Builds connection of $repo: Cloudflare did not list the build triggers (HTTP $code)" >&2
      elif [ "$(jq '.result | length' "$file" 2>/dev/null || echo 0)" = 0 ]; then problem "The Worker \`$worker\` has no Workers Builds trigger: its Git connection is gone."; fi
    fi
  fi
  finish "cloudflare-${repo##*/}" "Cloudflare setup of ${repo##*/} is incomplete" \
    "In Cloudflare: Workers & Pages → the Worker → Settings → Build → reconnect the Git repo (check that Cloudflare still has access to the GitHub organization), then make the *Workers Builds* check required on \`main\`."
}

# ---------- Cloudflare Access ----------

# Every app's Access application must use the standard reusable policy (name: ACCESS_POLICY_NAME, default "Factory apps"),
# so who may log in is decided in one place. The application is found by the repo's name in its name or domain.
# Can't judge (no token, Cloudflare unreadable, no application for the app): says so on stderr, files nothing.
# $1 = repo
check_access() {
  local repo=$1 name=${1##*/} policy=${ACCESS_POLICY_NAME:-Factory apps} base res code file pid app
  base="https://api.cloudflare.com/client/v4/accounts/${CLOUDFLARE_ACCOUNT_ID:-}/access"
  # Only the apps in the scout's apps.json have a login of their own (not the factory's relay).
  jq -e --arg r "$name" 'any(.[]; .repo == $r)' "$APPS_FILE" >/dev/null 2>&1 || return 0
  if [ -z "${CLOUDFLARE_API_TOKEN:-}" ] || [ -z "${CLOUDFLARE_ACCOUNT_ID:-}" ]; then echo "skipped the Access policy of $repo: no Cloudflare token" >&2; return 0; fi
  res=$(bearer_get "$CLOUDFLARE_API_TOKEN" "$base/apps?per_page=100"); code=${res%%$'\t'*}; file=${res#*$'\t'}
  if [ "$code" != 200 ]; then echo "skipped the Access policy of $repo: Cloudflare did not list the Access applications (HTTP $code; the token may lack Access: Apps and Policies: Read)" >&2; return 0; fi
  app=$(jq -c --arg s "$name" '[.result[]? | select(((.domain // "") | contains("/") | not) and (((.name // "") | ascii_downcase | contains($s | ascii_downcase)) or ((.domain // "") | ascii_downcase | contains($s | ascii_downcase))))][0] // empty' "$file" 2>/dev/null)
  if [ -z "$app" ]; then echo "skipped the Access policy of $repo: no Access application matches \"$name\"" >&2; return 0; fi
  res=$(bearer_get "$CLOUDFLARE_API_TOKEN" "$base/policies?per_page=100"); code=${res%%$'\t'*}; file=${res#*$'\t'}
  if [ "$code" != 200 ]; then echo "skipped the Access policy of $repo: Cloudflare did not list the Access policies (HTTP $code)" >&2; return 0; fi
  pid=$(jq -r --arg n "$policy" '[.result[]? | select(.name == $n)][0].id // empty' "$file" 2>/dev/null)
  if [ -z "$pid" ]; then
    problem "The reusable Access policy \"$policy\" does not exist, so \`$(jq -r '.domain // .name' <<<"$app")\` can't use it."
  elif ! jq -e --arg p "$pid" '[.policies[]? | (if type == "object" then .id else . end)] | index($p) != null' <<<"$app" >/dev/null 2>&1; then
    problem "The Access application \`$(jq -r '.domain // .name' <<<"$app")\` does not use the policy \"$policy\"."
  fi
  finish "access-${name}" "Access policy of ${name} is not the standard one" \
    "Run \`bash agents/access/apply.sh $name\` (docs/new-app.md, Standard login policy) or attach \"$policy\" in Cloudflare Zero Trust → Access → Applications → the app → Policies."
}

# The app's `ACCESS_TEAM_DOMAIN` and `ACCESS_AUD` in wrangler.toml [vars] must equal the team domain and the audience tag of its
# Access application (KV-105). Empty or different values make every /api route answer 503. Apps whose wrangler.toml has no
# such settings (or no wrangler.toml) are not judged. Can't judge (no token, Cloudflare unreadable, no application): says so, files nothing.
# $1 = repo
check_access_settings() {
  local repo=$1 name=${1##*/} base res code file app aud team have tmp_toml want_team want_aud
  base="https://api.cloudflare.com/client/v4/accounts/${CLOUDFLARE_ACCOUNT_ID:-}/access"
  jq -e --arg r "$name" 'any(.[]; .repo == $r)' "$APPS_FILE" >/dev/null 2>&1 || return 0
  if [ -z "${CLOUDFLARE_API_TOKEN:-}" ] || [ -z "${CLOUDFLARE_ACCOUNT_ID:-}" ]; then echo "skipped the Access settings of $repo: no Cloudflare token" >&2; return 0; fi
  tmp_toml=$(mktemp -p "$TMP")
  if ! gh api "repos/$repo/contents/wrangler.toml" --jq .content 2>/dev/null | base64 -d > "$tmp_toml" 2>/dev/null || [ ! -s "$tmp_toml" ]; then
    echo "skipped the Access settings of $repo: no wrangler.toml to read" >&2; return 0
  fi
  have=$(python3 -I "$ROOT/agents/new-app/access_vars.py" get "$tmp_toml" 2>/dev/null) || have=none
  if [ "$have" = none ] || [ -z "$have" ]; then echo "skipped the Access settings of $repo: wrangler.toml has no ACCESS_TEAM_DOMAIN / ACCESS_AUD" >&2; return 0; fi
  want_team=${have%%$'\t'*}; want_aud=${have#*$'\t'}
  res=$(bearer_get "$CLOUDFLARE_API_TOKEN" "$base/apps?per_page=100"); code=${res%%$'\t'*}; file=${res#*$'\t'}
  if [ "$code" != 200 ]; then echo "skipped the Access settings of $repo: Cloudflare did not list the Access applications (HTTP $code)" >&2; return 0; fi
  app=$(jq -c --arg s "$name" '[.result[]? | select(((.domain // "") | contains("/") | not) and (((.name // "") | ascii_downcase | contains($s | ascii_downcase)) or ((.domain // "") | ascii_downcase | contains($s | ascii_downcase))))][0] // empty' "$file" 2>/dev/null)
  if [ -z "$app" ]; then echo "skipped the Access settings of $repo: no Access application matches \"$name\"" >&2; return 0; fi
  aud=$(jq -r '.aud // empty' <<<"$app")
  res=$(bearer_get "$CLOUDFLARE_API_TOKEN" "$base/organizations"); code=${res%%$'\t'*}; file=${res#*$'\t'}
  team=""; [ "$code" != 200 ] || team=$(jq -r '.result.auth_domain // empty' "$file" 2>/dev/null)
  if [ -z "$aud" ] || [ -z "$team" ]; then echo "skipped the Access settings of $repo: Cloudflare gave no audience tag or team domain (HTTP $code)" >&2; return 0; fi
  team=${team#https://}; team=${team%/}; want_team=${want_team#https://}; want_team=${want_team%/}
  if [ -z "$want_aud" ] || [ -z "$want_team" ]; then
    problem "\`ACCESS_TEAM_DOMAIN\` or \`ACCESS_AUD\` in \`wrangler.toml\` of $repo is empty, so every \`/api\` route answers 503."
  else
    [ "$want_aud" = "$aud" ] || problem "\`ACCESS_AUD\` in \`wrangler.toml\` of $repo is \`$want_aud\`, but the Access application's audience tag is \`$aud\`: every \`/api\` route rejects the login."
    [ "$want_team" = "$team" ] || problem "\`ACCESS_TEAM_DOMAIN\` in \`wrangler.toml\` of $repo is \`$want_team\`, but the team domain is \`$team\`: every \`/api\` route rejects the login."
  fi
  local title; title="$(tr '[:lower:]' '[:upper:]' <<<"${name:0:1}")${name:1}'s API answers 503 because Access isn't configured"
  finish "access-settings-${name}" "$title" \
    "Set \`ACCESS_TEAM_DOMAIN = \"$team\"\` and \`ACCESS_AUD = \"$aud\"\` in \`[vars]\` of \`wrangler.toml\` in $repo (a PR; docs/new-app.md, Repair path). Running the new app workflow for the app's New app ticket again opens it." builder
}

# ---------- Foreman ----------

# FOREMAN_URL and FOREMAN_INGEST_SECRET must exist for the workflows that send usage records (agents/usage/lib.sh).
# Only their presence and shape are checked; nothing is printed.
check_foreman_settings() {
  secret_format FOREMAN_URL "${FOREMAN_URL:-}" '^https://[^[:space:]]+$' || true
  secret_format FOREMAN_INGEST_SECRET "${FOREMAN_INGEST_SECRET:-}" '^[^[:space:]]+$' || true
  finish secret-foreman "secret FOREMAN_URL / FOREMAN_INGEST_SECRET is missing or invalid" \
    "Set both in Infisical (project \`factory\`, environment \`prod\`, \`/shared\`) and let the sync copy them to GitHub; without them no usage reaches Foreman (docs/usage.md)."
}

# The public routes of agents/access/public-paths.json must reach the app, not Cloudflare Access: a POST with a deliberately
# wrong secret has to be answered by the Worker with 401. A redirect (the Access login) or 403 means Access is in front.
# The app's address is the setting <KEY>_URL (FOREMAN_URL for foreman). Redirects are never followed.
check_public_paths() {
  local key path var base code access title file="${PUBLIC_PATHS_FILE:-$ROOT/agents/access/public-paths.json}" name
  while IFS= read -r key; do
    var="${key^^}_URL"; base=${!var:-}; access=0
    if [ -z "$base" ]; then skip "public routes of $key" "no $var"; continue; fi
    name="$(tr '[:lower:]' '[:upper:]' <<<"${key:0:1}")${key:1}"
    while IFS= read -r path; do
      code=$(printf 'header = "Authorization: Bearer %s"\n' "wrong-secret-from-the-health-check" | curl -sS --max-time 30 -K - -o /dev/null -w '%{http_code}' \
        -X POST -H "Content-Type: application/json" --data '{}' "${base%/}$path" 2>/dev/null) || code=0
      case "$code" in
        401) ;;
        3??|403) access=1; problem "\`POST $path\` with a wrong secret answered HTTP $code instead of 401 from the Worker: Cloudflare Access is in front of the route, so the factory's requests never arrive." ;;
        0|000) problem "\`POST $path\` of $name got no answer." ;;
        *) problem "\`POST $path\` with a wrong secret answered HTTP $code instead of 401." ;;
      esac
    done < <(jq -r --arg k "$key" '.[$k][]' "$file")
    if [ "$access" = 1 ]; then title="$name's ingest route is behind Access"; else title="$name's ingest route does not answer as expected"; fi
    finish "public-$key" "$title" \
      "Run the Access workflow (\`.github/workflows/access.yml\`, dry run first) or \`bash agents/access/public.sh\`: it creates a path-scoped Access application with a Bypass policy for the route (docs/new-app.md, Public routes)."
  done < <(jq -r 'keys[]' "$file")
}

# ---------- Linear links ----------

check_linear_links() { # $1 = repo, $2 = project
  local repo=$1 pr id number branch res state attached cutoff
  cutoff=$(date -u -d '2 hours ago' +%FT%TZ)
  pr=$(gh pr list -R "$repo" --state merged --label agent-built --limit 20 --json number,headRefName,mergedAt 2>/dev/null \
    | jq -c --arg c "$cutoff" '[.[] | select(.mergedAt < $c)] | sort_by(.mergedAt) | last // empty') || pr=""
  if [ -n "$pr" ]; then
    number=$(jq -r .number <<<"$pr"); branch=$(jq -r .headRefName <<<"$pr")
    id=$(sed -nE 's/^([A-Za-z]+-[0-9]+)-.*/\1/p' <<<"$branch" | tr '[:lower:]' '[:upper:]')
    if [ -z "$id" ]; then
      problem "The last merged agent PR (#$number) has a branch (\`$branch\`) that doesn't start with a ticket identifier."
    else
      res=$(linear_gql 'query($id: String!) { issue(id: $id) { identifier state { name type } attachments(first: 50) { nodes { url } } } }' "$(jq -n --arg id "$id" '{id: $id}')" 2>/dev/null) || res=""
      state=$(jq -r '.data.issue.state.type // empty' <<<"$res" 2>/dev/null)
      attached=$(jq -r --arg u "$repo/pull/$number" '[.data.issue.attachments.nodes[]? | select(.url | endswith($u))] | length' <<<"$res" 2>/dev/null || echo 0)
      if [ -z "$state" ]; then problem "Linear has no ticket $id for the last merged agent PR (#$number)."
      else
        [ "$attached" != 0 ] || problem "$id has no link to the merged PR #$number: Linear's GitHub integration is not linking PRs of \`$repo\`."
        [ "$state" = completed ] || problem "$id is not Done although PR #$number is merged (state type: $state): Linear's GitHub automation for merged PRs is not working."
      fi
    fi
  fi
  finish "linear-${repo##*/}" "Linear is not linking PRs of ${repo##*/}" \
    "Linear → Settings → Integrations → GitHub: check that it still has access to \`$repo\` and that the pull request automations (opened → In Review, merged → Done) are on."
}

# ---------- Real Linear queries ----------

# Every query the relay (relay/src/index.ts) and the agents (agents/lib/linear.sh) send, one per NUL-terminated record.
extract_queries() {
  perl -0777 -ne 'print "$1\0" while /linear_gql\s+\x27(query[^\x27]*)\x27/g' "$ROOT/agents/lib/linear.sh"
  perl -0777 -ne 'print "$1\0" while /`(query\s[^`]*)`/g' "$ROOT/relay/src/index.ts"
}

# Sample variables come from the Factory project: $id = an issue, $t = its team, $p = the project, $n = its name, $l = a label name, $s = a state name.
check_linear_queries() {
  local ctx project_id team_id issue_id q vars name v n=0 out msg
  ctx=$(linear_project_context "$HEALTH_PROJECT" 2>/dev/null) || ctx=""
  project_id=$(jq -r '.id // empty' <<<"$ctx" 2>/dev/null); team_id=$(jq -r '.team.id // empty' <<<"$ctx" 2>/dev/null)
  if [ -z "$project_id" ]; then
    problem "The Linear project \`$HEALTH_PROJECT\` was not found (or the query failed), so the other queries have no sample data."
  else
    issue_id=$(linear_gql 'query($p: ID!) { issues(first: 1, filter: { project: { id: { eq: $p } } }) { nodes { id } } }' "$(jq -n --arg p "$project_id" '{p: $p}')" 2>/dev/null | jq -r '.data.issues.nodes[0].id // empty') || issue_id=""
    [ -n "$issue_id" ] || problem "The Linear project \`$HEALTH_PROJECT\` has no issues to use as sample data."
  fi
  if [ -n "$project_id" ] && [ -n "$issue_id" ]; then
    while IFS= read -r -d '' q; do
      n=$((n + 1))
      name=$(grep -oE '^query[[:space:]]*[A-Za-z]*' <<<"$q" | head -n1)
      vars='{}'
      while IFS= read -r v; do
        case "$v" in
          id) vars=$(jq -c --arg x "$issue_id" '.id = $x' <<<"$vars") ;;
          t) vars=$(jq -c --arg x "$team_id" '.t = $x' <<<"$vars") ;;
          p) vars=$(jq -c --arg x "$project_id" '.p = $x' <<<"$vars") ;;
          n) vars=$(jq -c --arg x "$HEALTH_PROJECT" '.n = $x' <<<"$vars") ;;
          l) vars=$(jq -c '.l = "factory:follow-up"' <<<"$vars") ;;
          s) vars=$(jq -c '.s = "Agent Working"' <<<"$vars") ;;
          *) problem "A query ($name, \`${q:0:60}…\`) uses the variable \`\$$v\` and the health check has no sample value for it: add one to \`check_linear_queries\` in \`agents/health/checks.sh\`."; vars=""; break ;;
        esac
      done < <(grep -oP '\$\K\w+(?=:)' <<<"$q" | sort -u)
      [ -n "$vars" ] || continue
      if out=$(linear_gql "$q" "$vars" 2>&1); then
        msg=$(jq -r '[.errors[]?.message] | join("; ")' <<<"$out" 2>/dev/null) || msg=""
      else
        msg=$(jq -r '[.errors[]?.message] | join("; ")' <<<"$out" 2>/dev/null) || msg=""
        [ -n "$msg" ] || msg="the request failed"
      fi
      [ -z "$msg" ] || problem "Linear rejected the query \`${q:0:80}…\`: ${msg:0:300}"
    done < <(extract_queries)
    [ "$n" -ge 8 ] || problem "Only $n queries were found in the sources (expected at least 8): the extraction in \`extract_queries\` no longer matches how the queries are written."
  fi
  finish linear-queries "Linear queries fail against the real API" \
    "A query the relay or an agent sends is rejected by Linear (too complex, renamed field, missing permission). Fix the query in \`relay/src/index.ts\` or \`agents/lib/linear.sh\`, like KOE-32 did." builder
}

# ---------- Scheduled workflows ----------

# $1 = workflow file. Prints how often it runs, in minutes: the shortest gap its `cron:` lines allow (an approximation
# that is exact for the shapes used here: every N minutes, hourly, daily, weekly, monthly). Prints nothing without a schedule.
schedule_interval() {
  grep -E '^[[:space:]]*-[[:space:]]*cron:' "$1" | sed -E 's/^[^"]*"([^"]*)".*$/\1/' | while read -r min hour dom _ dow; do
    case "$min" in \*/*) echo "${min#*/}" ;;
      *) case "$hour" in \*) echo 60 ;; \*/*) echo $((${hour#*/} * 60)) ;;
           *) if [ "$dow" != '*' ]; then echo 10080; elif [ "$dom" != '*' ]; then echo 43200; else echo 1440; fi ;;
         esac ;;
    esac
  done | sort -n | head -n1
}

# $1 = a failed workflow run (JSON). Starts it again once (`rerun`: the same run, attempt 2) and waits up to HEALTH_RERUN_WAIT
# seconds (default 600) for it. Prints success, failure, pending (not finished in time) or refused (could not be started, for
# example when the factory app's token has no `actions: write`). A run that is already an attempt 2 is never started again.
rerun_once() {
  local id attempt waited=0 limit=${HEALTH_RERUN_WAIT:-600} st
  id=$(jq -r .id <<<"$1"); attempt=$(jq -r '.run_attempt // 1' <<<"$1")
  if [ "$attempt" -gt 1 ]; then echo failure; return 0; fi
  if ! gh api -X POST "repos/$FACTORY_REPO/actions/runs/$id/rerun" >/dev/null 2>&1; then echo refused; return 0; fi
  while [ "$waited" -le "$limit" ]; do
    st=$(gh api "repos/$FACTORY_REPO/actions/runs/$id" --jq '[.status, (.conclusion // ""), (.run_attempt // 1)] | @tsv' 2>/dev/null) || st=""
    if [ "$(cut -f1 <<<"$st")" = completed ] && [ "$(cut -f3 <<<"$st")" -gt 1 ] 2>/dev/null; then
      case "$(cut -f2 <<<"$st")" in success) echo success ;; *) echo failure ;; esac; return 0
    fi
    sleep "${HEALTH_POLL:-20}"; waited=$((waited + ${HEALTH_POLL:-20}))
  done
  echo pending
}

# $1 = workflow file (path), uses $SCHEDULE_NOW (epoch). One result per scheduled workflow: `scheduled-<name>`.
# Ignored: cancelled, skipped and in-progress runs. A job that runs more than once a day is flagged only when its two latest
# finished runs both failed; a daily or weekly job after one. Also flagged: no run for more than twice its interval plus 60 minutes (at least 48 hours for a job that runs more than once a day).
check_scheduled_workflow() {
  local path=$1 file name interval need runs failing last stale allowed title
  file=$(basename "$path"); name=$(sed -nE 's/^name:[[:space:]]*"?([^"]*)"?[[:space:]]*$/\1/p' "$path" | head -n1); name=${name:-$file}
  interval=$(schedule_interval "$path"); [ -n "$interval" ] || return 0
  need=1; [ "$interval" -lt 1440 ] && need=2
  runs=$(gh api "repos/$FACTORY_REPO/actions/workflows/$file/runs?per_page=30" 2>/dev/null) || runs=""
  if ! jq -e '.workflow_runs | type == "array"' <<<"$runs" >/dev/null 2>&1; then skip "scheduled-$file" "could not read its runs"; return 0; fi
  # Finished runs that say something: success, failure, timed_out. Newest first.
  failing=$(jq -c --argjson n "$need" '[.workflow_runs[] | select(.status == "completed" and (.conclusion == "success" or .conclusion == "failure" or .conclusion == "timed_out"))] | sort_by(.created_at) | reverse
    | if length >= $n and ([.[0:$n][] | select(.conclusion != "success")] | length) == $n then .[0] else empty end' <<<"$runs")
  local again="" rerun_note=""
  # A failed job that isn't a daily one is started again once: only when that run fails too is it a problem (docs/health-check.md).
  if [ -n "$failing" ] && [ "$interval" -ne 1440 ] && [ -z "$DRY_RUN" ]; then
    again=$(rerun_once "$failing")
    case "$again" in
      success) failing="" ;;
      pending) unknown "scheduled-${file%.yml}" "$name failed" "the run started again hasn't finished"; return 0 ;;
      refused) rerun_note=" It could not be started again (the factory app's token may lack \`actions: write\`)." ;;
      *) rerun_note=" It was started again once and failed again." ;;
    esac
  fi
  if [ -n "$failing" ]; then
    local url msg job step ann since
    url=$(jq -r .html_url <<<"$failing")
    ann=$(gh api "repos/$FACTORY_REPO/actions/runs/$(jq -r .id <<<"$failing")/jobs" --jq '[.jobs[] | select(.conclusion == "failure" or .conclusion == "timed_out")][0] | "\(.id)\t\(.name)\t\([.steps[]? | select(.conclusion == "failure")][0].name // "")"' 2>/dev/null) || ann=""
    job=$(cut -f1 <<<"$ann"); msg=""
    [ -z "$job" ] || msg=$(gh api "repos/$FACTORY_REPO/check-runs/$job/annotations" --jq '[.[] | select(.annotation_level == "failure")][0].message // .[0].message // empty' 2>/dev/null | head -n1 | cut -c1-300) || msg=""
    step=$(cut -f2- <<<"$ann" | tr '\t' ' ')
    # Since when: the oldest run of the unbroken row of failures (finished runs only), within the runs read.
    since=$(jq -r '[.workflow_runs[] | select(.status == "completed" and (.conclusion == "success" or .conclusion == "failure" or .conclusion == "timed_out"))] | sort_by(.created_at) | reverse
      | (map(.conclusion == "success") | index(true)) as $i | (if $i == null then . else .[0:$i] end) | last | .created_at[0:10]' <<<"$runs")
    if [ -n "$msg" ]; then msg="failed: \`$msg\`"; else msg="failed (no error line in the run's annotations)"; fi
    problem "The latest run of *$name* (\`$file\`) $msg. Run: $url. Failing since $since.$rerun_note"
    [ -z "$step" ] || problem "Failed job and step: $step."
  fi
  title="$name failed"
  if [ "${#PROBLEMS[@]}" -eq 0 ]; then
    last=$(jq -r '[.workflow_runs[] | .created_at] | sort | last // empty' <<<"$runs")
    if [ -n "$last" ]; then
      stale=$(( SCHEDULE_NOW - $(date -u -d "$last" +%s) ))
      # Allowed gap: twice the interval plus a 60 minute grace. For a job that runs more than once a day the gap is at least 48
      # hours: GitHub throttles the schedules of a repo with little activity to a few runs a day (measured: 8-15 hours between
      # runs of the 15-minute deploy watch, the 10-minute retry and the hourly stuck check), and still skips some. Twice the
      # interval was 30 minutes (KV-124); plus 60 minutes was still too short (KV-137, then KV-141, KV-142, KV-143). A
      # schedule GitHub really paused shows as days without a run, which the 48 hours still catches.
      allowed=$((interval * 120 + 3600))
      [ "$interval" -ge 1440 ] || [ "$allowed" -ge 172800 ] || allowed=172800
      if [ "$stale" -gt "$allowed" ]; then problem "*$name* (\`$file\`) hasn't run since $last, more than its allowed gap of $((allowed / 60)) minutes (twice its $interval minute interval plus 60 minutes, at least 48 hours for a job that runs more than once a day, because GitHub throttles schedules). GitHub can pause schedules of repositories without recent activity: check Actions → $name, and push a commit or re-enable the workflow."; title="$name hasn't run"; fi
    fi
  fi
  finish "scheduled-${file%.yml}" "$title" \
    "Open the run, read the failing step's log and fix the cause (or re-enable the schedule under Actions → $name if GitHub paused it). Never fixed by this check: it only reports." builder
}

check_scheduled_workflows() {
  local f
  SCHEDULE_NOW=${HEALTH_NOW:-$(date -u +%s)}
  for f in "${SCHEDULE_DIR:-$ROOT/.github/workflows}"/*.yml; do
    [ -f "$f" ] && grep -qE '^[[:space:]]*-[[:space:]]*cron:' "$f" || continue
    # The health check can't report its own failure (docs/health-check.md): its result would need the very run that failed.
    [ "$(basename "$f")" != health.yml ] || continue
    check_scheduled_workflow "$f"
  done
}

# ---------- Workflow warnings ----------

# stdin -> stdout. Log text is untrusted: masks emails and token-like strings, drops backticks and control characters, cuts at 300.
mask_warning() {
  tr -d '\r`' | tr -c '[:print:]\n' ' ' | sed -E 's/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/<email>/g; s/(gh[pousr]_|github_pat_|sk-ant-|lin_api_|xox[a-z]-)[A-Za-z0-9_-]+/<token>/g; s/[A-Za-z0-9_+\/=-]{32,}/<token>/g' | cut -c1-300
}

# The factory's own best-effort steps warn when they carry on without something (a directory without a lockfile, a Linear call that
# failed, no usable Claude text). Those lines say nothing about the code or its actions, so they are not notices. A step that loses
# work (a ticket that could not be created) is an ::error:: and fails its own run, so it is broken, not a notice.
BEST_EFFORT_RE='has no package-lock\.json|npm ci failed in|Linear lookup failed|Linear (comment|description|label|state|upload) |Linear gave no|Claude gave no usable|Could not record Claude usage|Could not send the usage record|Foreman answered HTTP|Uploading .* to Linear failed|Could not (comment on|change the state of|add label|relate|rewrite|find or create label|read usage artifact|list the artifacts)|Couldn.t collect check details|Couldn.t read the PR head commit|Linear (project|issue|user|state|label)|FACTORY_APP_TOKEN is not set|hit the 2000-event limit|No publish times|More than [0-9]+ tickets|never uses Agent Ready|Not filing manual ticket|Could not read what shipped|pending after waiting'

# $1 = repo ("owner/name"). Reads the last 24 hours of Actions runs (every workflow, so the builder's job logs too): the
# `warning` annotations of each job, and in its log the `##[warning]` lines, npm "deprecated" notices and Node
# DeprecationWarnings. One result `warnings-<repo>` of level **notice**: never a ticket in the daily check; the weekly report
# lists them (HEALTH_WARN_WINDOW seconds back, default one day; every warning is also appended to $NOTICES_FILE when set).
# Only reports; never fails a run. Caps: 30 runs, 60 jobs per repo.
check_workflow_warnings() {
  local repo=$1 name=${1##*/} runs since merged n_runs found rid wf url jobs jid jname n=0 line
  found="$TMP/warnings-$name.jsonl"
  runs=$(gh api "repos/$repo/actions/runs?per_page=30" 2>/dev/null) || runs=""
  if ! jq -e '.workflow_runs | type == "array"' <<<"$runs" >/dev/null 2>&1; then skip "warnings-$name" "could not read its runs"; return 0; fi
  since=$(date -u -d "@$(( ${HEALTH_NOW:-$(date -u +%s)} - ${HEALTH_WARN_WINDOW:-86400} ))" +%Y-%m-%dT%H:%M:%SZ)
  # Runs from before the latest merge to main say nothing about the code as it is now (a fix may have landed since).
  merged=$(gh api "repos/$repo/commits/main" --jq '.commit.committer.date' 2>/dev/null) || merged=""
  case "$merged" in [0-9][0-9][0-9][0-9]-*Z) if [[ "$merged" > "$since" ]]; then since=$merged; fi ;; esac
  CHECK_LEVEL=notice
  : > "$found"
  n_runs=$(jq -r --arg s "$since" '[.workflow_runs[] | select(.created_at >= $s)] | length' <<<"$runs")
  while IFS=$'\t' read -r rid wf url; do
    jobs=$(gh api "repos/$repo/actions/runs/$rid/jobs?per_page=100" 2>/dev/null) || continue
    while IFS=$'\t' read -r jid jname; do
      [ "$n" -lt 60 ] || break 2; n=$((n + 1))
      {
        gh api "repos/$repo/check-runs/$jid/annotations?per_page=100" 2>/dev/null \
          | jq -r '.[]? | select(.annotation_level == "warning") | .message // empty' 2>/dev/null | head -n 20
        gh api "repos/$repo/actions/jobs/$jid/logs" 2>/dev/null \
          | sed -E 's/^[0-9T:.Z-]+ //' \
          | grep -E '^##\[warning\]|^npm warn deprecated|DeprecationWarning' | sed -E 's/^##\[warning\]//' | head -n 20
      } | while IFS= read -r line; do
        [ -n "$line" ] && ! grep -qE "$BEST_EFFORT_RE" <<<"$line" && printf '%s\n' "$line" | mask_warning | jq -Rc --arg w "$wf" --arg j "$jname" --arg u "$url" '{workflow: $w, job: $j, url: $u, text: .}'
      done >> "$found" || true
    done < <(jq -r '.jobs[]? | [.id, .name] | @tsv' <<<"$jobs")
  done < <(jq -r --arg s "$since" '.workflow_runs[] | select(.created_at >= $s) | [.id, (.name // "workflow" | gsub("[\t\n`]"; " ")), .html_url] | @tsv' <<<"$runs")
  if [ "$n_runs" -eq 0 ]; then unknown "warnings-$name" "warnings in the workflow runs of $name" "no runs since $since"; return 0; fi
  [ -z "${NOTICES_FILE:-}" ] || jq -c --arg r "$repo" '. + {repo: $r}' "$found" >> "$NOTICES_FILE"
  # One bullet per (workflow, warning): how many jobs had it, and a link to the latest run.
  while IFS= read -r line; do problem "$line"; done < <(jq -rs 'group_by([.workflow, .text]) | .[] | "*\(.[0].workflow)* (job `\(.[0].job | gsub("`"; ""))`, \(length) time\(if length > 1 then "s" else "" end) in the last 24 hours): `\(.[0].text)`. Run: \(.[0].url)"' "$found")
  finish "warnings-$name" "warnings in the workflow runs of $name" \
    "Notice only (never a ticket in the daily check; the weekly factory report lists it). Read the warning and fix its cause (for a deprecated action: bump it to a version that targets a supported Node version)."
}
