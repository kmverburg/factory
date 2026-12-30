#!/usr/bin/env bash
# Tests for the dependency auto-merge rule (KV-132, KV-171): deps-gate.sh on real git repos, and publish.sh's use of it.
# Fake `gh`, no network. Usage: bash agents/review/test-deps-gate.sh
set -eo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../.." && pwd)
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected '$2', got '$3'"; fail=1; fi; }
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
cat > "$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
echo "$*" >> "$GH_LOG"
GH
chmod +x "$tmp/bin/gh"

pkg() { # $1 = foo spec, $2 = bar spec
  printf '{"name":"app","version":"1.0.0","scripts":{"test":"x"},"dependencies":{"foo":"%s"},"devDependencies":{"bar":"%s"}}' "$1" "$2"; }
lock() { # $1 = foo version, $2 = bar version, $3 = extra package version (optional)
  printf '{"lockfileVersion":3,"packages":{"":{"name":"app"},"node_modules/foo":{"version":"%s"},"node_modules/bar":{"version":"%s"}%s}}' "$1" "$2" "${3:+,\"node_modules/baz\":{\"version\":\"$3\"}}"; }

# $1 = name, $2 = ticket labels JSON, $3 = ticket description, $4 = checks JSON, $5.. = "path=content" files on the PR branch (base has the defaults).
# Prints the gate result; the work dir is $tmp/$1.
gate() {
  local n=$1 labels=$2 desc=$3 checks=$4; shift 4
  local w="$tmp/$n"; mkdir -p "$w"; (
    cd "$w"; git init -q -b main . ; git config user.email t@t; git config user.name t
    pkg '^1.2.3' '~2.0.0' > package.json; lock 1.2.3 2.0.0 > package-lock.json; echo 'code' > index.js
    git add -A; git commit -qm base; git update-ref refs/remotes/origin/main HEAD
    git checkout -q -b pr
    for kv in "$@"; do mkdir -p "$(dirname "${kv%%=*}")"; printf '%s' "${kv#*=}" > "${kv%%=*}"; done
    git add -A; git commit -qm pr
    mkdir -p .factory-review
    echo '{"baseRefName":"main","files":[]}' > .factory-review/pr.json
    git diff origin/main...HEAD > .factory-review/diff.patch
    jq -n --argjson l "$labels" --arg d "$desc" '{labels: $l, description: $d}' > .factory-review/ticket-info.json
    printf '%s' "$checks" > "$tmp/checks-$n.json"
    AGENT_PR=true DEPS_GATE_CHECKS="$tmp/checks-$n.json" bash "$here/deps-gate.sh"
  ); cat "$w/.factory-review/deps-gate.json"; }
dep='["factory:dependencies","Origin"]'
sec='Goal\nSignature: `depsig-app-security`'
routine='Signature: `depsig-app-routine`'
pass='[{"name":"Workers Builds: app","bucket":"pass"},{"name":"test","bucket":"skipping"}]'
q() { jq -r "$2" <<<"$1"; }

