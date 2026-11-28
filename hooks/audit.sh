#!/usr/bin/env bash
# PostToolUse audit trail: one JSON line per tool call, credentials masked.
# Output: $GOV_HOME/audit/YYYY-MM-DD.jsonl (append-only by convention).
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || exit 0

input=$(cat)
cwd=$(jq -r '.cwd // ""' <<<"$input")

summary=$(jq -r '(.tool_input.command // .tool_input.file_path // .tool_input.notebook_path // .tool_input.url // .tool_input.pattern // "") | if type=="array" then join(" ") else tostring end' <<<"$input" | head -c 500 | gov_redact)
branch=""
[ -n "$cwd" ] && branch=$(git -C "$cwd" rev-parse --abbrev-ref HEAD 2>/dev/null || true)

gov_log "$(jq -c --arg ts "$(gov_ts)" --arg cwd "$cwd" --arg branch "$branch" --arg input "$summary" --arg agent "${GOV_AGENT_NAME:-claude}" \
  '{ts:$ts,event:"tool",agent:$agent,session:(.session_id // ""),subagent:(.agent_type // .agent_id // ""),cwd:$cwd,branch:$branch,tool:(.tool_name // ""),input:$input}' <<<"$input")"
exit 0
