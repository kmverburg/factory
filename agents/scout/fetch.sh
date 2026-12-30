#!/usr/bin/env bash
# Usage: fetch.sh <worker-name> [filters-json]
# Prints the events of a Worker from Workers Logs (Workers Observability telemetry query).
# filters-json is a JSON array of {key, operation, value}; the default is the error events.
# SCOUT_WINDOW_HOURS sets how far back to look (default 24). At most 2000 events come back per query.
# Needs CLOUDFLARE_ACCOUNT_ID and CLOUDFLARE_OBSERVABILITY_TOKEN (read-only). Never prints the token.
set -eo pipefail
: "${CLOUDFLARE_ACCOUNT_ID:?}" "${CLOUDFLARE_OBSERVABILITY_TOKEN:?}"
to=$(( $(date +%s) * 1000 ))
from=$(( to - ${SCOUT_WINDOW_HOURS:-24} * 3600 * 1000 ))
filters=${2:-'[{"key":"$metadata.level","operation":"eq","type":"string","value":"error"}]'}
body=$(jq -n --arg w "$1" --argjson from "$from" --argjson to "$to" --argjson f "$filters" '{
  queryId: "factory-log-scout", view: "events", limit: 2000,
  timeframe: {from: $from, to: $to},
  parameters: {
    filterCombination: "and",
    filters: ([{key: "$metadata.service", operation: "eq", type: "string", value: $w}]
      + [$f[] | . + {type: (.type // (if (.value | type) == "number" then "number" elif (.value | type) == "boolean" then "boolean" else "string" end))}])
  }
}')
# A 429 or 5xx (or no answer at all) is retried with a growing pause (5, 10, 20, ... seconds, at most 120; Retry-After when
# Cloudflare sends it, same cap), up to FETCH_MAX_ATTEMPTS tries (default 5). FETCH_BASE_DELAY sets the first pause.
max=${FETCH_MAX_ATTEMPTS:-5}; delay=${FETCH_BASE_DELAY:-5}
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
attempt=1
while :; do
  code=$(curl -sS -o "$work/body" -D "$work/headers" -w '%{http_code}' -X POST \
    "https://api.cloudflare.com/client/v4/accounts/$CLOUDFLARE_ACCOUNT_ID/workers/observability/telemetry/query" \
    -H "Authorization: Bearer $CLOUDFLARE_OBSERVABILITY_TOKEN" -H "Content-Type: application/json" -d "$body") || code=000
  case "$code" in
    2??) cat "$work/body"; exit 0 ;;
    000|429|5??) ;;
    *) echo "Workers Logs query for $1 failed: HTTP $code" >&2; cat "$work/body" >&2; exit 22 ;;
  esac
  if [ "$attempt" -ge "$max" ]; then
    echo "Workers Logs query for $1 failed: HTTP $code after $attempt tries" >&2; cat "$work/body" >&2 2>/dev/null || true; exit 22
  fi
  wait=$delay
  retry_after=$(tr -d '\r' < "$work/headers" 2>/dev/null | sed -n 's/^[Rr]etry-[Aa]fter: *//p' | tail -1)
  case "$retry_after" in ''|*[!0-9]*) ;; *) wait=$retry_after ;; esac
  [ "$wait" -le 120 ] || wait=120
  echo "Workers Logs answered HTTP $code for $1; try $((attempt + 1)) of $max in ${wait}s" >&2
  sleep "$wait"
  attempt=$((attempt + 1)); delay=$((delay * 2)); [ "$delay" -le 120 ] || delay=120
done