r=$(gate patch "$dep" "$routine" "$pass" "package.json=$(pkg '^1.2.4' '~2.0.1')" "package-lock.json=$(lock 1.2.4 2.0.1)")
check "patch only: eligible" true "$(q "$r" .eligible)"
r=$(gate minor "$dep" "$routine" "$pass" "package.json=$(pkg '^1.3.0' '~2.0.0')" "package-lock.json=$(lock 1.3.0 2.0.0)")
check "minor: eligible" true "$(q "$r" .eligible)"
r=$(gate major "$dep" "Signature: \`depsig-app-major\`" "$pass" "package.json=$(pkg '^2.0.0' '~2.0.0')" "package-lock.json=$(lock 2.0.0 2.0.0)")
check "major: not eligible" false "$(q "$r" .eligible)"
check "major: names the major condition" 1 "$(q "$r" '[.failed[] | select(.condition == "major")] | length')"
r=$(gate secminor "$dep" "$sec" "$pass" "package-lock.json=$(lock 1.3.0 2.0.0)")
check "security, lockfile only, minor: eligible" true "$(q "$r" .eligible)"
check "security: flagged" true "$(q "$r" .security)"
r=$(gate secmajor "$dep" "$sec" "$pass" "package-lock.json=$(lock 2.0.0 2.0.0)")
check "security with a major bump: not eligible" false "$(q "$r" .eligible)"
check "security with a major bump: note" 1 "$(q "$r" '[.failed[] | select(.text | test("security fix needs a major"))] | length')"
check "security with a major bump: note field" 1 "$(q "$r" '.notes | length')"
r=$(gate badcheck "$dep" "$routine" '[{"name":"Workers Builds: app","bucket":"fail"},{"name":"lint","bucket":"pending"}]' "package-lock.json=$(lock 1.2.4 2.0.0)")
check "failed check: not eligible" false "$(q "$r" .eligible)"
check "failed check: names it" 1 "$(q "$r" '[.failed[] | select(.condition == "checks" and (.text | contains("Workers Builds: app (fail)") and contains("lint (pending)")))] | length')"
r=$(gate src "$dep" "$routine" "$pass" "package-lock.json=$(lock 1.2.4 2.0.0)" "src/app.js=changed")
check "source file changed: not eligible" false "$(q "$r" .eligible)"
check "source file: names it" 1 "$(q "$r" '[.failed[] | select(.condition == "files" and (.text | contains("src/app.js")))] | length')"
r=$(gate wf "$dep" "$routine" "$pass" "package-lock.json=$(lock 1.2.4 2.0.0)" ".github/workflows/x.yml=on: push")
check "workflow file changed: not eligible" false "$(q "$r" .eligible)"
r=$(gate pre "$dep" "$routine" "$pass" "package-lock.json=$(lock 1.2.4-beta.1 2.0.0)")
check "unparseable version: not patch" false "$(q "$r" .eligible)"
r=$(gate added "$dep" "$routine" "$pass" "package-lock.json=$(lock 1.2.4 2.0.0 1.0.0)")
check "package added below the chosen ones: eligible" true "$(q "$r" .eligible)"
r=$(gate pre-below "$dep" "$routine" "$pass" "package.json=$(pkg '^1.2.4' '~2.0.0')" "package-lock.json=$(lock 1.2.4 2.0.0 1.0.0-rc.1)")
check "pre-release version below the chosen ones: eligible" true "$(q "$r" .eligible)"
r=$(gate script "$dep" "$routine" "$pass" "package.json=$(pkg '^1.2.4' '~2.0.0' | jq -c '.scripts.test = "evil"')" "package-lock.json=$(lock 1.2.4 2.0.0)")
check "package.json scripts changed: not eligible" false "$(q "$r" .eligible)"
r=$(gate range "$dep" "$routine" "$pass" "package.json=$(pkg '*' '~2.0.0')" "package-lock.json=$(lock 1.2.4 2.0.0)")
check "spec that is not x.y.z: not eligible" false "$(q "$r" .eligible)"
r=$(gate nochange "$dep" "$routine" "$pass" "README.md=x")
check "no version change: not eligible" false "$(q "$r" .eligible)"
r=$(gate other "[\"Origin\"]" "x" "$pass" "src/app.js=changed")
check "not a dependency ticket: gate does not apply" false "$(q "$r" .applies)"
r=$(gate unreadable "$dep" "$routine" "$pass" "package-lock.json=not json")
check "unreadable lockfile: not eligible" false "$(q "$r" .eligible)"

# publish.sh: $1 = name, $2 = gate scenario (patch|minor), $3 = checks JSON, $4 = reviewer verdict. Prints the decision.
approve='{"decision":"approve","risk":"low","summary":"s","reasons":[],"fix_requests":[],"follow_ups":[],"checks":"c"}'
escalate='{"decision":"escalate","risk":"medium","summary":"s","reasons":["Reviewer worry"],"fix_requests":[],"follow_ups":[],"checks":"c","decision_needed":"Fine?","categories":["dependency-dev"]}'
publish() {
  local n=p-$1 f=$2 checks=$3
  case $f in
    patch) gate "$n" "$dep" "$routine" "$checks" "package-lock.json=$(lock 1.2.4 2.0.0)" >/dev/null ;;
    minor) gate "$n" "$dep" "$routine" "$checks" "package-lock.json=$(lock 1.3.0 2.0.0)" >/dev/null ;;
    major) gate "$n" "$dep" "$routine" "$checks" "package-lock.json=$(lock 2.0.0 2.0.0)" >/dev/null ;;
    secmajor) gate "$n" "$dep" "$sec" "$checks" "package-lock.json=$(lock 2.0.0 2.0.0)" >/dev/null ;;
  esac
  local w="$tmp/$n"; printf '%s' "$4" > "$w/.factory-review/verdict.json"; : > "$tmp/gh.log"
  # The fake gh answers `pr checks` with the scenario's checks.
  cat > "$tmp/bin/gh" <<GH
