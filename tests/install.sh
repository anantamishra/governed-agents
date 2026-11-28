#!/usr/bin/env bash
# install-global.sh: merges, stays idempotent, keeps foreign entries, and uninstall restores the originals exactly.
set -u
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SB=$(mktemp -d "${TMPDIR:-/tmp}/gov-test.XXXXXX"); trap 'rm -rf "$SB"' EXIT
ok() { [ "$1" = "$2" ] && echo "ok   $3" || echo "FAIL $3 (got '$1' want '$2')"; }
mkdir -p "$SB/claude" "$SB/codex" "$SB/bin"
# A baseline with someone else's hook and setting that must survive.
cat > "$SB/claude/settings.json" <<'EOF'
{"theme":"dark","hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"echo foreign-hook"}]}]}}
EOF
cat > "$SB/codex/hooks.json" <<'EOF'
{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"echo foreign-codex-hook"}]}]}}
EOF
cp "$SB/claude/settings.json" "$SB/claude.orig"; cp "$SB/codex/hooks.json" "$SB/codex.orig"
export CLAUDE_HOME="$SB/claude" CODEX_HOME="$SB/codex" GOV_HOME="$SB/claude/governed" GOV_BIN_DIR="$SB/bin"
I="$SRC/scripts/install-global.sh"

"$I" --dry-run >/dev/null 2>&1
ok "$(cmp -s "$SB/claude/settings.json" "$SB/claude.orig" && echo same)" same "dry-run changes nothing"
"$I" >/dev/null 2>&1; ok $? 0 "install succeeds"
S="$SB/claude/settings.json"
ok "$(jq -r '.theme' "$S")" dark "foreign setting kept"
ok "$(jq '[.hooks.PreToolUse[].hooks[].command] | map(select(test("foreign-hook"))) | length' "$S")" 1 "foreign Claude hook kept"
ok "$(jq '[.hooks.PreToolUse[].hooks[].command] | map(select(test("guard.sh"))) | length' "$S")" 1 "guard hook added"
ok "$(jq -r '.env.GOV_AGENT' "$S")" 1 "GOV_AGENT env set"
ok "$(jq -r '.env.GOV_MAX_PARALLEL' "$S")" 5 "parallel cap env set to 5"
ok "$(jq '.permissions.deny | length > 0' "$S")" true "deny rules added"
ok "$(jq '[.. | strings | select(test("guard-codex.sh"))] | length' "$SB/codex/hooks.json")" 1 "Codex guard hook added"
ok "$(jq '[.. | strings | select(test("foreign-codex-hook"))] | length' "$SB/codex/hooks.json")" 1 "foreign Codex hook kept"
ok "$([ -x "$GOV_HOME/hooks/guard.sh" ] && echo yes)" yes "hooks copied into the governed dir"
ok "$([ -L "$SB/bin/handoff" ] && echo yes)" yes "handoff command linked"

cp "$S" "$SB/after1.json"; cp "$SB/codex/hooks.json" "$SB/after1-codex.json"
"$I" >/dev/null 2>&1
ok "$(jq -S . "$S" | md5 -q 2>/dev/null || jq -S . "$S" | md5sum | cut -d' ' -f1)" "$(jq -S . "$SB/after1.json" | md5 -q 2>/dev/null || jq -S . "$SB/after1.json" | md5sum | cut -d' ' -f1)" "second install changes nothing (Claude)"
ok "$(jq -S . "$SB/codex/hooks.json" | cksum)" "$(jq -S . "$SB/after1-codex.json" | cksum)" "second install changes nothing (Codex)"

"$I" --uninstall >/dev/null 2>&1; ok $? 0 "uninstall succeeds"
ok "$(jq -S . "$S" | cksum)" "$(jq -S . "$SB/claude.orig" | cksum)" "Claude settings restored exactly"
ok "$(jq -S . "$SB/codex/hooks.json" | cksum)" "$(jq -S . "$SB/codex.orig" | cksum)" "Codex hooks restored exactly"
ok "$([ -e "$SB/bin/handoff" ] && echo present || echo gone)" gone "handoff command removed"
