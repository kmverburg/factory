#!/usr/bin/env bash
# Sends every usage record still stored on GitHub (artifacts live up to 90 days) to Foreman once, so Foreman starts with history.
# Usage: FOREMAN_URL=… FOREMAN_INGEST_SECRET=… GH_TOKEN=… bash agents/usage/backfill.sh <owner/repo>…
# (no repos: every repo in agents/scout/apps.json plus this one, GITHUB_REPOSITORY). Prints how many records were sent.
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
source "$here/lib.sh"
{ [ -n "$FOREMAN_URL" ] && [ -n "$FOREMAN_INGEST_SECRET" ]; } || { echo "FOREMAN_URL and FOREMAN_INGEST_SECRET are required" >&2; exit 1; }
repos=("$@")
if [ ${#repos[@]} -eq 0 ]; then
  owner=${GITHUB_REPOSITORY%%/*}
  while IFS= read -r r; do repos+=("$owner/$r"); done < <(jq -r '.[].repo' "$here/../scout/apps.json")
  [ -z "$GITHUB_REPOSITORY" ] || repos+=("$GITHUB_REPOSITORY")
fi
sent=0
for repo in "${repos[@]}"; do
  recs=$(bash "$here/collect.sh" "$repo") || continue
  while IFS= read -r rec; do
    [ -n "$rec" ] || continue
    usage_send "$rec"; sent=$((sent + 1))
  done < <(jq -c '.[]' <<<"$recs")
done
echo "Sent $sent usage record(s) to Foreman."
