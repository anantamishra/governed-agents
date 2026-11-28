#!/usr/bin/env bash
# Handoff state keeper: lets work move between Claude Code and Codex without losing the thread.
#
#   handoff.sh snapshot        Claude Stop hook        save state after every turn (owner=claude)
#   handoff.sh limit           Claude StopFailure hook mark the limit, notify the human
#   handoff.sh inject          Claude SessionStart     tell Claude what Codex did while it was away
#   handoff.sh codex-snapshot  Codex Stop hook         save state after every Codex turn (owner=codex)
#   handoff.sh refresh         scripts/handoff.sh      re-read git facts, change nothing else
#   handoff.sh render          scripts/handoff.sh      print the handoff note for the current repo
#
# Safety: this runs inside live sessions. It never blocks, never prompts, never fails the caller:
# every path exits 0, writes are atomic (tmp + mv), and non-git directories are ignored.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

mode="${1:-snapshot}"
command -v jq >/dev/null 2>&1 || exit 0

input=""
[ -t 0 ] || input=$(cat 2>/dev/null || true)
[ -n "$input" ] || input='{}'

cwd=$(jq -r '.cwd // empty' <<<"$input" 2>/dev/null || true)
cwd="${cwd:-$PWD}"
root=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null) || exit 0

key=$(printf '%s' "$root" | shasum | cut -c1-12)
dir="$GOV_HOME/handoff/$key"
state="$dir/state.json"
mkdir -p "$dir" 2>/dev/null || exit 0

# ---- helpers -------------------------------------------------------------------------------

prev_state() { if [ -r "$state" ]; then cat "$state"; else echo '{}'; fi; }

# Most recent user prompts from the Claude transcript, as a JSON array of strings.
recent_prompts() {
  local tp
  tp=$(jq -r '.transcript_path // empty' <<<"$input" 2>/dev/null || true)
  tp="${tp/#\~/$HOME}"
  [ -n "$tp" ] && [ -r "$tp" ] || { echo '[]'; return 0; }
  jq -c 'select(.type=="user") | .message.content
         | (if type=="string" then . else (map(select(.type=="text").text) | join(" ")) end)
         | select(length > 0 and (startswith("<") | not)) | .[0:700]' "$tp" 2>/dev/null |
    tail -n 4 | jq -sc '.' 2>/dev/null || echo '[]'
}

# save <owner> <status> <reason> [claude|codex]  -> merges git facts + conversation facts into state.json
save() {
  local owner=$1 status=$2 reason=$3
  local branch head status_short diffstat commits prompts last_msg now prev tmp
  branch=$(git -C "$root" symbolic-ref --short HEAD 2>/dev/null || echo detached)
  head=$(git -C "$root" rev-parse HEAD 2>/dev/null || true)
  status_short=$(git -C "$root" status --short 2>/dev/null | head -40 | gov_redact)
  diffstat=$(git -C "$root" diff HEAD --stat 2>/dev/null | tail -25)
  commits=$(git -C "$root" log --oneline -6 2>/dev/null)
  now=$(gov_ts)
  prev=$(prev_state)

  prompts='[]'
  last_msg=""
  if [ "$mode" = snapshot ] || [ "$mode" = limit ]; then
    prompts=$(recent_prompts | gov_redact)
    last_msg=$(jq -r '.last_assistant_message // empty' <<<"$input" 2>/dev/null | head -c 2500 | gov_redact)
  elif [ "$mode" = codex-snapshot ]; then
    last_msg=$(jq -r '.last_assistant_message // empty' <<<"$input" 2>/dev/null | head -c 2500 | gov_redact)
  fi

  # A limit error's "last message" is the API error string, not Claude's work: keep the earlier one.
  [ "$mode" = limit ] && last_msg=""

  tmp=$(mktemp "$dir/.state.XXXXXX") || return 0
  jq -n --argjson prev "$prev" \
    --arg root "$root" --arg repo "$(basename "$root")" --arg branch "$branch" --arg head "$head" \
    --arg owner "$owner" --arg status "$status" --arg reason "$reason" --arg now "$now" --argjson epoch "$(date +%s)" \
    --arg st "$status_short" --arg ds "$diffstat" --arg cm "$commits" \
    --argjson prompts "$prompts" --arg last "$last_msg" --arg mode "$mode" '
    $prev + {root:$root, repo:$repo, branch:$branch, head:$head, owner:$owner, status:$status, reason:$reason,
             updated:$now, updated_epoch:$epoch, git_status:$st, diff_stat:$ds, commits:$cm}
    + (if ($prompts | length) > 0 then {prompts:$prompts} else {} end)
    + (if ($last | length) > 0 then {last_message:$last, last_message_by:$owner} else {} end)
    + (if $mode != "refresh" then {last_agent_epoch:$epoch} else {} end)
    + (if $owner == "claude" then {claude_head:$head, handoff_head:null} else {} end)' >"$tmp" 2>/dev/null &&
    mv "$tmp" "$state" 2>/dev/null || rm -f "$tmp"
}

