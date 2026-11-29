# Input: {now, records}. Prints the usage part of the weekly report: this week (last 7 days) against the week before.
def sum(f): map(f) | add // 0;
def tok: .input_tokens + .output_tokens + .cache_read_tokens + .cache_write_tokens;
def r2: . * 100 | round / 100;
def stats: {runs: length, tokens: sum(tok), cost: (sum(.cost_usd) | r2),
  wasted_runs: (map(select(.outcome | test("no changes"))) | length), wasted_cost: (map(select(.outcome | test("no changes"))) | sum(.cost_usd) | r2)};
def grouped(k): group_by(k) | map({name: ((.[0] | k) // "unknown"), runs: length, tokens: sum(tok), cost: (sum(.cost_usd) | r2)}) | sort_by(-.cost);
.now as $now
| ($now - 7 * 86400) as $w
| (.records | map(. + {t: (.time | fromdateiso8601)})) as $all
| ($all | map(select(.t >= $w))) as $this
| ($all | map(select(.t < $w and .t >= $w - 7 * 86400))) as $prev
| {this: ($this | stats), prev: ($prev | stats),
   per_agent: ($this | grouped(.agent)), per_app: ($this | grouped(.repo)),
   top_tickets: ($this | map(select(.ticket != "")) | grouped(.ticket) | .[:5])}
