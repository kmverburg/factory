# Input: a Workers Observability telemetry query response (or a bare array of events).
# Output: error groups, most frequent first, with {key, count, first_seen, last_seen, message, frame, sample}.
# Everything is masked first, so no group (or signature key) contains emails or tokens.

include "mask";

def first_frame:
  ((. // "") | split("\n") | map(select(test("^\\s*at\\s"))) | .[0] // "")
  | sub("^\\s+"; "")
  | gsub(":[0-9]+(:[0-9]+)?"; "")
  | gsub("\\?[^)\\s]*"; "");

def iso: (. / 1000 | floor | todate);

# A line that is only a request ("GET https://host/path"), as Workers logs the invocation of a failed request.
def request_only: test("^(GET|HEAD|POST|PUT|PATCH|DELETE|OPTIONS|CONNECT|TRACE) \\S+$");

def short($max): tostring | mask | .[0:$max];

# What is known about how a request failed, from Cloudflare's $workers fields (masked, short).
def failure_details($w):
  ($w.outcome // empty | select(. != "") | "outcome: \(short(60))"),
  (($w.event.response.status // empty) | "status: \(short(10))");

[ events[]
  | (."$metadata" // {}) as $m
  | (."$workers" // {}) as $w
  | (.source // {}) as $s
  | (($m.error // $m.message // $s.message // "") | tostring) as $raw
  | (($m.stack // $s.stack // $raw) | tostring) as $stack
  | { message: ($raw | mask | split("\n")[0] | .[0:500]),
      stack: ($stack | mask | .[0:2000]),
      ts: (.timestamp // $m.timestamp // 0),
      rid: (($w.requestId // $m.requestId // "") | tostring),
      details: ([failure_details($w)] | join(", ")) }
  | select(.message != "")
]
# Lines of one request belong together: a request-only line is dropped when the same request also logged a real error
# message, and several request-only lines of one request count once. Lines without a request id stay as they are.
| . as $all
| ([ .[] | select(.rid != "" and (.message | request_only | not)) | .rid ] | unique) as $real
| ($all | map(select(.rid != "" and (.message | request_only))) | group_by(.rid) | map(.[0])) as $firsts
| [ $all[]
    | . as $e
    | select(
        .rid == "" or (.message | request_only | not)
        or (($real | index($e.rid)) == null and ($firsts | any(.rid == $e.rid and .ts == $e.ts and .message == $e.message))))
  ]
| group_by((.message | normalize_message) + "\n" + (.stack | first_frame))
| map(sort_by(.ts)
  | { key: ((.[0].message | normalize_message) + "\n" + (.[0].stack | first_frame)),
      count: length,
      first_seen: (.[0].ts | iso),
      last_seen: (.[-1].ts | iso),
      message: .[-1].message,
      frame: (.[-1].stack | first_frame),
      sample: ({ message: .[-1].message, stack: .[-1].stack, timestamp: (.[-1].ts | iso) }
        + (if .[-1].details != "" then {details: .[-1].details} else {} end)) })
| sort_by(-.count, .key)
