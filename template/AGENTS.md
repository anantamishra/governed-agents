# Agent rules

Shared by every coding agent in this repo (Claude Code, Codex, Cursor Agent, Antigravity).
Fill in the project section; leave the governance section as is.

## Project

- What this is: <one line>
- Stack: <e.g. Next.js 15, Prisma, Postgres>
- Install / dev / build: `<cmd>` / `<cmd>` / `<cmd>`
- Test / lint / typecheck: `<cmd>` / `<cmd>` / `<cmd>`
- Do not touch without asking: <migrations, billing code, generated files>

## Roles

| Role | Tool | Can | Cannot |
|---|---|---|---|
| Builder | Claude Code | Edit source, run build/test, commit on its own branch | Push to a protected branch, deploy, merge |
| Reviewers | Codex and Antigravity (`scripts/review.sh`) | Read the diff, return a verdict each | Edit anything |
| Security checker | `security-checker` subagent | Read the diff, report findings | Edit anything |
| Tester | `tester` subagent | Add and run tests | Change source to make tests pass |

## Governance

1. Work on a branch named `agent/<tool>/<task>`. Never commit to `main`/`master`. For parallel agents use `scripts/worktree.sh`.
2. Protected branches (`main`, `master`, `production`, `prod`, `release*`) change only through a reviewed merge that a human approves.
3. Before asking for a merge: tests pass, `security-checker` reports PASS, and `scripts/review.sh` shows every reviewer approving the final commit. Any new commit needs a new review.
4. Never read, print, copy, or commit secrets: `.env*` (except `.env.example`), keys, tokens, `~/.ssh`, `~/.aws`, auth files. If you need a value, ask the human.
5. Never deploy, publish, run production migrations, merge a PR, or delete remote data. Ask the human to do it.
6. Never skip hooks (`--no-verify`), change git hook config, edit the governance files (`.githooks/`, `.claude/settings*.json`), or set `GOV_*` environment variables.
7. Prefer the smallest change that solves the task. No drive-by refactors. State what you changed and what you did not verify.
8. When blocked by a guard, stop and tell the human what you needed. Do not look for a way around it.
9. At most 5 agents run in parallel (subagents, Codex runs and reviewers together; `GOV_MAX_PARALLEL`). Check `slots.sh count` before launching a background agent, register it with `slots.sh acquire subagent <agentId>`, and wait for a free slot instead of exceeding the cap.

Every tool call is written to the audit log at `~/.claude/governed/audit/`.
