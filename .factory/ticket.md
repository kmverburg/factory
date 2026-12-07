# KV-132: Dependency PRs: auto-approve and auto-merge patch and security updates

Goal

Weekly dependency PRs and security-fix PRs no longer need Koen's approval when they are low risk. They go to Done on their own, and only the risky ones land in Needs Human.

Acceptance criteria

• ☐ A dependency PR is auto-approved and auto-merged when all of these hold:

  ◦ It only contains patch bumps, or it is a security fix.

  ◦ No dependency in it jumps a major version.

  ◦ All required checks pass, including the Cloudflare preview build.

  ◦ The reviewer agent finds nothing wrong.

  ◦ It changes only dependency files (manifest and lockfile), with no workflow or source changes.

• ☐ Minor and major bumps keep the current flow: Needs Human, then Koen approves.

• ☐ A security fix that needs a major bump still goes to Needs Human, with a note saying why.

• ☐ If any condition fails, the PR goes to Needs Human exactly as today, and the comment names which condition failed.

• ☐ The Linear ticket for an auto-merged dependency update moves to Done and is labeled Autonomous.

• ☐ The weekly report and Foreman show these as autonomous deliveries.

• ☐ docs/ and CLAUDE.md describe the new rule and its conditions.

• ☐ Tests cover patch only, minor, major, security with and without a major bump, a failed check, and a PR that touches non-dependency files.

Out of scope

• Auto-merging minor or major updates.

• Changing how the weekly dependency and security tickets are created.

• Changing the required checks on main.

+++ Agent notes

• Relevant code: agents/deps/, the reviewer's approve and escalate logic in agents/review/, and the auto-merge labels (agent-approved).

• Changes to workflow files are escalated by the reviewer. Prefer putting the decision in the agents/ scripts so no workflow edit is needed.

• Treat a missing or unparseable version as "not patch" and escalate.

+++
