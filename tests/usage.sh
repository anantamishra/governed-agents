#!/usr/bin/env bash
set -u
unset GOV_AGENT GOV_REVIEWERS GOV_HANDOFF_THRESHOLD
SB=$(mktemp -d "${TMPDIR:-/tmp}/gov-test.XXXXXX"); trap 'rm -rf "$SB"' EXIT
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mkdir -p $SB/gov/hooks $SB/repo
export GOV_HOME=$SB/gov GOV_NO_NOTIFY=1
cp $SRC/hooks/*.sh $GOV_HOME/hooks/; chmod +x $GOV_HOME/hooks/*.sh
SL="bash $GOV_HOME/hooks/statusline.sh"; H="bash $GOV_HOME/hooks/handoff.sh"
ok() { [ "$1" = "$2" ] && echo "ok   $3" || echo "FAIL $3 (got '$1' want '$2')"; }
cd $SB/repo; git init -q -b main; git config user.email t@t; git config user.name t; echo a>a; git add .; git commit -qm i
S() { ls $GOV_HOME/handoff/*/state.json 2>/dev/null | head -1; }
now=$(date +%s); fut=$((now+3600)); past=$((now-60))
sl_in() { jq -nc --arg cwd "$SB/repo" --argjson f "$1" --argjson fr "$2" --argjson s "$3" --argjson sr "$4" \
  '{cwd:$cwd,rate_limits:{five_hour:{used_percentage:$f,resets_at:$fr},seven_day:{used_percentage:$s,resets_at:$sr}}}'; }

echo "##### 1. under threshold: displays, records, no alarm"
out=$(sl_in 72.4 $fut 41 $fut | $SL); echo "status line: $(printf '%s' "$out" | sed 's/\x1b\[[0-9;]*m//g')"
ok "$(jq -r '.five.pct' $GOV_HOME/usage.json)" 72.4 "usage.json recorded"
sleep 0.3; ok "$(ls $GOV_HOME/usage-notified 2>/dev/null | wc -l | tr -d ' ')" 0 "no notification below 95%"
ok "$(echo '{}' | (cd $SB/repo && jq -nc --arg c $SB/repo '{cwd:$c,session_id:"s1"}' | $H usage-nudge) | wc -c | tr -d ' ')" 0 "no nudge below 95%"

echo "##### 2. five-hour crosses 96%"
out=$(sl_in 96.2 $fut 41 $fut | $SL); echo "status line: $(printf '%s' "$out" | sed 's/\x1b\[[0-9;]*m//g')"
sleep 1.2
ok "$(cat $GOV_HOME/usage-notified)" "five:$fut" "crossing recorded once"
ok "$(jq -r '.status' $(S))" near_limit "handoff note saved with status=near_limit"
echo "     reason: $(jq -r '.reason' $(S))"
sl_in 97 $fut 41 $fut | $SL >/dev/null; sleep 0.5
ok "$(wc -l < $GOV_HOME/usage-notified | tr -d ' ')" 1 "no repeat notification on later turns"

echo "##### 3. UserPromptSubmit nudges Claude exactly once per session"
n1=$(jq -nc --arg c $SB/repo '{cwd:$c,session_id:"sess-A",prompt:"continue"}' | $H usage-nudge)
echo "$n1" | jq -r '.hookSpecificOutput.additionalContext' | cut -c1-200
echo "$n1" | jq -e '.hookSpecificOutput.hookEventName=="UserPromptSubmit"' >/dev/null && echo "ok   valid UserPromptSubmit JSON" || echo "FAIL json"
n2=$(jq -nc --arg c $SB/repo '{cwd:$c,session_id:"sess-A"}' | $H usage-nudge); ok "${n2:-empty}" empty "second prompt, same session: silent"
n3=$(jq -nc --arg c $SB/repo '{cwd:$c,session_id:"sess-B"}' | $H usage-nudge); [ -n "$n3" ] && echo "ok   a different session is nudged" || echo "FAIL other session not nudged"

echo "##### 4. Claude's Stop hook keeps status=near_limit while over threshold"
jq -nc --arg c $SB/repo '{cwd:$c,last_assistant_message:"done"}' | $H snapshot
ok "$(jq -r '.status' $(S))" near_limit "snapshot keeps near_limit"
echo "     handoff allowed without --force?"
mkdir -p $SB/shim; printf '#!/bin/sh\necho launched > "$SHIM_OUT"\n' > $SB/shim/codex; chmod +x $SB/shim/codex
(cd $SB/repo && PATH=$SB/shim:$PATH SHIM_OUT=$SB/launch $SRC/scripts/handoff.sh --print >/dev/null 2>&1; echo "     print exit=$?")

echo "##### 5. window already reset -> ignored"
sl_in 99 $past 41 $fut | $SL >/dev/null
n4=$(jq -nc --arg c $SB/repo '{cwd:$c,session_id:"sess-C"}' | $H usage-nudge); ok "${n4:-empty}" empty "expired window: no nudge"

echo "##### 6. seven-day window"
rm -f $GOV_HOME/usage-nudged; sl_in 10 $fut 96 $fut | $SL >/dev/null; sleep 0.8
ok "$(grep -c seven: $GOV_HOME/usage-notified)" 1 "seven-day crossing recorded"
jq -nc --arg c $SB/repo '{cwd:$c,session_id:"sess-D"}' | $H usage-nudge | jq -r '.hookSpecificOutput.additionalContext' | cut -c1-110

echo "##### 7. stale usage data (>6h) is ignored"
jq '.updated_epoch = (now - 30000 | floor)' $GOV_HOME/usage.json > $GOV_HOME/u.tmp && mv $GOV_HOME/u.tmp $GOV_HOME/usage.json
rm -f $GOV_HOME/usage-nudged
n5=$(jq -nc --arg c $SB/repo '{cwd:$c,session_id:"sess-E"}' | $H usage-nudge); ok "${n5:-empty}" empty "stale data: no nudge"

echo "##### 8. no usage data (API-key user / first turn): silent, exit 0"
out=$(echo '{"cwd":"/tmp"}' | $SL); ok "${out:-empty}" empty "prints nothing"; echo "exit=$?"
echo 'garbage' | $SL; ok $? 0 "garbage input -> exit 0"

echo "##### 9. threshold is configurable"
rm -f $GOV_HOME/usage-notified $GOV_HOME/usage-nudged
out=$(sl_in 82 $fut 10 $fut | GOV_HANDOFF_THRESHOLD=80 $SL); sleep 0.8
ok "$(cat $GOV_HOME/usage-notified 2>/dev/null)" "five:$fut" "threshold 80 triggers at 82%"
