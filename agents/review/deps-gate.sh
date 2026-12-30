#!/usr/bin/env bash
# Reviewer: may a dependency PR be approved and merged without Koen (KV-132)? Writes .factory-review/deps-gate.json:
# {applies, security, eligible, failed: [{condition, text}], notes: [text]}. Plain code, so the reviewer prompt can't be
# talked out of it. Needs git history of the base branch, .factory-review/{pr.json,diff.patch,ticket-info.json} and
# DEPS_GATE_CHECKS (a file with the PR's checks as JSON from checks_list). Never fails the run: on any error it says "not eligible".
# Eligible: only package.json / package-lock.json change, every version change of a package in package.json is a patch or minor
# (a minor bump of a 0.x package only for security fixes), no major jump, no dependency added or removed in package.json, no new
# install script or package from outside the npm registry anywhere in the lockfile, and all other checks pass. Packages below
# the ones in package.json are not judged by version (KV-171). The reviewer's own verdict is the last condition (publish.sh).
set -eo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$here/workflows.sh"
out=.factory-review/deps-gate.json
info=.factory-review/ticket-info.json
rm -f "$out"
if [ "${AGENT_PR:-}" != "true" ] || ! jq -e '(.labels // []) | index("factory:dependencies") != null' "$info" >/dev/null 2>&1; then
  echo '{"applies":false}' > "$out"; exit 0
fi
security=false
jq -e '(.description // "") | test("depsig-[^`[:space:]]*-security")' "$info" >/dev/null 2>&1 && security=true
failed='[]'
add() { failed=$(jq -c --arg c "$1" --arg t "$2" '. + [{condition: $c, text: $t}]' <<<"$failed"); }

base=$(jq -r '.baseRefName // "main"' .factory-review/pr.json)
mb=$(git merge-base "origin/$base" HEAD 2>/dev/null) || mb=""
files=$({ jq -r '.files[]?.path // empty' .factory-review/pr.json; sed -nE 's#^diff --git a/(.+) b/(.+)$#\1\n\2#p' .factory-review/diff.patch; } | sort -u)
other=$(grep -vE '(^|/)package(-lock)?\.json$' <<<"$files" | head -n 5 | tr '\n' ' ' || true)
[ -z "$files" ] && add files "No changed files found."
[ -z "$other" ] || add files "Changes files other than package.json and package-lock.json: ${other% }."

changes='[]'; problems='[]'; lock_changed=false
if [ -z "$mb" ]; then problems='["the base branch could not be compared"]'
else
  while IFS= read -r dir; do
    [ "$dir" = "." ] && dir=""
    show() { git show "$1:$2" 2>/dev/null || true; }
    bp=$(show "$mb" "${dir}package.json"); hp=$(show HEAD "${dir}package.json")
    bl=$(show "$mb" "${dir}package-lock.json"); hl=$(show HEAD "${dir}package-lock.json")
    # A missing or unreadable file is an empty slurpfile, which the filter reports as a problem.
    res=$(jq -n -c --slurpfile bp <(jq -c . <<<"$bp" 2>/dev/null || true) --slurpfile hp <(jq -c . <<<"$hp" 2>/dev/null || true) \
      --slurpfile bl <(jq -c . <<<"$bl" 2>/dev/null || true) --slurpfile hl <(jq -c . <<<"$hl" 2>/dev/null || true) \
      -f "$here/deps-gate.jq" 2>/dev/null) || res='{"changes":[],"problems":["a dependency file could not be read"]}'
    changes=$(jq -c --argjson r "$res" '. + $r.changes' <<<"$changes")
    problems=$(jq -c --argjson r "$res" '. + $r.problems' <<<"$problems")
    [ "$(jq -r '.lock_changed // false' <<<"$res")" != true ] || lock_changed=true
  done < <(grep -E '(^|/)package(-lock)?\.json$' <<<"$files" | sed -E 's#package(-lock)?\.json$##; s#^$#.#' | sort -u)
fi
[ "$(jq length <<<"$changes")" != "0" ] || [ "$(jq length <<<"$problems")" != "0" ] || [ "$lock_changed" = true ] || problems='["no dependency version change could be read"]'
list() { jq -r --arg k "$1" '[.[] | select(.kind == $k) | "\(.name) \(.from) → \(.to)"] | unique | .[:5] | join(", ")' <<<"$changes"; }
n() { jq --arg k "$1" '[.[] | select(.kind == $k)] | length' <<<"$changes"; }
notes='[]'
if [ "$(n major)" != "0" ]; then
  if [ "$security" = true ]; then
    add major "This security fix needs a major version bump ($(list major)), which only Koen approves."
    notes=$(jq -c '. + ["A security fix that needs a major bump always goes to Koen."]' <<<"$notes")
  else add major "Jumps a major version: $(list major)."; fi
fi
[ "$(n unknown)" = "0" ] || add version "A version could not be read as x.y.z (or ^x.y.z, ~x.y.z), so it is not treated as a patch or minor bump: $(list unknown)."
if [ "$security" != true ] && [ "$(n zero-minor)" != "0" ]; then add version "Contains a minor bump of a 0.x package, which can break (only patch bumps merge automatically for those): $(list zero-minor)."; fi
[ "$(jq length <<<"$problems")" = "0" ] || add version "Not only a dependency version bump: $(jq -r 'unique | join("; ")' <<<"$problems")."

# All other checks (the Cloudflare preview build included) must have passed.
if [ -f "${DEPS_GATE_CHECKS:-}" ] && bad=$(jq -r '[.[] | select(.bucket != "pass" and .bucket != "skipping") | "\(.name) (\(.bucket))"] | join(", ")' "$DEPS_GATE_CHECKS" 2>/dev/null); then
  [ -z "$bad" ] || add checks "Checks not passing: $bad."
else add checks "The PR's checks could not be read."; fi

jq -n --argjson f "$failed" --argjson s "$security" --argjson n "$notes" \
  '{applies: true, security: $s, eligible: ($f | length == 0), failed: $f, notes: $n}' > "$out"
