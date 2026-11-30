# Weekly factory report numbers. Input: {now: epoch seconds, issues: [Linear tickets as agents/insights/record.jq reads them]}.
# Every ticket becomes a ticket record (agents/insights/record.jq, the same function the collector sends to Foreman) and the
# numbers are counted from the records, so the report and Foreman can't disagree. Run with jq -L agents/insights.
# Output: {this: stats, prev: stats, health, health_reasons}. Claude only words the suggestions.
include "record";
def pct($a; $b): if $b == 0 then null else (($a * 1000 / $b) | round) / 10 end;
def top($n): .[0:$n];

# A week of finished tickets: failures, escalations and fix rounds are counted on the tickets that finished in the week.
def window($recs; $from; $to):
  ([$recs[] | select(.completed_at != null) | . + {t: (.completed_at | ts)} | select(.t >= $from and .t < $to)]) as $done
  | ([$done[] | .delivery | select(. != null)]) as $deliv
  | ([$done[] | .escalations[]] | group_by(.category) | map({reason: .[0].category, count: (map(.count) | add)}) | sort_by(-.count, .reason)) as $esc
  | ([$done[] | .failures[]] | group_by(.cause) | map({reason: .[0].cause, count: (map(.count) | add)}) | sort_by(-.count, .reason)) as $fail
  | {
      finished: ($done | length),
      autonomous: ($deliv | map(select(. == "autonomous")) | length),
      human_involved: ($deliv | map(select(. == "human_involved")) | length),
      autonomous_pct: pct($deliv | map(select(. == "autonomous")) | length; $deliv | length),
      fix_rounds_total: ([$done[].fix_rounds] | add // 0),
      tickets_with_fixes: ([$done[] | select(.fix_rounds > 0)] | length),
      round_limit_hit: ([$done[] | select(.limit_hit)] | length),
      escalations: ([$esc[].count] | add // 0),
      escalation_reasons: ($esc | top(5)),
      failed_runs: ([$fail[].count] | add // 0),
      failure_causes: ($fail | top(5))
    };

def health($t; $p):
  [ (if $t.failed_runs > $p.failed_runs then "failed runs went up (\($p.failed_runs) → \($t.failed_runs))" else empty end),
    (if $t.autonomous_pct != null and $p.autonomous_pct != null and $t.autonomous_pct < $p.autonomous_pct
       then "the autonomous share went down (\($p.autonomous_pct)% → \($t.autonomous_pct)%)" else empty end) ] as $why
  | {reasons: $why,
     health: (if ($why | length) == 0 then "onTrack"
              elif ($why | length) == 2 and $t.failed_runs >= 3 then "offTrack"
              else "atRisk" end)};

. as $in | ($in.now) as $now
| [$in.issues[] | ticket_record] as $recs
| window($recs; $now - 7 * 86400; $now + 1) as $this
| window($recs; $now - 14 * 86400; $now - 7 * 86400) as $prev
| health($this; $prev) as $h
| {this: $this, prev: $prev, health: $h.health, health_reasons: $h.reasons}
