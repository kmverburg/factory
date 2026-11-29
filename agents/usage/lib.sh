# shellcheck shell=bash
# Records Claude usage (docs/usage.md). Sourced by the scripts that run Claude. Recording never fails or slows down a run:
# every problem is a warning and every function returns 0 (except usage_run, which returns Claude's exit code).
# Env: USAGE_DIR (default $RUNNER_TEMP/factory-usage, uploaded as an artifact by the workflow), USAGE_TICKET, GITHUB_REPOSITORY,
#      GITHUB_RUN_ID, GITHUB_SERVER_URL, FOREMAN_URL + FOREMAN_INGEST_SECRET (optional: records are also sent to Foreman).
USAGE_LIB_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage_dir() { echo "${USAGE_DIR:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}/factory-usage}"; }

# $1 = record JSON. Sends it to Foreman when FOREMAN_URL and FOREMAN_INGEST_SECRET are both set; otherwise does nothing.
usage_send() {
  [ -n "$FOREMAN_URL" ] && [ -n "$FOREMAN_INGEST_SECRET" ] || return 0
  if ! curl -fsS --max-time 10 -o /dev/null -X POST "${FOREMAN_URL%/}/api/usage" \
      -H "Authorization: Bearer $FOREMAN_INGEST_SECRET" -H "Content-Type: application/json" --data "$1" 2>/dev/null; then
    echo "::warning::Could not send the usage record to Foreman"
  fi
  return 0
}

# $1 = agent (build, review, scout, issue-writer, report), $2 = outcome, $3 = Claude's run summary file.
# Optional env: USAGE_TICKET, USAGE_REPO (default $GITHUB_REPOSITORY). Adds the record to $USAGE_DIR/records.json.
usage_record() {
  local file=$3 meta rec dir
  { [ -s "$file" ] || { echo "::notice::No Claude run summary to record usage from"; return 0; }
    dir=$(usage_dir); mkdir -p "$dir"
    meta=$(jq -nc --arg ticket "${USAGE_TICKET:-${ISSUE_IDENTIFIER:-${IDENTIFIER:-}}}" --arg agent "$1" --arg repo "${USAGE_REPO:-${GITHUB_REPOSITORY:-}}" \
      --arg run_id "${GITHUB_RUN_ID:-}" --arg outcome "$2" \
      --arg run_url "${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-}/actions/runs/${GITHUB_RUN_ID:-}" \
      '{time: (now | todate), ticket: $ticket, agent: $agent, repo: $repo, run_id: $run_id, run_url: $run_url, outcome: $outcome}')
    rec=$(jq -c -f "$USAGE_LIB_DIR/extract.jq" --slurpfile prices "$USAGE_LIB_DIR/prices.json" --argjson meta "$meta" "$file")
    [ -n "$rec" ] || { echo "::notice::The Claude run summary has no result; no usage recorded"; return 0; }
    if [ -s "$dir/records.json" ]; then jq -c --argjson r "$rec" '. + [$r]' "$dir/records.json" > "$dir/records.tmp" && mv "$dir/records.tmp" "$dir/records.json"
    else jq -nc --argjson r "$rec" '[$r]' > "$dir/records.json"; fi
    usage_send "$rec"
  } || echo "::warning::Could not record Claude usage"
  return 0
}

# Runs a `claude -p` command (stdin and exit code pass through) with JSON output, records its usage as agent $1 (outcome
# "ok" or "failed") and prints the answer text as `claude -p` would. Usage: usage_run <agent> claude -p ...
usage_run() {
  local agent=$1 raw rc=0 tmp
  shift
  raw=$("$@" --output-format json) || rc=$?
  if jq -e 'type == "object" and has("result")' >/dev/null 2>&1 <<<"$raw"; then
    tmp=$(mktemp) || tmp=""
    if [ -n "$tmp" ]; then
      printf '%s' "$raw" > "$tmp"
      usage_record "$agent" "$([ "$rc" = 0 ] && echo ok || echo failed)" "$tmp"
      rm -f "$tmp"
    fi
    jq -r '.result // empty' <<<"$raw"
  else
    printf '%s\n' "$raw"
  fi
  return "$rc"
}
