#!/usr/bin/env bash
# shellcheck disable=SC2154  # perm_cf_* come from lib/cloudflare.sh
# Makes the public routes of agents/access/public-paths.json public (KV-106): for every path of every app, a path-scoped
# Cloudflare Access application with a Bypass policy for everyone is created, or reused when it exists. Repeatable.
# A public path is public together with everything below it (Cloudflare applies the exception to the whole prefix), so keep
# other routes out of that prefix; the notice is printed for every path. public-paths.json is plain JSON (no comments), so this is documented here and in docs/new-app.md.
# Usage: bash agents/access/public.sh [--dry-run]
# Env: CLOUDFLARE_API_TOKEN, CLOUDFLARE_ACCOUNT_ID; optional PUBLIC_PATHS_FILE, CF_API.
set -eo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
DRY=0; [ "$1" = "--dry-run" ] && DRY=1
FILE=${PUBLIC_PATHS_FILE:-$here/public-paths.json}
: "${CLOUDFLARE_API_TOKEN:?CLOUDFLARE_API_TOKEN is not set}" "${CLOUDFLARE_ACCOUNT_ID:?CLOUDFLARE_ACCOUNT_ID is not set}"
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
# shellcheck source=../lib/cloudflare.sh
source "$here/../lib/cloudflare.sh"

if ! cf GET "/accounts/$CLOUDFLARE_ACCOUNT_ID/access/apps?per_page=100"; then echo "::error::Could not list the Access applications: $(cf_err "$perm_cf_apps")"; exit 1; fi
apps=$(jq -c '.result // []' <<<"$CF_BODY")
fail=0
while IFS=$'\t' read -r key path; do
  # The app's own application: matches the name or the domain, and has no path of its own.
  app=$(jq -c --arg s "$key" '[.[] | select(((.domain // "") | contains("/") | not) and (((.name // "") | ascii_downcase | contains($s | ascii_downcase)) or ((.domain // "") | ascii_downcase | contains($s | ascii_downcase))))][0] // empty' <<<"$apps")
  if [ -z "$app" ]; then echo "::warning::$key: no Access application for the app matches, so $path was skipped"; fail=1; continue; fi
  domain=$(jq -r '.domain // empty' <<<"$app")
  [ -n "$domain" ] || { echo "::warning::$key: its Access application has no domain"; fail=1; continue; }
  if cf_ensure_public_path "$apps" "$domain$path" "$key public route $path" "$([ "$DRY" = 1 ] && echo dry)"; then
    echo "$([ "$DRY" = 1 ] && echo "dry run: ")$domain$path: $PUBLIC_NOTE (Bypass for everyone)"
    echo "$([ "$DRY" = 1 ] && echo "dry run: ")Note: $domain$path is public, including everything below it ($path/…): Cloudflare applies the exception to the whole prefix. Keep other routes out of that prefix."
  else echo "::error::$key: $PUBLIC_ERR"; fail=1; fi
done < <(jq -r 'to_entries[] | .key as $k | .value[] | [$k, .] | @tsv' "$FILE")
exit $fail
