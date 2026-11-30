#!/usr/bin/env bash
# Fails when a script passes a variable that is likely to grow (tickets, records, logs, pages, ...) to jq as an
# --arg or --argjson value. Linux refuses one argument over ~128 KB ("Argument list too long"), so such data goes through
# stdin, --slurpfile or --rawfile. A line that stays small on purpose says why in a trailing "# small: <reason>" comment.
# Usage: bash agents/ci/check-argv.sh [file...]   (default: every script in agents/, except tests)
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$here/../.." || exit 1
if [ "$#" -gt 0 ]; then files=("$@"); else
  files=()
  for f in agents/*.sh agents/*/*.sh; do
    case "$f" in agents/ci/*|*/test*.sh) ;; *) files+=("$f") ;; esac
  done
fi
grow='(issues|tickets|records|logs|pages?|all|comments|events|prs|items|texts|groups|findings|rows)'
# --arg|--argjson <jq name> "<value>": flag when the jq name or a variable inside the value is one of the growing names.
name_re="(^|[^A-Za-z0-9])${grow}([^A-Za-z0-9]|$)"
status=0
for f in "${files[@]}"; do
  n=0
  while IFS= read -r line; do
    n=$((n + 1))
    [[ "$line" == *"--arg"* ]] || continue
    [[ "$line" =~ \#\ small: ]] && continue
    # every "--arg(json) name value" pair on the line
    rest=$line
    while [[ "$rest" =~ --arg(json)?[[:space:]]+([A-Za-z_][A-Za-z0-9_]*)[[:space:]]+(\"[^\"]*\"|\'[^\']*\'|[^[:space:]]+) ]]; do
      jqname=${BASH_REMATCH[2]}; value=${BASH_REMATCH[3]}
      rest=${rest#*"${BASH_REMATCH[0]}"}
      vars=$(grep -oE '\$\{?[A-Za-z_][A-Za-z0-9_]*' <<<"$value" | tr -d '${' | tr '\n' ' ')
      hit=""
      [[ "$jqname" =~ $name_re ]] && hit=$jqname
      for v in $vars; do [[ "$v" =~ (^|_)${grow}(_|$) ]] && hit=$v; done
      if [ -n "$hit" ]; then
        echo "::error file=$f,line=$n::'$hit' may grow past the 128 KB argument limit; pass it with --slurpfile/--rawfile or stdin, or add '# small: <why>' to the line"
        status=1
      fi
    done
  done < "$f"
done
exit $status
