#!/usr/bin/env bash
# PreToolUse guard for Claude Code.
#   deny -> blocked outright
#   ask  -> a human must approve in the prompt, even if an allow rule matches
#   pass -> no output, normal permission flow
# Reads the hook JSON on stdin. Always exits 0; the decision is in the JSON.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || exit 0

input=$(cat)
tool=$(jq -r '.tool_name // ""' <<<"$input")
cwd=$(jq -r '.cwd // ""' <<<"$input")
sid=$(jq -r '.session_id // ""' <<<"$input")

decision=pass
reason=""

# deny beats ask beats pass; the first reason at the strongest level wins.
decide() {
  case "$1" in
    deny) if [ "$decision" != deny ]; then decision=deny; reason="$2"; fi ;;
    ask) if [ "$decision" = pass ]; then decision=ask; reason="$2"; fi ;;
  esac
}

has() { grep -Eiq -- "$1" <<<"$cmd"; }

# Each `git ... <sub> ...` invocation in $cmd, cut at the next ; & | (so other commands' flags are not read).
git_seg() { grep -oE "(^|[;&|[:space:](])git([[:space:]][^;&|]*)?[[:space:]]$1([[:space:]][^;&|]*)?" <<<"$cmd" | sed -E 's/^[;&|[:space:](]+//'; }

check_push() {
  local dir branch tok toks=() refspecs=()
  has '(^|[[:space:];&|(])push([[:space:]]|$)' || return 0
  # shellcheck disable=SC2206
  toks=($cmd)
  local after=0
  for tok in "${toks[@]}"; do
    if [ "$after" = 1 ]; then
      case "$tok" in -*) ;; *) refspecs+=("$tok") ;; esac
    fi
    [ "$tok" = push ] && after=1
  done
  # refspecs[0] is the remote; the rest are branches
  local explicit=0 hit=0 ref
  for ref in "${refspecs[@]:1}"; do
    explicit=1
    ref="${ref#+}"
    ref="${ref##*:}"
    ref="${ref#refs/heads/}"
    [[ "$ref" =~ ^($GOV_PROTECTED_BRANCHES)$ ]] && hit=1
  done
  if [ "$explicit" = 0 ]; then
    dir=$(gov_git_dir "$cmd" "$cwd")
    branch=$(git -C "$dir" symbolic-ref --short HEAD 2>/dev/null || true)
    [[ "$branch" =~ ^($GOV_PROTECTED_BRANCHES)$ ]] && hit=1
  fi
  [ "$hit" = 1 ] && decide ask "Push to a protected branch needs your approval (agents ship through a reviewed branch)."
  has 'push.*--force-with-lease' && decide ask "Force push (with lease) needs your approval."
  return 0
}

