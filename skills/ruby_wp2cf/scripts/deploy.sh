#!/usr/bin/env bash
# Deploy a wp2cf workspace. Usage: deploy.sh <workspace> preview|production [extra wrangler args, e.g. --dry-run]
#   preview    → Worker <name>-preview on <name>-preview.<your-subdomain>.workers.dev, noindex (no DNS change)
#   production → Worker <name>; only after the site owner approves. Add custom-domain routes to wrangler.jsonc first.
# Auth: CLOUDFLARE_API_TOKEN (+ CLOUDFLARE_ACCOUNT_ID if the token sees several accounts), or `npx wrangler login`.
# wrangler is the one Node tool needed (Cloudflare ships no Ruby deploy tool); npx fetches it on first use.
set -euo pipefail
[ -f "${WP2CF_CONFIG:-$HOME/.config/wp2cf/env}" ] && set -a && . "${WP2CF_CONFIG:-$HOME/.config/wp2cf/env}" && set +a
WS="${1:?workspace}"; TARGET="${2:?preview|production}"; shift 2
case "$TARGET" in preview|production) ;; *) echo "target must be preview or production (got: $TARGET)"; exit 2 ;; esac
B="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$WS"
ruby "$B/scaffold.rb" --out . > migration/scaffold.json   # refresh wrangler.jsonc (preview domain from config)
if [ "$TARGET" = preview ]; then ruby "$B/build.rb" --out . --preview > /dev/null; else ruby "$B/build.rb" --out . > /dev/null; fi
STRICT=(); [ "$TARGET" = production ] && STRICT=(--strict-links)  # broken internal links block production only
ruby "$B/verify.rb" --out . ${STRICT[@]+"${STRICT[@]}"} > /dev/null || { echo "verify failed — fix before deploying (see migration/verify.json)"; exit 1; }
export NODE_OPTIONS="${NODE_OPTIONS:-} --dns-result-order=ipv4first"
if [ "$TARGET" = preview ]; then
  npx --yes wrangler@4 deploy --env preview "$@"
else
  npx --yes wrangler@4 deploy --env="" "$@"
fi
