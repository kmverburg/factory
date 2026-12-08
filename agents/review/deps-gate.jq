# Dependency auto-merge gate (KV-132), one file pair. Input: --slurpfile bl/hl (lockfile at the base / head, [] when missing)
# and bp/hp (package.json). Output: {changes: [{name, from, to, kind}], problems: [text]}.
# kind: patch | minor | major | unknown. A version that isn't plain x.y.z (pre-release, range, missing) is unknown.
def ver: ([try (capture("^(?<a>[0-9]+)\\.(?<b>[0-9]+)\\.(?<c>[0-9]+)$") | [.a, .b, .c] | map(tonumber)) catch null] | first) // null;
def spec: if type == "string" then (sub("^[\\^~]"; "") | ver) else null end;
def kind($f; $t): ($f | ver) as $a | ($t | ver) as $b
  | if $a == null or $b == null then "unknown"
    elif $a[0] != $b[0] then "major" elif $a[1] != $b[1] then "minor" else "patch" end;
def kind_spec($f; $t): ($f | spec) as $a | ($t | spec) as $b
  | if $a == null or $b == null then "unknown"
    elif $a[0] != $b[0] then "major" elif $a[1] != $b[1] then "minor" else "patch" end;
def lock: if length == 0 or (.[0].packages | type) != "object" then null
  else .[0].packages | to_entries | map(select(.key != "")) | map({key, value: (.value.version // null)}) | from_entries end;
def sections: ["dependencies", "devDependencies", "peerDependencies", "optionalDependencies"];
def deps($p): ($p[0] // {}) as $o | [sections[] as $s | ($o[$s] // {}) | to_entries[] | {key: ($s + "/" + .key), value}] | from_entries;
. as $in
| ($bl | lock) as $b | ($hl | lock) as $h
| ($bp | length) as $bpn | ($hp | length) as $hpn
| (if $bpn > 0 or $hpn > 0 then
    (if $bpn == 0 or $hpn == 0 then {changes: [], problems: ["package.json is added or removed"]}
     else (deps($bp)) as $x | (deps($hp)) as $y
       | {changes: [$y | to_entries[] | select($x[.key] != null and $x[.key] != .value)
             | {name: (.key | sub("^[a-zA-Z]+/"; "")), from: $x[.key], to: .value, kind: kind_spec($x[.key]; .value)}],
          problems: ((if (($x | keys) != ($y | keys)) then ["a dependency is added or removed in package.json"] else [] end)
            + (if (($bp[0] | del(.dependencies, .devDependencies, .peerDependencies, .optionalDependencies))
                   != ($hp[0] | del(.dependencies, .devDependencies, .peerDependencies, .optionalDependencies)))
               then ["package.json changes more than dependency versions"] else [] end))} end)
  else {changes: [], problems: []} end) as $pj
| (if ($bl | length) > 0 or ($hl | length) > 0 then
    (if $b == null or $h == null then {changes: [], problems: ["the lockfile is added, removed or not in a readable format (lockfileVersion 2 or 3)"]}
     else {changes: [$h | to_entries[] | select($b[.key] != null and $b[.key] != .value)
                 | {name: (.key | sub("^.*node_modules/"; "")), from: $b[.key], to: .value, kind: kind($b[.key]; .value)}],
           problems: (if (($b | keys) != ($h | keys)) then ["the lockfile adds or removes packages"] else [] end)} end)
  else {changes: [], problems: []} end) as $lk
| {changes: ($pj.changes + $lk.changes), problems: ($pj.problems + $lk.problems)}
