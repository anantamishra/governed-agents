#!/usr/bin/env bash
set -u
unset GOV_AGENT GOV_REVIEWERS
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SB=$(mktemp -d "${TMPDIR:-/tmp}/gov-test.XXXXXX"); trap 'rm -rf "$SB"' EXIT
mkdir -p $SB/gov $SB/shim; export GOV_HOME=$SB/gov
mkdir -p $GOV_HOME/hooks; cp $SRC/hooks/slots.sh $GOV_HOME/hooks/   # review.sh fails closed without the slot counter
ok() { [ "$1" = "$2" ] && echo "ok   $3" || echo "FAIL $3 (got '$1' want '$2')"; }

# stub reviewers: approve by default; set STUB_VERDICT=CHANGES to reject
cat > $SB/shim/codex <<'EOF'
#!/usr/bin/env bash
out=""; while [ $# -gt 0 ]; do case "$1" in -o) out=$2; shift;; esac; shift; done
cat >/dev/null; printf 'stub codex review\nVERDICT: %s\n' "${STUB_VERDICT:-APPROVE}" > "$out"
EOF
cat > $SB/shim/agy <<'EOF'
#!/usr/bin/env bash
printf 'stub agy review\nVERDICT: %s\n' "${STUB_VERDICT:-APPROVE}"
EOF
chmod +x $SB/shim/*; export PATH=$SB/shim:$PATH

git init -q --bare $SB/remote.git
git init -q -b main $SB/proj; cd $SB/proj; git config user.email t@t; git config user.name t
mkdir -p scripts .githooks; cp $SRC/scripts/review.sh $SRC/scripts/worktree.sh scripts/; cp $SRC/githooks/pre-push .githooks/; chmod +x scripts/* .githooks/*
git config core.hooksPath .githooks; echo base > a.txt; git add .; git commit -qm base; git remote add origin $SB/remote.git
git push -q origin main 2>&1 | head -1     # human push (no GOV_AGENT): not gated

scripts/worktree.sh claude feat >/dev/null 2>&1
WT=$SB/proj-claude-feat; cd $WT
echo "feature" >> a.txt; git commit -qam "feature"
ok "$(basename "$(git rev-parse --show-toplevel)")" proj-claude-feat "we are in the worktree folder"

echo "##### review runs in the WORKTREE"
GOV_AGENT=1 scripts/review.sh --with codex,agy origin/main 2>&1 | grep -E '^(RESULT|review:)'
ls $GOV_HOME/reviews/
ok "$(ls $GOV_HOME/reviews/ | sed -E 's/-[0-9a-f]{8}$//')" proj "verdicts stored under the MAIN repo name (+path hash), not the worktree folder"

echo "##### merge, then push main from the MAIN checkout as an agent"
cd $SB/proj; git merge -q --ff-only agent/claude/feat
GOV_AGENT=1 GOV_REVIEWERS=codex,agy git push -q origin main 2>&1 | head -2
ok "$(git ls-remote --heads origin main | cut -c1-8)" "$(git rev-parse --short=8 HEAD)" "push to main allowed: worktree review found from the main checkout"

echo "##### a rejected review still blocks"
cd $WT; echo "more" >> a.txt; git commit -qam "more"
STUB_VERDICT=CHANGES GOV_AGENT=1 scripts/review.sh --with codex,agy origin/main >/dev/null 2>&1; ok $? 1 "review.sh exits 1 on CHANGES"
cd $SB/proj; git merge -q --ff-only agent/claude/feat
GOV_AGENT=1 GOV_REVIEWERS=codex,agy git push -q origin main 2>&1 | grep -c governed-agents | { read n; [ "$n" -ge 1 ] && echo "ok   push blocked after CHANGES" || echo "FAIL push not blocked"; }
ok "$(git ls-remote --heads origin main | cut -c1-8)" "$(git rev-parse --short=8 HEAD~1)" "remote main unchanged"
