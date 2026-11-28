#!/usr/bin/env bash
# Parallel-agent slots: a tiny cross-process semaphore so no more than GOV_MAX_PARALLEL agents run at once
# (default 5). Shared by Claude subagents (via hooks), Codex runs and review runs (via scripts).
#
#   slots.sh acquire <kind> <id> [wait_seconds] [pid]   take a slot; exit 0 = got it, 1 = all slots busy
#   slots.sh release <id>                               give it back
#   slots.sh reserve <id>                               short-lived hold made BEFORE an agent starts (TTL 120s)
#   slots.sh consume <agent_id> [kind]                  an agent started: swap the oldest reservation for a real slot
#   slots.sh count | list | reset
#
# A slot disappears on its own when: its pid (if given) is dead, or its TTL passed (reservations 120s,
# everything else 3h). So a crash can delay work, never block it forever. `slots.sh reset` clears everything.
# Fail-safe: any internal error exits 0 from acquire/reserve (never blocks work because the counter broke).
set -uo pipefail

GOV_HOME="${GOV_HOME:-$HOME/.claude/governed}"
dir="$GOV_HOME/slots"
cap="${GOV_MAX_PARALLEL:-5}"
case "$cap" in '' | *[!0-9]*) cap=5 ;; esac
RESERVE_TTL=120
SLOT_TTL=10800
mkdir -p "$dir" 2>/dev/null || exit 0

safe() { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_' | cut -c1-80; }

lock() {
  local i=0
  while ! mkdir "$dir/.lock" 2>/dev/null; do
    i=$((i + 1))
    if [ "$i" -gt 100 ]; then rm -rf "$dir/.lock"; fi   # a holder that died: break the lock after ~5s
    sleep 0.05
  done
}
unlock() { rmdir "$dir/.lock" 2>/dev/null || true; }

# Drop expired slots and slots whose process is gone. Caller holds the lock.
prune() {
  local now f ts kind pid ttl age
  now=$(date +%s)
  for f in "$dir"/*; do
    [ -f "$f" ] || continue
    IFS='|' read -r ts kind pid ttl <"$f" || { rm -f "$f"; continue; }
    age=$((now - ${ts:-0}))
    if [ "$age" -gt "${ttl:-$SLOT_TTL}" ]; then rm -f "$f"; continue; fi
    if [ "${pid:-0}" -gt 1 ] 2>/dev/null && ! kill -0 "$pid" 2>/dev/null; then rm -f "$f"; fi
  done
}

count_now() { local n=0 f; for f in "$dir"/*; do [ -f "$f" ] && n=$((n + 1)); done; echo "$n"; }

put() { # id kind pid ttl
  printf '%s|%s|%s|%s\n' "$(date +%s)" "$2" "${3:-0}" "$4" >"$dir/$(safe "$1")"
}

# An agent that already stopped must not take a slot. A fast subagent can finish BEFORE the orchestrator
# registers it (the stop hook fires first), so the stop hook leaves a marker and acquire/consume honour it.
STOPPED_TTL=3600
already_stopped() { # id
  local m="$dir/.stopped/$(safe "$1")"
  [ -f "$m" ] && [ $(( $(date +%s) - $(cat "$m" 2>/dev/null || echo 0) )) -lt "$STOPPED_TTL" ]
}
prune_stopped() {
  local m now; now=$(date +%s)
  for m in "$dir"/.stopped/*; do
    [ -f "$m" ] || continue
    [ $(( now - $(cat "$m" 2>/dev/null || echo 0) )) -ge "$STOPPED_TTL" ] && rm -f "$m"
  done
}

cmd="${1:-count}"
shift || true
case "$cmd" in
  stopped)
    id="${1:?agent id required}"
    lock
    mkdir -p "$dir/.stopped"; prune_stopped
    date +%s >"$dir/.stopped/$(safe "$id")"
    rm -f "$dir/$(safe "$id")"
    unlock
    ;;
  acquire)
    kind="${1:-agent}"; id="${2:?id required}"; wait_s="${3:-0}"; pid="${4:-0}"
    already_stopped "$id" && exit 0   # finished before it was registered: nothing to hold
    deadline=$(( $(date +%s) + wait_s ))
    while :; do
      lock
      prune
      if [ "$(count_now)" -lt "$cap" ]; then put "$id" "$kind" "$pid" "$SLOT_TTL"; unlock; exit 0; fi
      unlock
      [ "$(date +%s)" -ge "$deadline" ] && break
      sleep 2
    done
    echo "slots: all $cap parallel-agent slots are busy (GOV_MAX_PARALLEL=$cap). Waiting agents: $(bash "$0" list | tr '\n' ' ')" >&2
    exit 1
    ;;
  reserve)
    id="${1:?id required}"
    lock; prune
    if [ "$(count_now)" -lt "$cap" ]; then put "$id" reservation 0 "$RESERVE_TTL"; unlock; exit 0; fi
    unlock
    echo "slots: all $cap parallel-agent slots are busy (GOV_MAX_PARALLEL=$cap)." >&2
    exit 1
    ;;
  consume)
    id="${1:?agent id required}"; kind="${2:-subagent}"
    lock; prune
    if already_stopped "$id"; then   # finished before registration: just drop one reservation
      oldest=$(for f in "$dir"/*; do [ -f "$f" ] && grep -q '|reservation|' "$f" && printf '%s %s\n' "$(cut -d'|' -f1 "$f")" "$f"; done | sort -n | head -1 | cut -d' ' -f2-)
      [ -n "${oldest:-}" ] && rm -f "$oldest"
      unlock; exit 0
    fi
    # the oldest reservation made for this start is replaced by the real entry
    oldest=$(for f in "$dir"/*; do [ -f "$f" ] && grep -q '|reservation|' "$f" && printf '%s %s\n' "$(cut -d'|' -f1 "$f")" "$f"; done | sort -n | head -1 | cut -d' ' -f2-)
    [ -n "${oldest:-}" ] && rm -f "$oldest"
    put "$id" "$kind" 0 "$SLOT_TTL"
    unlock
    ;;
  release)
    id="${1:?id required}"
    lock; rm -f "$dir/$(safe "$id")"; unlock
    ;;
  count) lock; prune; count_now; unlock ;;
  list)
    lock; prune
    for f in "$dir"/*; do [ -f "$f" ] && printf '%s(%s)\n' "$(basename "$f")" "$(cut -d'|' -f2 "$f")"; done
    unlock
    ;;
  reset) lock; rm -f "$dir"/* 2>/dev/null; unlock; echo "slots cleared" ;;
  *) echo "usage: slots.sh acquire|reserve|consume|release|count|list|reset" >&2; exit 2 ;;
esac
exit 0
