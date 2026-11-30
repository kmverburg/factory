#!/usr/bin/env bash
# Sends every usage record still stored on GitHub (artifacts live up to 90 days) to Foreman, so Foreman starts with history.
# Run by .github/workflows/usage-backfill.yml, or by hand. Safe to repeat: Foreman keeps one row per run and agent, so a record
# it already has is updated, never added twice.
# Usage: FOREMAN_URL=… FOREMAN_INGEST_SECRET=… GH_TOKEN=… bash agents/usage/backfill.sh <owner/repo or repo>…
# (no repos: every repo in agents/scout/apps.json plus this one, GITHUB_REPOSITORY).
# Env: DRY_RUN=true (only count; needs no Foreman settings), USAGE_DAYS (default 90), USAGE_BATCH_RECORDS (1000) and
#      USAGE_BATCH_BYTES (900000) = Foreman's limits (1000 records, 1 MB per request) with some room.
# Anything but a 2xx answer from Foreman fails the run with the status. Exit codes: 0 done, 1 failed.
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
dry=false; [ "$DRY_RUN" != true ] || dry=true
days=${USAGE_DAYS:-90}
max_records=${USAGE_BATCH_RECORDS:-1000}
max_bytes=${USAGE_BATCH_BYTES:-900000}
for n in "$days" "$max_records" "$max_bytes"; do
  [[ $n =~ ^[1-9][0-9]*$ ]] || { echo "::error::Not a positive number: '$n'"; exit 1; }
done
if [ "$dry" = false ] && { [ -z "$FOREMAN_URL" ] || [ -z "$FOREMAN_INGEST_SECRET" ]; }; then
  echo "::error::FOREMAN_URL and FOREMAN_INGEST_SECRET are required (or run with a dry run)"; exit 1
fi
owner=${GITHUB_REPOSITORY%%/*}
repos=()
for r in "$@"; do
  [[ $r =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)?$ ]] || { echo "::error::Not a repository name: '$r'"; exit 1; }
  case "$r" in */*) repos+=("$r") ;; *) repos+=("$owner/$r") ;; esac
done
if [ ${#repos[@]} -eq 0 ]; then
  while IFS= read -r r; do repos+=("$owner/$r"); done < <(jq -r '.[].repo' "$here/../scout/apps.json")
  [ -z "$GITHUB_REPOSITORY" ] || repos+=("$GITHUB_REPOSITORY")
fi
since=$(( $(date +%s) - days * 86400 ))
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

# Collect: one array per repo, then one list. Foreman's key is (run_url, agent); the last record per key wins, as it would there.
: > "$tmp/all"
for repo in "${repos[@]}"; do
  recs=$(bash "$here/collect.sh" "$repo" "$since") || recs="[]"
  jq -e 'type == "array"' >/dev/null 2>&1 <<<"$recs" || recs="[]"
  echo "$repo: $(jq length <<<"$recs") usage record(s) in the last $days days"
  jq -c '.[]' <<<"$recs" >> "$tmp/all"
done
jq -s -c 'reduce .[] as $r ({}; .[($r.run_url // "") + "|" + ($r.agent // "")] = $r) | [.[]]' "$tmp/all" > "$tmp/records.json"
total=$(jq length "$tmp/records.json")
jq -c --argjson max "$max_records" --argjson bytes "$max_bytes" -f "$here/batches.jq" "$tmp/records.json" > "$tmp/batches"  # small: two numbers; the records are read from the file
batches=$(wc -l < "$tmp/batches" | tr -d ' ')

if [ "$dry" = true ]; then
  echo "Dry run: would send $total usage record(s) to Foreman in $batches request(s). Nothing was sent."
  exit 0
fi
if [ "$total" -eq 0 ]; then echo "No usage records to send."; exit 0; fi

received=0; new=0; existing=0; counted=true; i=0
while IFS= read -r line; do
  i=$((i + 1))
  jq -r . <<<"$line" > "$tmp/body"   # a batch can be ~900 KB: far over the 128 KB argument limit, so curl reads it from a file
  # The secret goes to curl through stdin, not the command line. Redirects are never followed.
  if ! code=$(printf 'header = "Authorization: Bearer %s"\n' "$FOREMAN_INGEST_SECRET" | curl -sS --max-time 60 -K - -o "$tmp/answer" -w '%{http_code}' \
      -X POST "${FOREMAN_URL%/}/api/usage" -H "Content-Type: application/json" --data-binary @"$tmp/body" 2>/dev/null); then
    echo "::error::Could not send batch $i of $batches to Foreman (no answer). Sent so far: $received record(s)."; exit 1
  fi
  if ! [[ $code =~ ^2[0-9][0-9]$ ]]; then
    echo "::error::Foreman answered HTTP $code instead of 2xx for batch $i of $batches; nothing more was sent. A 3xx or 403 usually means Cloudflare Access is in front of /api/usage (docs/usage.md)"; exit 1
  fi
  n=$(jq -r 'if type == "object" and (.received | type) == "number" then .received else empty end' "$tmp/answer" 2>/dev/null)
  received=$((received + ${n:-$(jq length "$tmp/body")}))
  # Foreman may say how many records were new; today it only says how many it received.
  if jq -e 'type == "object" and (.inserted | type) == "number" and (.existing | type) == "number"' "$tmp/answer" >/dev/null 2>&1; then
    new=$((new + $(jq .inserted "$tmp/answer"))); existing=$((existing + $(jq .existing "$tmp/answer")))
  else counted=false; fi
  echo "Batch $i of $batches: HTTP $code, $(jq length "$tmp/body") record(s)"
done < "$tmp/batches"
if [ "$counted" = true ]; then echo "Sent $received usage record(s) to Foreman: $new new, $existing already there."
else echo "Sent $received usage record(s) to Foreman (HTTP 2xx for every request). Foreman does not say which were new; records it already has are updated, not added twice."; fi
