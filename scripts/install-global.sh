#!/usr/bin/env bash
# Install the governed-agents layer for Claude Code and Codex (global, applies to every project).
#   scripts/install-global.sh --dry-run    show what would change, touch nothing
#   scripts/install-global.sh              install (backs up both config files first)
#   scripts/install-global.sh --uninstall  remove our hooks, rules, env and command; keep audit logs
# Idempotent: running it twice changes nothing the second time. Existing hooks are never removed.
set -euo pipefail

mode=install
case "${1:-}" in
  --dry-run) mode=dry ;;
  --uninstall) mode=uninstall ;;
  "") ;;
  *) echo "usage: $0 [--dry-run|--uninstall]" >&2; exit 2 ;;
esac

src="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLAUDE_HOME="${CLAUDE_HOME:-$HOME/.claude}"
CODEX_HOME="${CODEX_HOME:-$HOME/.codex}"
GOV_HOME="${GOV_HOME:-$CLAUDE_HOME/governed}"
BIN_DIR="${GOV_BIN_DIR:-$HOME/.local/bin}"
settings="$CLAUDE_HOME/settings.json"
codex_hooks="$CODEX_HOME/hooks.json"

command -v jq >/dev/null || { echo "jq is required" >&2; exit 1; }
command -v python3 >/dev/null || { echo "python3 is required" >&2; exit 1; }
[ -f "$settings" ] || echo '{}' >"$settings"

export SETTINGS="$settings" CODEX_HOOKS="$codex_hooks" GOV_HOME MODE="$mode" HAVE_CODEX="$([ -d "$CODEX_HOME" ] && echo 1 || echo 0)"
python3 - <<'PY'
import json, os, sys

gov, mode = os.environ["GOV_HOME"], os.environ["MODE"]
marker = "/governed/hooks/"
changed = []

def ours(entry):
    return any(marker in h.get("command", "") for h in entry.get("hooks", []))

def strip(cfg, event):
    cfg.setdefault("hooks", {})
    cfg["hooks"][event] = [e for e in cfg["hooks"].get(event, []) if not ours(e)]
    if not cfg["hooks"][event]:
        del cfg["hooks"][event]

def cmd(script, *args, env=""):
    return f'{env}bash "{gov}/hooks/{script}"' + "".join(f" {a}" for a in args)

# ---------------------------------------------------------------- Claude Code settings.json
path = os.environ["SETTINGS"]
s = json.load(open(path))
before = json.dumps(s, sort_keys=True)

DENY = [
    "Read(~/.ssh/**)", "Read(~/.aws/**)", "Read(~/.gnupg/**)", "Read(~/.config/gh/**)",
    "Read(~/.codex/auth.json)", "Read(~/.gemini/oauth_creds.json)",
    "Bash(sudo *)", "Bash(git push --force*)", "Bash(git push -f*)",
    "Bash(rm -rf /)", "Bash(rm -rf /*)", "Bash(rm -rf ~)", "Bash(rm -rf ~/*)",
]
ENV = {"GOV_AGENT": "1", "GOV_REVIEWERS": "codex,agy", "GOV_HANDOFF_THRESHOLD": "95", "GOV_MAX_PARALLEL": "5"}
STATUSLINE = {"type": "command", "command": cmd("statusline.sh")}
CLAUDE_HOOKS = {
    "PreToolUse": {"matcher": "Bash|Monitor|Read|Edit|Write|MultiEdit|NotebookEdit|NotebookRead|Grep|Glob",
                   "hooks": [{"type": "command", "command": cmd("guard.sh")}]},
    "PostToolUse": {"hooks": [{"type": "command", "command": cmd("audit.sh")}]},
    # keep the handoff note current after every turn; fast and fail-safe
    "Stop": {"hooks": [{"type": "command", "command": cmd("handoff.sh", "snapshot"), "timeout": 15}]},
    # the usage limit (or a billing problem) ended the turn: mark it and notify
    "StopFailure": {"matcher": "rate_limit|billing_error",
                    "hooks": [{"type": "command", "command": cmd("handoff.sh", "limit"), "timeout": 15}]},
    # a subagent finished: free its parallel-agent slot (max GOV_MAX_PARALLEL, default 5)
    "SubagentStop": {"hooks": [{"type": "command", "command": cmd("subagent-slots.sh"), "timeout": 10}]},
    # usage near the limit: ask Claude to propose the handoff (once per session per window)
    "UserPromptSubmit": {"hooks": [{"type": "command", "command": cmd("handoff.sh", "usage-nudge"), "timeout": 10}]},
    # if Codex worked while Claude was away, brief Claude on it
    "SessionStart": {"matcher": "startup|resume|clear",
                     "hooks": [{"type": "command", "command": cmd("handoff.sh", "inject"), "timeout": 15}]},
}

for event in CLAUDE_HOOKS:
    strip(s, event)
perms = s.setdefault("permissions", {})
deny = [d for d in perms.get("deny", []) if d not in DENY]
env = {k: v for k, v in s.get("env", {}).items() if k not in ENV}

sl = s.get("statusLine")
sl_is_ours = isinstance(sl, dict) and marker in sl.get("command", "")

if mode == "uninstall":
    if deny: perms["deny"] = deny
    else: perms.pop("deny", None)
    if env: s["env"] = env
    else: s.pop("env", None)
    if sl_is_ours: s.pop("statusLine", None)
    if not perms: s.pop("permissions", None)   # do not leave an empty container behind
