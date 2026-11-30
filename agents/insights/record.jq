# The ticket record (docs/insights.md): the one place where a Linear ticket is turned into what Foreman stores (the contract of
# KV-111) and what the weekly report counts. Used by collect.sh and agents/report/compute.jq (jq -L agents/insights).
# A ticket is {identifier, title, url, createdAt, updatedAt, completedAt, state, project, prs: [urls],
#   labels: [{name, group}], history: [{createdAt, to}], comments: [{createdAt, body}]}.
def ts: if . == null then null else (sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) end;
def iso: if . == null then null else todate end;
def lbl($g): [.labels[]? | select((.group // "" | ascii_downcase) == ($g | ascii_downcase)) | .name | ascii_downcase][0] // null;
def has_label($n): [.labels[]? | .name | ascii_downcase] | index($n | ascii_downcase) != null;
# The reason of an escalation or a failed run, normalised so the same cause groups together.
def norm: gsub("https?://[^ )]+"; "<link>") | gsub("#[0-9]+"; "#N") | gsub("[0-9]+"; "N") | gsub("[`*]"; "") | gsub("\\s+"; " ") | sub("^ "; "") | sub(" $"; "") | .[0:120];
def is_escalation: (.body | startswith("🙋")) and (.body | contains("Reviewer agent wants you to look at"));
# Structured: the reviewer's category marker (<!-- factory-escalation: a,b -->). Older comments only have text: the bullets, normalised.
def escalation_categories:
  (.body | capture("<!-- factory-escalation: (?<c>[a-z,-]+) -->").c // "" | split(",") | map(select(. != ""))) as $cats
  | if ($cats | length) > 0 then $cats else [.body | split("\n")[] | select(startswith("- ")) | .[2:] | norm | select(length > 0)] end;
def failure_cause: if (.body | contains("Claude reported:")) then ((.body | split("Claude reported:")[1] | split("\n") | map(select(length > 0 and (startswith("`") | not))) | .[0] // "") | norm) else "" end
  | if . == "" then "no cause reported" else . end;
def counted($key): group_by(.) | map({($key): .[0], count: length}) | sort_by(-.count, .[$key]);
def source:
  if has_label("source:logs") then "scout" elif has_label("factory:health") then "health"
  elif has_label("factory:follow-up") then "reviewer_follow_up" elif has_label("factory:rule-proposal") then "rule_proposal"
  elif has_label("factory:dependencies") then "deps" elif has_label("New app") then "new_app"
  elif lbl("Origin") == "agent" then "other" elif lbl("Origin") == "human" then "linear" else null end;
# The last move to Agent Ready (at or before $limit when given).
def ready_at($limit): [.history[]? | select((.to // "" | ascii_downcase) == "agent ready") | .createdAt | ts | select($limit == null or . <= $limit)] | max;

def ticket_record:
  (.completedAt | ts) as $c
  | ready_at($c) as $r
  | [.comments[]? | select(is_escalation)] as $esc
  | [.comments[]? | select(.body | startswith("💥"))] as $fail
  | [.prs[]? | (capture("github\\.com/(?<r>[^/]+/[^/]+)/pull/[0-9]+")? | .r)][0] as $repo
  | {
      ticket: .identifier,
      title: (.title // null | if . == null then null else .[0:200] end),
      url: (.url // null),
      project: (.project // null),
      repo: $repo,
      status: (.state // "Unknown"),
      created_at: (.createdAt | ts | iso),
      completed_at: ($c | iso),
      origin: lbl("Origin"),
      source: source,
      delivery: (lbl("Delivery") | if . == null then null else gsub(" "; "_") end),
      manual: has_label("factory:manual"),
      agent_ready_at: ($r | iso),
      lead_time_seconds: (if $c != null and $r != null then $c - $r else null end),
      fix_rounds: ([.comments[]? | select(.body | contains("Reviewer asked for fixes on"))] | length),
      limit_hit: ([$esc[] | (escalation_categories | index("fix-cap") != null) or (.body | contains("automatic rounds"))] | any),
      escalations: ([$esc[] | escalation_categories[]] | counted("category")),
      failures: ([$fail[] | failure_cause] | counted("cause")),
      updated_at: ((.updatedAt // .completedAt // .createdAt) | ts | iso)
    };
