#!/usr/bin/env bash
# Run every suite; exit 1 if any check prints FAIL. Suites use stub reviewers and temp directories: no quota, no network.
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
rc=0; total=0
for t in "$here"/*.sh; do
  [ "$(basename "$t")" = run-all.sh ] && continue
  out=$(bash "$t" 2>&1 </dev/null); ok=$(printf '%s\n' "$out" | grep -c '^ok'); bad=$(printf '%s\n' "$out" | grep -c '^FAIL')
  printf '%-18s ok=%-3s FAIL=%s\n' "$(basename "$t")" "$ok" "$bad"
  total=$((total + ok)); [ "$bad" -eq 0 ] || { rc=1; printf '%s\n' "$out" | grep '^FAIL' | sed 's/^/    /'; }
done
echo "total ok: $total"; exit $rc
