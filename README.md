# governed-agents

Guardrails, audit trail, review gates and secret protection for coding agents (Claude Code builds; Codex and Antigravity review).
Local config and hooks only: no server, no accounts.

## Install (once, global)

```bash
scripts/install-global.sh --dry-run   # see what changes
scripts/install-global.sh             # installs, backs up ~/.claude/settings.json first
scripts/install-global.sh --uninstall # removes our hooks, rules and env; keeps audit logs
```

Adds to `~/.claude`: a `PreToolUse` guard, a `PostToolUse` audit log, deny rules, `GOV_AGENT=1` for agent shells,
and three subagents (`security-checker`, `tester`, `reviewer`). Your existing allow rules and hooks are untouched.

## Add to a project

```bash
scripts/init-project.sh /path/to/project
```

Creates `AGENTS.md` (shared rules; `CLAUDE.md` imports it), `.githooks/` (secret scan, review gate),
`scripts/review.sh`, `scripts/worktree.sh`. Skips anything that exists; leaves husky setups alone and tells you how to chain.

## What happens

| Action | Result |
|---|---|
| Read/edit `.env`, keys, `~/.ssh`, auth files | **Denied** (`.env.example` is fine) |
| `sudo`, force push, `--no-verify`, `rm -rf /`, `curl \| sh`, changing `GOV_*` or hook config | **Denied** |
| Push to `main`/`master`/`prod`/`release*`, deploy, publish, prod migration, `gh pr merge`, `reset --hard`, `rm -rf` outside the project, destructive SQL, ssh | **Asks you** |
| Edit governance files (`.githooks/`, `settings.json`) | **Asks you** |
| Commit with a secret file or credential-looking line | **Blocked** by `pre-commit` |
| Agent push to a protected branch without an APPROVE from every reviewer (Codex, Antigravity) for that commit | **Blocked** by `pre-push` |
| Every tool call | Logged to `~/.claude/governed/audit/YYYY-MM-DD.jsonl`, credentials masked |

## Daily use

```bash
scripts/worktree.sh claude add-login   # isolated branch + folder for one agent
scripts/lanes.sh start claude:separator codex:charmap   # parallel lanes (max 5); then status / overlap / land
# ...build in Claude Code, commit...
# in Claude Code: "use the security-checker subagent", then "use the tester subagent"
scripts/review.sh                      # Codex + Antigravity review the diff read-only, one verdict each
scripts/audit.sh                       # what was blocked or sent to you today
scripts/audit.sh summary               # tool calls by agent and tool
```

## When Claude hits its usage limit: hand off to Codex

Nothing to set up per project. After install:

1. **Claude keeps a note current.** A `Stop` hook saves the task (your recent prompts, Claude's last message, branch, uncommitted
   files) after every turn. A `StopFailure` hook (`rate_limit`, `billing_error`) marks the limit and shows a macOS notification.
2. **You run one command**, in the project folder: `handoff` (`handoff "also fix X"`, `--print` to preview, `--exec` for headless).
   It refuses if Claude looks like it is still running (`--force` overrides), moves off `main`/`master` onto `agent/codex/handoff-*`
   (uncommitted work comes along), removes Codex from the reviewer list, and starts Codex with the note.
3. **Codex runs under the same rules**: `guard-codex.sh` (ask-class commands become denials Codex relays to you, because Codex hooks
   cannot ask), the audit log, `workspace-write` sandbox, the git hooks.
4. **When Claude comes back**, a `SessionStart` hook briefs it: Codex's commits, the diff since the handoff, uncommitted files, and
   Codex's last message. Then ownership returns to Claude. Nothing is injected if Codex did not work in that repo.

**Before the limit (default 95%).** Claude Code exposes plan usage only to the status line, so install adds a small one
(`5h 72% · 7d 41%`, amber from 80%, red at the threshold). The first time the 5-hour or 7-day window crosses `GOV_HANDOFF_THRESHOLD`
it saves the handoff note (status `near_limit`, so `handoff` works without `--force`) and sends a notification. On your next prompt a
`UserPromptSubmit` hook asks Claude to say so in one sentence and propose finishing the step and handing off; once per session per
window. Change the threshold in the `env` block of `~/.claude/settings.json`. Needs a Pro/Max/Ultra plan; API-key users get no usage data.
An existing `statusLine` of yours is never replaced: have it call `hooks/statusline.sh` with the same stdin.

First-time step: Codex runs a hook only after you trust it. Start `codex`, type `/hooks`, and trust the governed-agents entries.
`handoff` warns you until the hooks have run at least once.

Every hook exits 0 and writes atomically, so a failure cannot break a Claude or Codex session. `scripts/install-global.sh --uninstall`
removes everything and restores both config files exactly.

