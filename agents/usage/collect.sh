#!/usr/bin/env bash
# Prints one JSON array with the usage records stored as `factory-usage-*` artifacts of a repo's Actions runs.
# Usage: collect.sh <owner/repo> [since (epoch seconds, default: 90 days ago)]   Env: GH_TOKEN (needs actions: read).
# Problems (a missing artifact, an unreadable zip) are warnings; the records that could be read are still printed.
set -o pipefail
repo=$1
since=${2:-$(( $(date +%s) - 90 * 86400 ))}
[ -n "$repo" ] || { echo "usage: collect.sh <owner/repo> [since]" >&2; exit 2; }
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
list=$(gh api --paginate "repos/$repo/actions/artifacts?per_page=100" --jq '.artifacts[] | select((.name | startswith("factory-usage-")) and (.expired | not)) | [.id, .created_at] | @tsv' 2>/dev/null) \
  || { echo "::warning::Could not list the artifacts of $repo" >&2; list=""; }
: > "$tmp/all"
while IFS=$'\t' read -r id created; do
  [ -n "$id" ] || continue
  [ "$(date -u -d "$created" +%s 2>/dev/null || echo 0)" -ge "$since" ] || continue
  if gh api "repos/$repo/actions/artifacts/$id/zip" > "$tmp/a.zip" 2>/dev/null && unzip -p "$tmp/a.zip" records.json 2>/dev/null | jq -c '.[]' >> "$tmp/all" 2>/dev/null; then :
  else echo "::warning::Could not read usage artifact $id of $repo" >&2; fi
done <<<"$list"
jq -s -c 'unique_by([.run_id, .agent, .time, .ticket, .cost_usd, .output_tokens])' "$tmp/all"
