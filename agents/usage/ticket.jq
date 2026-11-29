# Input: the usage records of one ticket (array). Prints the Linear comment text with the sum.
def n: tostring | [match("\\d{1,3}(?=(\\d{3})*$)"; "g").string] | join(",");
def usd: . * 100 | round / 100 | "$" + (tostring | if test("\\.\\d$") then . + "0" elif test("\\.") then . else . + ".00" end);
(map(.input_tokens + .output_tokens + .cache_read_tokens + .cache_write_tokens) | add // 0) as $tokens
| "📊 Claude usage for this ticket: \(length) run(s), \($tokens | n) tokens, about \((map(.cost_usd) | add // 0) | usd) (API-equivalent estimate: the factory runs on a subscription, so this is not what was billed).\n\n"
+ "| Agent | Runs | Tokens | Estimated cost |\n|---|---|---|---|\n"
+ (group_by(.agent) | map("| \(.[0].agent) | \(length) | \(map(.input_tokens + .output_tokens + .cache_read_tokens + .cache_write_tokens) | add | n) | \(map(.cost_usd) | add | usd) |") | join("\n"))
+ "\n\nTokens are input, output, cache read and cache write added up. Details: docs/usage.md."
