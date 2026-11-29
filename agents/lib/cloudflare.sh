# shellcheck shell=bash disable=SC2034,SC2154
# Cloudflare helpers shared by the new app workflow and agents/access/apply.sh (KV-100): the API call with its
# real answer, errors that name the token, and the one standard Access policy ("Factory apps") every app uses.
# Needs: CLOUDFLARE_API_TOKEN, CLOUDFLARE_ACCOUNT_ID, $work (a scratch directory). Optional: CF_API,
# ACCESS_POLICY_NAME (default "Factory apps"), ACCESS_POLICY_SOURCE (the app whose rules the policy is copied
# from the first time, matched against Access application names and domains; default "backpack").
# Nothing here prints a token; only its type and last 4 characters.

CF_API=${CF_API:-https://api.cloudflare.com/client/v4}
ACCESS_POLICY_NAME=${ACCESS_POLICY_NAME:-Factory apps}
ACCESS_POLICY_SOURCE=${ACCESS_POLICY_SOURCE:-backpack}

# "account token (cfat_, ends in abcd)", "user token (cfut_, …)" or "token of unknown type (…)".
cf_token_kind() { case "$CLOUDFLARE_API_TOKEN" in cfat_*) echo account ;; cfut_*) echo user ;; *) echo unknown ;; esac; }
cf_token_desc() {
  local kind last4=${CLOUDFLARE_API_TOKEN: -4}
  kind=$(cf_token_kind)
  case "$kind" in
    account) echo "account token (cfat_…$last4)" ;;
    user) echo "user token (cfut_…$last4)" ;;
    *) echo "token of unknown type (…$last4)" ;;
  esac
}
# Where the permission to read the token itself is set, by token type.
cf_perm_self() {
  case "$(cf_token_kind)" in
    account) echo "Cloudflare token: Account → API Tokens → Read" ;;
    *) echo "Cloudflare token: User → API Tokens → Read" ;;
  esac
}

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
# Cloudflare's real answer: "HTTP 403: <errors[].message>." the token that was used, and for permission errors $1.
cf_err() {
  local msg hint="" tok
  tok=" Token used: $(cf_token_desc)."
  msg=$(jq -r '[.errors[]? | (.message // empty)] | join("; ")' <<<"$CF_BODY" 2>/dev/null) || msg=""
  if [ -z "$msg" ] && ! jq -e . >/dev/null 2>&1 <<<"$CF_BODY"; then msg=$(printf '%s' "$CF_BODY" | tr '\n' ' ' | head -c 200); fi
  if [ "$CF_STATUS" = 000 ]; then echo "no response from Cloudflare (${CF_CURL_ERR:-curl gave no error text}).$tok"; return; fi
  [ -n "$msg" ] || msg="no error text in the response"
  case "$CF_STATUS" in 401|403) [ -z "$1" ] || hint=" Permission needed: $1." ;; esac
  echo "HTTP $CF_STATUS: $msg.$tok$hint"
}
perm_cf_apps="Cloudflare token: Account → Access: Apps and Policies → Edit"
perm_cf_org="Cloudflare token: Account → Access: Organizations, Identity Providers, and Groups → Read"

# --- The standard Access policy -------------------------------------------------------------------------------
# The rules of a policy, for comparing: decision, include, exclude, require (their order doesn't matter).
POLICY_RULES='{decision, include: ((.include // []) | map(tojson) | sort), exclude: ((.exclude // []) | map(tojson) | sort), require: ((.require // []) | map(tojson) | sort)}'

