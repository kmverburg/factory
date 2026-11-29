# New app workflow

One ticket creates and wires up a whole new app, then builds version 1. Koen only describes the app.

## Starting it
Create a ticket in the **Factory** project with the label **New app** (Claude in chat creates these too), then move it to **Agent Ready**. The relay sees the label and, instead of a normal build, sends `factory-new-app` to the factory repo, which runs `.github/workflows/new-app.yml` → `agents/new-app/run.sh`. The description is read as fields, one per line:

```
Name: notes
Domain: notes.example.com
What it should do: Shared notes for two people. (may continue on the next lines)
Secrets: OPENAI_API_KEY, OTHER_KEY      (optional: runtime secrets only this app needs)
```

`Name` is lowercase letters, digits and hyphens (the repo and Worker name; the Linear project gets it in title case). A missing or invalid field makes the workflow comment what to fix and move the ticket to Needs Human; nothing is created. The text is untrusted: `agents/new-app/parse.py` checks every value against strict patterns before it is used.

## What it creates
| Step | What | Where |
|---|---|---|
| Cloudflare check | Reads the permissions of `CLOUDFLARE_API_TOKEN` (`agents/new-app/permissions.json`): Workers Scripts, Workers KV Storage, DNS and Zone (custom domain), Access apps, Access organization read. If any is missing it files **one manual ticket** with the exact permissions, blocking the New app ticket, and stops before creating anything. If the token can't read its own permissions, the login step below is the proof. | Cloudflare |
| GitHub repo | `kmverburg/<name>` (private) from `templates/app-starter/` via `agents/app-starter/fill.sh`, pushed as the first commit to `main`. Then: auto-merge allowed, branches deleted on merge, Actions may create pull requests, a ruleset on `main` requiring the `check` job, and the factory's labels (`agent-built`, `agent-approved`, `agent-fixing`, `needs-human`, `deploy-revert`, `usage-reported`). | GitHub |
| Login | A Cloudflare Access application for the domain that lets `ACCESS_EMAIL` (default Koen) in, created through the API; its audience tag and the team domain are written into the starter's `wrangler.toml` (`ACCESS_TEAM_DOMAIN`, `ACCESS_AUD`) before the first push. An existing application for the domain is reused. The preview hostname needs its own Access application later (see [app starter](app-starter.md)). | Cloudflare |
| Linear | A project with the app's name in the New app ticket's team, and the label `New app` in the team. | Linear |
| Factory wiring | One ticket in the Factory project and one PR (`new-app/<name>`, label `agent-built`) that adds the app to `PROJECT_REPOS` in `relay/wrangler.jsonc` and to `agents/scout/apps.json`. The reviewer escalates it (it changes `PROJECT_REPOS`), so Koen approves it. | factory repo |
| First ticket | "Build version 1 of `<name>`" in the new project, with the description as its starting point, Origin › Human, label Auto-start, **Blocked** by the wiring ticket. When the PR is merged the relay knows the repo, releases the ticket to Agent Ready and the builder starts. | Linear |
| Runtime secrets | If the description has a `Secrets:` line, one manual ticket lists exactly those names (shared secrets are organization secrets and reach every repo, so there is nothing to do for them). | Linear |

The Worker, its KV storage and its custom domain are created by the starter's first deploy (`wrangler deploy`), not by this workflow.

When every step worked, the New app ticket gets a comment listing everything with links and moves to **Done**. If a step failed, the comment says which, and the ticket goes to Needs Human; move it back to Agent Ready to run it again.

## Running it again, and dry runs
Every step reuses what exists: the repo (and its `main`, which is never overwritten), the settings and ruleset, the Linear project and label, the Access application (matched by domain), the wiring branch/PR and the tickets (matched by a marker in their description). Running it twice creates nothing twice.

A dry run only reads and lists what it would create: run the **New app** workflow by hand (Actions → New app → Run workflow, with the ticket id; `dry_run` is on by default), or `bash agents/new-app/run.sh --dry-run` with the environment from the workflow.

## Needs
The factory GitHub app needs **Administration** (repos, rulesets), Contents, Pull requests and Actions permissions on the organization, and must be installed on all repositories so it reaches the new repo. Organization secrets `CLOUDFLARE_API_TOKEN` and `CLOUDFLARE_ACCOUNT_ID` must reach the factory repo. The workflow uses no Claude.

## Tests
`bash agents/new-app/test.sh` (part of the **Agent scripts** check): the field parser, the PROJECT_REPOS/scout editing, and the whole run with fake `gh`, `curl` and local git repos: bad ticket, dry run, missing Cloudflare permission, a full run and a second run that creates nothing. The relay's routing is tested in `relay/test/relay.test.ts` ("New app tickets").
