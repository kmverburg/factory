# Dependency auto-merge gate (KV-132, KV-171), one file pair. Input: --slurpfile bl/hl (lockfile at the base / head, [] when missing)
# and bp/hp (package.json). Output: {changes: [{name, from, to, kind}], problems: [text], lock_changed: bool}.
# Versions are judged only for the packages in package.json (the ones we chose), never for what sits below them in the lockfile.
# kind: patch | minor | zero-minor (a minor bump of a 0.x package, which can break) | major | unknown.
# A version that isn't x.y.z, ^x.y.z, ~x.y.z (a missing minor or patch counts as 0, so ^4 -> ^4.173.1 is a minor bump) is unknown.
def ver: ([try (capture("^(?<a>[0-9]+)(?:\\.(?<b>[0-9]+))?(?:\\.(?<c>[0-9]+))?$") | [.a, (.b // "0"), (.c // "0")] | map(tonumber)) catch null] | first) // null;
def exact: if type == "string" and test("^[0-9]+\\.[0-9]+\\.[0-9]+$") then ver else null end;
def spec: if type == "string" then (sub("^[\\^~]"; "") | ver) else null end;
def cmp($a; $b):
  if $a == null or $b == null then "unknown"
  elif $a[0] != $b[0] then "major"
  elif $a[1] != $b[1] then (if $a[0] == 0 then "zero-minor" else "minor" end)
  else "patch" end;
def kind($f; $t): cmp($f | exact; $t | exact);
def kind_spec($f; $t): cmp($f | spec; $t | spec);
def lock: if length == 0 or (.[0].packages | type) != "object" then null else .[0].packages | del(.[""]) end;
def sections: ["dependencies", "devDependencies", "peerDependencies", "optionalDependencies"];
def deps($p): ($p[0] // {}) as $o | [sections[] as $s | ($o[$s] // {}) | to_entries[] | {key: ($s + "/" + .key), value}] | from_entries;
def names($p): [deps($p) | keys[] | sub("^[a-zA-Z]+/"; "")] | unique;
def registry: type == "string" and (startswith("https://registry.npmjs.org/") or startswith("https://registry.yarnpkg.com/"));
. as $in
| ($bl | lock) as $b | ($hl | lock) as $h
| ($bp | length) as $bpn | ($hp | length) as $hpn
| (if $bpn > 0 and $hpn > 0 then
    (deps($bp)) as $x | (deps($hp)) as $y
    | {changes: [$y | to_entries[] | select($x[.key] != null and $x[.key] != .value)
          | {name: (.key | sub("^[a-zA-Z]+/"; "")), from: $x[.key], to: .value, kind: kind_spec($x[.key]; .value)}],
       problems: ((if (($x | keys) != ($y | keys)) then ["a dependency is added or removed in package.json"] else [] end)
         + (if (($bp[0] | del(.dependencies, .devDependencies, .peerDependencies, .optionalDependencies))
                != ($hp[0] | del(.dependencies, .devDependencies, .peerDependencies, .optionalDependencies)))
            then ["package.json changes more than dependency versions"] else [] end))}
  elif $bpn > 0 or $hpn > 0 then {changes: [], problems: ["package.json is added or removed"]}
  elif ($bl | length) > 0 or ($hl | length) > 0 then {changes: [], problems: ["package.json could not be read"]}
  else {changes: [], problems: []} end) as $pj
| (if ($bl | length) > 0 or ($hl | length) > 0 then
    (if $b == null or $h == null then {changes: [], problems: ["the lockfile is added, removed or not in a readable format (lockfileVersion 2 or 3)"], changed: false}
     else
       (names($hp)) as $direct
       | {changes: [$direct[] as $n | ("node_modules/" + $n) as $k
             | select($b[$k] != null and $h[$k] != null and ($b[$k].version // null) != ($h[$k].version // null))
             | {name: $n, from: ($b[$k].version // null), to: ($h[$k].version // null), kind: kind($b[$k].version // null; $h[$k].version // null)}],
          changed: ($b != $h),
          # What a package brings in the lockfile, however deep: a new install script or a source outside the npm registry.
          problems: ([$h | to_entries[] | .key as $k | .value as $v | ($b[$k] // null) as $o
              | select(($v.hasInstallScript == true and ($o == null or $o.hasInstallScript != true))
                    or (($v.link == true or ($v.resolved != null and ($v.resolved | registry | not))) and ($o == null or $o.resolved != $v.resolved or $o.link != $v.link)))
              | (if ($v.hasInstallScript == true and ($o == null or $o.hasInstallScript != true)) then "a package gets an install script: " else "a package comes from outside the npm registry: " end)
                + ($k | sub("^.*node_modules/"; ""))] | unique | .[:5])} end)
  else {changes: [], problems: [], changed: false} end) as $lk
| {changes: ($pj.changes + $lk.changes), problems: ($pj.problems + $lk.problems), lock_changed: $lk.changed}