# Sets POLICY_ID (and POLICY_NOTE "created"/"reused"). Reuses the policy named $ACCESS_POLICY_NAME and never changes
# it. If there is none, creates it as a reusable policy from the rules of the allow policy of the source app.
# $1 = JSON list of the Access applications (the answer of GET .../access/apps). Returns 1 with POLICY_ERR set.
POLICY_ID=""; POLICY_NOTE=""; POLICY_ERR=""
cf_ensure_policy() {
  local acc=$CLOUDFLARE_ACCOUNT_ID src n body pol
  POLICY_ID=""; POLICY_NOTE=""; POLICY_ERR=""
  if ! cf GET "/accounts/$acc/access/policies?per_page=100"; then
    POLICY_ERR="Could not list the reusable Access policies: $(cf_err "$perm_cf_apps")"; return 1
  fi
  POLICY_ID=$(jq -r --arg n "$ACCESS_POLICY_NAME" '[.result[]? | select(.name == $n)][0].id // empty' <<<"$CF_BODY" 2>/dev/null) || POLICY_ID=""
  if [ -n "$POLICY_ID" ]; then POLICY_NOTE="reused"; return 0; fi
  src=$(jq -c --arg s "$ACCESS_POLICY_SOURCE" '[.[]? | select(((.domain // "") | contains("/") | not) and (((.name // "") | ascii_downcase | contains($s | ascii_downcase)) or ((.domain // "") | ascii_downcase | contains($s | ascii_downcase))))][0] // empty' <<<"$1" 2>/dev/null) || src=""
  if [ -z "$src" ]; then POLICY_ERR="There is no reusable Access policy \"$ACCESS_POLICY_NAME\" yet, and no Access application matching \"$ACCESS_POLICY_SOURCE\" to copy its rules from."; return 1; fi
  # The app's allow policies; a policy that is only a reference (an id without rules) is read first.
  pol='[]'
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    if [ "$(jq 'has("include")' <<<"$p")" != true ] && [ -n "$(jq -r '.id // empty' <<<"$p")" ]; then
      cf GET "/accounts/$acc/access/policies/$(jq -r .id <<<"$p")" && p=$(jq -c .result <<<"$CF_BODY") || { POLICY_ERR="Could not read a policy of the Access application to copy: $(cf_err "$perm_cf_apps")"; return 1; }
    fi
    pol=$(jq -c --argjson p "$p" '. + [$p]' <<<"$pol")
  done < <(jq -c '.policies[]?' <<<"$src")
  n=$(jq '[.[] | select(.decision == "allow")] | length' <<<"$pol")
  if [ "$n" != 1 ]; then POLICY_ERR="The Access application matching \"$ACCESS_POLICY_SOURCE\" has $n allow policies; expected exactly one to copy. Create the reusable policy \"$ACCESS_POLICY_NAME\" by hand."; return 1; fi
  body=$(jq -c --arg n "$ACCESS_POLICY_NAME" '[.[] | select(.decision == "allow")][0] | {name: $n, decision, include: (.include // []), exclude: (.exclude // []), require: (.require // [])} + (if .session_duration then {session_duration} else {} end)' <<<"$pol")
  if ! cf POST "/accounts/$acc/access/policies" "$body"; then POLICY_ERR="Could not create the reusable Access policy \"$ACCESS_POLICY_NAME\": $(cf_err "$perm_cf_apps")"; return 1; fi
  POLICY_ID=$(jq -r '.result.id // empty' <<<"$CF_BODY" 2>/dev/null) || POLICY_ID=""
  if [ -z "$POLICY_ID" ]; then POLICY_ERR="Could not create the reusable Access policy \"$ACCESS_POLICY_NAME\": HTTP $CF_STATUS: the answer had no policy id. Token used: $(cf_token_desc)."; return 1; fi
  POLICY_NOTE="created"
}

