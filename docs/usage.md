# Claude usage

The factory records what each Claude run used, so you can see what is expensive and what is wasted. The numbers also
feed Foreman (KV-92) once it exists.

## What is recorded

After every Claude step: the builder (new builds, fix rounds, conflict rounds), the reviewer, the log scout (each
Claude call), the issue writer and the weekly report's suggestions. One record per run or call:

| Field | Meaning |
|---|---|
| `input_tokens`, `output_tokens`, `cache_read_tokens`, `cache_write_tokens` | From Claude's run summary |
| `turns`, `duration_ms`, `model` | From the run summary (the model with the most tokens) |
| `cost_usd`, `cost_source` | Claude's own cost (`claude`). Under a subscription login Claude may leave it at 0: then it is calculated from the tokens with `agents/usage/prices.json` (`price table`) |
| `ticket`, `agent`, `repo`, `run_url`, `run_id`, `time` | Tags (`agent`: `build`, `review`, `scout`, `issue-writer`, `report`; the scout and report have no ticket) |
| `outcome` | Builder: `PR opened`, `fix pushed`, `fix round with no changes` (a fix round that pushed nothing: it changed nothing or asked a question), `no PR (needs human)`, `failed`. Reviewer: `approved`, `fix requested`, `escalated`, `no verdict`, `failed`. Scout, issue writer, report: `ok` or `failed` |

Costs are **API-equivalent estimates**: the factory runs on a subscription, so nothing is billed per token. Prices live
in one file, `agents/usage/prices.json`; the first entry whose `match` is part of the model name wins.

## Where it is stored

Each run writes `records.json` (a JSON array) to `$RUNNER_TEMP/factory-usage` and uploads it as the run's artifact
`factory-usage-<agent>` (kept by GitHub for up to 90 days). Nothing else is stored. Recording never fails or slows down a
run: `agents/usage/lib.sh` turns every problem into a warning.

- Builder and reviewer: `agents/usage/record.sh` reads the action's `claude-execution-output.json`.
- Scout, issue writer and report: `usage_run` in `agents/usage/lib.sh` runs `claude -p --output-format json`, records
  the usage and prints the answer text as before.

## Where it is shown

- **Ticket comment:** when an agent PR is merged, `agents/usage/merged.sh` (a step of `update.yml`, run on every push to
  the base branch) comments on the ticket: runs per agent, tokens, estimated cost. The merged PR gets the label
  `usage-reported`, so it happens once. Runs from before this feature have no records, so such tickets get no comment.
- **Weekly report:** the "Claude usage" section (`agents/usage/report.jq`, `render.jq`): totals against last week, per
  agent and per app, the five most expensive tickets, and what went to rounds that changed nothing. It reads the
  artifacts of the factory repo and every repo in `agents/scout/apps.json` (needs the factory app token).

## Foreman

When the settings `FOREMAN_URL` and `FOREMAN_INGEST_SECRET` are present (repo or org secrets), every record is also sent
with `POST <FOREMAN_URL>/api/usage` and the secret as a bearer token. The sender checks the HTTP status of every send and
warns on anything but 2xx ("Foreman answered HTTP 302 …"); it never follows redirects, so the secret only goes to
`FOREMAN_URL`. Without the settings the run says so once ("Usage is not sent to Foreman: FOREMAN_URL /
FOREMAN_INGEST_SECRET not set"), so a missing secret can't stay hidden.

**The public route:** `/api/usage` is the only route of Foreman outside the Cloudflare login. Access would otherwise answer
the POST with a login redirect (302) or 403 before it reaches the Worker. `agents/access/public-paths.json` lists it, and
`agents/access/public.sh` (run by the Access workflow, and by the new-app workflow for new apps) creates a path-scoped
Access application with a Bypass policy for it, see [new apps](new-app.md#public-routes). The daily health check POSTs a
wrong secret to the route and expects 401 from the Worker; a redirect or 403 files a ticket. It also checks that both
settings exist. If sends warn about 302 or 403: start the Access workflow (dry run first).

**A public route reserves its whole prefix.** Cloudflare applies an Access exception to everything below the path, so making `/api/usage` public also makes `/api/usage/summary` (the route Foreman's own page uses) public: the more specific application only exists for the exact path, and `/api/usage/…` inherits it. Keep other routes out of that prefix; `public.sh` prints this for every public path.

### Sending the history (the "Usage backfill" workflow)

Foreman starts with the usage the factory already recorded: GitHub keeps the `factory-usage-*` artifacts for up to 90
days. Start **Usage backfill** (Actions → Usage backfill → Run workflow) once; it needs no laptop.

| Input | Meaning |
|---|---|
| `repos` | Space separated, `name` or `owner/name`. Empty (default): the factory repo and every repo in `agents/scout/apps.json` (the same repos as the relay's `PROJECT_REPOS`) |
| `days` | How far back to read artifacts (default 90, GitHub's maximum) |
| `dry_run` | Only print how many records it would send and in how many requests; needs no Foreman settings |

It reads the artifacts with the factory app's token (`FACTORY_APP_CLIENT_ID`, `FACTORY_APP_PRIVATE_KEY`) and sends them with
`FOREMAN_URL` and `FOREMAN_INGEST_SECRET`, using `agents/usage/backfill.sh` (also usable by hand:
`DRY_RUN=true GH_TOKEN=… bash agents/usage/backfill.sh [owner/repo …]`).

- **Same status check as the live sender:** anything but 2xx (a redirect to the Access login, 401, 403, 413, 5xx, no answer)
  fails the run and shows the status; later batches are not sent.
- **Safe to repeat:** Foreman keeps one row per run and agent (`run_url` + `agent`) and updates a record it already has, so
  a second run adds nothing. The run lists the records per repo and the total sent. Foreman's answer only says how many
  records it *received* (`{"ok":true,"received":N}`), not which were new, so the run can't tell "new" from "already
  there" until Foreman reports it; if its answer has `inserted` and `existing` numbers, the run shows those.
- **Batches:** at most 1000 records and about 900 KB per request (Foreman's limits are 1000 records and 1 MB), split by
  `agents/usage/batches.jq`.
- A repo without artifacts (or whose artifacts can't be read: a warning) just has 0 records; the run still succeeds.

Runs from before recording started (the first artifacts are from 29 Nov 2026, 00:46 UTC) have no records. Runs that never
ran Claude have none either: a run that only merges the base branch into a PR (the "Merge" job) writes no artifact. That is
why some builds in the factory's and Foreman's run lists (for example KV-99 at 09:01 and KV-96 at 08:42 UTC on 29 Nov,
both merge-only runs) have no `factory-usage-*` artifact while the runs of the same tickets that ran the builder do.

## Can Claude report the plan's usage (5-hour and weekly percentages)?

Not found to work from a workflow. `claude -p "/usage"` (Claude Code 2.1.332, headless) only prints this session's
estimated cost, durations and token counts, the same numbers the run summary has; no limit percentages. Settings → Usage
shows those percentages in the interactive app only, and the run summary has no field for them. So the factory records
no plan percentages. The only plan signal in a run is the usage limit message when a limit is hit, see
[usage limits](usage-limits.md). This was checked without a subscription login, so a login might add more: if
`/usage` ever prints percentages in a workflow, add them to `extract.jq`.

Tests: `bash agents/usage/test.sh`.
