#!/usr/bin/env bash
# Give each agent its own working copy and branch so parallel agents cannot overwrite each other.
# Usage: scripts/worktree.sh <agent> <task-name> [base-ref]
#   scripts/worktree.sh claude add-login      -> ../<repo>-claude-add-login on branch agent/claude/add-login
set -euo pipefail

agent="${1:?agent name required (claude|codex|agy|cursor)}"
task="${2:?task name required}"
base="${3:-HEAD}"

root=$(git rev-parse --show-toplevel)
repo=$(basename "$root")
branch="agent/$agent/$task"
dir="$(dirname "$root")/$repo-$agent-$task"

git -C "$root" worktree add -b "$branch" "$dir" "$base"
echo
echo "worktree: $dir"
echo "branch:   $branch"
echo "next:     cd \"$dir\" && $agent"
