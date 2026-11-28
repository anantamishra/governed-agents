#!/usr/bin/env bash
# SubagentStop hook: a Claude subagent finished, give its parallel-agent slot back.
# (Claude Code has no hook BEFORE a subagent starts, so slots are taken by the orchestrator via
#  `slots.sh acquire subagent <agentId>`; this hook only releases. Entries also expire after 3h.)
# Fail-safe: always exits 0.
set -uo pipefail
command -v jq >/dev/null 2>&1 || exit 0
id=$(cat 2>/dev/null | jq -r '.agent_id // empty' 2>/dev/null || true)
# `stopped` releases the slot AND leaves a marker, so an agent registered AFTER it finished does not leak a slot.
[ -n "$id" ] && bash "$(dirname "${BASH_SOURCE[0]}")/slots.sh" stopped "$id" >/dev/null 2>&1
exit 0
