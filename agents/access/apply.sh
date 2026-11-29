#!/usr/bin/env bash
# shellcheck disable=SC2154  # perm_cf_* come from lib/cloudflare.sh
# Puts the standard Access policy ("Factory apps") on existing apps' Cloudflare Access applications (KV-100).
# Usage: bash agents/access/apply.sh [--dry-run] <app> [<app> ...]
#   <app> is matched against the Access applications' names and domains (case-insensitive), e.g. backpack feast foreman.
# Creates the reusable policy first if it doesn't exist (copied from the rules of ACCESS_POLICY_SOURCE, default backpack),
# then attaches it. An app-specific policy is removed only when its rules are exactly the same as "Factory apps";
# otherwise it stays (the standard policy is added next to it) and the output says what differs. The standard policy is
# always attached before anything is removed, in one request, so nobody is locked out.
# Env: CLOUDFLARE_API_TOKEN, CLOUDFLARE_ACCOUNT_ID; optional ACCESS_POLICY_NAME, ACCESS_POLICY_SOURCE, CF_API.
set -eo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
DRY=0; [ "$1" = "--dry-run" ] && { DRY=1; shift; }
[ $# -gt 0 ] || { echo "Usage: apply.sh [--dry-run] <app> [<app> ...]" >&2; exit 2; }
: "${CLOUDFLARE_API_TOKEN:?CLOUDFLARE_API_TOKEN is not set}" "${CLOUDFLARE_ACCOUNT_ID:?CLOUDFLARE_ACCOUNT_ID is not set}"
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
# shellcheck source=../lib/cloudflare.sh
source "$here/../lib/cloudflare.sh"

fail=0
if ! cf GET "/accounts/$CLOUDFLARE_ACCOUNT_ID/access/apps?per_page=100"; then echo "::error::Could not list the Access applications: $(cf_err "$perm_cf_apps")"; exit 1; fi
apps=$(jq -c '.result // []' <<<"$CF_BODY")
if [ "$DRY" = 1 ]; then
  cf GET "/accounts/$CLOUDFLARE_ACCOUNT_ID/access/policies?per_page=100" || { echo "::error::$(cf_err "$perm_cf_apps")"; exit 1; }
  POLICY_ID=$(jq -r --arg n "$ACCESS_POLICY_NAME" '[.result[]? | select(.name == $n)][0].id // empty' <<<"$CF_BODY")
  [ -n "$POLICY_ID" ] && echo "dry run: policy \"$ACCESS_POLICY_NAME\" exists" || echo "dry run: would create the policy \"$ACCESS_POLICY_NAME\" from the app matching \"$ACCESS_POLICY_SOURCE\""
else
  cf_ensure_policy "$apps" || { echo "::error::$POLICY_ERR"; exit 1; }
  echo "policy \"$ACCESS_POLICY_NAME\": $POLICY_NOTE"
  cf GET "/accounts/$CLOUDFLARE_ACCOUNT_ID/access/policies/$POLICY_ID" || { echo "::error::Could not read the policy: $(cf_err "$perm_cf_apps")"; exit 1; }
  standard=$(jq -c "$POLICY_RULES" <<<"$(jq -c .result <<<"$CF_BODY")")
fi

for a in "$@"; do
  app=$(jq -c --arg s "$a" '[.[] | select(((.domain // "") | contains("/") | not) and (((.name // "") | ascii_downcase | contains($s | ascii_downcase)) or ((.domain // "") | ascii_downcase | contains($s | ascii_downcase))))][0] // empty' <<<"$apps")
  if [ -z "$app" ]; then echo "::warning::$a: no Access application matches"; fail=1; continue; fi
  label="$a ($(jq -r '.domain // .name' <<<"$app"))"
  if [ "$DRY" = 1 ]; then echo "dry run: would attach \"$ACCESS_POLICY_NAME\" to $label"; continue; fi
  # Does every app-specific policy have exactly the standard rules? Then they can go; otherwise the policy is added next to them.
  specific=$(jq -c --arg p "$POLICY_ID" '[.policies[]? | select(type == "object" and .id != $p and (.reusable | not))]' <<<"$app")
  differing=$(jq -c --argjson std "$standard" "[.[] | select(($POLICY_RULES) != \$std) | .name]" <<<"$specific")
  others=$(jq -c --arg p "$POLICY_ID" '[.policies[]? | select(type == "object" and .id != $p and .reusable)] | length' <<<"$app")
  if [ "$differing" = "[]" ] && [ "$others" = 0 ]; then mode=replace; else mode=add; fi
  if cf_attach_policy "$app" "$POLICY_ID" "$mode"; then
    echo "ok: $label: $ACCESS_POLICY_NAME $ATTACH_NOTE"
    [ "$mode" = add ] || true
    [ "$differing" = "[]" ] || echo "note: $label keeps its own policy (${differing}): its rules differ from \"$ACCESS_POLICY_NAME\", so it was not removed. Compare the two in Cloudflare Zero Trust → Access → Policies."
    [ "$others" = 0 ] || echo "note: $label also uses other reusable policies; they were left attached."
  else echo "::error::$label: $ATTACH_ERR"; fail=1; fi
done
exit $fail
