#!/usr/bin/env bash
# Parallel lanes: independent features, each in its own worktree and branch, at most GOV_MAX_PARALLEL (default 5).
#   scripts/lanes.sh start <agent:task> [<agent:task> ...]   create the worktrees (agent = claude|codex|agy)
#   scripts/lanes.sh run codex:<task> <prompt-file>          run a Codex lane headless; it may commit on its own branch
#   scripts/lanes.sh status                                  every lane: commits ahead, files changed
#   scripts/lanes.sh overlap                                 files that more than one lane has changed
#   scripts/lanes.sh land <agent:task> [...]                 one at a time: rebase on main, test, review, merge locally
# Nothing here pushes. Pushing main stays a separate, gated (or human) step.
# Tests for `land`: $GOV_TEST_CMD, else `npm test` if package.json exists.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "lanes: not in a git repository" >&2; exit 1; }
# Always work from the main checkout, even if invoked inside a lane.
root=$(cd "$root" && cd "$(git rev-parse --git-common-dir)/.." && pwd -P)
repo=$(basename "$root")
cap="${GOV_MAX_PARALLEL:-5}"
case "$cap" in '' | *[!0-9]*) cap=5 ;; esac
mainbr=$(git -C "$root" symbolic-ref --short HEAD 2>/dev/null || echo main)

