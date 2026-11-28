#!/usr/bin/env bash
# Codex PreToolUse guard. Same rules as guard.sh. Codex hooks cannot "ask", so an ask-class
# decision becomes a denial whose reason tells Codex to stop and put the question to the human.
set -uo pipefail
export GOV_AGENT_NAME=codex
command -v jq >/dev/null 2>&1 || exit 0

out=$("$(dirname "${BASH_SOURCE[0]}")/guard.sh")   # stdin passes straight through
[ -n "$out" ] || exit 0

jq -c 'if .hookSpecificOutput.permissionDecision == "ask"
       then .hookSpecificOutput.permissionDecision = "deny"
            | .hookSpecificOutput.permissionDecisionReason += " Codex cannot request approval from a hook: stop, tell the user exactly what needs to run, and let them run or approve it."
       else . end' <<<"$out"
exit 0
