#!/usr/bin/env bash
# Give each agent its own working copy and branch so parallel agents cannot overwrite each other.
# Usage: scripts/worktree.sh <agent> <task-name> [base-ref]
#   scripts/worktree.sh claude add-login      -> ../<repo>-claude-add-login on branch agent/claude/add-login
set -euo pipefail

agent="${1:?agent name required (claude|codex|agy)}"
task="${2:?task name required}"
base="${3:-HEAD}"

# Both end up in a branch name and a directory name: keep them boring.
case "$agent" in claude | codex | agy) ;; *) echo "worktree: agent must be claude, codex or agy" >&2; exit 2 ;; esac
[[ "$task" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] && [[ "$task" != *..* ]] || { echo "worktree: task may only contain letters, digits, '.', '_' and '-' (and not start with '-')" >&2; exit 2; }

root=$(git rev-parse --show-toplevel)
repo=$(basename "$root")
branch="agent/$agent/$task"
dir="$(dirname "$root")/$repo-$agent-$task"

git -C "$root" worktree add -b "$branch" "$dir" "$base"
echo
echo "worktree: $dir"
echo "branch:   $branch"
echo "next:     cd \"$dir\" && $agent"
