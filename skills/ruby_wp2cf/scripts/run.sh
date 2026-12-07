#!/usr/bin/env bash
set -euo pipefail
cfg="${WP2CF_CONFIG:-$HOME/.config/wp2cf/env}"
if [[ -f "$cfg" ]]; then set -a; source "$cfg"; set +a; fi
B="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
URL="${1:?usage: wp2cf migrate <url> [workspace] [--full]}"; shift
ruby -e 'abort "wp2cf needs Ruby 3.3+" if (RUBY_VERSION.split(".").map(&:to_i).first(2) <=> [3, 3]) < 0; require "nokogiri"'
SITE_HOST=$(ruby -r "$B/../lib/util" -e 'u = ARGV[0]; u = "https://#{u}" unless u.match?(%r{\Ahttps?://}i); h = url_host(u).to_s.sub(/\Awww\./, ""); abort "invalid URL" unless h.match?(/\A[a-z0-9][a-z0-9.-]*\z/i); print h' "$URL")
WS="${WP2CF_WORKSPACE:-$PWD/wp2cf-sites}/$SITE_HOST"
if (($#)) && [[ "$1" != --* ]]; then WS="$1"; shift; fi
MODE=(--sample); EXPORT_ARGS=()
for arg; do if [[ "$arg" == --full ]]; then MODE=(); else EXPORT_ARGS+=("$arg"); fi; done
mkdir -p "$WS"
WS="$(cd "$WS" && pwd)"
# survey first: it checks that the site is WordPress; exit 3 = not WordPress (report already printed), stop here
SURVEY_RC=0; ruby "$B/survey.rb" "$URL" --out "$WS" > /dev/null || SURVEY_RC=$?
if [[ "$SURVEY_RC" == 3 ]]; then exit 3; elif [[ "$SURVEY_RC" != 0 ]]; then echo "[wp2cf] survey failed (exit $SURVEY_RC)"; exit "$SURVEY_RC"; fi
ruby "$B/export.rb" --out "$WS" "${MODE[@]}" "${EXPORT_ARGS[@]}"
ruby "$B/scaffold.rb" --out "$WS" > "$WS/migration/scaffold.json"
cat "$WS/migration/scaffold.json" >&2
ruby "$B/build.rb" --out "$WS" > "$WS/migration/build.log" 2>&1 || { tail -30 "$WS/migration/build.log"; exit 1; }
ruby "$B/verify.rb" --out "$WS" >/dev/null || echo '[wp2cf] verify reported problems (migration/verify.json)' >&2
if [[ "${WP2CF_NO_COMPARE:-}" != 1 ]]; then
  PORT_FILE=$(mktemp)
  ruby "$B/serve.rb" "$WS/dist" "$PORT_FILE" > "$WS/migration/ruby-server.log" 2>&1 & SRV=$!
  trap 'kill "$SRV" 2>/dev/null || true' EXIT
  for _ in {1..100}; do [[ -s "$PORT_FILE" ]] && break; sleep .05; done
  if [[ -s "$PORT_FILE" ]]; then
    ruby "$B/compare.rb" --out "$WS" --target "http://127.0.0.1:$(cat "$PORT_FILE")" --n 12 >/dev/null ||
      echo '[wp2cf] compare failed or skipped' >&2
  else
    echo '[wp2cf] local compare server failed (migration/ruby-server.log)' >&2
  fi
  kill "$SRV" 2>/dev/null || true
fi
PREVIEW=""
if [[ "${WP2CF_NO_DEPLOY:-}" != 1 ]]; then
  if [[ -n "${CLOUDFLARE_API_TOKEN:-}" ]] || npx --yes wrangler@4 whoami 2>/dev/null | grep -q 'associated with'; then
    if bash "$B/deploy.sh" "$WS" preview > "$WS/migration/deploy.log" 2>&1; then
      PREVIEW=$(ruby -rjson -e 's = JSON.parse(File.read(ARGV[0])); puts(s["previewUrl"] || File.read(ARGV[1])[%r{https://[^\s]+\.workers\.dev}])' "$WS/migration/scaffold.json" "$WS/migration/deploy.log")
    else
      echo '[wp2cf] preview deploy failed (migration/deploy.log)' >&2
    fi
  else
    echo '[wp2cf] no Cloudflare credentials — skipped deploy' >&2
  fi
fi
ruby "$B/summary.rb" "$WS" "$PREVIEW"
