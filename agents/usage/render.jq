# Input: output of report.jq. Prints the "Claude usage" section of the weekly report (markdown), or nothing without records.
def n: tostring | [match("\\d{1,3}(?=(\\d{3})*$)"; "g").string] | join(",");
def usd: "$" + (. * 100 | round / 100 | tostring | if test("\\.\\d$") then . + "0" elif test("\\.") then . else . + ".00" end);
def row($name; f): "| \($name) | \(.this | f) | \(.prev | f) |";
def tbl($l): if length == 0 then "- none" else "| \($l) | Runs | Tokens | Est. cost |\n|---|---|---|---|\n" + (map("| \(.name) | \(.runs) | \(.tokens | n) | \(.cost | usd) |") | join("\n")) end;
if (.this.runs + .prev.runs) == 0 then empty else
"### Claude usage\n\nFrom the usage records of the factory's runs (docs/usage.md). Costs are API-equivalent estimates: the factory runs on a subscription.\n\n"
+ "| | This week | Week before |\n|---|---|---|\n"
+ ([row("Runs"; .runs | n), row("Tokens"; .tokens | n), row("Estimated cost"; .cost | usd),
    row("Runs that changed nothing"; "\(.wasted_runs) (\(.wasted_cost | usd))")] | join("\n"))
+ "\n\n**Per agent**\n\n" + (.per_agent | tbl("Agent"))
+ "\n\n**Per app**\n\n" + (.per_app | tbl("App"))
+ "\n\n**Five most expensive tickets**\n\n" + (.top_tickets | tbl("Ticket"))
+ "\n\n\"Runs that changed nothing\" are fix rounds where the builder pushed no change; their cost is wasted."
end
