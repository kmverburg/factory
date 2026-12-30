# Daily factory health check

The factory checks itself every day and files a Linear ticket for each thing that is broken, so Koen doesn't find out first. Fixing is out of scope: the tickets do that.

`.github/workflows/health.yml` runs `agents/health/health.sh` every day at 04:30 UTC. Start it by hand under Actions → *Factory health check* → *Run workflow*. **Dry run** (ticked by default) prints the results and doesn't touch Linear. `bash agents/health/test.sh` tests it with a fake `gh` and `curl`.

## Levels: broken or notice

Koen only hears about what stops the factory or an app (KV-174). Every result has a **level**:

- **broken**: the relay, the secrets, GitHub, Cloudflare, Access, Linear, the Linear queries and a failed scheduled workflow. Becomes a ticket, but only after a **second look**: a broken result that fails is checked again `HEALTH_RETRY_DELAY` seconds later (default 300) in the same run, and becomes a ticket only if it fails twice. A pass the second time was a blip: no ticket, and an open ticket is left alone (the result is *unknown*).
- **notice**: workflow warnings (`warnings-<repo>`). Never a ticket in the daily check. The [weekly factory report](weekly-report.md#notices) lists them in one short section grouped by cause across all repos. The only notice that becomes a ticket is a **deprecation**, at most one per repo, when it was in two weekly reports in a row.

A failed scheduled workflow that is not a daily job is **started again once** by the check (`gh api -X POST …/runs/<id>/rerun`, then it waits up to `HEALTH_RERUN_WAIT` seconds, default 600): only if that run fails too is it a ticket, and the ticket says so. A run that already is a second attempt is never started again, and a dry run starts nothing. Starting a run needs `actions: write` on the factory app's token; if GitHub refuses, the ticket says it could not be started again.

Warnings from the factory's own best-effort steps (a directory without a lockfile, a Linear call that failed, no usable Claude text; `BEST_EFFORT_RE` in `agents/health/checks.sh`) are not notices. A step that **loses work** (a ticket that could not be created) logs an `::error::` and fails its own run (the caller sync, the log scout, the dependency check, the deploy watch and the secret scan do), so it shows up as a failed scheduled workflow, which is broken.

## What it checks

Each check is a result with an id; a failed one becomes one ticket.

| Id | Check |
|---|---|
| `relay` | `GET /health` answers, and `GET /health?deep=1` (with `HEALTH_CHECK_SECRET`) says the relay's GitHub app credentials (or, before `FACTORY_APP_ID` is set, its personal token) are valid and can read every repo in `PROJECT_REPOS`, and that its Linear key works |
| `github-<repo>` | the factory app is installed on the repo; the repo has `.github/workflows/factory.yml` (and for app repos it equals the template); `main` has required status checks; auto-merge is allowed; the latest ticket-started *Factory* run didn't fail |
| `cloudflare-<repo>` | what the app's `cloudflare` setting in `agents/scout/apps.json` asks for. With `"cloudflare": {"required_check": "check"}` (Backpack, Feast: they deploy through GitHub Actions) the deploy workflow's `check` job is a required check on `main` and reported on its latest commit. Without it (the factory's relay) a required *Workers Builds: …* check exists and reported, and the Worker still has a Workers Builds trigger (its Git connection); if the token can't list the Workers, that last part is skipped with a note instead of a ticket |
| `access-<repo>` | the app's Cloudflare Access application (found by the repo name in its name or domain; apps in `agents/scout/apps.json` only) uses the reusable policy "Factory apps" (`ACCESS_POLICY_NAME`), see [new app](new-app.md#standard-login-policy-factory-apps). Skipped, with a note in the log, when there is no token or no matching application |
| `access-settings-<repo>` | `ACCESS_TEAM_DOMAIN` and `ACCESS_AUD` in the top-level `[vars]` of the app's `wrangler.toml` equal the team domain and audience tag of its Access application; empty or different values make every `/api` route answer 503 ("<App>'s API answers 503 because Access isn't configured"). The fix is a PR; running the new app workflow again opens it ([repair path](new-app.md#repair-path-for-the-access-settings)). Skipped, with a note, when there is no token, no `wrangler.toml` with these settings or no matching application |
| `linear-<repo>` | the last agent PR merged more than 2 hours ago has a Linear ticket that links it and is Done |
| `secret-<NAME>` | every secret the workflows use is set, has the right format (length, prefix) and passes one harmless API call: Linear `viewer`, Cloudflare token verify, GitHub app token creation |
| `scheduled-<workflow>` | one per workflow in `.github/workflows/` that has a `schedule:` trigger (read from the files, not a fixed list), see [Scheduled workflows](#scheduled-workflows) |
| `warnings-<repo>` | **notice**, never a ticket: one per repo in `PROJECT_REPOS` (the factory included): warnings in the last 24 hours of its GitHub Actions runs, see [Workflow warnings](#workflow-warnings) |
| `linear-queries` | every GraphQL **query** in `agents/lib/linear.sh` and `relay/src/index.ts` runs against the real Linear API, with sample values from the *Factory* project, and succeeds. This catches problems the tests (which fake Linear) can't, like [KOE-32](https://linear.app/koenv/issue/KV-32/bug-relay-doesnt-release-blocked-tickets-when-their-blocker-is-done)'s oversized query |

Existing tickets are found by the `Health check: <id>` marker among all open tickets of the **team** (whatever project they are in: the builder may have moved one to an app's project), with or without the label; the label is added (and created if the team has none) when missing.

Repos come from the relay's `PROJECT_REPOS`; a repo's Worker name comes from `agents/scout/apps.json` (the factory's own from `relay/wrangler.jsonc`). A new query is found by itself, but a new *variable name* needs a sample value in `check_linear_queries` (`agents/health/checks.sh`); until then the check fails and says so. Mutations are never run. The test fails if another file starts calling the Linear API.

A check that can't run because its prerequisite is already reported (no GitHub token, no Linear key) is skipped, so one root cause makes one ticket.

## Scheduled workflows

A scheduled factory job can fail without anyone noticing (the first Monday run of the weekly report failed with "Argument list too long", KV-120, and nothing said so). `check_scheduled_workflows` (`agents/health/checks.sh`) reads every workflow file with a `cron:` line and looks at its latest runs (`GET /repos/{repo}/actions/workflows/{file}/runs`, scheduled or started by hand). Each gets the result `scheduled-<file name without .yml>`, so a failure is one ticket "Factory health: <workflow name> failed", found again by its marker, created through the issue writer with **Origin › Agent**, and commented once when a later run succeeds, like every other check.

- **Failed** means the latest finished run is `failure` or `timed_out`. The ticket has the run link, the first error line of the failed job's check-run annotations (or says there is none), the failed job and step, and since when it has been failing (the oldest run of the unbroken row of failures among the last 30 runs).
- **Jobs that run more than once a day** (deploy watch every 15 minutes, retry every 10, the stuck check every hour) are flagged only when their **two latest finished runs** both failed. Daily and weekly jobs after one failure. The interval is the shortest gap between the workflow's cron lines (every N minutes, hourly, daily, weekly, monthly).
- **Hasn't run:** a workflow whose latest run (of any kind) is older than twice its interval plus 60 minutes, and for a job that runs more than once a day (deploy watch, retry, stuck check) at least 48 hours (a daily job: 49 hours) is flagged "<workflow> hasn't run since <date>", because GitHub can pause schedules. A run still in progress counts as a run. The grace exists because GitHub does not keep to cron: in this repo it throttles the schedules to a few runs a day (8 to 15 hours between runs of the 15-minute deploy watch, the 10-minute retry and the hourly stuck check). Limits of twice the interval (KV-124) and plus 60 minutes (KV-137) flagged that normal behaviour (KV-141, KV-142, KV-143); a really paused schedule still shows as days without a run. A workflow without any run yet, or whose runs can't be read, is skipped (with a note in the log), not flagged.
- **Ignored:** cancelled and skipped runs and runs still in progress; they are not looked at for failure and don't count as a run in the two-in-a-row rule.
- Only the factory repo is covered; the app repos have no scheduled workflows yet.

**The health check can't report its own failure:** if `health.yml` fails or stops, there is no run left to file the ticket, so it is left out of this check. It is covered by the weekly factory report (`agents/report/`), which adds the line "Scheduled runs failed this week: N" (all failed `schedule` runs in the factory repo in the last 7 days, health check included), and by the stuck check and GitHub's own failure emails. Tests: the "scheduled" cases in `agents/health/test.sh`.

## Workflow warnings

A deprecation notice ("Node.js 20 is deprecated … actions/create-github-app-token@v2", KV-138) only shows as a warning on a run that otherwise succeeds, so nobody sees it until the runner forces the change. `check_workflow_warnings` (`agents/health/checks.sh`) reads the runs of the last 24 hours of every repo in `PROJECT_REPOS` (up to 30 runs and 60 jobs per repo, every workflow, so the builder's and reviewer's jobs are included) and collects, per job:

- the check-run annotations with level `warning` (`GET /repos/{repo}/check-runs/{job}/annotations`), and
- the job log's `##[warning]` lines, `npm warn deprecated` lines and Node `DeprecationWarning` lines (`GET /repos/{repo}/actions/jobs/{job}/logs`). The builder's log is a job log like the others; other text in it is not scanned.

Only runs created after the latest commit on the repo's `main` count: a warning from before a fix was merged says nothing about the code now. When no run is left to look at, the result is *unknown* (see [Tickets](#tickets)). Each repo gets the result `warnings-<repo>` with the level **notice**: the daily check prints it (`NOTICE warnings-<repo>`) and files nothing. The weekly report runs the same function over the last 7 days (`HEALTH_WARN_WINDOW`) for every repo, groups the warnings by cause across repos and lists them, see [weekly report](weekly-report.md#notices). An old `warnings-<repo>` ticket is still closed by the usual "problem is gone" comment once a day passes without warnings. Repos whose runs can't be read are skipped with a note.

Log text is untrusted: it is masked (emails, token-like strings), stripped of backticks and control characters, cut at 300 characters and shown only inside code spans. The check never fails a run on a warning and doesn't fix anything; it can't see warnings in the app repos' own code or dependencies beyond what their workflow logs print. Tests: the "warnings" cases in `agents/health/test.sh`.

## Stuck tickets and PRs (hourly)

A factory run can die without reporting back (GitHub losing contact with its runner, as in KV-62). `agents/health/stuck.sh`, run every hour by `.github/workflows/stuck.yml`, makes sure nothing stays stuck silently. It uses the factory app token to read the runs of each app's `factory.yml` workflow, its open agent PRs and the Linear project of each repo in `PROJECT_REPOS`. Test: `bash agents/health/test-stuck.sh`.

**Tickets.** A ticket in **Agent Working** is stuck when no factory run for it is in progress and it hasn't changed for more than an hour. Runs that are queued, waiting or in progress never count as stuck. Runs belong to a ticket by its identifier in the run's name (the caller workflow names dispatch runs `Factory KV-1`) or in its branch name. Callers that don't name their runs yet are handled carefully: while a dispatch run without a ticket name is in progress, nothing in that repo counts as stuck. If a repo's runs can't be read, it is skipped.

- First time: comment "🏭 The last run stopped without reporting back (run link, conclusion); starting it again." With an open agent PR (label `agent-built`, branch starting with the identifier) the work continues as a **fix round** on that PR (a `factory-fix` event, the round count unchanged, the PR labelled `agent-fixing`), so finished work isn't thrown away. Without a PR the ticket goes back to **Agent Ready**, which starts a fresh build through the relay.
- Stuck again within 24 hours: **Needs Human** (and Delivery › Human involved) with a comment that links both runs and what is known about why they stopped (the failed job and step, and GitHub's own message). Never retried more than once in a row.

**PRs without a verdict.** An open agent PR with none of the labels `agent-approved`, `needs-human` or `agent-fixing` for more than an hour (not a draft, ticket not done or in Needs Human; a ticket in **In Review** counts like any other) with no run in progress gets its review started again once (a `factory-review` event, which the caller workflow turns into a call of the review workflow), with a comment on the ticket. If it is still without a verdict an hour after that, the ticket goes to **Needs Human** with a comment linking both review runs, and the PR gets `needs-human`.

Both remember their retry in a hidden marker in the comment on the ticket (`<!-- stuck-check:ticket|review prev=<run url> -->`); a marker older than 24 hours is ignored.

**Dry run:** start the workflow by hand (the default is a dry run) or run `bash agents/health/stuck.sh --dry-run` with `GH_TOKEN`, `FACTORY_REPO` and `LINEAR_API_KEY`: it only lists what it found.

**Rollout.** The check needs the `run-name` and the `factory-review` event in each app repo's caller workflow (`templates/app-repo/.github/workflows/factory.yml`); the caller sync opens "Update factory caller workflow" PRs for that. Until an app has merged it, its runs can't be matched to tickets (so nothing is retried while a dispatch run is active) and PRs can't be re-reviewed there (the dispatch is accepted but starts nothing).

## Tickets

- Only **broken** results that failed twice become tickets (see [Levels](#levels-broken-or-notice)).
- Title `Factory health: <what is wrong>`, in the **Factory** project, labels **Origin › Agent** and `factory:health`. The text says what is wrong and how to fix it.
- **Who fixes it:** each check says (`finish ID TITLE FIX [WHO]` in `checks.sh`, result field `fixer`). `builder`: a change in the repo (code, config, workflow): the ticket is created in **Todo** and moved to **Agent Ready** by the check itself, like the weekly dependency tickets (today: `access-settings-*`, `linear-queries`, `scheduled-*`). `koen` (the default): a secret, an account, or a Cloudflare, GitHub or Linear setting: the ticket goes to **Needs Human**, assigned to Koen, with numbered steps; the builder never starts on it. Reviewer rules are unchanged: a workflow change still needs Koen's approval.
- **Limits:** one automatic start per problem per 14 days: if a problem fails again within 14 days after its started ticket was closed, that ticket is reopened as **Needs Human** (assigned to Koen) with a comment linking both attempts (the first ticket and its pull requests, and the failing check run). At most 2 automatic starts per day (`HEALTH_MAX_STARTS`); a builder problem over that limit stays in Todo with the line `Auto-start: waiting` in its description and starts on the next run with a free start. The line `Auto-start: <date>` records when a ticket was started.
- A failure that has an open ticket (matched by the `Health check: \`<id>\`` line in its description, in any project of the team) updates that ticket's description instead of creating a new one.
- **A check that passes on real evidence closes its ticket:** one short comment ("this problem is gone"), `Health status: resolved` in the description and the state **Done**. A ticket with an open pull request (a linked PR, or one whose state can't be read) is never closed by the check; the fix is still on its way.
- **Unknown:** a check that had nothing to look at (the warnings check without runs since the latest merge) is neither a pass nor a failure: it prints `unknown <id>` and changes nothing.
- **Failing again:** if a check fails within 14 days of its ticket being closed (Done), that ticket is reopened (Todo, with a comment) and its description refreshed, instead of a new ticket. After 14 days a new ticket is made.
- If Linear can't be reached the results are printed and the run fails.

## The relay's health route

- `GET /health` answers `{"ok": true}`.
- `GET /health?deep=1` needs `Authorization: Bearer <HEALTH_CHECK_SECRET>` (otherwise 401, and always 401 when the relay has no such secret). It makes read-only calls to GitHub (`GET /app` with a signed JWT for the app credentials, or `/rate_limit` for the fallback token; `/repos/<repo>` for each mapped repo) and Linear (`viewer`) and answers `{ok, auth, github, linear, repos}` (`auth` is `app` or `token`) with HTTP status codes only, 503 when something fails. It never returns a token.

## Setup

Add `HEALTH_CHECK_SECRET` (a random string of 16+ characters) to Infisical, in `/cloudflare/factory-relay` (for the relay) and in the folder synced to this repo (for the workflow), with the same value. Until the relay has it, the `relay` check reports "refused `HEALTH_CHECK_SECRET`". The workflow also uses the secrets listed in the README's Secrets table: `CLAUDE_CODE_OAUTH_TOKEN`, `LINEAR_API_KEY`, `CLOUDFLARE_ACCOUNT_ID`, `CLOUDFLARE_API_TOKEN`, `CLOUDFLARE_BUILDS_TOKEN` (needs *Workers Scripts: Read* and *Workers Builds Configuration: Read* for the connection check), `CLOUDFLARE_OBSERVABILITY_TOKEN`, `FACTORY_APP_CLIENT_ID` and `FACTORY_APP_PRIVATE_KEY`, all as secrets of **this** repo.

## Limits

- Secrets are checked in this repo only; the app repos' copies can't be read, only their effects (for example a failed *Factory* run).
- The Claude GitHub App's installation can't be read with the factory app's token. A missing installation shows up as a failed latest *Factory* run, not as its own check.
- The Cloudflare Workers Builds API calls (`builds/workers/<tag>/triggers`) are not documented as stable; if Cloudflare changes them the `cloudflare-<repo>` ticket says which call failed.
