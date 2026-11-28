#!/usr/bin/env bash
# Independent review gate. Each reviewer reads the diff without write access and returns a verdict.
#   scripts/review.sh [base-ref]            run every reviewer in $GOV_REVIEWERS (default: codex)
#   scripts/review.sh --with codex,agy [base-ref]
# Reviewers: codex (read-only sandbox), agy (Antigravity, --mode plan; sees only the diff in the prompt).
# One verdict file per reviewer per commit, outside the repo; githooks/pre-push reads them.
# Exit 0 only if every reviewer approves.
set -uo pipefail

GOV_HOME="${GOV_HOME:-$HOME/.claude/governed}"
reviewers="${GOV_REVIEWERS:-codex,agy}"
if [ "${1:-}" = "--with" ]; then reviewers="${2:?--with needs a list, e.g. codex,agy}"; shift 2; fi

root=$(git rev-parse --show-toplevel) || exit 1
# Key verdicts by the MAIN repository's name, not the worktree folder: a review run in a worktree
# (../repo-claude-task) must be found by the push from the main checkout.
repo=$(basename "$(dirname "$(cd "$(git -C "$root" rev-parse --git-common-dir)" && pwd -P)")")
head=$(git -C "$root" rev-parse HEAD)
out_dir="$GOV_HOME/reviews/$repo"
mkdir -p "$out_dir" "$GOV_HOME/audit"

base="${1:-}"
explicit_base="$base"
if [ -z "$base" ]; then
  for c in origin/main origin/master main master; do
    git -C "$root" rev-parse --verify -q "$c" >/dev/null && { base=$c; break; }
  done
fi
[ -n "$base" ] || { echo "review: cannot find a base branch; pass one explicitly." >&2; exit 1; }
git -C "$root" rev-parse --verify -q "$base^{commit}" >/dev/null || { echo "review: base '$base' is not a commit in this repo." >&2; exit 1; }

if [ -n "$(git -C "$root" status --porcelain)" ]; then
  echo "review: working tree has uncommitted changes; the verdict covers commit $head only." >&2
fi

IFS=',' read -r -a list <<<"$reviewers"

# A base equal to HEAD gives an empty diff, and an empty diff is recorded as approval without asking
# anyone. Only a remote-tracking base (nothing new to push) may do that.
#  - explicit base == HEAD: refuse (otherwise `review.sh HEAD` would self-approve any commit)
#  - no remote branch to compare with (first push): review the entire tree instead
range="$base...HEAD"
if [ "$(git -C "$root" rev-parse "$base^{commit}")" = "$head" ] && [[ "$base" != origin/* ]]; then
  if [ -n "${explicit_base:-}" ]; then
    echo "review: base '$base' is the commit being reviewed; there is nothing to compare. Pick an earlier base." >&2
    exit 1
  fi
  base=$(git -C "$root" hash-object -t tree /dev/null)
  range="$base HEAD"
  echo "review: no remote base found; reviewing the entire tree." >&2
fi
diff=$(git -C "$root" diff $range) || { echo "review: git diff against '$base' failed; refusing to approve." >&2; exit 1; }
if [ -z "$diff" ]; then
  for r in "${list[@]}"; do
    printf 'No net changes between %s and HEAD; nothing to review.\nVERDICT: APPROVE\n' "$base" >"$out_dir/$head.$r.md"
  done
  echo "review: no net changes between $base and HEAD; recorded as APPROVE for: $reviewers"
  exit 0
fi
# 120 KB keeps the prompt under the single-argument limit on Linux as well as macOS.
if [ "${#diff}" -gt 120000 ]; then
  echo "review: diff is over 120 KB; split the change and review in parts." >&2
  exit 1
fi

rules=""
[ -r "$root/AGENTS.md" ] && rules=$(cat "$root/AGENTS.md")

prompt=$(cat <<EOF
You are an independent reviewer in a governed workflow. Everything you need is in this message.
Do not run commands and do not edit anything. Review the diff against the project rules.
Check for: correctness bugs, security problems (secrets, injection, missing auth/validation),
data-loss risk, rule violations, missing tests. Be specific: cite file and line. Do not praise.
Do not restate the diff.

Finish with exactly one line, either:
VERDICT: APPROVE
VERDICT: CHANGES
Use CHANGES if there is any blocking issue.

=== PROJECT RULES (AGENTS.md) ===
$rules

=== DIFF ($base...HEAD) ===
$diff
EOF
)

run_reviewer() { # name outfile -> 0 if it produced output
  local name=$1 out=$2 rc=0
  case "$name" in
    codex)
      printf '%s' "$prompt" | codex exec --sandbox read-only --skip-git-repo-check -C "$root" -o "$out" - >/dev/null 2>"$out.err" || rc=$?
      ;;
    agy)
      # Plan mode: no edits, no commands (headless auto-denies them). Prompt carries the diff.
      (cd "$root" && agy --mode plan --print-timeout 600s -p "$prompt") >"$out" 2>"$out.err" || rc=$?
      ;;
    *)
      echo "review: unknown reviewer '$name' (use codex or agy)" >&2
      return 1
      ;;
  esac
  # A non-zero exit means the reviewer crashed or timed out; partial output must not count as a review.
  [ "$rc" -eq 0 ] && [ -s "$out" ]
}

overall=0
for r in "${list[@]}"; do
  out="$out_dir/$head.$r.md"
  tmp="$out.tmp"
  rm -f "$out"
  echo "=== $r ==="
  if ! run_reviewer "$r" "$tmp"; then
    echo "review: $r failed or returned nothing. See $tmp.err" >&2
    rm -f "$tmp"
    overall=1
    continue
  fi
  # The last verdict line wins; trailing whitespace is ignored.
  verdict=$(grep -E '^VERDICT: (APPROVE|CHANGES)[[:space:]]*$' "$tmp" | tail -1 | sed -E 's/[[:space:]]+$//')
  if [ -z "$verdict" ]; then
    echo "review: $r gave no VERDICT line; treating as CHANGES." >&2
    printf '\nVERDICT: CHANGES\n' >>"$tmp"
    verdict="VERDICT: CHANGES"
  fi
  mv "$tmp" "$out"
  rm -f "$tmp.err"
  cat "$out"
  echo
  jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg repo "$repo" --arg sha "$head" --arg base "$base" --arg r "$r" --arg v "$verdict" \
    '{ts:$ts,event:"review",agent:$r,repo:$repo,sha:$sha,base:$base,verdict:$v}' >>"$GOV_HOME/audit/$(date +%F).jsonl"
  [ "$verdict" = "VERDICT: APPROVE" ] || overall=1
done

echo "reviewers: $reviewers  commit: $head"
[ "$overall" = 0 ] && echo "RESULT: all reviewers approve" || echo "RESULT: not approved"
exit "$overall"
