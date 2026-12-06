#!/usr/bin/env bash
# Re-run export (from the saved raw HTML, no crawl), scaffold and build with both editions on copies of one existing
# workspace, and report every difference in content/, public/ and dist/. Removes live-site drift from the comparison:
# both editions read the same crawled pages. Sample workspaces still ask the REST API for a few records.
# Usage: test/export-parity.sh <workspace>
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
php_repo=${PHP_WP2CF_REPO:-"$root/../php_wp2cf"}
src=${1:?usage: export-parity.sh <workspace>}
[ -f "$src/migration/crawl.json" ] || { echo "$src has no migration/crawl.json"; exit 2; }
work=$(mktemp -d "${TMPDIR:-/tmp}/wp2cf-export-parity.XXXXXXXX")
mode=$(python3 -c 'import json,sys; print("--sample" if json.load(open(sys.argv[1])).get("sample") else "")' "$src/migration/crawl.json")
export WP2CF_CONFIG=/dev/null PUBLIC_PREVIEW=0
for e in ruby php; do
  mkdir -p "$work/$e"; cp -a "$src/migration" "$work/$e/"
  bin="$root/bin/wp2cf"; [ "$e" = php ] && bin="$php_repo/bin/wp2cf"
  "$bin" export --out "$work/$e" --no-crawl $mode > "$work/$e.export.log" 2>&1
  "$bin" scaffold --out "$work/$e" > /dev/null 2>&1
  "$bin" build --out "$work/$e" > /dev/null 2>&1
done
printf 'Workspaces in %s\n' "$work"
fail=0
for d in content public dist; do
  if diff -r -I '"exportedAt"' "$work/php/$d" "$work/ruby/$d" > "$work/$d.diff"; then
    printf '%-7s identical (%s files)\n' "$d" "$(find "$work/ruby/$d" -type f | wc -l)"
  else printf '%-7s DIFFERENT — see %s\n' "$d" "$work/$d.diff"; head -20 "$work/$d.diff" | cut -c1-200; fail=1; fi
done
[ "$fail" = 0 ] && echo "PASS: identical export, scaffold and build." || { echo "FAIL"; exit 1; }
