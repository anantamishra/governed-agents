#!/usr/bin/env bash
set -u
unset GOV_MAX_PARALLEL GOV_AGENT GOV_REVIEWERS
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SB=$(mktemp -d "${TMPDIR:-/tmp}/gov-test.XXXXXX"); trap 'rm -rf "$SB"' EXIT
mkdir -p $SB; export GOV_HOME=$SB/gov
S="bash $SRC/hooks/slots.sh"
ok() { [ "$1" = "$2" ] && echo "ok   $3" || echo "FAIL $3 (got '$1' want '$2')"; }
for f in $SRC/hooks/slots.sh $SRC/hooks/subagent-slots.sh; do bash -n $f || echo "SYNTAX ERR $f"; done

echo "##### 1. cap of 5 holds under 12 truly concurrent starts"
for i in $(seq 1 12); do ( $S acquire subagent "agent$i" 0 >/dev/null 2>&1; echo $? > $SB/rc.$i ) & done; wait
got=$(cat $SB/rc.* | grep -c '^0$'); denied=$(cat $SB/rc.* | grep -c '^1$')
ok "$got" 5 "exactly 5 acquired"; ok "$denied" 7 "the other 7 were refused"
ok "$($S count)" 5 "count is 5"

echo "##### 2. releasing frees exactly one slot"
first=$($S list | head -1 | sed 's/(.*//'); $S release "$first"
ok "$($S count)" 4 "count drops to 4"
$S acquire subagent late 0 >/dev/null 2>&1; ok $? 0 "a new agent can start"
$S acquire subagent toomany 0 >/dev/null 2>&1; ok $? 1 "but a sixth is refused"

echo "##### 3. a dead process frees its own slot"
$S reset >/dev/null
sleep 1 & pid=$!
$S acquire codex "run-$pid" 0 $pid >/dev/null 2>&1
ok "$($S count)" 1 "slot held while the process lives"
wait $pid; ok "$($S count)" 0 "slot gone after the process exits"

echo "##### 4. expired entries are pruned (a crash cannot block forever)"
$S reset >/dev/null; mkdir -p $GOV_HOME/slots
printf '%s|subagent|0|10800\n' "$(( $(date +%s) - 20000 ))" > $GOV_HOME/slots/ancient
printf '%s|reservation|0|120\n' "$(( $(date +%s) - 500 ))" > $GOV_HOME/slots/stale-reservation
ok "$($S count)" 0 "3h-old slot and 500s-old reservation both pruned"

echo "##### 5. reservations become real slots without double counting"
$S reset >/dev/null
for i in 1 2 3; do $S reserve "res$i" >/dev/null 2>&1; done
ok "$($S count)" 3 "3 reservations hold 3 slots"
$S consume agentX subagent
ok "$($S count)" 3 "consume swaps one reservation for the agent (still 3)"
ok "$($S list | grep -c 'agentX(subagent)')" 1 "agentX is registered"

echo "##### 6. waiting works: starts as soon as a slot frees"
$S reset >/dev/null; for i in 1 2 3 4 5; do $S acquire subagent "w$i" 0 >/dev/null 2>&1; done
( sleep 2; $S release w3 ) &
start=$(date +%s); $S acquire review waiter 10 >/dev/null 2>&1; rc=$?; took=$(( $(date +%s) - start ))
ok $rc 0 "waiter acquired after a release"; [ "$took" -ge 1 ] && [ "$took" -le 6 ] && echo "ok   waited ${took}s, not the full 10" || echo "FAIL wait time $took"
wait

echo "##### 7. the SubagentStop hook releases by agent_id"
$S reset >/dev/null; $S acquire subagent a750abc 0 >/dev/null 2>&1
ok "$($S count)" 1 "registered"
echo '{"hook_event_name":"SubagentStop","agent_id":"a750abc","agent_type":"Explore"}' | bash $SRC/hooks/subagent-slots.sh; ok $? 0 "hook exits 0"
ok "$($S count)" 0 "released"
echo 'garbage' | bash $SRC/hooks/subagent-slots.sh; ok $? 0 "garbage input -> exit 0"

