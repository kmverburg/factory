# Ticket insights: records for Foreman's Performance screen

Every day `agents/insights/collect.sh` (`.github/workflows/insights.yml`, 06:30 UTC, so before the Monday report at 07:00) turns every Linear ticket that changed in the last 14 days into a **ticket record** and sends the records to Foreman (`POST <FOREMAN_URL>/api/ticket-records`). Foreman's Performance screen shows the numbers; the weekly update in Linear is a short note computed from the same records. The numbers are counted once, in code (`agents/insights/record.jq`), so Foreman and Linear can't disagree.

Run it by hand: `bash agents/insights/collect.sh --dry-run` (needs `LINEAR_API_KEY`; prints how many records it would send), or start the workflow (inputs: *dry run*, and *all*). Test: `bash agents/insights/test.sh`.

## The record

One function, `ticket_record` in `record.jq`, used by `collect.sh` and `agents/report/compute.jq`. The contract (field names exactly as Foreman defines them, KV-111):

| Field | Where it comes from |
|---|---|
| `ticket`, `title` (200 characters), `url`, `project`, `status` | The ticket. |
| `repo` | The GitHub pull request linked to the ticket (`owner/name`), null when none. |
| `created_at`, `completed_at`, `updated_at` | `createdAt`, `completedAt` (null for Canceled and open tickets), `updatedAt`. `updated_at` is Linear's own, so an unchanged ticket never overwrites a newer record. |
| `origin` | The **Origin** label (`human`, `agent`) or null. |
| `delivery` | The **Delivery** label (`autonomous`, `human_involved`) or null. |
| `manual` | True with the label `factory:manual`. |
| `source` | From labels: `source:logs` → `scout`, `factory:health` → `health`, `factory:follow-up` → `reviewer_follow_up`, `factory:rule-proposal` → `rule_proposal`, `factory:dependencies` → `deps`, `New app` → `new_app`; any other Origin › Agent ticket → `other`, Origin › Human → `linear`; no Origin → null. |
| `agent_ready_at`, `lead_time_seconds` | The last move to Agent Ready before completion, and the seconds from there to `completed_at`. Null for tickets never in Agent Ready and for tickets that aren't completed. |
| `fix_rounds`, `limit_hit` | "Reviewer asked for fixes" comments; the automatic round limit was reached (category `fix-cap`, or the text "automatic rounds"). |
| `escalations` | `[{category, count}]` per ticket: the reviewer's reason categories where they exist, else the normalised bullet points of the comment (numbers and links replaced, as before). |
| `failures` | `[{cause, count}]` from "factory build/fix run failed" comments: the first line Claude reported, normalised, or "no cause reported". |

**Structured data:** the reviewer's Linear escalation comment ends with the hidden marker `<!-- factory-escalation: dependency-dev,schema -->` (the same marker the PR comment has, see `docs/escalation-learning.md`). Comments from before that only have text and use the text normalisation.

Nothing in a record contains comment text beyond the normalised, 120-character reasons and causes.

## Sending

- A normal run sends every ticket changed in the last 14 days (`INSIGHTS_DAYS`); **all** (`--all`, workflow input *all*) is the backfill: every ticket of team Koenv (`INSIGHTS_TEAM`), including Done, Canceled and archived ones.
- Batches of at most 1000 records and 900 KB (Foreman's limits are 1000 and 1 MB), using `agents/usage/batches.jq`.
- The bearer token is `FOREMAN_INGEST_SECRET`, sent through curl's stdin and never printed. Redirects are never followed. Anything but a 2xx answer fails the run with the status (a 3xx or 403 means Cloudflare Access is in front of the route).
- Safe to run repeatedly: Foreman keeps one row per ticket and ignores a record whose `updated_at` is older than the stored one. The run says how many records were sent, stored and ignored as older.
- Needs `LINEAR_API_KEY`, `FOREMAN_URL` and `FOREMAN_INGEST_SECRET` (the last two already exist for the usage sender). Pull request links come from Linear, so no GitHub token is needed.

## The public route

`/api/ticket-records` is public (outside Cloudflare Access, protected only by the secret), like `/api/usage`: it's in `agents/access/public-paths.json` and `.github/workflows/access.yml` runs by itself when that file changes on `main`. The daily health check (`check_public_paths`) probes every entry of that file with a wrong secret and expects a 401, so it covers this route too. A public route also makes everything below it public: Foreman answers 404 to anything below `/api/ticket-records/`.
