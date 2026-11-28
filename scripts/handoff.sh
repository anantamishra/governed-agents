#!/usr/bin/env bash
# handoff: continue the task Claude Code was doing, with Codex, without losing the thread.
# Run it in the project folder after Claude stops (the limit notification tells you when).
#
#   handoff                    start Codex (interactive) with the saved note
#   handoff "also fix X"       same, plus an extra instruction
#   handoff --print            show the prompt Codex would get; start nothing
#   handoff --exec             run Codex headless (codex exec) instead of interactive
#   handoff --force            hand off even if Claude looks like it is still running
#
# What it does for you: refreshes the note from git, moves off protected branches, keeps Codex out
# of the reviewer list, marks Codex as the owner so Claude is briefed when it comes back.
set -uo pipefail

GOV_HOME="${GOV_HOME:-$HOME/.claude/governed}"
hook="$GOV_HOME/hooks/handoff.sh"
protected='main|master|production|prod|release|release/.*'

die() { echo "handoff: $*" >&2; exit 1; }

print_only=0 headless=0 force=0 extra=""
while [ $# -gt 0 ]; do
  case "$1" in
    --print) print_only=1 ;;
    --exec) headless=1 ;;
    --force) force=1 ;;
    -h | --help) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) extra="${extra:+$extra }$1" ;;
  esac
  shift
done

root=$(git rev-parse --show-toplevel 2>/dev/null) || die "run this inside the project Claude was working on."
[ -x "$hook" ] || [ -r "$hook" ] || die "governed-agents is not installed (run scripts/install-global.sh)."
command -v codex >/dev/null || die "codex is not installed or not on PATH."
command -v jq >/dev/null || die "jq is required."

key=$(printf '%s' "$root" | shasum | cut -c1-12)
state="$GOV_HOME/handoff/$key/state.json"

# 1. Refresh git facts. Works even if Claude never saved a note: the note then holds git facts only.
printf '{"cwd":"%s"}' "$root" | bash "$hook" refresh

# 2. Refuse to run two agents on one working tree.
if [ -r "$state" ] && [ "$force" = 0 ]; then
  owner=$(jq -r '.owner // ""' "$state"); status=$(jq -r '.status // ""' "$state")
  # last_agent_epoch changes only when an agent saved (not on refresh), so it measures real activity.
  last=$(jq -r '.last_agent_epoch // empty' "$state")
  if [ "$owner" = claude ] && [ "$status" = active ] && [ -n "$last" ] && [ $(( $(date +%s) - last )) -lt 300 ]; then
    die "Claude saved its state $(( $(date +%s) - last ))s ago and no limit was recorded, so its session may still be open.
  Two agents editing one tree can overwrite each other. If Claude has really stopped: handoff --force"
  fi
fi

# 3. Never let the Codex session sit on a protected branch.
branch=$(git symbolic-ref --short HEAD 2>/dev/null || echo detached)
if [[ "$branch" =~ ^($protected)$ ]] && [ "$print_only" = 0 ]; then
  newb="agent/codex/handoff-$(date +%m%d-%H%M)"
  git switch -c "$newb" >/dev/null 2>&1 || die "could not create branch $newb"
  echo "handoff: moved to branch $newb (uncommitted changes came along); '$branch' is protected."
  branch=$newb
  printf '{"cwd":"%s"}' "$root" | bash "$hook" refresh   # so the note names the new branch
fi

# 4. Codex must not review its own work.
reviewers=$(printf '%s' "${GOV_REVIEWERS:-codex,agy}" | tr ',' '\n' | grep -vx codex | paste -sd, -)
reviewers="${reviewers:-agy}"

# 5. Build the prompt.
note=$(bash "$hook" render <<<"{\"cwd\":\"$root\"}" | head -c 9000)
# read -d '' instead of $(cat <<EOF): macOS bash 3.2 cannot parse apostrophes in a heredoc inside $( ).
read -r -d '' prompt <<EOF || true
You are taking over an in-progress task from Claude Code, which stopped (usage limit). Continue the work; do not start over.

Start by running \`git status\` and \`git diff\` and compare with the note below. If they disagree, trust git.
Read AGENTS.md and follow it. You are on branch \`$branch\`. Hard rules for this session:
- Do not push to a protected branch, deploy, publish, merge, or touch secrets (.env, keys, auth files).
- A guard may deny a command. If so, stop, tell the user what you needed, and wait. Do not look for a way around it.
- When you finish, run the review gate (scripts/review.sh). Reviewers for this session: $reviewers (you are not one of them).
- End each turn with a short summary of what you changed and what is left, so Claude can pick it up later.
${extra:+
Extra instruction from the user: $extra
}
=== HANDOFF NOTE (written by the previous agent's hooks) ===
$note
EOF

if [ "$print_only" = 1 ]; then
  printf '%s\n' "$prompt"
  exit 0
fi

# 6. Mark Codex as the owner (so Claude is briefed on return) and remember where the handoff started.
head=$(git rev-parse HEAD 2>/dev/null || true)
tmp=$(mktemp "$(dirname "$state")/.state.XXXXXX") && jq --arg head "$head" --arg b "$branch" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '. + {owner:"codex", status:"active", reason:"handed off", handoff_head:$head, handoff_branch:$b, updated:$now}' "$state" >"$tmp" 2>/dev/null &&
  mv "$tmp" "$state" || rm -f "$tmp"
mkdir -p "$GOV_HOME/audit"
jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg root "$root" --arg b "$branch" --arg r "$reviewers" \
  '{ts:$ts,event:"handoff",action:"to-codex",root:$root,branch:$b,reviewers:$r}' >>"$GOV_HOME/audit/$(date +%F).jsonl"

echo "handoff: Codex is taking over $(basename "$root") on $branch. Reviewers: $reviewers."

# Codex runs a hook only after you trust it (/hooks, once). If our hooks never produced a Codex
# audit line, they are probably not trusted yet, so this session has no guard, audit or auto-save.
if ! grep -rqsE '"event":"(tool|guard)","agent":"codex"' "$GOV_HOME/audit" 2>/dev/null; then
  cat >&2 <<'EOF'

handoff: WARNING - the governed-agents hooks have not run in Codex yet, so they are probably not trusted.
  Until then this Codex session has its sandbox and the git hooks, but no command guard, audit log or auto-save.
  Fix once: start `codex`, type /hooks, and trust the governed-agents entries (guard-codex.sh, audit.sh, handoff.sh).
  Starting anyway in 5 seconds (Ctrl-C to stop).
EOF
  sleep 5
fi

# GOV_AGENT=1 turns on the git review gate for this session; Codex hooks supply the guard + audit.
if [ "$headless" = 1 ]; then
  # A headless Codex run is an agent run: take a parallel-agent slot. `exec` keeps this pid, so the slot
  # frees itself when Codex exits (a dead pid is pruned).
  if [ -r "$GOV_HOME/hooks/slots.sh" ] && ! bash "$GOV_HOME/hooks/slots.sh" acquire codex "handoff-$$" 0 "$$" >&2; then
    die "no free agent slot (max parallel agents reached). Wait for one to finish, or run \`handoff\` without --exec."
  fi
  exec env GOV_AGENT=1 GOV_REVIEWERS="$reviewers" GOV_AGENT_NAME=codex \
    codex exec --sandbox workspace-write -C "$root" "$prompt"
fi
exec env GOV_AGENT=1 GOV_REVIEWERS="$reviewers" \
  codex -C "$root" --sandbox workspace-write --ask-for-approval on-request "$prompt"
