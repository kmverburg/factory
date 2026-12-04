# Tickets in the wrong project

A ticket never stops in Needs Human just because it sits in the wrong project (KV-122). Two parts:

## Follow-ups land in the right project
The reviewer's verdict can give a follow-up a `repo` (the repo name, for example `foreman`). The issue writer maps it to a Linear project through the relay's `PROJECT_REPOS` and creates the ticket there. Without `repo`, or for a repo that is not in `PROJECT_REPOS`, the ticket goes to the source ticket's project; for an unknown repo the description says so. See `docs/issue-writer.md`.

## The builder re-routes instead of asking
Before changing anything, the builder checks which repo the ticket concerns. When the change belongs in another app repo (one in `PROJECT_REPOS`) it writes the repo name to `.factory/MOVE_TO.md` and makes no code changes. `agents/build/publish.sh` then calls `linear_reroute` (`agents/lib/reroute.sh`):

1. moves the ticket to the project of that repo (it keeps its identifier),
2. comments "🔁 Moved to <project>: the change belongs in <repo>",
3. sets the ticket to Agent Ready, so the relay starts the build in the right repo.

Nobody needed Koen, so the **Delivery › Human involved** label is not set. It happens at most **once** per ticket: the "🔁 Moved to" comment is the record, and a second "wrong repo" answer sends the ticket to Needs Human with an explanation (as does a repo without a project, the repo the ticket is already in, a failed move, or a fix round on an open PR). Tickets that already sit in the wrong project are not moved by this.

Tests: `bash agents/lib/test-reroute.sh`, `bash agents/lib/test-issue-writer.sh`, `bash agents/ci/smoke-test.sh`.
