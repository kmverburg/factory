# Weekly factory report

Every Monday `agents/report/report.sh` (`.github/workflows/weekly-report.yml`, 07:00 UTC, after the log scout, the dependency check and the daily ticket records) posts a **short project update on the Factory project** in Linear: the headline numbers (tickets finished, autonomous share, failed runs, health), Claude's two or three suggestions, and a link to Foreman's Performance screen (when `FOREMAN_URL` is set). The detailed lists and trends live in Foreman (`docs/insights.md`). Nothing is posted outside Linear.

Run it by hand: `bash agents/report/report.sh --dry-run` (needs `LINEAR_API_KEY`; prints the update, posts nothing), or start the workflow with *dry run* ticked (the default for manual runs). Test: `bash agents/report/test.sh`.

## The numbers

Every ticket of the Factory team that changed in the last 14 days becomes a **ticket record** (`agents/insights/record.jq`, the same function that makes the records sent to Foreman) and `compute.jq` counts the records, so the update and Foreman can't disagree. Claude only words the suggestions.

| Number | How it is counted |
|---|---|
| Tickets finished | Records whose `completed_at` falls in the week. |
| Autonomous share | The `delivery` of those records. Tickets without a Delivery label (not built by the factory) are left out of the share. |
| Scheduled runs failed | The number of failed `schedule` runs in the factory repo in the last 7 days, from GitHub (`GH_TOKEN` and `GITHUB_REPOSITORY`/`FACTORY_REPO`); left out when unavailable. It covers the daily health check, which can't report its own failure ([health check](health-check.md#scheduled-workflows)). |
| Failed runs and escalations | The `failures` and `escalations` of the tickets finished in the week (a record has no dates per comment). They also feed Claude's suggestions: top 5 causes and reasons, plus how many finished tickets hit the round limit. |

The other numbers the report used to list (lead time, fix rounds, ideas by origin, per-reason lists) are records fields now and are shown by Foreman.

## Notices

The daily health check files tickets only for what is broken; workflow warnings are **notices** ([levels](health-check.md#levels-broken-or-notice)). The report runs `check_workflow_warnings` (`agents/health/checks.sh`) over the last 7 days for every repo in the relay's `PROJECT_REPOS` and adds one short section "Notices", grouped by cause across all repos (`notices.jq`: numbers in the text are ignored, so the same warning with another version number is one cause; at most 5 causes are shown). Needs `GH_TOKEN` and `FACTORY_REPO`/`GITHUB_REPOSITORY`; left out without them. The factory's own best-effort warnings are not notices. Warning text is untrusted log text: masked, shown in code spans only, never given to Claude.

The only notice that becomes a ticket is a **deprecation** (a warning containing "deprecat"), at most one per repo (`Factory health: deprecation in the workflows of <repo>`, marker `Health check: \`deprecation-<repo>\``, created through the issue writer), and only when the repo had a deprecation in two reports in a row. The update ends with a hidden marker `<!-- factory-notices: deprecation:<repo> … -->`; the next report reads the previous update's marker (`linear_last_project_update`). Tests: the "notices" and "deprecation" cases in `agents/report/test.sh`.

## Health

- **On track**: failed runs did not go up and the autonomous share did not go down.
- **At risk**: failed runs went up, or the autonomous share went down (needs finished tickets in both weeks).
- **Off track**: both, and at least 3 failed runs this week.

## Suggestions

Two or three bullets from Claude (`agents/report/prompt.md`) based only on the escalation reasons, failure causes and round-limit count, aimed at raising the autonomous share. If Claude is unavailable the report lists the top escalation reasons instead.

## Limits

Records depend on the comment texts of the reviewer and builder (`agents/review/publish.sh`, `agents/build/report-failure.sh`); if those change, update `record.jq` and its tests. Only the first 1000 tickets of two weeks are read. The usage section (`agents/usage/report.jq`) is no longer part of the update; Foreman has the usage screens.
