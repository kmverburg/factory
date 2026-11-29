#!/usr/bin/env python3
"""Reads a New app ticket's description and prints JSON: {name, domain, summary, details, secrets, visibility, problems}.
Fields are lines like "Name: notes", "Domain: notes.example.com", "What it should do: ..." (may continue on the next
lines until the next field) "Secrets: OPENAI_API_KEY, OTHER_KEY" and "Visibility: private" (default public). The text is untrusted: nothing is run or
fetched, values are checked against strict patterns. Usage: parse.py < description"""
import json, re, sys

KEYS = {
    "name": "name", "app name": "name",
    "domain": "domain", "hostname": "domain",
    "what it should do": "what", "description": "what", "what": "what",
    "secrets": "secrets", "runtime secrets": "secrets", "app secrets": "secrets",
    "visibility": "visibility", "repo visibility": "visibility",
    "repo": "repo", "repository": "repo",
}

def clean(line):
    line = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", line)  # markdown links keep their text
    return re.sub(r"[*`<>]", "", line).strip()

text = sys.stdin.read().replace("\r", "")
# Fields the workflow uses itself are dropped from the details, and so is the Agent notes section; everything else
# (sections, lists, links) is passed on to the "Build version 1" ticket.
fields, current, skipping, details = {}, None, None, []
for raw in text.split("\n"):
    line, st = clean(raw), raw.strip()
    if skipping == "plus":  # inside "+++ Agent notes" ... "+++"
        if st == "+++": skipping = None
        continue
    if skipping == "heading":  # under an "Agent notes" heading, until the next heading
        if not st.startswith("#"): continue
        skipping = None
    if (st.startswith("+++") or st.startswith("#")) and re.sub(r"^[#+\s]+", "", st).lower().startswith("agent notes"):
        skipping, current = ("plus" if st.startswith("+++") else "heading"), None
        continue
    m = re.match(r"^[-*+]?\s*([A-Za-z ]{2,25}?)\s*:\s*(.*)$", line)
    if m and m.group(1).lower() in KEYS:
        current = KEYS[m.group(1).lower()]
        fields.setdefault(current, [])
        if m.group(2): fields[current].append(m.group(2))
        if current == "what":
            if m.group(2): details.append(m.group(2))
        elif current == "secrets":
            details.append(re.sub(r"[<>\x00-\x08\x0b-\x1f]", "", raw).rstrip())
        continue
    if current in ("name", "domain", "repo", "visibility"): current = None
    if current == "secrets" and line: fields[current].append(line)
    if line.startswith("+++") or line.startswith("## "): current = None
    details.append(re.sub(r"[<>\x00-\x08\x0b-\x1f]", "", raw).rstrip())

problems = []
name = (fields.get("name") or [""])[0].strip().lower()
if not re.match(r"^[a-z][a-z0-9-]{0,38}[a-z0-9]$", name) or "--" in name:
    problems.append("Name: 2-40 characters, lowercase letters, digits and single hyphens, starting with a letter (for example `notes`).")
    name = ""
domain = (fields.get("domain") or [""])[0].strip().lower().rstrip("/")
domain = re.sub(r"^https?://", "", domain)
if not re.match(r"^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,}$", domain):
    problems.append("Domain: a hostname such as `notes.example.com`.")
    domain = ""
what = re.sub(r"\n{3,}", "\n\n", "\n".join(details)).strip()
if len(what.split()) < 30:
    problems.append("What it should do: a few more words. \"Build version 1\" starts from this description, so it needs the full picture (about 30 words or more; sections like *What it should do*, *Version 1*, *Secrets* and *Out of scope* are all passed on).")
first = next((re.sub(r"^[#>\s*-]+", "", l) for l in what.split("\n") if l.strip()), "")
first = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", first)
summary = re.sub(r"[\"\\<>&{}\x00-\x1f]", "", first)[:100].strip() or ""
secrets = []
for s in re.findall(r"\b[A-Z][A-Z0-9_]{2,}\b", " ".join(fields.get("secrets", []))):
    if s not in secrets and s not in ("NONE", "OPTIONAL", "N", "A"): secrets.append(s)
visibility = (fields.get("visibility") or [""])[0].strip().lower() or "public"
if visibility not in ("public", "private"):
    problems.append("Visibility: `public` (the default) or `private`.")
    visibility = "public"
print(json.dumps({"name": name, "domain": domain, "summary": summary, "details": what, "secrets": secrets, "visibility": visibility, "problems": problems}))
