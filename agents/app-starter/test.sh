#!/usr/bin/env bash
# Tests for the app starter (KV-89): fills in the placeholders for a sample app, installs it and runs its own
# tests, so the starter can't silently break. Needs Node 20+, network (npm, Playwright's Chromium) and nothing
# else; SKIP_INSTALL=1 only checks the placeholders and the file checks. Usage: bash agents/app-starter/test.sh
set -eo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../.." && pwd)
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected '$2', got '$3'"; fail=1; fi; }
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fill() { bash "$here/fill.sh" "$@" 2>&1; }

# --- placeholders
export APP_NAME=sample-app APP_DOMAIN=sample.example.com APP_DESCRIPTION="A sample app, it's for testing"
out=$(fill "$tmp/app") || { echo "FAIL fill: $out"; exit 1; }
check "fill: no placeholders left" "" "$(grep -rl '{{APP_' "$tmp/app" || true)"
check "fill: name in package.json" "sample-app" "$(jq -r .name "$tmp/app/package.json")"
check "fill: description in package.json" "$APP_DESCRIPTION" "$(jq -r .description "$tmp/app/package.json")"
check "fill: name in lock file" "sample-app" "$(jq -r .name "$tmp/app/package-lock.json")"
check "fill: route in wrangler.toml" 'routes = [{ pattern = "sample.example.com", custom_domain = true }]' "$(grep '^routes' "$tmp/app/wrangler.toml")"
check "fill: Worker name" 'name = "sample-app"' "$(grep '^name' "$tmp/app/wrangler.toml")"
check "fill: workflow name" "Deploy sample-app" "$(sed -n 's/^name: //p' "$tmp/app/.github/workflows/deploy.yml")"
check "fill: CLAUDE.md names the app" "# sample-app" "$(head -1 "$tmp/app/CLAUDE.md")"
grep -q "sample.example.com" "$tmp/app/CLAUDE.md" && echo "ok   fill: domain in CLAUDE.md" || { echo "FAIL fill: domain in CLAUDE.md"; fail=1; }
grep -q "$APP_DESCRIPTION" "$tmp/app/public/index.html" && echo "ok   fill: description in the page" || { echo "FAIL fill: description in the page"; fail=1; }
# The starter carries the same factory caller as the template and the new app gets the current one.
check "fill: factory caller is the template's" "" "$(diff "$root/templates/app-repo/.github/workflows/factory.yml" "$tmp/app/.github/workflows/factory.yml" || true)"
check "starter's own caller copy matches the template" "" "$(diff "$root/templates/app-repo/.github/workflows/factory.yml" "$root/templates/app-starter/.github/workflows/factory.yml" || true)"
check "starter keeps its placeholders (workflows are templates)" "3" "$(grep -rhoE '\{\{APP_(NAME|DOMAIN|DESCRIPTION)\}\}' "$root/templates/app-starter" --exclude=package-lock.json | sort -u | wc -l | tr -d ' ')"
# Not active workflows in the factory repo.
[ ! -e "$root/.github/workflows/deploy.yml" ] && echo "ok   starter workflows are not under the factory's .github/" || { echo "FAIL deploy.yml sits in the factory's .github/workflows"; fail=1; }
# Required parts of the starter.
for f in wrangler.toml src/worker.js src/access.js public/index.html playwright.config.js CLAUDE.md .github/workflows/deploy.yml .github/workflows/factory.yml tests/app.spec.js tests/api.spec.js tests/access-settings.spec.js scripts/access-settings.js; do
  [ -f "$tmp/app/$f" ] && echo "ok   has $f" || { echo "FAIL missing $f"; fail=1; }
done
grep -q '^\[observability\]' "$tmp/app/wrangler.toml" && grep -q '^\[previews' "$tmp/app/wrangler.toml" && echo "ok   logs and previews block in wrangler.toml" || { echo "FAIL wrangler.toml needs [observability] and [previews]"; fail=1; }
grep -q '^  check:' "$tmp/app/.github/workflows/deploy.yml" && echo "ok   deploy.yml has a check job" || { echo "FAIL deploy.yml needs a check job"; fail=1; }

# --- bad input is refused, and nothing is written
for bad in "APP_NAME=Bad_Name" "APP_NAME=a--b" "APP_DOMAIN=not_a_host" "APP_DESCRIPTION=" 'APP_DESCRIPTION=say "hi"' "APP_DESCRIPTION=<b>x</b>" "APP_DESCRIPTION={{APP_NAME}}"; do
  if env "$bad" bash "$here/fill.sh" "$tmp/bad" >/dev/null 2>&1; then echo "FAIL accepted: $bad"; fail=1; else echo "ok   refuses $bad"; fi
  [ ! -e "$tmp/bad" ] || { echo "FAIL wrote files for $bad"; fail=1; }
done
mkdir "$tmp/full"; touch "$tmp/full/x"
if bash "$here/fill.sh" "$tmp/full" >/dev/null 2>&1; then echo "FAIL filled into a non-empty directory"; fail=1; else echo "ok   refuses a non-empty directory"; fi

# --- the guard against empty Access settings (KV-105)
cd "$tmp/app"
if node scripts/access-settings.js 2>/dev/null; then echo "FAIL access guard: passed with empty values in a filled-in app"; fail=1; else echo "ok   access guard fails when the top-level values are empty"; fi
sed -i -e '/^\[vars\]/,/^\[previews/ s|^ACCESS_TEAM_DOMAIN = ""|ACCESS_TEAM_DOMAIN = "team.cloudflareaccess.com"|' -e '/^\[vars\]/,/^\[previews/ s|^ACCESS_AUD = ""|ACCESS_AUD = "aud123"|' wrangler.toml
if node scripts/access-settings.js; then echo "ok   access guard passes once [vars] is filled in"; else echo "FAIL access guard failed with values filled in"; fail=1; fi
check "access guard: the previews block keeps its own (empty) values" 2 "$(sed -n '/^\[previews.vars\]/,$p' wrangler.toml | grep -c '= ""')"
cd "$here"
check "access guard: skipped in the template itself" "" "$(cd "$root/templates/app-starter" && node scripts/access-settings.js 2>&1)"

# --- install and run the app's own tests
if [ -z "$SKIP_INSTALL" ]; then
  cd "$tmp/app"
  if npm ci --no-audit --no-fund >"$tmp/npm.log" 2>&1; then echo "ok   npm ci"; else echo "FAIL npm ci"; tail -20 "$tmp/npm.log"; exit 1; fi
  if npm run check >"$tmp/check.log" 2>&1; then echo "ok   npm run check"; else echo "FAIL npm run check"; tail -20 "$tmp/check.log"; fail=1; fi
  if npx playwright install chromium >"$tmp/pw.log" 2>&1; then echo "ok   playwright install chromium"; else echo "FAIL playwright install"; tail -20 "$tmp/pw.log"; exit 1; fi
  if npm test >"$tmp/test.log" 2>&1; then echo "ok   npm test (starter's own tests)"; else echo "FAIL npm test"; tail -60 "$tmp/test.log"; fail=1; fi
  if npx wrangler deploy --dry-run >"$tmp/dry.log" 2>&1; then echo "ok   wrangler deploy --dry-run"; else echo "FAIL wrangler deploy --dry-run"; tail -20 "$tmp/dry.log"; fail=1; fi
fi
exit $fail