render() {
  [ -r "$state" ] || { echo "(no saved state; only the git facts below are known)"; }
  jq -r '
    "# Handoff: \(.repo // "repo")  (branch \(.branch // "?"))",
    "Previous agent: \(.last_message_by // .owner // "unknown")   Reason: \(.reason // "n/a")   Saved: \(.updated // "n/a")",
    "HEAD: \(.head // "?")",
    "",
    "## What the user asked (oldest first)",
    ((.prompts // []) | if length == 0 then "(not recorded)" else map("- " + (gsub("\n"; " "))) | join("\n") end),
    "",
    "## Previous agent'"'"'s last message",
    (.last_message // "(none recorded)"),
    "",
    "## Uncommitted changes",
    (if (.git_status // "") == "" then "(clean)" else .git_status end),
    "",
    "## Diff stat vs HEAD",
    (if (.diff_stat // "") == "" then "(none)" else .diff_stat end),
    "",
    "## Recent commits",
    (.commits // "(none)")' "$state" 2>/dev/null
}

# Prints "window|pct|resets" for the worst window at or above the threshold, nothing otherwise.
# Ignores windows that already reset and data older than 6 hours (the status line stopped updating).
usage_over() {
  local f="$GOV_HOME/usage.json"
  [ -r "$f" ] || return 1
  jq -r --argjson thr "${GOV_HANDOFF_THRESHOLD:-95}" --argjson now "$(date +%s)" '
    select(($now - (.updated_epoch // 0)) < 21600)
    | [(.five // empty | {w:"5-hour",pct,resets}), (.seven // empty | {w:"7-day",pct,resets})]
    | map(select(.pct != null and .pct >= $thr and (.resets // 0) > $now)) | sort_by(-.pct) | .[0]
    | select(. != null) | "\(.w)|\(.pct)|\(.resets)"' "$f" 2>/dev/null
}

notify() { # title message
  [ -z "${GOV_NO_NOTIFY:-}" ] || return 0
  command -v osascript >/dev/null 2>&1 || return 0
  osascript -e "display notification \"${2//\"/}\" with title \"${1//\"/}\" sound name \"Glass\"" >/dev/null 2>&1 || true
}

# ---- modes ---------------------------------------------------------------------------------

case "$mode" in
  snapshot)
    # Cheap and frequent. A stop-hook loop guard: do nothing if we are inside a stop-hook continuation.
    [ "$(jq -r '.stop_hook_active // false' <<<"$input" 2>/dev/null)" = true ] && exit 0
    # Stay "near_limit" while usage is over the threshold, so `handoff` is allowed without --force.
    if [ -n "$(usage_over)" ]; then save claude near_limit "usage over threshold"; else save claude active "turn complete"; fi
    ;;

  near-limit)
    # Called by the status line the first time a usage window crosses the threshold.
    save claude near_limit "usage ${2:-?}%"
    ;;

  usage-nudge)
    # UserPromptSubmit: once per session per window, ask Claude to propose the handoff to the user.
    over=$(usage_over)
    [ -n "$over" ] || exit 0
    IFS='|' read -r w pct resets <<<"$over"
    sid=$(jq -r '.session_id // "x"' <<<"$input" 2>/dev/null)
    nkey="$sid:$w:$resets"
    grep -qxs "$nkey" "$GOV_HOME/usage-nudged" 2>/dev/null && exit 0
    echo "$nkey" >>"$GOV_HOME/usage-nudged"
    back=$(date -r "$resets" +%H:%M 2>/dev/null || echo "later")
    msg="Usage notice (from governed-agents): the user's Claude plan usage is at ${pct}% of the ${w} limit (resets about ${back}). "
    msg+="At the start of your reply, tell the user this in one sentence and propose that you finish the current step and then hand off to Codex: "
    msg+="the handoff note is already saved, and they continue by running \`handoff\` in this folder in a terminal. Ask whether to hand off now or keep going here. "
    msg+="Do not run handoff yourself and do not start unrelated new work; if they keep going, do not raise this again this session."
    jq -nc --arg c "$msg" '{hookSpecificOutput:{hookEventName:"UserPromptSubmit",additionalContext:$c}}'
    gov_log "$(jq -nc --arg ts "$(gov_ts)" --arg w "$w" --arg p "$pct" '{ts:$ts,event:"handoff",action:"usage-nudge",window:$w,pct:$p}')"
    ;;

  limit)
    err=$(jq -r '.error // "limit"' <<<"$input" 2>/dev/null)
    save claude limit "$err"
    repo=$(basename "$root")
    notify "Claude stopped: $err" "$repo is saved. Run 'handoff' in that folder to continue with Codex."
    gov_log "$(jq -nc --arg ts "$(gov_ts)" --arg repo "$repo" --arg root "$root" --arg err "$err" \
      '{ts:$ts,event:"handoff",action:"claude-limit",repo:$repo,root:$root,reason:$err}')"
    ;;

  codex-snapshot)
    save codex active "codex turn complete"
    ;;

  refresh)
    owner=$(jq -r '.owner // "claude"' <<<"$(prev_state)")
    status=$(jq -r '.status // "active"' <<<"$(prev_state)")
    reason=$(jq -r '.reason // ""' <<<"$(prev_state)")
    save "$owner" "$status" "$reason"
    ;;

  render)
    render
    ;;

  inject)
    # Only speak up if Codex worked in this repo while Claude was away.
    [ -r "$state" ] || exit 0
    owner=$(jq -r '.owner // ""' "$state" 2>/dev/null)
    if [ "$owner" = codex ]; then
      since=$(jq -r '.handoff_head // .claude_head // empty' "$state" 2>/dev/null)
      new_commits=""
      changed=""
      if [ -n "$since" ] && git -C "$root" cat-file -e "$since^{commit}" 2>/dev/null; then
        new_commits=$(git -C "$root" log --oneline "$since"..HEAD 2>/dev/null | head -15)
        changed=$(git -C "$root" diff "$since" --stat 2>/dev/null | tail -20)
      fi
      ctx=$(jq -r --arg nc "$new_commits" --arg ch "$changed" '
        "Handoff note (from governed-agents): Codex worked in this repo while Claude Code was unavailable (usage limit). " +
        "Do not assume your last view of the code is current; read the state below, then run git status and git diff before editing.\n" +
        "Branch: \(.branch)   HEAD: \(.head)\n" +
        (if $nc != "" then "Commits since the handoff:\n" + $nc + "\n" else "" end) +
        (if $ch != "" then "Changes since the handoff:\n" + $ch + "\n" else "" end) +
        "Uncommitted now:\n" + (if (.git_status // "") == "" then "(clean)" else .git_status end) + "\n" +
        (if ((.last_message_by // "") == "codex" and (.last_message // "") != "") then "Codex'"'"'s last message:\n" + .last_message + "\n" else "" end) +
        "Codex was told not to push to protected branches or deploy; verify with git log. Its work still needs the normal review gate (scripts/review.sh)."' "$state" 2>/dev/null)
      if [ -n "$ctx" ]; then
        jq -nc --arg c "$ctx" '{hookSpecificOutput:{hookEventName:"SessionStart",additionalContext:$c}}'
      fi
      mode=snapshot
      save claude active "claude resumed"
      gov_log "$(jq -nc --arg ts "$(gov_ts)" --arg root "$root" '{ts:$ts,event:"handoff",action:"claude-resumed-after-codex",root:$root}')"
    fi
    ;;
esac

exit 0