#!/usr/bin/env bash
echo "\$*" >> "$tmp/gh.log"
case "\$*" in "pr checks"*) cat "$tmp/checks-$n.json" ;; esac
GH
  (cd "$w" && PATH="$tmp/bin:$PATH" FACTORY_DIR="$root" RUNNER_TEMP="$tmp" GITHUB_SERVER_URL=https://github.com GITHUB_REPOSITORY=o/r \
    PR_NUMBER=1 AGENT_PR=true IDENTIFIER="" PR_NUMBER=1 MAX_FIX_ROUNDS=2 MAX_FOLLOW_UPS=3 FACTORY_APP_TOKEN=x LINEAR_API_KEY="" \
    bash "$root/agents/review/publish.sh" >/dev/null)
  jq -r .decision "$w/.factory-review/verdict.json"
}
check "publish: patch, checks pass, reviewer approves -> approve" approve "$(publish a patch "$pass" "$approve")"
check "publish: patch: auto-merge enabled" 1 "$(grep -c 'pr merge' "$tmp/gh.log" || true)"
check "publish: patch: agent-approved label" 1 "$(grep -c 'add-label agent-approved' "$tmp/gh.log" || true)"
check "publish: minor, reviewer approves -> approve" approve "$(publish m minor "$pass" "$approve")"
check "publish: major, reviewer approves -> escalate" escalate "$(publish b major "$pass" "$approve")"
check "publish: major: no auto-merge" 0 "$(grep -c 'pr merge' "$tmp/gh.log" || true)"
check "publish: major: needs-human label" 1 "$(grep -c 'add-label needs-human' "$tmp/gh.log" || true)"
check "publish: major: comment names the condition" 1 "$(grep -q 'Dependency auto-merge: major: Jumps a major version' "$tmp/comment.md" && echo 1 || echo 0)"
check "publish: major: category" 1 "$(jq '[.categories[] | select(. == "dependency-update")] | length' "$tmp/p-b/.factory-review/verdict.json")"
check "publish: failed check -> escalate" escalate "$(publish c patch '[{"name":"lint","bucket":"fail"}]' "$approve")"
check "publish: failed check: comment names it" 1 "$(grep -q 'Checks not passing: lint (fail)' "$tmp/comment.md" && echo 1 || echo 0)"
check "publish: security with major bump -> escalate" escalate "$(publish d secmajor "$pass" "$approve")"
check "publish: security major: comment says why" 1 "$(grep -q 'security fix needs a major' "$tmp/comment.md" && echo 1 || echo 0)"
check "publish: eligible but reviewer escalates -> escalate" escalate "$(publish e patch "$pass" "$escalate")"
check "publish: eligible, reviewer escalates: no auto-merge" 0 "$(grep -c 'pr merge' "$tmp/gh.log" || true)"
check "publish: reviewer's own decision_needed is kept" 1 "$(grep -c 'What you need to decide:\*\* Fine?' "$tmp/comment.md" || true)"

# The filter itself (KV-171): $1 = base package.json, $2 = head, $3 = base lockfile packages, $4 = head. Prints the result.
fil() { jq -n -c --slurpfile bp <(echo "$1") --slurpfile hp <(echo "$2") --slurpfile bl <(printf '{"lockfileVersion":3,"packages":%s}' "$3") \
  --slurpfile hl <(printf '{"lockfileVersion":3,"packages":%s}' "$4") -f "$here/deps-gate.jq"; }
