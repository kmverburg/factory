# Splits an array of usage records into request bodies for Foreman, one compact JSON array per line.
# Foreman accepts at most 1000 records and 1 MB per request. Args: --argjson max <records> --argjson bytes <body size>.
reduce .[] as $r ({done: [], cur: [], size: 2};
  ($r | tojson | utf8bytelength) as $n
  | if (.cur | length) > 0 and ((.cur | length) >= $max or .size + $n + 1 > $bytes)
    then .done += [.cur] | .cur = [$r] | .size = 2 + $n
    else .cur += [$r] | .size += $n + 1 end)
| .done + (if (.cur | length) > 0 then [.cur] else [] end) | .[] | tojson
