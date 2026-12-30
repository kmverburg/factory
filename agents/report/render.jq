# Input: {report: compute.jq output, suggestions: markdown, date: "YYYY-MM-DD", link: Foreman's address or ""}.
# Prints the project update markdown: a short note. The detailed lists and trends live in Foreman's Performance screen.
def pc: if . == null then "–" else "\(.)%" end;
.report as $r | $r.this as $t | $r.prev as $p |
"## Weekly factory report, week to \(.date)\n\n"
+ "**Health: " + ({onTrack: "on track", atRisk: "at risk", offTrack: "off track"}[$r.health]) + "**"
+ (if ($r.health_reasons | length) > 0 then " (" + ($r.health_reasons | join("; ")) + ")" else "" end) + "\n\n"
+ "- Tickets finished: \($t.finished) (week before: \($p.finished))\n"
+ "- Autonomous share: \($t.autonomous_pct | pc) (week before: \($p.autonomous_pct | pc))\n"
+ "- Failed runs: \($t.failed_runs) (week before: \($p.failed_runs))\n"
+ (if (.scheduled_failed // "") != "" then "- Scheduled runs failed this week: \(.scheduled_failed)\n" else "" end) + "\n"
+ .suggestions
+ (if (.notices // "") != "" then "\n\n" + .notices else "" end)
+ "\n\n" + (if (.link // "") != "" then "Details, trends and lists: [Foreman, Performance screen](\(.link))." else "Details, trends and lists are in Foreman's Performance screen." end)
+ " Counted from the ticket records in code (docs/insights.md)."
+ (if (.marker // "") != "" then "\n\n" + .marker else "" end)
