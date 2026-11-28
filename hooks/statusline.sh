#!/usr/bin/env bash
# Claude Code status line + usage watcher.
# The status line is the only place Claude Code exposes plan usage (rate_limits.*.used_percentage, 0-100),
# so this script (1) prints a compact usage line, (2) records usage for the hooks, and (3) the first time a
# window crosses GOV_HANDOFF_THRESHOLD (default 95) it saves the handoff note and notifies you.
# Fail-safe: always exits 0; prints nothing when there is no usage data (API-key users, first turn).
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || exit 0
input=$(cat 2>/dev/null || true)
[ -n "$input" ] || exit 0

thr="${GOV_HANDOFF_THRESHOLD:-95}"
IFS='|' read -r five five_r seven seven_r cwd < <(jq -r '[
    (.rate_limits.five_hour.used_percentage // ""), (.rate_limits.five_hour.resets_at // ""),
    (.rate_limits.seven_day.used_percentage // ""), (.rate_limits.seven_day.resets_at // ""),
    (.cwd // .workspace.current_dir // "")] | map(tostring) | join("|")' <<<"$input" 2>/dev/null)

[ -n "${five:-}${seven:-}" ] || exit 0   # no usage data: print nothing

# 1. record for the hooks (atomic)
mkdir -p "$GOV_HOME" 2>/dev/null
tmp=$(mktemp "$GOV_HOME/.usage.XXXXXX" 2>/dev/null) && {
  jq -n --argjson now "$(date +%s)" --arg f "${five:-}" --arg fr "${five_r:-}" --arg s "${seven:-}" --arg sr "${seven_r:-}" '
    {updated_epoch:$now}
    + (if $f != "" then {five:{pct:($f|tonumber), resets:(($fr|tonumber?) // 0)}} else {} end)
    + (if $s != "" then {seven:{pct:($s|tonumber), resets:(($sr|tonumber?) // 0)}} else {} end)' >"$tmp" 2>/dev/null &&
    mv "$tmp" "$GOV_HOME/usage.json" || rm -f "$tmp"
}

# 2. display
fmt() { # label pct
  [ -n "$2" ] || return 0
  local p color
  p=$(printf '%.0f' "$2" 2>/dev/null || echo "$2")
  color=''; [ "$p" -ge 80 ] 2>/dev/null && color='\033[33m'; [ "$p" -ge "$thr" ] 2>/dev/null && color='\033[31m'
  printf "${color}%s %s%%\033[0m" "$1" "$p"
}
out="$(fmt 5h "${five:-}")"
[ -n "${seven:-}" ] && out="${out:+$out · }$(fmt 7d "$seven")"
printf '%b' "$out"

# 3. first crossing of the threshold per window: save the note, notify once
now=$(date +%s)
seen="$GOV_HOME/usage-notified"
for w in five seven; do
  if [ "$w" = five ]; then pct="${five:-}"; resets="${five_r:-0}"; label="5-hour"; else pct="${seven:-}"; resets="${seven_r:-0}"; label="7-day"; fi
  [ -n "$pct" ] || continue
  p=$(printf '%.0f' "$pct" 2>/dev/null || echo 0)
  [ "$p" -ge "$thr" ] 2>/dev/null || continue
  [ "${resets:-0}" -gt "$now" ] 2>/dev/null || continue
  key="$w:$resets"
  grep -qxs "$key" "$seen" 2>/dev/null && continue
  echo "$key" >>"$seen"
  (
    [ -n "${cwd:-}" ] && printf '{"cwd":"%s"}' "$cwd" | bash "$(dirname "${BASH_SOURCE[0]}")/handoff.sh" near-limit "$p" >/dev/null 2>&1
    gov_log "$(jq -nc --arg ts "$(gov_ts)" --arg w "$label" --argjson p "$p" '{ts:$ts,event:"handoff",action:"usage-threshold",window:$w,pct:$p}')"
    if [ -z "${GOV_NO_NOTIFY:-}" ] && command -v osascript >/dev/null 2>&1; then
      osascript -e "display notification \"$label usage is at $p%. Finish the step, then run 'handoff' to continue with Codex.\" with title \"Claude is nearly at its limit\" sound name \"Glass\"" >/dev/null 2>&1
    fi
  ) >/dev/null 2>&1 &
done
exit 0
