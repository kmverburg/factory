#!/usr/bin/env bash
# Collects one ticket record per Linear ticket of team Koenv (agents/insights/record.jq) and sends them to Foreman's
# POST /api/ticket-records (docs/insights.md). Run daily by .github/workflows/insights.yml, or by hand. Safe to repeat: Foreman keeps
# one row per ticket and ignores a record older than the one it has.
# Usage: bash agents/insights/collect.sh [--dry-run] [--all]
#   --dry-run (or DRY_RUN=true): only print how many records would be sent; needs no Foreman settings.
#   --all (or ALL=true): the backfill, every ticket of the team including Done, Canceled and archived ones. Default: tickets changed in
#   the last INSIGHTS_DAYS (14) days.
# Env: LINEAR_API_KEY, FOREMAN_URL, FOREMAN_INGEST_SECRET. Optional: INSIGHTS_TEAM (default Koenv), INSIGHTS_BATCH_RECORDS (1000) and
#      INSIGHTS_BATCH_BYTES (900000) = Foreman's limits (1000 records, 1 MB per request) with some room, INSIGHTS_ISSUES_FILE
#      (recorded tickets JSON instead of Linear, for tests).
# Anything but a 2xx answer from Foreman fails the run with the status. Redirects are never followed. Exit codes: 0 done, 1 failed.
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../lib/linear.sh
source "$here/../lib/linear.sh"
# shellcheck source=lib.sh
source "$here/lib.sh"
dry=false; [ "$DRY_RUN" != true ] || dry=true
all=false; [ "$ALL" != true ] || all=true
for a in "$@"; do
  case "$a" in --dry-run) dry=true ;; --all) all=true ;; *) echo "::error::Unknown argument: $a"; exit 1 ;; esac
done
days=${INSIGHTS_DAYS:-14}
max_records=${INSIGHTS_BATCH_RECORDS:-1000}
max_bytes=${INSIGHTS_BATCH_BYTES:-900000}
for n in "$days" "$max_records" "$max_bytes"; do
  [[ $n =~ ^[1-9][0-9]*$ ]] || { echo "::error::Not a positive number: '$n'"; exit 1; }
done
if [ "$dry" = false ] && { [ -z "$FOREMAN_URL" ] || [ -z "$FOREMAN_INGEST_SECRET" ]; }; then
  echo "::error::FOREMAN_URL and FOREMAN_INGEST_SECRET are required (or run with a dry run)"; exit 1
fi
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

if [ -n "$INSIGHTS_ISSUES_FILE" ]; then cp "$INSIGHTS_ISSUES_FILE" "$tmp/issues.json"
else
  [ -n "$LINEAR_API_KEY" ] || { echo "::error::LINEAR_API_KEY is required"; exit 1; }
  team=${INSIGHTS_TEAM:-Koenv}
  team_id=$(linear_gql 'query($n: String!) { teams(first: 1, filter: { name: { eqIgnoreCase: $n } }) { nodes { id } } }' "$(jq -n --arg n "$team" '{n: $n}')" 2>/dev/null | jq -r '.data.teams.nodes[0].id // empty' 2>/dev/null) || team_id=""
  [ -n "$team_id" ] || { echo "::error::Linear team '$team' not found"; exit 1; }
  if [ "$all" = true ]; then insights_fetch_issues "$team_id" "" "$tmp/issues.json" 2000 archived
  else insights_fetch_issues "$team_id" "$(date -u -d "@$(( $(date +%s) - days * 86400 ))" +%Y-%m-%dT%H:%M:%SZ)" "$tmp/issues.json" 400
  fi || { echo "::error::Could not read the tickets from Linear"; exit 1; }
fi
# One record per ticket; compact lines in a file (never a command-line argument).
jq -c -L "$here" 'include "record"; [.[] | ticket_record]' "$tmp/issues.json" > "$tmp/records.json" || { echo "::error::Could not build the ticket records"; exit 1; }
total=$(jq length "$tmp/records.json")
jq -c --argjson max "$max_records" --argjson bytes "$max_bytes" -f "$here/../usage/batches.jq" "$tmp/records.json" > "$tmp/batches"  # small: two numbers; the records are read from the file
batches=$(wc -l < "$tmp/batches" | tr -d ' ')
scope="changed in the last $days days"; [ "$all" = false ] || scope="all, including Done, Canceled and archived"

if [ "$dry" = true ]; then
  echo "Dry run: would send $total ticket record(s) ($scope) to Foreman in $batches request(s). Nothing was sent."
  exit 0
fi
if [ "$total" -eq 0 ]; then echo "No ticket records to send ($scope)."; exit 0; fi

sent=0; stored=0; ignored=0; i=0
while IFS= read -r line; do
  i=$((i + 1))
  jq -r . <<<"$line" > "$tmp/body"   # a batch can be ~900 KB: far over the 128 KB argument limit, so curl reads it from a file
  # The secret goes to curl through stdin, not the command line. Redirects are never followed.
  if ! code=$(printf 'header = "Authorization: Bearer %s"\n' "$FOREMAN_INGEST_SECRET" | curl -sS --max-time 60 -K - -o "$tmp/answer" -w '%{http_code}' \
      -X POST "${FOREMAN_URL%/}/api/ticket-records" -H "Content-Type: application/json" --data-binary @"$tmp/body" 2>/dev/null); then
    echo "::error::Could not send batch $i of $batches to Foreman (no answer). Sent so far: $sent record(s)."; exit 1
  fi
  if ! [[ $code =~ ^2[0-9][0-9]$ ]]; then
    echo "::error::Foreman answered HTTP $code instead of 2xx for batch $i of $batches; nothing more was sent. A 3xx or 403 usually means Cloudflare Access is in front of /api/ticket-records (docs/insights.md)"; exit 1
  fi
  n=$(jq length "$tmp/body")
  sent=$((sent + n))
  s=$(jq -r 'if type == "object" and (.stored | type) == "number" then .stored else empty end' "$tmp/answer" 2>/dev/null)
  g=$(jq -r 'if type == "object" and (.ignored | type) == "number" then .ignored else empty end' "$tmp/answer" 2>/dev/null)
  stored=$((stored + ${s:-$n})); ignored=$((ignored + ${g:-0}))
  echo "Batch $i of $batches: HTTP $code, $n record(s), ${g:-0} ignored as older"
done < "$tmp/batches"
echo "Sent $sent ticket record(s) to Foreman ($scope): $stored stored, $ignored ignored as older."
