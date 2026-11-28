#!/usr/bin/env bash
# Shared helpers for the governed-agents hooks. Sourced, never executed.

GOV_HOME="${GOV_HOME:-$HOME/.claude/governed}"
GOV_AUDIT_DIR="$GOV_HOME/audit"
GOV_PROTECTED_BRANCHES='main|master|production|prod|release.*'

gov_ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# Mask anything that looks like a credential before it reaches the audit log.
gov_redact() {
  sed -E \
    -e 's/(sk-ant-|sk-|ghp_|gho_|github_pat_|xox[baprs]-)[A-Za-z0-9_-]{12,}/\1***REDACTED***/g' \
    -e 's/AKIA[0-9A-Z]{16}/AKIA***REDACTED***/g' \
    -e 's/AIza[0-9A-Za-z_-]{30,}/AIza***REDACTED***/g' \
    -e 's/(Bearer[[:space:]]+)[A-Za-z0-9._~+\/-]{16,}/\1***REDACTED***/g' \
    -e 's/((api[_-]?key|secret|token|passw(or)?d)[[:space:]]*[=:][[:space:]]*)[^[:space:]"'"'"']+/\1***REDACTED***/Ig'
}

# gov_log <json-object-string>: append one line to today's audit file.
gov_log() {
  mkdir -p "$GOV_AUDIT_DIR" 2>/dev/null || return 0
  printf '%s\n' "$1" >>"$GOV_AUDIT_DIR/$(date +%F).jsonl" 2>/dev/null || true
}

# True when the path points at a credential or secret store.
# .env.example / .sample / .template / .dist are allowed.
gov_is_secret_path() {
  local p="${1//\"/}"
  p="${p//\'/}"
  local base="${p##*/}"
  case "$base" in
    .env.example | .env.sample | .env.template | .env.dist) return 1 ;;
    .env | .env.* | *.pem | *.p12 | *.pfx | id_rsa | id_rsa.* | id_ed25519 | id_ed25519.* | id_ecdsa | id_ecdsa.* | .netrc | .npmrc | credentials.json | .credentials.json | jetski-standalone-oauth-token | oauth_creds.json)
      case "$base" in *.pub) return 1 ;; esac
      return 0
      ;;
  esac
  case "$p" in
    */.ssh/* | .ssh/* | */.aws/* | .aws/* | */.gnupg/* | .gnupg/* | */.config/gh/* | */.codex/auth.json | */.docker/config.json) return 0 ;;
  esac
  return 1
}

# Resolve the repo directory a git command acts on: -C <dir> if given, else cwd.
gov_git_dir() {
  local cmd="$1" cwd="$2"
  if [[ "$cmd" =~ git[[:space:]]+-C[[:space:]]+(\"[^\"]+\"|\'[^\']+\'|[^[:space:]]+) ]]; then
    local d="${BASH_REMATCH[1]}"
    d="${d#[\"\']}"
    d="${d%[\"\']}"
    printf '%s' "$d"
  else
    printf '%s' "$cwd"
  fi
}
