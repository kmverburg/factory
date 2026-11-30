# shellcheck shell=bash
# Reads tickets from Linear in the shape agents/insights/record.jq reads. Sourced after agents/lib/linear.sh.
# Ticket data is big (every ticket with every comment), so it only travels through files and stdin (never a jq --arg value).

# $1 = team id, $2 = start (ISO, or "" for every ticket), $3 = output file, $4 = max pages of 25 (default 40), $5 = "archived" to include
# archived tickets. Writes a JSON array of the team's tickets updated since the start. Returns 1 when Linear can't be read.
insights_fetch_issues() {
  local after="null" i=0 out=$3 max=${4:-40} dir page nd
  dir=$(mktemp -d) || return 1
  page="$dir/page.json"; nd="$dir/nodes.ndjson"; : > "$nd"
  while [ "$i" -lt "$max" ]; do
    jq -n --arg t "$1" --arg s "$2" --argjson a "$after" --argjson arch "$([ "$5" = archived ] && echo true || echo false)" \
      '{t: $t, s: (if $s == "" then "1970-01-01T00:00:00Z" else $s end), a: $a, arch: $arch}' > "$dir/vars.json" || { rm -rf "$dir"; return 1; }
    linear_gql 'query($t: ID!, $s: DateTimeOrDuration!, $a: String, $arch: Boolean) { issues(first: 25, after: $a, includeArchived: $arch, filter: { team: { id: { eq: $t } }, updatedAt: { gte: $s } }) { pageInfo { hasNextPage endCursor } nodes { identifier title url createdAt updatedAt completedAt state { name } project { name } attachments(first: 20) { nodes { url } } labels(first: 50) { nodes { name parent { name } } } history(first: 100) { nodes { createdAt toState { name } } } comments(first: 100) { nodes { createdAt body } } } } }' \
      "$(<"$dir/vars.json")" > "$page" || { rm -rf "$dir"; return 1; }
    jq -e '.data.issues.nodes' "$page" >/dev/null 2>&1 || { rm -rf "$dir"; return 1; }
    jq -c '.data.issues.nodes[] | {identifier, title, url, createdAt, updatedAt, completedAt, state: .state.name, project: .project.name,
      prs: [.attachments.nodes[]?.url | select(test("github\\.com/[^/]+/[^/]+/pull/"))],
      labels: [.labels.nodes[] | {name, group: .parent.name}], history: [.history.nodes[] | {createdAt, to: .toState.name}], comments: .comments.nodes}' "$page" >> "$nd" || { rm -rf "$dir"; return 1; }
    if [ "$(jq -r '.data.issues.pageInfo.hasNextPage' "$page")" != true ]; then
      jq -s -c . "$nd" > "$out"; rm -rf "$dir"; return 0
    fi
    after=$(jq -c '.data.issues.pageInfo.endCursor' "$page"); i=$((i + 1))
  done
  jq -s -c . "$nd" > "$out"; rm -rf "$dir"
  echo "::warning::More than $((max * 25)) tickets; only the first $((max * 25)) were read" >&2
}
