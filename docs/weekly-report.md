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

## Health

- **On track**: failed runs did not go up and the autonomous share did not go down.
- **At risk**: failed runs went up, or the autonomous share went down (needs finished tickets in both weeks).
- **Off track**: both, and at least 3 failed runs this week.

## Suggestions

Two or three bullets from Claude (`agents/report/prompt.md`) based only on the escalation reasons, failure causes and round-limit count, aimed at raising the autonomous share. If Claude is unavailable the report lists the top escalation reasons instead.

## Limits

Records depend on the comment texts of the reviewer and builder (`agents/review/publish.sh`, `agents/build/report-failure.sh`); if those change, update `record.jq` and its tests. Only the first 1000 tickets of two weeks are read. The usage section (`agents/usage/report.jq`) is no longer part of the update; Foreman has the usage screens.
