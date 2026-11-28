#!/usr/bin/env bash
# Add the governance layer to one project.
# Usage: scripts/init-project.sh /path/to/project
# Never overwrites an existing AGENTS.md / CLAUDE.md. Never replaces an existing hooks setup (husky etc.).
set -euo pipefail

src="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
target="${1:?usage: init-project.sh /path/to/project}"
[ -d "$target/.git" ] || [ -f "$target/.git" ] || { echo "$target is not a git repo" >&2; exit 1; }
cd "$target"

copy_new() { # src dest
  if [ -e "$2" ]; then echo "kept existing  $2"; else mkdir -p "$(dirname "$2")"; cp "$1" "$2"; echo "created        $2"; fi
}

copy_new "$src/template/AGENTS.md" AGENTS.md
if [ -e CLAUDE.md ]; then
  grep -q '@AGENTS.md' CLAUDE.md || echo "NOTE: CLAUDE.md exists without '@AGENTS.md'; add that line so Claude Code reads the shared rules."
else
  printf '@AGENTS.md\n' >CLAUDE.md; echo "created        CLAUDE.md"
fi

copy_new "$src/scripts/review.sh" scripts/review.sh
copy_new "$src/scripts/worktree.sh" scripts/worktree.sh
copy_new "$src/scripts/lanes.sh" scripts/lanes.sh
chmod +x scripts/review.sh scripts/worktree.sh scripts/lanes.sh

mkdir -p .githooks
for h in pre-commit pre-push; do
  cp "$src/githooks/$h" ".githooks/$h"; chmod +x ".githooks/$h"
done
echo "installed      .githooks/pre-commit, .githooks/pre-push"

current=$(git config --get core.hooksPath || true)
if [ -d .husky ] || { [ -n "$current" ] && [ "$current" != .githooks ]; }; then
  cat <<EOF

This repo already manages git hooks (${current:-.husky}). I did not change core.hooksPath.
Add these lines to your existing pre-commit / pre-push hooks to enable the governance checks:
  .githooks/pre-commit || exit 1     # in the pre-commit hook
  .githooks/pre-push "\$@" || exit 1  # in the pre-push hook (it reads stdin, so use: exec .githooks/pre-push "\$@")
EOF
else
  git config core.hooksPath .githooks
  echo "set            core.hooksPath = .githooks"
fi

echo
echo "Next: fill in the Project section of AGENTS.md, then commit AGENTS.md CLAUDE.md scripts/ .githooks/."
