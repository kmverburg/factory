#!/usr/bin/env bash
# Makes a new app from the starter: copies templates/app-starter/ into a new directory and fills in the
# placeholders {{APP_NAME}}, {{APP_DOMAIN}} and {{APP_DESCRIPTION}} (the only things that differ between apps).
# It also copies the current factory caller from templates/app-repo, so the new app never gets an old one.
# Inputs (environment): APP_NAME (lowercase letters, digits and hyphens: the Worker and package name),
# APP_DOMAIN (the hostname, e.g. notes.example.com), APP_DESCRIPTION (one line of plain text).
# Usage: APP_NAME=notes APP_DOMAIN=notes.example.com APP_DESCRIPTION="Shared notes" bash agents/app-starter/fill.sh <target-dir>
# The target directory must not exist or be empty. Touches nothing outside it; no network.
set -eo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../.." && pwd)
starter="$root/templates/app-starter"
target=$1
fail() { echo "::error::$*" >&2; exit 1; }

[ -n "$target" ] || fail "Usage: fill.sh <target-dir>"
[[ "$APP_NAME" =~ ^[a-z][a-z0-9-]{0,38}[a-z0-9]$ && "$APP_NAME" != *--* ]] || fail "APP_NAME must be 2-40 characters: lowercase letters, digits and single hyphens, starting with a letter"
[[ "$APP_DOMAIN" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,}$ ]] || fail "APP_DOMAIN must be a lowercase hostname such as notes.example.com"
[ -n "$APP_DESCRIPTION" ] && [ ${#APP_DESCRIPTION} -le 200 ] || fail "APP_DESCRIPTION must be 1-200 characters"
# It ends up in JSON, HTML and Markdown: only plain text.
[[ "$APP_DESCRIPTION" != *[\"\\\<\>\&]* && "$APP_DESCRIPTION" != *'{{'* && "$APP_DESCRIPTION" != *[[:cntrl:]]* ]] || fail 'APP_DESCRIPTION must be plain text on one line without " \ < > & or {{'
if [ -e "$target" ]; then
  [ -d "$target" ] && [ -z "$(ls -A "$target")" ] || fail "$target exists and is not empty"
fi

mkdir -p "$target"
cp -R "$starter/." "$target/"
cp "$root/templates/app-repo/.github/workflows/factory.yml" "$target/.github/workflows/factory.yml"

# Literal replacement (the values may contain any character the checks above allow).
replace() { # $1 = file
  awk '
    function rep(s, from, to,   out, i) {
      out = ""
      while ((i = index(s, from)) > 0) { out = out substr(s, 1, i - 1) to; s = substr(s, i + length(from)) }
      return out s
    }
    { $0 = rep($0, "{{APP_NAME}}", ENVIRON["APP_NAME"]); $0 = rep($0, "{{APP_DOMAIN}}", ENVIRON["APP_DOMAIN"]); print rep($0, "{{APP_DESCRIPTION}}", ENVIRON["APP_DESCRIPTION"]) }
  ' "$1" > "$1.tmp" && mv "$1.tmp" "$1"
}
export APP_NAME APP_DOMAIN APP_DESCRIPTION
while IFS= read -r -d '' f; do
  grep -Iq . "$f" 2>/dev/null || continue # skip empty and binary files
  grep -q '{{APP_' "$f" && replace "$f"
done < <(find "$target" -type f -print0)

if grep -rq '{{APP_' "$target"; then fail "placeholders left in: $(grep -rl '{{APP_' "$target" | tr '\n' ' ')"; fi
echo "Created $APP_NAME in $target"
