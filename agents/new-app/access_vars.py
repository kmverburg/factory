"""Reads and repairs the Cloudflare Access settings in an app's wrangler.toml (KV-105).
Only the two lines ACCESS_TEAM_DOMAIN and ACCESS_AUD in the top-level [vars] table are looked at or changed;
[previews.vars] and everything else stay as they are.
  get <file>               prints "<team domain>\t<aud>" when [vars] has both settings, "none" when it doesn't
  set <file> <team> <aud>  rewrites the two values that differ; prints "changed" or "same"
"""
import re
import sys

KEYS = ("ACCESS_TEAM_DOMAIN", "ACCESS_AUD")


def locate(lines):
    """Line index of each setting inside the top-level [vars] table."""
    found, in_vars = {}, False
    for i, line in enumerate(lines):
        head = re.match(r"\s*\[([^\]]*)\]\s*(#.*)?$", line)
        if head:
            in_vars = head.group(1).strip() == "vars"
            continue
        m = re.match(r'(ACCESS_TEAM_DOMAIN|ACCESS_AUD)\s*=\s*"([^"]*)"', line) if in_vars else None
        if m and m.group(1) not in found:
            found[m.group(1)] = i
    return found


def value(line):
    return re.match(r'[A-Z_]+\s*=\s*"([^"]*)"', line).group(1)


def main(argv):
    if len(argv) < 3 or argv[1] not in ("get", "set"):
        sys.exit(__doc__)
    with open(argv[2], encoding="utf-8") as f:
        lines = f.read().split("\n")
    found = locate(lines)
    if len(found) < 2:
        print("none")
        return
    if argv[1] == "get":
        print(value(lines[found["ACCESS_TEAM_DOMAIN"]]) + "\t" + value(lines[found["ACCESS_AUD"]]))
        return
    want = {"ACCESS_TEAM_DOMAIN": argv[3], "ACCESS_AUD": argv[4]}
    if not all(re.fullmatch(r"[A-Za-z0-9._-]+", v) for v in want.values()):
        sys.exit("refusing values with unexpected characters")
    changed = False
    for k, i in found.items():
        if value(lines[i]) != want[k]:
            lines[i] = re.sub(r'"[^"]*"', '"' + want[k] + '"', lines[i], count=1)
            changed = True
    if changed:
        with open(argv[2], "w", encoding="utf-8") as f:
            f.write("\n".join(lines))
    print("changed" if changed else "same")


main(sys.argv)
