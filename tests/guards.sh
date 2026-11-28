#!/usr/bin/env bash
set -u
unset GOV_AGENT GOV_REVIEWERS
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SB=$(mktemp -d "${TMPDIR:-/tmp}/gov-test.XXXXXX"); trap 'rm -rf "$SB"' EXIT
mkdir -p $SB/gov; export GOV_HOME=$SB/gov
ok() { [ "$1" = "$2" ] && echo "ok   $3" || echo "FAIL $3 (got '$1' want '$2')"; }
for f in $SRC/scripts/*.sh $SRC/hooks/*.sh $SRC/githooks/*; do bash -n $f || echo "SYNTAX ERR $f"; done

cd $SB; git init -q -b main r; cd r; git config user.email t@t; git config user.name t
echo a > a; git add .; git commit -qm one; echo b >> a; git commit -qam two
mkdir -p scripts; cp $SRC/scripts/review.sh scripts/

echo "##### review.sh base == HEAD is refused (no self-approval)"
out=$(scripts/review.sh HEAD 2>&1); rc=$?; ok $rc 1 "explicit base HEAD -> exit 1"; echo "$out" | head -1
ls $GOV_HOME/reviews/r 2>/dev/null | wc -l | tr -d ' ' | { read n; ok "$n" 0 "no approval file written"; }

echo "##### pre-push: last verdict decides"
common=$(cd .git && pwd -P); repo="$(basename "$(dirname "$common")")-$(printf %s "$common" | shasum | cut -c1-8)"; sha=$(git rev-parse HEAD); mkdir -p $GOV_HOME/reviews/$repo
push() { printf 'refs/heads/x %s refs/heads/main %s\n' "$sha" 0000000000000000000000000000000000000000 | GOV_AGENT=1 GOV_REVIEWERS=codex bash $SRC/githooks/pre-push 2>&1 >/dev/null; echo $?; }
printf 'REVIEWED-BASE: EMPTY\nVERDICT: APPROVE\nmore text\nVERDICT: CHANGES\n' > $GOV_HOME/reviews/$repo/$sha.codex.md; ok "$(push | tail -1)" 1 "APPROVE then CHANGES -> blocked"
printf 'REVIEWED-BASE: EMPTY\nVERDICT: CHANGES\nVERDICT: APPROVE   \n' > $GOV_HOME/reviews/$repo/$sha.codex.md; ok "$(push | tail -1)" 0 "CHANGES then APPROVE(trailing spaces) -> allowed"
rm $GOV_HOME/reviews/$repo/$sha.codex.md; ok "$(push | tail -1)" 1 "no verdict -> blocked"
printf 'refs/heads/x %s refs/heads/release-1.0 0000000000000000000000000000000000000000\n' "$sha" | GOV_AGENT=1 GOV_REVIEWERS=codex bash $SRC/githooks/pre-push >/dev/null 2>&1; ok $? 1 "release-1.0 is protected"
printf 'refs/heads/x %s refs/heads/feature/y 0000000000000000000000000000000000000000\n' "$sha" | GOV_AGENT=1 GOV_REVIEWERS=codex bash $SRC/githooks/pre-push >/dev/null 2>&1; ok $? 0 "feature branch unaffected"
echo "default reviewers now: $(grep -o 'GOV_REVIEWERS:-[a-z,]*' $SRC/githooks/pre-push $SRC/scripts/review.sh | tr '\n' ' ')"

echo "##### pre-commit fails closed without lib.sh"
git config core.hooksPath $SRC/githooks
echo 'K=1' > .env; git add -f .env
out=$(GOV_HOME=/nonexistent git commit -qm x 2>&1); rc=$?; ok $rc 1 "staged .env blocked even with no lib.sh"; echo "$out" | head -1
git reset -q; rm .env; echo ok > b.txt; git add b.txt; GOV_HOME=/nonexistent git commit -qm y && echo "ok   normal commit still works"

echo "##### worktree.sh validation"
cp $SRC/scripts/worktree.sh scripts/
scripts/worktree.sh evil x 2>&1 | head -1; scripts/worktree.sh claude ../etc 2>&1 | head -1; scripts/worktree.sh claude -rf 2>&1 | head -1
scripts/worktree.sh claude good-task >/dev/null 2>&1 && echo "ok   valid task accepted"

echo "##### guard: release* protected, still fine for others"
G="bash $SRC/hooks/guard.sh"
dt() { # tool command -> decision ("pass" when the guard prints nothing)
  local out; out=$(jq -nc --arg t "$1" --arg c "$2" '{tool_name:$t,cwd:"/tmp",tool_input:(if $c=="" then {} else {command:$c} end)}' | $G)
  if [ -z "$out" ]; then echo pass; else jq -r '.hookSpecificOutput.permissionDecision' <<<"$out"; fi
}
d() { dt Bash "$1"; }
fp() { # tool path -> decision for a file-path tool
  local out; out=$(jq -nc --arg t "$1" --arg p "$2" '{tool_name:$t,cwd:"/tmp",tool_input:{file_path:$p,path:$p}}' | $G)
  if [ -z "$out" ]; then echo pass; else jq -r '.hookSpecificOutput.permissionDecision' <<<"$out"; fi
}
# --- the gate's own state is not writable by a shell redirect without a human
ok "$(d 'echo "VERDICT: APPROVE" > ~/.claude/governed/reviews/proj-1/abc.codex.md')" ask "forging a verdict file asks"
ok "$(d 'cp x ~/.claude/governed/hooks/guard.sh')" ask "overwriting an installed hook asks"
ok "$(d 'scripts/review.sh --with codex,agy origin/main')" pass "running review.sh is fine"
ok "$(d 'ls ~/.claude')" pass "ls ~/.claude is fine"
# --- regression: flags are judged per git segment, not across the whole line
ok "$(d 'cp a/githooks/pre-push b/ && chmod +x scripts/x.sh && git commit -qm "sync"')" pass "pre-push path + chmod +x is not a force push"
ok "$(d 'git commit -qm done && ls | head -n 3')" pass "head -n after git commit is not commit -n"
ok "$(d 'git status && git push -f origin feature')" deny "real force push after another command still denied"
ok "$(d 'git push --force origin x')" deny "git push --force denied"
ok "$(d 'git push origin +feature')" deny "git push +refspec denied"
ok "$(d 'git -C /tmp/r push -f origin x')" deny "git -C ... push -f denied"
ok "$(d 'git commit -n -m x')" deny "git commit -n denied"
ok "$(d 'git commit --no-verify -m x')" deny "git commit --no-verify denied"
ok "$(d 'git push --no-verify origin feature')" deny "git push --no-verify denied"
ok "$(d 'git push -u origin feature/x')" pass "git push -u feature passes"
ok "$(dt Monitor 'cat .env')" deny "Monitor: secret read denied (was ungoverned in Agentric)"
ok "$(dt Monitor 'git push origin main')" ask "Monitor: push to main asks"
ok "$(dt Monitor 'tail -f app.log')" pass "Monitor: harmless command passes"
ok "$(dt Monitor '')" deny "Monitor with no command (ws form) denied"
ok "$(fp Grep /Users/ananta/app/.env)" deny "Grep on .env denied"
ok "$(fp Glob /Users/ananta/.ssh/id_rsa)" deny "Glob on ssh key denied"
ok "$(fp Grep /Users/ananta/app/src)" pass "Grep on source passes"
ok "$(d 'git push origin release-1.0')" ask "push release-1.0 asks"
ok "$(d 'git push origin feature/x')" pass "push feature passes"
echo "##### slug.js has no raw combining marks"
true # (checked against a sibling project in the original run)  sed -n 11p | LC_ALL=C grep -c '[^ -~]' | { read n; ok "$n" 0 "regex line is ASCII escapes (agy's finding was correct, now fixed)"; }
