#!/usr/bin/env python3
"""Adds a new app to the factory's relay config and scout list.
  wire.py check PROJECT REPO WRANGLER APPS   prints "both", "relay", "scout" or "none" (what is already there)
  wire.py apply PROJECT REPO WRANGLER APPS   adds what is missing, keeping the files' formatting
The relay's relay/wrangler.jsonc has comments, so its PROJECT_REPOS block is edited as text, not parsed."""
import json, re, sys

mode, project, repo, wrangler, apps = sys.argv[1:6]
if not re.match(r"^[A-Za-z0-9 ]+$", project) or not re.match(r"^[a-z0-9-]+$", repo):
    sys.exit("unsafe project or repo name")

# The first (production) PROJECT_REPOS block that has entries; the previews block is empty.
BLOCK = re.compile(r'("PROJECT_REPOS"\s*:\s*\{)([^{}]*[^\s{}][^{}]*?)(\s*\})', re.S)
text = open(wrangler).read()
m = BLOCK.search(text)
if not m:
    sys.exit("PROJECT_REPOS block not found in " + wrangler)
in_relay = re.search(r'^\s*"%s"\s*:' % re.escape(project), m.group(2), re.M | re.I) is not None
data = json.load(open(apps))
in_scout = any(a.get("project", "").lower() == project.lower() for a in data)

if mode == "check":
    print("both" if in_relay and in_scout else "relay" if in_relay else "scout" if in_scout else "none")
elif mode == "apply":
    if not in_relay:
        body = m.group(2).rstrip()
        indent = re.search(r'\n(\s*)"', body).group(1) if re.search(r'\n(\s*)"', body) else "      "
        if not body.endswith(","): body += ","
        text = text[:m.start()] + m.group(1) + body + '\n%s"%s": "%s"' % (indent, project, repo) + m.group(3) + text[m.end():]
        open(wrangler, "w").write(text)
    if not in_scout:
        # Same entry shape as the other apps: the worker has the repo's name, the default signals apply.
        raw = open(apps).read().rstrip()
        entry = '  {\n    "project": "%s",\n    "repo": "%s",\n    "worker": "%s",\n    "cloudflare": {"required_check": "check"}\n  }' % (project, repo, repo)
        assert raw.endswith("]")
        raw = raw[:-1].rstrip() + ",\n" + entry + "\n]\n"
        json.loads(raw)
        open(apps, "w").write(raw)
