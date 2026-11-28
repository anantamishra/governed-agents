#!/usr/bin/env bash
# duel.sh with stub Claude/Codex/agy CLIs: parallel run, blind judging, pick lands the winner, drop cleans up.
set -u
unset GOV_AGENT GOV_REVIEWERS GOV_DUEL_JUDGES
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SB=$(mktemp -d "${TMPDIR:-/tmp}/gov-test.XXXXXX"); trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/shim" "$SB/gov/hooks"; export GOV_HOME="$SB/gov" STUB_DIR="$SB"; cp "$SRC/hooks/slots.sh" "$GOV_HOME/hooks/"
ok() { [ "$1" = "$2" ] && echo "ok   $3" || echo "FAIL $3 (got '$1' want '$2')"; }

# One stub for every CLI. Reads the prompt on stdin; judge prompts contain WINNER:, review prompts VERDICT:, otherwise it is a worker.
cat > "$SB/shim/worker" <<'EOS'
#!/usr/bin/env bash
tool=$(basename "$0"); dir=""; out=""; judgeish=0; readonly_=0; stdin_prompt=1
args=("$@"); i=0
while [ $i -lt ${#args[@]} ]; do
  case "${args[$i]}" in -C) dir=${args[$((i+1))]};; -o) out=${args[$((i+1))]};; --tools) readonly_=1;; --sandbox) [ "${args[$((i+1))]}" = read-only ] && readonly_=1;; --mode) readonly_=1;; -p) [ "$tool" = agy ] && { prompt_arg="${args[$((i+1))]}"; };; esac
  i=$((i+1))
done
prompt=""; [ "$tool" = agy ] || prompt=$(cat)   # agy takes the prompt as an argument; the others read stdin
prompt="$prompt${prompt_arg:-}"
if printf '%s' "$prompt" | grep -q 'WINNER:'; then
  printf '%s' "$prompt" > "$STUB_DIR/judge-$tool.prompt"
  res="${STUB_WINNER:-A}"; text=$(printf 'looks fine\nWINNER: %s\n' "$res")
elif printf '%s' "$prompt" | grep -q 'VERDICT:'; then
  text=$(printf 'review ok\nVERDICT: APPROVE\n')
else
  [ -n "${STUB_NOWORK_FOR:-}" ] && [ "$STUB_NOWORK_FOR" = "$tool" ] && exit 0
  [ -n "$dir" ] || dir=$PWD
  case "$tool" in claude) n=1;; *) n=2;; esac
  printf 'solution-%s\n' "$n" > "$dir/f.txt"; printf 'impl %s\n' "$n" > "$dir/impl.txt"
  text="worked"
fi
if [ -n "$out" ]; then printf '%s\n' "$text" > "$out"; else printf '%s\n' "$text"; fi
EOS
chmod +x "$SB/shim/worker"; for t in claude codex agy; do ln -s worker "$SB/shim/$t"; done
export PATH="$SB/shim:$PATH"

git init -q --bare "$SB/remote.git"; git init -q -b main "$SB/proj"; cd "$SB/proj"
git config user.email t@t; git config user.name t
mkdir scripts; cp "$SRC/scripts/review.sh" "$SRC/scripts/worktree.sh" "$SRC/scripts/lanes.sh" "$SRC/scripts/duel.sh" scripts/; chmod +x scripts/*.sh
echo base > f.txt; git add .; git commit -qm base; git remote add origin "$SB/remote.git"; git push -q origin main
echo "Make f.txt say something useful." > "$SB/task.txt"
D=scripts/duel.sh

ok "$($D run 'bad name!' "$SB/task.txt" >/dev/null 2>&1; echo $?)" 2 "bad task name refused"
out=$($D run feat "$SB/task.txt" 2>&1); rc=$?
ok "$rc" 0 "duel run completes"
ok "$(echo "$out" | grep -c '^claude: commits=1')" 1 "claude's attempt committed and measured"
ok "$(echo "$out" | grep -c '^codex: commits=1')" 1 "codex's attempt committed and measured"
ok "$(echo "$out" | grep -c '^judge ')" 3 "three judges answered (claude, codex, agy)"
ok "$(echo "$out" | grep -c '^duel: votes: ')" 1 "vote tally printed"
ok "$(ls "$SB/proj-claude-duel-feat" "$SB/proj-codex-duel-feat" >/dev/null 2>&1 && echo both)" both "two worktrees exist"
ok "$(git -C "$SB/proj" branch --list 'agent/*/duel-feat' | wc -l | tr -d ' ')" 2 "two lane branches"
ok "$(cat "$GOV_HOME"/duels/proj-feat.map | wc -l | tr -d ' ')" 2 "A/B mapping stored"
jp=$(cat "$SB/judge-claude.prompt")
ok "$(printf '%s' "$jp" | grep -ci 'codex\|claude')" 0 "judges never see tool names (blind)"
ok "$(printf '%s' "$jp" | grep -c 'solution-1')" 1 "judge sees candidate 1's diff"
ok "$(printf '%s' "$jp" | grep -c 'solution-2')" 1 "judge sees candidate 2's diff"
ok "$(bash "$GOV_HOME/hooks/slots.sh" count)" 0 "all slots released"
ok "$(git -C "$SB/proj" log --oneline | wc -l | tr -d ' ')" 1 "nothing landed on main by itself"

$D pick feat codex >/dev/null 2>&1; ok $? 0 "pick codex lands through the gate"
ok "$(cat "$SB/proj/f.txt")" solution-2 "main has codex's version"
ok "$(git -C "$SB/proj" branch --list 'agent/*/duel-feat' | wc -l | tr -d ' ')" 0 "both branches removed"
ok "$([ -d "$SB/proj-claude-duel-feat" ] || [ -d "$SB/proj-codex-duel-feat" ] && echo left || echo gone)" gone "both worktrees removed"
ok "$([ -e "$GOV_HOME/duels/proj-feat.map" ] && echo left || echo gone)" gone "duel state cleaned"

# drop
$D run second "$SB/task.txt" >/dev/null 2>&1
$D drop second >/dev/null 2>&1; ok "$(git -C "$SB/proj" branch --list 'agent/*/duel-second' | wc -l | tr -d ' ')" 0 "drop removes both lanes"
ok "$(cat "$SB/proj/f.txt")" solution-2 "drop does not touch main"

# a contestant that produces nothing
STUB_NOWORK_FOR=codex $D run lazy "$SB/task.txt" >/dev/null 2>&1; ok $? 1 "no change from one contestant -> no comparison, exit 1"
ok "$(git -C "$SB/proj" branch --list 'agent/*/duel-lazy' | wc -l | tr -d ' ')" 2 "lanes kept for inspection"
$D drop lazy >/dev/null 2>&1

# a third run, then confirm nothing leaked
$D run third "$SB/task.txt" >/dev/null 2>&1
ok "$(bash "$GOV_HOME/hooks/slots.sh" count)" 0 "no slots leaked across the whole run"
$D drop third >/dev/null 2>&1
