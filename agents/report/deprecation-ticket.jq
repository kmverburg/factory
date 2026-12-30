# Issue writer spec for a deprecation that was in two weekly reports in a row. Args: $r = repo, $t = warning lines (markdown).
{title: "Factory health: deprecation in the workflows of \($r)", origin: "Agent", state: "todo", labels: ["factory:health"],
      goal: "A deprecation notice for `\($r)` was in two weekly factory reports in a row. Deprecations are the one kind of workflow warning that gets a ticket (docs/weekly-report.md).\n\n### What is wrong\n\($t)",
      acceptance: ["The workflow runs of `\($r)` no longer show this deprecation (bump the action or tool it names)."],
      out_of_scope: ["Other warnings (they are only listed in the weekly report)."],
      footer: "Health check: `deprecation-\($r)`\nHealth status: failing"}
