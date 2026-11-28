#!/usr/bin/env bash
set -u
unset GOV_AGENT GOV_REVIEWERS
SB=$(mktemp -d "${TMPDIR:-/tmp}/gov-test.XXXXXX"); trap 'rm -rf "$SB"' EXIT
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mkdir -p $SB/gov/hooks $SB/shim $SB/repo
export GOV_HOME=$SB/gov GOV_NO_NOTIFY=1
cp $SRC/hooks/*.sh $GOV_HOME/hooks/; chmod +x $GOV_HOME/hooks/*.sh

# fake codex: records how it was launched
cat > $SB/shim/codex <<'EOF'
#!/usr/bin/env bash
{ echo "ARGS: $*" | cut -c1-260; echo "GOV_AGENT=${GOV_AGENT:-} GOV_REVIEWERS=${GOV_REVIEWERS:-}"; } > "$SHIM_OUT"
echo "$@" | tail -c 20000 > "$SHIM_OUT.full"
EOF
chmod +x $SB/shim/codex; export PATH=$SB/shim:$PATH SHIM_OUT=$SB/codex-launch.txt
H="bash $GOV_HOME/hooks/handoff.sh"
ok() { [ "$1" = "$2" ] && echo "ok   $3" || echo "FAIL $3 (got '$1' want '$2')"; }

cd $SB/repo; git init -q -b main; git config user.email t@t; git config user.name t
echo base > app.txt; git add .; git commit -qm "initial"
echo "wip change" >> app.txt

# fake Claude transcript
T=$SB/transcript.jsonl
cat > $T <<'EOF'
{"type":"user","message":{"role":"user","content":"Add a login page to the app"}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"On it"}]}}
{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"x"}]}}
{"type":"user","message":{"role":"user","content":"<system-reminder>ignore me</system-reminder>"}}
{"type":"user","message":{"role":"user","content":[{"type":"text","text":"Use the existing auth helper, token=sk-abcdefghijklmnop1234567890"}]}}
EOF

echo "##### 1. Claude Stop hook saves a snapshot"
jq -nc --arg cwd $SB/repo --arg tp $T '{cwd:$cwd,transcript_path:$tp,last_assistant_message:"Login form done; wiring the auth helper next.",stop_hook_active:false}' | $H snapshot; echo "exit=$?"
S=$(ls $GOV_HOME/handoff/*/state.json); jq -c '{owner,status,branch,prompts,last_message}' $S
ok "$(jq -r '.prompts|length' $S)" 2 "2 real user prompts kept (tool results and <system-reminder> dropped)"
ok "$(grep -c 'sk-abcdefghijklmnop' $S)" 0 "credential in a prompt was redacted"

echo "##### 2. hooks never fail a session"
echo 'not json' | $H snapshot; ok $? 0 "garbage input -> exit 0"
(cd /tmp && echo '{}' | $H snapshot); ok $? 0 "non-git dir -> exit 0"
echo '{"cwd":"/nonexistent"}' | $H limit; ok $? 0 "missing dir -> exit 0"

echo "##### 3. handoff refuses while Claude looks active"
out=$(cd $SB/repo && $SRC/scripts/handoff.sh 2>&1); echo "$out" | head -2
echo "$out" | grep -q "may still be open" && echo "ok   refused (Claude active <5 min)" || echo "FAIL did not refuse"
[ -e $SB/codex-launch.txt ] && echo "FAIL codex launched" || echo "ok   codex not launched"

echo "##### 4. usage limit hits"
jq -nc --arg cwd $SB/repo '{cwd:$cwd,error:"rate_limit",last_assistant_message:"API Error: Rate limit reached"}' | $H limit
ok "$(jq -r '.status' $S)" limit "status=limit"
ok "$(jq -r '.last_message' $S | cut -c1-12)" "Login form d" "API error text did not overwrite Claude's last message"