echo "##### 8. GOV_MAX_PARALLEL is honoured"
$S reset >/dev/null
for i in 1 2 3; do GOV_MAX_PARALLEL=2 $S acquire subagent "m$i" 0 >/dev/null 2>&1; echo $? ; done | tr '\n' ' ' | { read r; ok "${r% }" "0 0 1" "cap 2: third refused"; }
GOV_MAX_PARALLEL=abc $S acquire subagent bad 0 >/dev/null 2>&1; ok $? 0 "a junk cap falls back to 5, never blocks"

echo "##### 9. the lock is not left behind"
[ ! -d $GOV_HOME/slots/.lock ] && echo "ok   no stale lock" || echo "FAIL lock left behind"

echo "##### 10. review.sh takes and frees a slot per reviewer (stub reviewers)"
$S reset >/dev/null
mkdir -p $SB/shim $GOV_HOME/hooks; cp $SRC/hooks/slots.sh $GOV_HOME/hooks/; cat > $SB/shim/codex <<'EOF'
#!/usr/bin/env bash
out=""; while [ $# -gt 0 ]; do case "$1" in -o) out=$2; shift;; esac; shift; done
cat >/dev/null; bash "$SRC_SLOTS" list > "$SLOT_LOG"; printf 'VERDICT: APPROVE\n' > "$out"
EOF
chmod +x $SB/shim/codex; export PATH=$SB/shim:$PATH SRC_SLOTS=$SRC/hooks/slots.sh SLOT_LOG=$SB/during.txt
git init -q -b main $SB/r; cd $SB/r; git config user.email t@t; git config user.name t; mkdir scripts; cp $SRC/scripts/review.sh scripts/
echo a > a; git add .; git commit -qm one; git checkout -q -b f; echo b >> a; git commit -qam two
GOV_AGENT=1 scripts/review.sh --with codex main >/dev/null 2>&1
ok "$(grep -c 'review-codex' $SB/during.txt)" 1 "slot was held while the reviewer ran"
ok "$($S count)" 0 "and released afterwards"
echo "##### 11. review.sh refuses to run when every slot is taken"
for i in 1 2 3 4 5; do $S acquire subagent "full$i" 0 >/dev/null 2>&1; done
sed -i.bak 's/acquire review "\$slot" 600/acquire review "$slot" 2/' scripts/review.sh
GOV_AGENT=1 scripts/review.sh --with codex main >/dev/null 2>&1; ok $? 1 "review fails cleanly when no slot frees up"

echo "##### 12. a fast agent that stops BEFORE it is registered does not leak a slot"
export GOV_HOME=$SB/gov2; rm -rf $GOV_HOME; S="bash $SRC/hooks/slots.sh"
echo '{"hook_event_name":"SubagentStop","agent_id":"fastone"}' | bash $SRC/hooks/subagent-slots.sh   # stop fires first
$S acquire subagent fastone 0 >/dev/null 2>&1; ok $? 0 "late registration returns success"
ok "$($S count)" 0 "but holds no slot"
$S acquire subagent slowone 0 >/dev/null 2>&1; ok "$($S count)" 1 "a different agent still registers normally"
echo '{"hook_event_name":"SubagentStop","agent_id":"slowone"}' | bash $SRC/hooks/subagent-slots.sh
ok "$($S count)" 0 "and its stop releases it (normal order)"
$S reserve r1 >/dev/null 2>&1; echo '{"agent_id":"fast2"}' | bash $SRC/hooks/subagent-slots.sh
$S consume fast2 subagent; ok "$($S count)" 0 "consume of an already-stopped agent also drops its reservation"
printf '%s\n' "$(( $(date +%s) - 4000 ))" > $GOV_HOME/slots/.stopped/oldone
$S acquire subagent oldone 0 >/dev/null 2>&1; ok "$($S count)" 1 "an expired marker no longer blocks registration"
