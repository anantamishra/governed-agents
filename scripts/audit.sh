#!/usr/bin/env bash
# Read the audit log.
#   scripts/audit.sh              today's decisions that were blocked or sent to a human
#   scripts/audit.sh tail         follow today's log live
#   scripts/audit.sh summary      tool-call counts by agent and tool, today
#   scripts/audit.sh YYYY-MM-DD   that day's blocked/asked decisions
set -euo pipefail
GOV_HOME="${GOV_HOME:-$HOME/.claude/governed}"
day="$(date +%F)"
case "${1:-}" in
  tail) exec tail -f "$GOV_HOME/audit/$day.jsonl" ;;
  summary) jq -rs 'map(select(.event=="tool")) | group_by(.agent+" "+.tool) | map("\(length)\t\(.[0].agent)\t\(.[0].tool)") | sort_by(-(split("\t")[0]|tonumber)) | .[]' "$GOV_HOME/audit/$day.jsonl" ;;
  [0-9]*) day="$1" ;;
esac
jq -r 'select(.event=="guard" or .event=="review") | [.ts, (.decision // .verdict), (.tool // "review"), (.input // .sha), (.reason // "")] | @tsv' "$GOV_HOME/audit/$day.jsonl"