lanes() { git -C "$root" worktree list --porcelain | awk '/^branch refs\/heads\/agent\//{sub("refs/heads/","",$2); print $2}'; }
spec() { # agent:task -> sets agent task branch dir
  agent=${1%%:*}; task=${1#*:}
  [ "$agent" != "$1" ] && [ -n "$task" ] || { echo "lanes: use <agent:task>, e.g. claude:separator" >&2; return 1; }
  branch="agent/$agent/$task"; dir="$(dirname "$root")/$repo-$agent-$task"
}

testcmd() { # dir -> the project's test command, or nothing
  local d=$1
  if [ -n "${GOV_TEST_CMD:-}" ]; then echo "$GOV_TEST_CMD"
  elif [ -f "$d/package.json" ]; then echo "npm test --silent"
  elif [ -f "$d/Package.swift" ]; then echo "swift test"
  elif [ -f "$d/Cargo.toml" ]; then echo "cargo test"
  elif [ -f "$d/go.mod" ]; then echo "go test ./..."
  elif [ -f "$d/pyproject.toml" ] || [ -f "$d/pytest.ini" ]; then echo "python3 -m pytest -q"
  fi
}

cmd="${1:-}"; shift || true
case "$cmd" in
  start)
    [ "$#" -gt 0 ] || { echo "usage: lanes.sh start <agent:task> ..." >&2; exit 2; }
    have=$(lanes | wc -l | tr -d ' ')
    if [ $((have + $#)) -gt "$cap" ]; then
      echo "lanes: $have lane(s) exist and $# requested; the cap is $cap. Land or remove a lane first." >&2; exit 1
    fi
    for s in "$@"; do
      spec "$s" || exit 2
      bash "$here/worktree.sh" "$agent" "$task" "$mainbr" >/dev/null || exit 1
      echo "lane $s"
      echo "  dir:    $dir"
      case "$agent" in
        claude) echo "  run:    cd \"$dir\" && GOV_AGENT=1 claude" ;;
        codex)  echo "  run:    cd \"$dir\" && GOV_AGENT=1 codex --sandbox workspace-write --ask-for-approval on-request" ;;
        agy)    echo "  run:    cd \"$dir\" && GOV_AGENT=1 agy" ;;
      esac
    done
    echo "Agents running at once must stay <= $cap (slots.sh enforces it for reviews and headless runs)."
    ;;
  run)
    spec "${1:-}" || exit 2
    [ "$agent" = codex ] && [ -r "${2:-}" ] && [ -d "$dir" ] || { echo "usage: lanes.sh run codex:<task> <prompt-file>  (after lanes.sh start)" >&2; exit 2; }
    command -v codex >/dev/null || { echo "lanes: codex not installed" >&2; exit 1; }
    slot="lane-$agent-$task-$$"
    bash "$here/../hooks/slots.sh" acquire codex "$slot" 600 "$$" >&2 2>/dev/null || bash "${GOV_HOME:-$HOME/.claude/governed}/hooks/slots.sh" acquire codex "$slot" 600 "$$" >&2 || { echo "lanes: no free agent slot" >&2; exit 1; }
    # A commit needs the worktree's own git dir, the object store and this agent's branch refs. Nothing else:
    # .git/config and .git/hooks stay read-only, so the lane cannot switch off the hooks.
    gd=$(git -C "$dir" rev-parse --absolute-git-dir); cd_=$(git -C "$dir" rev-parse --git-common-dir); cd_=$(cd "$dir" && cd "$cd_" && pwd -P)
    mkdir -p "$cd_/refs/heads/agent/$agent" "$cd_/logs/refs/heads/agent/$agent"
    codex exec --sandbox workspace-write -C "$dir" --add-dir "$gd" --add-dir "$cd_/objects" \
      --add-dir "$cd_/refs/heads/agent/$agent" --add-dir "$cd_/logs/refs/heads/agent/$agent" -o "$(mktemp "${TMPDIR:-/tmp}/lane-$task.XXXXXX")" - <"$2"
    rc=$?
    bash "${GOV_HOME:-$HOME/.claude/governed}/hooks/slots.sh" release "$slot" >/dev/null 2>&1
    exit $rc
    ;;
  testcmd)
    testcmd "${1:-.}"
    ;;
  status)
    for b in $(lanes); do
      n=$(git -C "$root" rev-list --count "$mainbr..$b"); behind=$(git -C "$root" rev-list --count "$b..$mainbr")
      f=$(git -C "$root" diff --name-only "$mainbr...$b" | wc -l | tr -d ' ')
      printf '%-34s ahead %s  behind %s  files %s\n' "$b" "$n" "$behind" "$f"
    done
    [ -n "$(lanes)" ] || echo "no lanes"
    ;;
  overlap)
    for b in $(lanes); do git -C "$root" diff --name-only "$mainbr...$b" | sed "s|^|$b\t|"; done |
      awk -F'\t' '{ n[$2]++; w[$2] = w[$2] " " $1 } END { for (f in n) if (n[f] > 1) { print "OVERLAP " f ":" w[f]; c++ } if (!c) print "no overlapping files" }'
    ;;
  land)
    [ "$#" -gt 0 ] || { echo "usage: lanes.sh land <agent:task> ..." >&2; exit 2; }
    [ -z "$(git -C "$root" status --porcelain --untracked-files=no)" ] || { echo "lanes: main checkout has uncommitted changes" >&2; exit 1; }
    for s in "$@"; do
      spec "$s" || exit 2
      git -C "$root" rev-parse --verify -q "$branch" >/dev/null || { echo "lanes: no branch $branch" >&2; exit 1; }
      echo "=== landing $branch ==="
      # 1. rebase the lane on the current main (earlier lanes may have landed)
      if ! git -C "$dir" rebase "$mainbr" >/dev/null 2>&1; then
        git -C "$dir" rebase --abort >/dev/null 2>&1
        echo "lanes: $branch conflicts with $mainbr. Resolve inside the lane:" >&2
        echo "       cd \"$dir\" && git rebase $mainbr   (fix, git add, git rebase --continue), then land again." >&2
        git -C "$dir" diff --name-only "$mainbr...$branch" | sed 's/^/         touches: /' >&2
        exit 3
      fi
      # 2. tests on the rebased result
      t=$(testcmd "$dir")
      [ -n "$t" ] || echo "lanes: no test command found (set GOV_TEST_CMD); landing without running tests." >&2
      if [ -n "$t" ] && ! (cd "$dir" && bash -c "$t" >/dev/null 2>&1); then
        echo "lanes: tests fail on the rebased $branch; fix them in the lane." >&2; exit 4
      fi
      # 3. fresh review of what will actually land (the rebase changed the commits)
      (cd "$dir" && bash "$here/review.sh" "$mainbr") || { echo "lanes: review did not approve $branch." >&2; exit 5; }
      # 4. fast-forward main (local only)
      git -C "$root" merge --ff-only "$branch" >/dev/null || { echo "lanes: cannot fast-forward $mainbr to $branch" >&2; exit 6; }
      echo "landed $branch at $(git -C "$root" rev-parse --short HEAD)"
    done
    ;;
  *) sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
