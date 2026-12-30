# New app workflow

One ticket creates and wires up a whole new app, then builds version 1. Koen only describes the app.

## Starting it
Create a ticket in the **Factory** project with the label **New app** (Claude in chat creates these too), then move it to **Agent Ready**. The relay sees the label and, instead of a normal build, sends `factory-new-app` to the factory repo, which runs `.github/workflows/new-app.yml` → `agents/new-app/run.sh`. The description is read as fields, one per line:

```
Name: notes
Domain: notes.example.com
What it should do: Shared notes for two people. (optional short line; may continue on the next lines)
Repo: notes                             (optional, not used: the repo is named after the app)
Secrets: OPENAI_API_KEY, OTHER_KEY      (optional: runtime secrets only this app needs)
Visibility: private                     (optional: public is the default)
```

`Name` is lowercase letters, digits and hyphens (the repo and Worker name; the Linear project gets it in title case).

### What to put in the ticket

"Build version 1" starts from the **whole description**, so write the version-1 spec in it, in sections if you like. [KV-92](https://linear.app/koenv/issue/KV-92/new-app-foreman-the-factorys-control-room) (Foreman) is the example: the fields at the top, a short `What it should do:` line, then the sections *What it should do*, *Version 1*, *Secrets* and *Out of scope*.

- Passed on as written (links to other tickets stay links): everything except the `Name`, `Domain`, `Repo` and `Visibility` lines and the **Agent notes** section (`+++ Agent notes … +++` or an `Agent notes` heading), which are left out.
- The `What it should do:` line is optional. With more text, all of it is used; if the line is all there is, it is used as is.
- Too thin (under about 30 words in total): the workflow comments on the New app ticket asking for more, moves it to Needs Human and creates nothing; add detail and move it back to Agent Ready.

A missing or invalid field makes the workflow comment what to fix and move the ticket to Needs Human; nothing is created. The text is untrusted: `agents/new-app/parse.py` checks every value against strict patterns before it is used.

## What it creates
| Step | What | Where |
|---|---|---|
| Cloudflare check | Reads the permissions of `CLOUDFLARE_API_TOKEN` (`agents/new-app/permissions.json`): Workers Scripts, Workers KV Storage, DNS and Zone (custom domain), Access apps, Access organization read. If any is missing it files **one manual ticket** with the exact permissions, blocking the New app ticket, and stops before creating anything. Reading them needs **User → API Tokens → Read** on the token. Without it the run continues, and its comment says once ("Note") why the permissions couldn't be read and which steps could not be checked in advance; each of those steps then proves itself when it runs. | Cloudflare |
| GitHub repo | `kmverburg/<name>` (**public** unless the ticket says `Visibility: private`, see below) from `templates/app-starter/` via `agents/app-starter/fill.sh`, pushed as the first commit to `main`. Then: auto-merge allowed, branches deleted on merge, Actions may create pull requests, a ruleset on `main` requiring the `check` job, and the factory's labels (`agent-built`, `agent-approved`, `agent-fixing`, `needs-human`, `deploy-revert`, `usage-reported`). | GitHub |
| Login | A Cloudflare Access application for the domain that uses the **standard policy "Factory apps"** (see below), created through the API; its audience tag and the team domain are written into the starter's `wrangler.toml` (`ACCESS_TEAM_DOMAIN`, `ACCESS_AUD`) before the first push. **On a run that does not create the repo, the repair path (below) compares them.** If an application for the domain already exists, its app-specific policy is replaced by "Factory apps" (the standard policy is attached in the same request that removes the old one, then the old one is deleted). The preview hostname needs its own Access application later (see [app starter](app-starter.md)). | Cloudflare |
| Linear | A project with the app's name in the New app ticket's team, and the label `New app` in the team. | Linear |
| Factory wiring | One ticket in the Factory project and one PR (branch `<ticket>-new-app-<name>`, such as `kv-180-new-app-reader`, label `agent-built`) that adds the app to `PROJECT_REPOS` in `relay/wrangler.jsonc` and to `agents/scout/apps.json`. The branch starts with the ticket number because the relay's `approve` and `approve.sh` find a ticket's PR by that. The reviewer escalates the PR (it changes `PROJECT_REPOS`), so the ticket goes to **Needs Human, assigned to Koen**, with a comment saying what to decide. **Koen comments `approve` on that ticket and the PR is merged**; nothing else is needed. A re-run reuses an open setup PR (also one on an old `new-app/<name>` branch) and never opens a second one. | factory repo |
| First ticket | "Build version 1 of `<name>`" in the new project, with the description as its starting point, Origin › Human, label Auto-start, **Blocked** by the wiring ticket. When the PR is merged, the relay starts a deploy with the new app. The ticket is released to Agent Ready only when the *running* relay knows the project: until then it stays Blocked with a ⏳ comment, and the relay's 5-minute cron check starts it as soon as the deploy is live (no action from Koen). If the relay still doesn't know the project 30 minutes after the wiring ticket was done, the ticket goes to Needs Human with the reason. A ticket in a project that is really not set up, moved to Agent Ready by hand, still gets "No GitHub repo is mapped to the Linear project …". | Linear |
| Runtime secrets | If the description has a `Secrets:` line, one manual ticket lists exactly those names (shared secrets are organization secrets and reach every repo, so there is nothing to do for them). | Linear |

The Worker, its KV storage and its custom domain are created by the starter's first deploy (`wrangler deploy`), not by this workflow.

When every step worked, the New app ticket gets a comment listing everything with links and moves to **Done**. If a step failed, the comment says which, and the ticket goes to Needs Human; move it back to Agent Ready to run it again.

## Repair path for the Access settings
`ACCESS_TEAM_DOMAIN` and `ACCESS_AUD` only reach `wrangler.toml` before the first push when one run creates the repo *and* the Access application. A repo that already exists (for example because an earlier run failed at the Access step) is reused, so on **every run** the workflow (`agents/new-app/run.sh`, step 5b, `agents/new-app/access_vars.py`) compares the two values in the top-level `[vars]` of the repo's `wrangler.toml` with the team domain and audience tag of the Access application it just created or reused:
- **Same:** nothing happens. The ticket comment says the values already match.
- **Empty or different:** a ticket "Fill in the Access settings in wrangler.toml" is filed in the app's Linear project (through `issue_write`, once per audience tag), and a PR with the factory app token (branch `<ticket>-fill-in-access-settings`, label `agent-built`, linked to that ticket) changes only those two lines. `[previews.vars]` and everything else stay as they are. The comment links the PR; running again reuses an open one.
- **First run in a new repo:** the values are written into the starter before the first push, as before, and the comment says so.
- **No Access application** (it can't be created or read): the run fails with a clear error, no PR is opened, and the ticket goes to Needs Human.
- A `wrangler.toml` without these settings (an older app) is not judged.

The **daily health check** (`check_access_settings` in `agents/health/checks.sh`) does the same comparison for every app in `agents/scout/apps.json` and files "Factory health: <App>'s API answers 503 because Access isn't configured" when the values are empty or different (see [health check](health-check.md)). The **app starter**'s own test (`tests/access-settings.spec.js`) fails when the top-level values are empty in any repo that isn't the starter template, so new apps carry that guard from the start.

## Standard login policy ("Factory apps")
Every app uses the same reusable Cloudflare Access policy, **Factory apps**, so who may log in is decided in one place (Cloudflare Zero Trust → Access → Policies → *Factory apps*). Change it there and every app follows.
- **Created once from Backpack's rules.** If no reusable policy with that name exists, the workflow copies the rules (who is included, excluded and required) of Backpack's Access application (the one whose name or domain contains `backpack`, setting `ACCESS_POLICY_SOURCE`). It needs exactly one allow policy on that application, otherwise it stops and asks for the policy to be created by hand. An existing policy is reused and **never overwritten**.
- **The name is a setting:** `ACCESS_POLICY_NAME` (default `Factory apps`).
- **New apps** get it attached instead of an app-specific policy. Running the workflow again for an existing app replaces its app-specific policy with it.
- **Existing apps:** `bash agents/access/apply.sh [--dry-run] backpack feast foreman` (needs `CLOUDFLARE_API_TOKEN` and `CLOUDFLARE_ACCOUNT_ID`; each argument is matched against Access application names and domains). It attaches "Factory apps" and removes an app-specific policy only when its rules are exactly the same; otherwise the policy stays, "Factory apps" is added next to it, and the output says the rules differ. The standard policy is always attached before anything is removed, in the same request, so nobody is locked out. Test: `bash agents/access/test.sh`.
- **The daily health check** verifies that every app's Access application uses "Factory apps" and files a "Factory health: Access policy of …" ticket for each that doesn't (`check_access` in `agents/health/checks.sh`).
- **Run it from GitHub:** the workflow `.github/workflows/access.yml` (Actions → Access → Run workflow, with a **dry run** option, on by default) runs `apply.sh backpack feast foreman` and then `public.sh`. It is safe to run again and prints what it changed. Start it with the dry run first.
- `FACTORY_OWNER_EMAIL` is no longer used for Access; it only assigns manual tickets in Linear.

## Public routes
One route of an app has to be reachable without the login: Foreman's `POST /api/usage` (the Worker checks the ingest secret itself). The standard policy covers the whole domain, so Access would answer the factory's request with a login redirect before it reaches the Worker. `agents/access/public-paths.json` lists the public routes per app (`{"foreman": ["/api/usage"]}`). For each entry `bash agents/access/public.sh [--dry-run]` creates a path-scoped Access application for `<domain><path>` (for example `foreman.kmverburg.nl/api/usage`) with a **Bypass** policy for everyone, or reuses it when it exists. It is more specific than the whole-domain application, so it wins; the rest of the app stays behind "Factory apps". It uses the same token and helpers as the standard policy (`agents/lib/cloudflare.sh`), and its errors are Cloudflare's real answers. An existing application for the path without a Bypass policy is reported as an error, not reused.
- **A public route reserves its whole prefix.** Cloudflare applies the Access exception to everything below the path too: making `/api/usage` public also makes `/api/usage/summary` (Foreman's summary route, used by its own page) public. `public.sh` prints "`<domain><path>` is public, including everything below it (`<path>/…`)" for every public path. Keep other routes out of that prefix (put them next to it, for example `/api/usage-summary`, not below it). The app starter's Worker answers 404 to everything below a public route (`PUBLIC_ROUTES` in `src/worker.js`).
- **New apps:** the new-app workflow applies the same file after the login application is in place (a step "Public route …" in its comment, or "would make … public" in a dry run). The app is matched by its name or domain containing the key.
- **Existing apps:** the Access workflow above.
- **The daily health check** (`check_public_paths`) sends a POST with a deliberately wrong secret to each public route (the app's address is `<KEY>_URL`, so `FOREMAN_URL`) and expects **401 from the Worker**. A redirect or 403 files "Factory health: Foreman's ingest route is behind Access". It also checks that `FOREMAN_URL` and `FOREMAN_INGEST_SECRET` exist (`check_foreman_settings`), without printing them.
- Tests: `bash agents/access/test.sh`, `bash agents/health/test.sh`.
- **Not tested against the real account:** builds can't reach Cloudflare, so these calls were only tested against a fake. After a merge, start the Access workflow with the dry run, then for real, then the health check.

## Public and private repos
New repos are **public**, like the factory, Backpack and Feast: on GitHub's free organization plan, rulesets (required checks) and auto-merge don't work on private repos. A ticket can ask for a private repo with `Visibility: private`. The workflow then creates it private, skips the auto-merge setting and the ruleset (it doesn't fail on them), still sets "Actions may create pull requests", branch deletion and the labels, and adds a **warning** to its comment: required checks and auto-merge don't work, make the repo public (or upgrade the plan) and run again. An existing repo keeps its visibility; if it is private, the same applies. Any other value is refused like a missing field.

## When a step fails
Every GitHub and Cloudflare call keeps its answer. Every Cloudflare error also names the token that was used: its type (account token `cfat_…` or user token `cfut_…`) and its last 4 characters, e.g. `Token used: account token (cfat_…WXYZ)`; the permission hint matches the type (account token: Account → API Tokens → Read; user token: User → API Tokens → Read). A failure in the comment looks like `Could not create the Cloudflare Access application for notes.example.com: HTTP 403: Authentication error. Permission needed: Cloudflare token: Account → Access: Apps and Policies → Edit.`: the HTTP status, the service's own text (Cloudflare's `errors[].message`, GitHub's `message`), and for permission errors (401/403) the exact permission and where to set it (Cloudflare token: Account → Access: Apps and Policies → Edit, Access: Organizations, Identity Providers, and Groups → Read, and Account → API Tokens → Read for an account token or User → API Tokens → Read for a user token; GitHub App: Repository permissions → Administration, Issues or Pull requests). If the answer has no text it says "no error text in the response"; if there was no answer at all, it shows curl's error. Repo settings, the Actions permission, the ruleset and the labels fail and are reported one by one. Tokens are removed from git's error text.

## Running it again, and dry runs
Every step reuses what exists: the repo (and its `main`, which is never overwritten), the settings and ruleset, the Linear project and label, the Access application (matched by domain), the wiring branch/PR and the tickets (matched by a marker in their description). Running it twice creates nothing twice.

Re-running is safe for the tickets too. Before creating "Build version 1" (marker `new-app-v1:<New app ticket>`), the factory wiring ticket and the runtime secrets ticket, the workflow looks for a ticket with the marker in **any** status: open, Done, Canceled, Duplicate, even archived. A ticket that exists is reused: nothing is created, its status is never changed and it gets no comment. The comment on the New app ticket then says "Build version 1 already exists: KV-xx (status)". Only when none exists is a ticket created. (Building a second version of an app is a normal ticket, not a re-run.)

A dry run only reads and lists what it would create: run the **New app** workflow by hand (Actions → New app → Run workflow, with the ticket id; `dry_run` is on by default), or `bash agents/new-app/run.sh --dry-run` with the environment from the workflow.

## Needs
The factory GitHub app needs **Administration** (repos, rulesets), Contents, Pull requests and Actions permissions on the organization, and must be installed on all repositories so it reaches the new repo. Organization secrets `CLOUDFLARE_API_TOKEN` and `CLOUDFLARE_ACCOUNT_ID` must reach the factory repo. The workflow uses no Claude.

## Tests
`bash agents/new-app/test.sh` (part of the **Agent scripts** check): the field parser, the PROJECT_REPOS/scout editing, and the whole run with fake `gh`, `curl` and local git repos: bad ticket, dry run, missing Cloudflare permission, a full run (public by default) and a second run that creates nothing, a private repo (warning, skipped ruleset and auto-merge), a Cloudflare error with a message, a Cloudflare failure without a body (status shown), a GitHub permission error (shown with the permission name) and a token that can't read its own permissions. The relay's routing is tested in `relay/test/relay.test.ts` ("New app tickets").