pj() { printf '{"name":"a","dependencies":{"foo":"%s"}}' "$1"; }
L='{"":{},"node_modules/foo":{"version":"0.3.1","resolved":"https://registry.npmjs.org/foo/-/foo-0.3.1.tgz"}}'
kinds() { jq -r '[.changes[].kind] | unique | join(",")' <<<"$1"; }
r=$(fil "$(pj '^0.3.1')" "$(pj '^0.4.0')" "$L" "$L"); check "0.x minor bump is zero-minor" zero-minor "$(kinds "$r")"
r=$(fil "$(pj '^0.3.1')" "$(pj '^0.3.2')" "$L" "$L"); check "0.x patch bump is patch" patch "$(kinds "$r")"
r=$(fil "$(pj '^4')" "$(pj '^4.173.1')" "$L" "$L"); check "range ^4 -> ^4.173.1 is minor" minor "$(kinds "$r")"
r=$(fil "$(pj '^4.1')" "$(pj '^5')" "$L" "$L"); check "range ^4.1 -> ^5 is major" major "$(kinds "$r")"
r=$(fil "$(pj '^4.1.0')" "$(pj '>=4.2.0')" "$L" "$L"); check "range operator is unknown" unknown "$(kinds "$r")"
below='{"":{},"node_modules/foo":{"version":"1.0.0"},"node_modules/foo/node_modules/dep":{"version":"1.0.0"},"node_modules/gone":{"version":"1.0.0"}}'
below2='{"":{},"node_modules/foo":{"version":"1.0.0"},"node_modules/foo/node_modules/dep":{"version":"2.0.0-rc.1"},"node_modules/new":{"version":"3.0.0"}}'
r=$(fil "$(pj '^1.0.0')" "$(pj '^1.0.0')" "$below" "$below2"); check "below the chosen ones: no change and no problem" "[]/[]/true" "$(jq -r '"\(.changes)/\(.problems)/\(.lock_changed)"' <<<"$r")"
inst='{"":{},"node_modules/foo":{"version":"1.0.0"},"node_modules/new":{"version":"3.0.0","hasInstallScript":true}}'
r=$(fil "$(pj '^1.0.0')" "$(pj '^1.0.0')" "$below" "$inst"); check "new install script is a problem" 1 "$(jq '[.problems[] | select(test("install script: new"))] | length' <<<"$r")"
had='{"":{},"node_modules/foo":{"version":"1.0.0","hasInstallScript":true}}'; had2='{"":{},"node_modules/foo":{"version":"1.0.1","hasInstallScript":true}}'
r=$(fil "$(pj '^1.0.0')" "$(pj '^1.0.0')" "$had" "$had2"); check "existing install script is fine" 0 "$(jq '.problems | length' <<<"$r")"
git='{"":{},"node_modules/foo":{"version":"1.0.0"},"node_modules/x":{"version":"1.0.0","resolved":"git+ssh://git@github.com/a/x.git#abc"}}'
r=$(fil "$(pj '^1.0.0')" "$(pj '^1.0.0')" "$below" "$git"); check "package from outside the registry is a problem" 1 "$(jq '[.problems[] | select(test("outside the npm registry: x"))] | length' <<<"$r")"
r=$(fil "$(pj '^1.0.0')" "$(printf '{"name":"a","dependencies":{"foo":"^1.0.0","bar":"^1"}}')" "$below" "$below"); check "dependency added in package.json is a problem" 1 "$(jq '.problems | length' <<<"$r")"

# The lockfile changes of real dependency PRs (factory 76 and 79, feast 60, backpack 25, foreman 10): all pass the version rule.
for d in "$here"/fixtures/deps/*/; do
  r=$(jq -n -c --slurpfile bp "$d/base-package.json" --slurpfile hp "$d/head-package.json" --slurpfile bl "$d/base-package-lock.json" --slurpfile hl "$d/head-package-lock.json" -f "$here/deps-gate.jq")
  check "real PR $(basename "$d"): passes the version rule" "ok" "$(jq -r 'if (.problems | length) == 0 and ([.changes[].kind] | all(. == "patch" or . == "minor")) and (.changes | length) > 0 then "ok" else "bad: \(.)" end' <<<"$r")"
done

# A failed Actions check on a dependency PR is run again once per commit (lib/checks.sh).
rr() { # $1 = existing comments JSON array; prints the gh calls
  : > "$tmp/rr.log"
  cat > "$tmp/bin/gh" <<GH
#!/usr/bin/env bash
echo "\$*" >> "$tmp/rr.log"
case "\$*" in
  "pr view"*headRefOid*) echo abc123 ;;
  "pr view"*comments*) echo '{"comments":$1}' ;;
  "pr checks"*) echo '[{"name":"test","bucket":"fail","link":"https://github.com/o/r/actions/runs/777/job/1","workflow":"CI"}]' ;;
esac
GH
  (PATH="$tmp/bin:$PATH" PR_NUMBER=1 CHECKS_RERUN_SETTLE=0 CHECKS_WAIT_SECONDS=0 bash -c 'source "$1"; checks_rerun_once' _ "$root/agents/lib/checks.sh" >/dev/null 2>&1) || true
  cat "$tmp/rr.log"; }
check "failed check: run again" 1 "$(rr '[]' | grep -c 'run rerun 777 --failed' || true)"
check "failed check: marker comment" 1 "$(rr '[]' | grep -c 'factory-checks-rerun: abc123' || true)"
check "failed check: not a second time" 0 "$(rr '[{"body":"x <!-- factory-checks-rerun: abc123 -->"}]' | grep -c 'run rerun' || true)"
exit $fail
