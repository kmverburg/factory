# Notices of the week for the weekly factory report (docs/weekly-report.md).
# Input: array of {repo, workflow, job, url, text}: the workflow warnings of every repo in the last 7 days.
# Args: $prev = the previous report's body (its hidden notices marker lists the repos that had a deprecation that week).
# Output: {markdown, marker, repeated}: a short section grouped by cause across repos, the hidden marker for the next
# report, and the repos whose deprecation was in two reports in a row (at most one ticket per repo).
def cause: ascii_downcase | gsub("[0-9]+"; "N") | .[0:120];
def deprecation: test("deprecat"; "i");
($prev | [capture("<!-- factory-notices:(?<l>[^>]*)-->").l // "" | scan("deprecation:([^ ]+)")[0]]) as $before
| (group_by(.text | cause)
   | map({text: .[0].text, deprecation: (.[0].text | deprecation), count: length, repos: (map(.repo | split("/")[-1]) | unique)})
   | sort_by(-.count)) as $groups
| ([.[] | select(.text | deprecation) | .repo | split("/")[-1]] | unique) as $dep
| {
    markdown: (if length == 0 then "### Notices\n- No workflow warnings this week."
      else "### Notices (workflow warnings, grouped by cause)\n"
        + ($groups[0:5] | map("- `\(.text)`: \(.count) time\(if .count > 1 then "s" else "" end) in \(.repos | join(", "))") | join("\n"))
        + (if ($groups | length) > 5 then "\n- and \(($groups | length) - 5) more cause(s)" else "" end) end),
    marker: ("<!-- factory-notices: " + ($dep | map("deprecation:" + .) | join(" ")) + " -->"),
    repeated: ($dep | map(select(. as $r | $before | index($r)))),
    texts: ([.[] | select(.text | deprecation) | {repo: (.repo | split("/")[-1]), text, workflow, url}] | group_by(.repo) | map({key: .[0].repo, value: (unique_by(.text | cause) | .[0:3])}) | from_entries)
  }
