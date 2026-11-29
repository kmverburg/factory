# Turns Claude's run summary (claude-execution-output.json: a message array, or the single result object of
# `claude -p --output-format json`) into one usage record. Run with: jq -f extract.jq --slurpfile prices prices.json
# --argjson meta '{ticket, agent, repo, run_url, run_id, outcome, time}'. Prints nothing when there is no result.
def price($model): ($prices[0]) as $p | ([$p.models[] | . as $m | select($model | ascii_downcase | contains($m.match))][0]) // $p.default;
def cost($u; $model): price($model) as $p
  | ((($u.input_tokens // 0) * $p.input + ($u.output_tokens // 0) * $p.output
    + ($u.cache_read_input_tokens // 0) * $p.cache_read + ($u.cache_creation_input_tokens // 0) * $p.cache_write) / 1000000);
def round6: . * 1000000 | round / 1000000;
[ (if type == "array" then .[] else . end) | objects ] as $msgs
| ($msgs | map(select(.type == "result")) | last) as $r
| select($r != null)
| ($msgs | map(select(.type == "system" and .subtype == "init" and .model != null)) | first | .model // null) as $init_model
| ($r.modelUsage // {}) as $mu
| ($r.usage // {}) as $u
| (if ($mu | length) > 0 then ($mu | to_entries | max_by((.value.inputTokens // 0) + (.value.outputTokens // 0)) | .key) else ($init_model // "unknown") end) as $model
| (if ($r.total_cost_usd | type) == "number" and $r.total_cost_usd > 0 then {v: $r.total_cost_usd, s: "claude"}
   elif ($mu | length) > 0 then {v: ([$mu | to_entries[] | cost({input_tokens: .value.inputTokens, output_tokens: .value.outputTokens,
        cache_read_input_tokens: .value.cacheReadInputTokens, cache_creation_input_tokens: .value.cacheCreationInputTokens}; .key)] | add), s: "price table"}
   else {v: cost($u; $model), s: "price table"} end) as $c
| $meta + {
    model: $model,
    input_tokens: ($u.input_tokens // 0),
    output_tokens: ($u.output_tokens // 0),
    cache_read_tokens: ($u.cache_read_input_tokens // 0),
    cache_write_tokens: ($u.cache_creation_input_tokens // 0),
    turns: ($r.num_turns // 0),
    duration_ms: ($r.duration_ms // 0),
    cost_usd: ($c.v | round6),
    cost_source: $c.s,
    is_error: ($r.is_error // false)
  }