# Recursive rm is fine inside the project or in /tmp; anything else needs a human.
check_rm() {
  has '(^|[;&|[:space:]])rm[[:space:]]+-[a-zA-Z]*[rR]' || return 0
  local tok seen=0
  for tok in $cmd; do
    [ "$tok" = rm ] && { seen=1; continue; }
    [ "$seen" = 1 ] || continue
    case "$tok" in
      -*) continue ;;
      ';' | '&&' | '||' | '|') seen=0 ;;
      /tmp/* | /private/tmp/* | /var/folders/*) ;;
      "$cwd"/*) ;;
      /* | \~* | \$HOME* | *..*) decide ask "Recursive delete outside the project needs your approval."; return 0 ;;
    esac
  done
}

check_bash() {
  cmd=$1

  # --- deny: never allowed for an agent ---
  has '(^|[;&|[:space:](])sudo[[:space:]]' && decide deny "sudo is not allowed for agents."
  has 'rm[[:space:]]+(-[a-zA-Z-]+[[:space:]]+)*(/|~|\$HOME|\.|\.\.|\*)([[:space:]]|$)' && has 'rm[[:space:]]+-[a-zA-Z]*[rR]' &&
    decide deny "Recursive delete of root, home, or the current directory is blocked."
  has '(curl|wget)[^|]*\|[[:space:]]*(sudo[[:space:]]+)?(ba|z|da)?sh' && decide deny "Piping a download into a shell is blocked."
  # Judge a git subcommand's flags only inside ITS segment (up to the next ; & |). Scanning the whole line
  # misread `... pre-push ... && chmod +x` as a force push and `git commit && head -n 3` as `commit -n`.
  # (Segments go through variables: with pipefail, `grep -q` exiting early can SIGPIPE the producer and hide a match.)
  local pseg cseg
  pseg=$(git_seg push || true)
  cseg=$(git_seg commit || true)
  grep -Eq -- '--force([[:space:]]|$)|[[:space:]]-[a-zA-Z]*f[a-zA-Z]*([[:space:]]|$)|[[:space:]]\+[A-Za-z]' <<<"$pseg" &&
    decide deny "Force push is blocked."
  { has 'git[[:space:]][^;&|]*(--no-verify|--no-gpg-sign)' || grep -Eq -- '[[:space:]]-n([[:space:]]|$)' <<<"$cseg"; } &&
    decide deny "Skipping git hooks (--no-verify) is blocked."
  has 'core\.hooksPath|git[[:space:]]+config[[:space:]].*hook' && decide deny "Changing git hook configuration is blocked."
  has 'GOV_[A-Z_]+=|(unset|env[[:space:]]+-u)[[:space:]]+GOV_' && decide deny "Governance environment variables cannot be changed by an agent."
  has 'chmod[[:space:]]+-R[[:space:]]+7[0-7][0-7]|mkfs|dd[[:space:]].*of=/dev/|:\(\)[[:space:]]*\{' && decide deny "Destructive system command blocked."

  # Any token that names a secret store.
  local tok delims=$'"\'<>;|&()='
  # shellcheck disable=SC2086
  for tok in $(tr "$delims" ' ' <<<"$cmd"); do
    if gov_is_secret_path "$tok"; then
      decide deny "Command touches a secret file ($tok). Ask the human to provide the value another way."
      break
    fi
  done

  # --- ask: a human decides ---
  check_push
  has '(^|[;&|[:space:]])(wrangler[[:space:]]+(deploy|publish)|vercel.*--prod|netlify[[:space:]]+deploy.*--prod|npm[[:space:]]+publish|yarn[[:space:]]+(npm[[:space:]]+)?publish|pnpm[[:space:]]+publish|docker[[:space:]]+push|terraform[[:space:]]+(apply|destroy)|kubectl[[:space:]]+(apply|delete|rollout)|helm[[:space:]]+(install|upgrade|uninstall))' &&
    decide ask "Deploys and publishes need your approval."
  has 'prisma[[:space:]]+(migrate[[:space:]]+(deploy|reset)|db[[:space:]]+(push|execute))' && decide ask "Database migrations need your approval."
  has 'gh[[:space:]]+(pr[[:space:]]+merge|release[[:space:]]+(create|delete)|repo[[:space:]]+(delete|create|edit)|api.*(-X|--method)[[:space:]]+(POST|PUT|PATCH|DELETE))' &&
    decide ask "Merging, releasing, or changing a GitHub repo needs your approval."
  has 'git[[:space:]]+(reset[[:space:]]+--hard|clean[[:space:]]+-[a-zA-Z]*f|branch[[:space:]]+-D|checkout[[:space:]]+--[[:space:]]+\.|restore[[:space:]]+\.|stash[[:space:]]+(drop|clear))' &&
    decide ask "This discards work that git cannot get back."
  check_rm
  # The gate's own state: review verdicts, hooks, handoff notes, audit log. Forging or editing these defeats it,
  # and the Edit/Write guard cannot see a shell redirect. (review.sh itself is run as a script, so it is unaffected.)
  has 'governed/(reviews|hooks|handoff|audit|bin)' && decide ask "This touches the governance state (review verdicts, hooks, audit). Approve only if you asked for it."
  has '(DROP|TRUNCATE)[[:space:]]+(TABLE|DATABASE|SCHEMA)|DELETE[[:space:]]+FROM' && decide ask "Destructive SQL needs your approval."
  has '(^|[;&|[:space:]])(ssh|scp|sftp)[[:space:]]|rsync[[:space:]].*[a-zA-Z0-9]@?[a-zA-Z0-9.-]+:' && decide ask "Remote access needs your approval."
}

check_file() {
  local p
  p=$(jq -r '.tool_input.file_path // .tool_input.notebook_path // .tool_input.path // ""' <<<"$input")
  [ -z "$p" ] && return 0
  if gov_is_secret_path "$p"; then
    decide deny "Access to secret file $p is blocked."
    return 0
  fi
  case "$tool" in
    Edit | Write | MultiEdit | NotebookEdit)
      case "$p" in
        */.claude/governed/* | */.githooks/* | */.claude/settings.json | */.claude/settings.local.json | */.codex/config.toml)
          decide ask "This file defines the governance rules. Edit it only with your approval."
          ;;
      esac
      ;;
  esac
}

# Codex edits files with apply_patch; the patch text lists every path it touches.
check_patch() {
  local patch p
  patch=$(jq -r '(.tool_input.command // .tool_input.input // .tool_input.patch // "") | if type=="array" then join("\n") else tostring end' <<<"$input")
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    if gov_is_secret_path "$p"; then
      decide deny "Access to secret file $p is blocked."
      return 0
    fi
    case "$p" in
      */.claude/governed/* | */.githooks/* | */.claude/settings.json | */.claude/settings.local.json | */.codex/config.toml | */.codex/hooks.json | .githooks/*)
        decide ask "This file defines the governance rules. Edit it only with your approval."
        ;;
    esac
  done < <(grep -oE '^\*\*\* (Add|Update|Delete) File: .*|^\*\*\* Move to: .*' <<<"$patch" | sed -E 's/^\*\*\* [A-Za-z ]+: //')
}

case "$tool" in
  # Monitor runs a shell command and streams its output; it takes the same checks as Bash.
  # (Agentric left it ungoverned for months: a tool that reaches the shell but is not in the matcher.)
  Bash | Monitor)
    mcmd=$(jq -r '.tool_input.command // ""' <<<"$input")
    if [ -z "$mcmd" ] && [ "$tool" = Monitor ]; then
      decide deny "Monitor without a shell command (for example its WebSocket form) cannot be inspected. Use a Bash command instead."
    else
      check_bash "$mcmd"
    fi
    ;;
  Read | Edit | Write | MultiEdit | NotebookEdit | NotebookRead | Grep | Glob) check_file ;;
  apply_patch) check_patch ;;
esac

[ "$decision" = pass ] && exit 0

summary=$(jq -r '(.tool_input.command // .tool_input.file_path // .tool_input.notebook_path // "") | if type=="array" then join(" ") else tostring end' <<<"$input" | head -c 400 | gov_redact)
gov_log "$(jq -nc --arg ts "$(gov_ts)" --arg sid "$sid" --arg cwd "$cwd" --arg tool "$tool" --arg agent "${GOV_AGENT_NAME:-claude}" \
  --arg decision "$decision" --arg reason "$reason" --arg input "$summary" \
  '{ts:$ts,event:"guard",agent:$agent,session:$sid,cwd:$cwd,tool:$tool,decision:$decision,reason:$reason,input:$input}')"

jq -nc --arg d "$decision" --arg r "[governed-agents] $reason" \
  '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:$d,permissionDecisionReason:$r}}'
exit 0
