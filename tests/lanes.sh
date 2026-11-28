#!/usr/bin/env bash
set -u
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SB=$(mktemp -d "${TMPDIR:-/tmp}/gov-test.XXXXXX"); trap 'rm -rf "$SB"' EXIT
mkdir -p $SB/shim $SB/gov/hooks; export GOV_HOME=$SB/gov; cp $SRC/hooks/slots.sh $GOV_HOME/hooks/
unset GOV_AGENT; export GOV_REVIEWERS=codex,agy
ok() { [ "$1" = "$2" ] && echo "ok   $3" || echo "FAIL $3 (got '$1' want '$2')"; }
cat > $SB/shim/codex <<'EOS'
#!/usr/bin/env bash
out=""; while [ $# -gt 0 ]; do case "$1" in -o) out=$2; shift;; esac; shift; done
cat >/dev/null; printf 'x\nVERDICT: APPROVE\n' > "$out"
EOS
cat > $SB/shim/agy <<'EOS'
#!/usr/bin/env bash
printf 'x\nVERDICT: APPROVE\n'
EOS
chmod +x $SB/shim/*; export PATH=$SB/shim:$PATH
git init -q -b main $SB/p; cd $SB/p; git config user.email t@t; git config user.name t
mkdir scripts; cp $SRC/scripts/review.sh $SRC/scripts/worktree.sh $SRC/scripts/lanes.sh scripts/
printf 'a\nb\nc\nd\ne\n' > f.txt; git add .; git commit -qm base
chmod +x scripts/*.sh; git add -A; git commit -qm modes; L=scripts/lanes.sh
ok "$($L start claude:sep codex:map 2>&1 | grep -c '^lane ')" 2 "two lanes created"
ok "$($L start claude:a claude:b claude:c claude:d 2>&1 | grep -c 'cap is 5')" 1 "6th lane refused (cap 5)"
(cd $SB/p-claude-sep && sed -i.bak 's/^c$/c-sep/' f.txt && rm f.txt.bak && git commit -qam sep)
(cd $SB/p-codex-map && sed -i.bak 's/^c$/c-map/' f.txt && rm f.txt.bak && git commit -qam map)
$L status
ok "$($L overlap | grep -c '^OVERLAP f.txt')" 1 "overlap on f.txt reported"
GOV_AGENT=1 $L land claude:sep >/dev/null 2>&1; ok $? 0 "first lane lands"
ok "$(sed -n 3p f.txt)" c-sep "main has lane 1"
GOV_AGENT=1 $L land codex:map >/dev/null 2>&1; ok $? 3 "second lane stops on conflict, not forced"
ok "$(git -C $SB/p-codex-map status --porcelain | wc -l | tr -d ' ')" 0 "conflicted lane left clean (rebase aborted)"
(cd $SB/p-codex-map && git rebase main >/dev/null 2>&1; printf 'a\nb\nc-sep+map\nd\ne\n' > f.txt; git add f.txt; GIT_EDITOR=true git rebase --continue >/dev/null 2>&1)
GOV_AGENT=1 $L land codex:map >/dev/null 2>&1; ok $? 0 "second lane lands after resolution + fresh review"
ok "$(sed -n 3p f.txt)" c-sep+map "main has both"