# Attaches the standard policy to an existing Access application. The policy is attached in the same request that
# removes the app-specific ones (mode "replace"), or next to them (mode "add"), so nobody is locked out in between.
# $1 = application JSON (an item of the apps list), $2 = POLICY_ID, $3 = replace|add. Sets ATTACH_NOTE; returns 1
# with ATTACH_ERR set. Afterwards app-specific policies that were replaced are deleted.
ATTACH_NOTE=""; ATTACH_ERR=""
cf_attach_policy() {
  local acc=$CLOUDFLARE_ACCOUNT_ID app=$1 pid=$2 mode=$3 id full ids old op
  ATTACH_NOTE=""; ATTACH_ERR=""
  id=$(jq -r '.id // empty' <<<"$app")
  ids=$(jq -c '[.policies[]? | (if type == "object" then .id else . end)]' <<<"$app")
  if [ "$mode" = replace ] && [ "$ids" = "$(jq -nc --arg p "$pid" '[$p]')" ]; then ATTACH_NOTE="already attached"; return 0; fi
  if [ "$mode" = add ] && jq -e --arg p "$pid" 'index($p) != null' <<<"$ids" >/dev/null; then ATTACH_NOTE="already attached"; return 0; fi
  if ! cf GET "/accounts/$acc/access/apps/$id"; then ATTACH_ERR="Could not read the Access application: $(cf_err "$perm_cf_apps")"; return 1; fi
  full=$(jq -c .result <<<"$CF_BODY")
  old=$(jq -c --arg p "$pid" '[.policies[]? | select(type == "object" and .id != $p)]' <<<"$full")
  if [ "$mode" = replace ]; then ids=$(jq -nc --arg p "$pid" '[$p]')
  else ids=$(jq -c --arg p "$pid" '[.policies[]? | (if type == "object" then .id else . end)] + [$p] | unique' <<<"$full"); fi
  if ! cf PUT "/accounts/$acc/access/apps/$id" "$(jq -c --argjson ids "$ids" '.policies = $ids' <<<"$full")"; then
    ATTACH_ERR="Could not attach \"$ACCESS_POLICY_NAME\" to the Access application: $(cf_err "$perm_cf_apps")"; return 1
  fi
  ATTACH_NOTE="attached"
  if [ "$mode" = replace ]; then
    # Only now, with the standard policy in place, the app-specific policies go (reusable ones stay).
    while IFS= read -r op; do
      [ -n "$op" ] || continue
      [ "$(jq -r '.reusable // false' <<<"$op")" = true ] && continue
      cf DELETE "/accounts/$acc/access/apps/$id/policies/$(jq -r .id <<<"$op")" || echo "warning: could not delete the app-specific policy: $(cf_err "$perm_cf_apps")" >&2
    done < <(jq -c '.[]' <<<"$old")
    ATTACH_NOTE="replaced the app-specific policy"
  fi
}

# --- Public routes (agents/access/public-paths.json) ---------------------------------------------------------
# A path-scoped Access application ("<domain><path>") with a Bypass policy for everyone. It is more specific than the
# whole-domain application, so Access lets that one route through (the app itself checks a secret there) and the rest
# of the app stays behind the standard login.
# $1 = JSON list of the Access applications (.result of GET .../access/apps), $2 = "<domain><path>", $3 = name,
# $4 = "dry" to change nothing. Sets PUBLIC_NOTE ("created", "reused", "would create", "would reuse"); returns 1 with
# PUBLIC_ERR set.
PUBLIC_NOTE=""; PUBLIC_ERR=""
cf_ensure_public_path() {
  local existing body
  PUBLIC_NOTE=""; PUBLIC_ERR=""
  existing=$(jq -c --arg d "$2" '[.[]? | select(.domain == $d)][0] // empty' <<<"$1" 2>/dev/null) || existing=""
  if [ -n "$existing" ]; then
    # Reused only when it lets everyone through; anything else would still block the route.
    if jq -e '[.policies[]? | select(type == "object") | .decision] | (length == 0 or index("bypass") != null)' <<<"$existing" >/dev/null 2>&1; then
      PUBLIC_NOTE=$([ "$4" = dry ] && echo "would reuse" || echo "reused"); return 0
    fi
    PUBLIC_ERR="The Access application for $2 exists but has no Bypass policy, so the route is not public. Give it a Bypass policy for everyone in Cloudflare Zero Trust → Access → Applications."; return 1
  fi
  if [ "$4" = dry ]; then PUBLIC_NOTE="would create"; return 0; fi
  body=$(jq -nc --arg d "$2" --arg n "$3" '{name: $n, domain: $d, type: "self_hosted", session_duration: "24h",
    policies: [{name: "Public route", decision: "bypass", include: [{everyone: {}}]}]}')
  if ! cf POST "/accounts/$CLOUDFLARE_ACCOUNT_ID/access/apps" "$body"; then
    PUBLIC_ERR="Could not create the Access application for $2: $(cf_err "$perm_cf_apps")"; return 1
  fi
  PUBLIC_NOTE="created"
}