else:
    perms["deny"] = deny + DENY
    s["env"] = {**env, **ENV}
    for event, entry in CLAUDE_HOOKS.items():
        s["hooks"].setdefault(event, []).append(entry)
    if sl is None or sl_is_ours:
        s["statusLine"] = STATUSLINE
    else:
        print(f"NOTE: you already have a statusLine ({sl.get('command', '?')[:60]}); left as is.\n"
              f"      Usage-triggered handoff needs usage data from a status line: have yours call\n"
              f"      `bash {gov}/hooks/statusline.sh` with the same stdin.")
if not s.get("hooks"): s.pop("hooks", None)

if json.dumps(s, sort_keys=True) != before:
    changed.append(f"Claude settings.json: deny rules, env, status line, hooks {', '.join(CLAUDE_HOOKS)}")
    if mode in ("install", "uninstall"):
        json.dump(s, open(path + ".new", "w"), indent=2)
        open(path + ".new", "a").write("\n")

# ---------------------------------------------------------------- Codex hooks.json
if os.environ["HAVE_CODEX"] == "1":
    cpath = os.environ["CODEX_HOOKS"]
    c = json.load(open(cpath)) if os.path.exists(cpath) else {}
    cbefore = json.dumps(c, sort_keys=True)
    CODEX_HOOKS = {
        "PreToolUse": {"matcher": "^Bash$|^apply_patch$", "hooks": [{"type": "command", "command": cmd("guard-codex.sh")}]},
        "PostToolUse": {"matcher": "^Bash$|^apply_patch$",
                        "hooks": [{"type": "command", "command": cmd("audit.sh", env="GOV_AGENT_NAME=codex ")}]},
        "Stop": {"hooks": [{"type": "command", "command": cmd("handoff.sh", "codex-snapshot")}]},
    }
    for event in CODEX_HOOKS:
        strip(c, event)
    if mode != "uninstall":
        for event, entry in CODEX_HOOKS.items():
            c["hooks"].setdefault(event, []).append(entry)
    if not c.get("hooks"): c.pop("hooks", None)
    if json.dumps(c, sort_keys=True) != cbefore:
        changed.append(f"Codex hooks.json: {', '.join(CODEX_HOOKS)} (Codex asks you to trust them once via /hooks)")
        if mode in ("install", "uninstall"):
            json.dump(c, open(cpath + ".new", "w"), indent=2)
            open(cpath + ".new", "a").write("\n")
else:
    print("Codex not found (~/.codex missing); skipping Codex hooks.")

print("no config change" if not changed else "config would change:" if mode == "dry" else "config changes:")
for line in changed:
    print("  -", line)
PY

# Back up and swap in each config file we rewrote.
for f in "$settings" "$codex_hooks"; do
  if [ -f "$f.new" ]; then
    [ -f "$f" ] && cp "$f" "$f.bak-$(date +%Y%m%d-%H%M%S)"
    jq -e . "$f.new" >/dev/null || { echo "refusing to write invalid JSON to $f" >&2; rm -f "$f.new"; exit 1; }
    mv "$f.new" "$f"
    echo "updated $f (backup: $f.bak-*)"
  fi
done

link="$BIN_DIR/handoff"
if [ "$mode" = dry ]; then
  echo "would copy hooks to $GOV_HOME/hooks: $(ls "$src/hooks" | tr '\n' ' ')"
  echo "would copy subagents to $CLAUDE_HOME/agents: $(ls "$src/agents" | tr '\n' ' ')"
  echo "would link $link -> $GOV_HOME/bin/handoff"
  exit 0
fi

if [ "$mode" = install ]; then
  mkdir -p "$GOV_HOME/hooks" "$GOV_HOME/audit" "$GOV_HOME/reviews" "$GOV_HOME/handoff" "$GOV_HOME/bin" "$CLAUDE_HOME/agents" "$BIN_DIR"
  cp "$src"/hooks/*.sh "$GOV_HOME/hooks/"
  chmod +x "$GOV_HOME"/hooks/*.sh
  cp "$src/scripts/handoff.sh" "$GOV_HOME/bin/handoff"
  chmod +x "$GOV_HOME/bin/handoff"
  if [ -e "$link" ] && [ "$(readlink "$link" 2>/dev/null)" != "$GOV_HOME/bin/handoff" ]; then
    echo "skipped $link (a different 'handoff' already exists there)"
  else
    ln -sf "$GOV_HOME/bin/handoff" "$link"
  fi

  # Files we installed before are listed in a manifest and may be upgraded in place.
  # A same-named file we did not install is never overwritten.
  manifest="$GOV_HOME/installed-agents"
  touch "$manifest"
  for a in "$src"/agents/*.md; do
    name="$(basename "$a")"
    dest="$CLAUDE_HOME/agents/$name"
    if [ -e "$dest" ] && ! cmp -s "$a" "$dest" && ! grep -qx "$name" "$manifest"; then
      echo "skipped $dest (exists, differs, and was not installed by us; remove it to install ours)"
    else
      cp "$a" "$dest"
      grep -qx "$name" "$manifest" || echo "$name" >>"$manifest"
    fi
  done
  echo "installed: hooks -> $GOV_HOME/hooks, subagents -> $CLAUDE_HOME/agents, command -> $link"
else
  [ "$(readlink "$link" 2>/dev/null)" = "$GOV_HOME/bin/handoff" ] && rm -f "$link"
  echo "uninstalled hooks, deny rules, env and the handoff command. Left in place: $GOV_HOME (audit logs, handoff notes), $CLAUDE_HOME/agents/*.md"
fi
