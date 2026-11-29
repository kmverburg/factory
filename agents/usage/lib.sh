# shellcheck shell=bash
# Records Claude usage (docs/usage.md). Sourced by the scripts that run Claude. Recording never fails or slows down a run:
# every problem is a warning and every function returns 0 (except usage_run, which returns Claude's exit code).
# Env: USAGE_DIR (default $RUNNER_TEMP/factory-usage, uploaded as an artifact by the workflow), USAGE_TICKET, GITHUB_REPOSITORY,
#      GITHUB_RUN_ID, GITHUB_SERVER_URL, FOREMAN_URL + FOREMAN_INGEST_SECRET (optional: records are also sent to Foreman).
USAGE_LIB_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage_dir() { echo "${USAGE_DIR:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}/factory-usage}"; }

# $1 = record JSON. Sends it to Foreman when FOREMAN_URL and FOREMAN_INGEST_SECRET are both set. Anything but a 2xx answer is
# a warning (a redirect to a login page, 401 and 403 included); redirects are never followed, so the secret only goes to
# FOREMAN_URL. Without the settings the run says so once (a marker file in the usage directory), on stderr because usage_run
# callers capture stdout.
usage_send() {
  local code dir flag
  if [ -z "$FOREMAN_URL" ] || [ -z "$FOREMAN_INGEST_SECRET" ]; then
    dir=$(usage_dir); flag="$dir/.send-skipped"
    if [ ! -e "$flag" ]; then
      echo "::notice::Usage is not sent to Foreman: FOREMAN_URL / FOREMAN_INGEST_SECRET not set" >&2
      mkdir -p "$dir" 2>/dev/null && : > "$flag" 2>/dev/null || true
    fi
    return 0
  fi
  # The secret goes to curl through stdin, not the command line.
  if ! code=$(printf 'header = "Authorization: Bearer %s"\n' "$FOREMAN_INGEST_SECRET" | curl -sS --max-time 10 -K - -o /dev/null -w '%{http_code}' \
      -X POST "${FOREMAN_URL%/}/api/usage" -H "Content-Type: application/json" --data "$1" 2>/dev/null); then
    echo "::warning::Could not send the usage record to Foreman (no answer)"
  elif ! [[ $code =~ ^2[0-9][0-9]$ ]]; then
    echo "::warning::Foreman answered HTTP $code instead of 2xx; the usage record was not stored. A 3xx or 403 usually means Cloudflare Access is in front of /api/usage (docs/usage.md)"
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