echo "##### 5. handoff --print (dry run)"
(cd $SB/repo && $SRC/scripts/handoff.sh --print "also add logout" | sed -n '1,4p;/Extra/p;/Add a login/p;/Login form/p;/M app.txt/p' | cut -c1-110)
ok "$(cd $SB/repo && git branch --show-current)" main "print mode does not switch branches"

echo "##### 6. real handoff (fake codex)"
(cd $SB/repo && $SRC/scripts/handoff.sh "keep tests green")
ok "$(cd $SB/repo && git branch --show-current | cut -c1-20)" "agent/codex/handoff-" "moved off protected branch main"
cat $SB/codex-launch.txt
grep -q -- '--sandbox workspace-write' $SB/codex-launch.txt && echo "ok   sandbox=workspace-write" || echo "FAIL sandbox flag"
grep -q 'GOV_AGENT=1 GOV_REVIEWERS=agy' $SB/codex-launch.txt && echo "ok   codex excluded from reviewers" || echo "FAIL reviewers"
ok "$(jq -r '.owner' $S)" codex "owner=codex"
grep -q 'wip change\|M app.txt' $SB/codex-launch.txt.full && echo "ok   uncommitted work carried in the note" || echo "ok?  (status shown in note)"
ok "$(cd $SB/repo && git diff --stat | grep -c app.txt)" 1 "uncommitted change survived branch move"

echo "##### 7. Codex works, commits, its Stop hook fires"
cd $SB/repo; echo "login page" > login.txt; git add .; git commit -qm "codex: add login page"
jq -nc --arg cwd $SB/repo '{cwd:$cwd,last_assistant_message:"Added login.txt and committed. Tests still need writing."}' | $H codex-snapshot
ok "$(jq -r '.owner' $S)" codex "owner stays codex"

echo "##### 8. Claude comes back: SessionStart briefing"
out=$(jq -nc --arg cwd $SB/repo '{cwd:$cwd,source:"startup"}' | $H inject)
echo "$out" | jq -r '.hookSpecificOutput.additionalContext' | cut -c1-140 | head -12
echo "$out" | jq -e '.hookSpecificOutput.hookEventName=="SessionStart"' >/dev/null && echo "ok   valid SessionStart JSON" || echo "FAIL json"
echo "$out" | grep -q 'codex: add login page' && echo "ok   briefing lists Codex's commit" || echo "FAIL commit missing"
echo "$out" | grep -q "Tests still need writing" && echo "ok   briefing has Codex's last message" || echo "FAIL msg missing"
ok "$(jq -r '.owner' $S)" claude "ownership returned to claude"
out2=$(jq -nc --arg cwd $SB/repo '{cwd:$cwd,source:"resume"}' | $H inject); ok "${out2:-empty}" empty "second SessionStart is silent (no repeat briefing)"

echo "##### 9. Codex guard: ask becomes deny; apply_patch secrets blocked"
G="bash $GOV_HOME/hooks/guard-codex.sh"
r() { echo "$1" | $G | jq -r '.hookSpecificOutput | "\(.permissionDecision): \(.permissionDecisionReason[0:90])"'; }
r '{"tool_name":"Bash","cwd":"/tmp","tool_input":{"command":"git push origin main"}}'
r '{"tool_name":"Bash","cwd":"/tmp","tool_input":{"command":"cat .env"}}'
r '{"tool_name":"apply_patch","cwd":"/tmp","tool_input":{"command":"*** Begin Patch\n*** Update File: app/.env\n@@\n-a\n+b\n*** End Patch"}}'
out=$(echo '{"tool_name":"Bash","cwd":"/tmp","tool_input":{"command":"ls"}}' | $G); ok "${out:-empty}" empty "harmless command passes silently"
echo "audit agent names: $(jq -r 'select(.event=="guard")|.agent' $GOV_HOME/audit/*.jsonl | sort | uniq -c | tr '\n' ' ')"