## Review panels: who reviews, and through which lens

A reviewer is `tool` or `tool:lens`. Tools: `codex`, `agy`, `claude` (a separate headless Claude session with no tools: it reads only the diff). Built-in lenses: `engineering`, `design`, `security`, `tests`.

```
scripts/review.sh --with codex:design,claude:engineering origin/main   # a one-off panel
```

For a standing panel, list extra reviewers in `.governed/reviewers` (one per line or comma-separated, `#` comments):

```
claude:engineering
codex:design
```

Rules, all stricter-only:
- **Additive.** Required reviewers = the global list (`GOV_REVIEWERS`, default `codex,agy`) plus the project file. A project can add reviewers, never remove one. To change the global list, edit the `GOV_REVIEWERS` entry in `~/.claude/settings.json` yourself.
- **Read from the base.** The project file and any lens override (`scripts/lenses/<lens>.md`) come from the commit you are comparing against, never from the change under review, so a change cannot edit its own reviewers. A new panel takes effect after you accept it.
- **The push gate asks for the same verdicts.** `pre-push` requires an APPROVE for every panel member, including lens reviewers (`codex.design` is the file-name form of `codex:design`).
- **Claude reviewing Claude's work is less independent** than Codex or agy (same model family, fresh context and a lens). Use it as an extra lens, not as a replacement for a different vendor.

## Parallel lanes (max 5)

`scripts/lanes.sh start claude:feature-a codex:feature-b` creates one worktree and branch per lane. `run codex:<task> <prompt-file>` runs a Codex lane headless; it can commit on its own branch but cannot change `.git/config` or hooks. `status` and `overlap` show progress and files two lanes both changed. `land <lane>...` lands lanes one at a time: rebase on the target, run the tests (auto-detects npm, swift, cargo, go, pytest, or set `GOV_TEST_CMD`), review the rebased result, fast-forward locally. A conflict stops the landing and leaves the lane clean. Nothing is pushed.

## Limits (read these)

- A running Claude session cannot be moved into Codex mid-conversation. The handoff starts a new Codex session from the note.
  The note is only as good as what the hooks saw: git state is always exact; the task description comes from your last prompts.

- Local enforcement. An agent with shell access can in principle edit hook files with a shell redirect; the guard asks on the
  Edit/Write tools and denies hook-config commands, but it does not parse every shell trick. Branch protection and required
  reviews on the git host are the real backstop. Add them for anything that matters.
- `GOV_AGENT=1` only applies to Claude Code shells. Codex and Antigravity are reviewers here; used as builders they are covered by
  `AGENTS.md` instructions, the shared git hooks (secret scan always; review gate only when `GOV_AGENT=1`) and their own
  sandboxes, not by this guard.
- Antigravity reviews in `--mode plan` and sees only the diff in its prompt (headless plan mode denies commands). Its `--sandbox`
  flag alone does NOT stop file writes; I tested it.
- The guard is regex-based: it will occasionally ask when it needn't, and can miss an unusual spelling of a dangerous command.
- **The hooks fail open.** If `jq` is missing or a hook crashes, the call proceeds (and is still audited). That is deliberate: a bug in
  a hook must not brick your session. Agentric does the opposite (its gate retries forever and denies when unreachable); that is
  safer for unattended agents and worse for interactive work. Pick per use.
- **The guard only sees tools in its matcher** (`Bash`, `Monitor`, file tools, `Grep`/`Glob`). A tool Claude Code adds later that
  runs commands will be allowed until added here, though the audit log (matcher: everything) still records it. Re-check the
  matcher after Claude Code upgrades. (Agentric shipped with exactly this gap for `Monitor`.)
- Humans in their own terminal are not gated by `pre-push`.

## Tests

`bash tests/run-all.sh` runs every suite (about 190 checks): guards, handoff, usage thresholds, slots, the install/uninstall round trip, the push gate, worktree reviews, lanes and panels. They use stub reviewers and temp directories, so they cost no quota and touch none of your real settings.

## Duel: Claude and Codex on the same task

`scripts/duel.sh run <task> <prompt-file>` runs both in parallel in separate worktrees, commits and tests each result, then three judges (claude, codex, agy) compare the two diffs labelled A and B in random order, without tool names. `pick <task> claude|codex` lands the winner through the full gate (rebase, tests, review panel) and removes both lanes; `drop <task>` discards both. Nothing lands on its own. Judges tend to favour their own tool's style even when blind, so read the diffs and treat the vote as advice. Costs about two agent runs plus three judge runs per duel, so use it for tasks where the best approach is unclear.
