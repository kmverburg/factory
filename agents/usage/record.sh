#!/usr/bin/env bash
# Workflow step after the builder or reviewer ran Claude: records its usage from the action's run summary
# ($RUNNER_TEMP/claude-execution-output.json). Never fails the run. Usage: bash record.sh build|review
# Env: CLAUDE_OUTCOME (the Claude step's outcome), PUBLISH_OUTCOME (the publish step's), EVENT_TYPE and PR_NUMBER_OUT (build),
#      IDENTIFIER or ISSUE_IDENTIFIER (ticket). Outcome words are in docs/usage.md.
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
source "$here/lib.sh"
agent=$1
outcome=""
if [ "$CLAUDE_OUTCOME" = failure ] || [ "$PUBLISH_OUTCOME" = failure ]; then outcome=failed
elif [ "$agent" = build ]; then
  if [ "$EVENT_TYPE" = factory-fix ]; then
    if [ -n "$PR_NUMBER_OUT" ]; then outcome="fix pushed"; else outcome="fix round with no changes"; fi
  elif [ -n "$PR_NUMBER_OUT" ]; then outcome="PR opened"; else outcome="no PR (needs human)"; fi
elif [ "$agent" = review ]; then
  case "$(jq -r '.decision // empty' .factory-review/verdict.json 2>/dev/null)" in
    approve) outcome=approved ;; fix) outcome="fix requested" ;; escalate) outcome=escalated ;; *) outcome="no verdict" ;;
  esac
fi
USAGE_TICKET=${IDENTIFIER:-$ISSUE_IDENTIFIER} usage_record "$agent" "${outcome:-unknown}" "${RUNNER_TEMP:-/tmp}/claude-execution-output.json"
exit 0
