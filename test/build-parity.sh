#!/usr/bin/env bash
# Run both static generators on the same exported workspace and report every difference.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
php_repo=${PHP_WP2CF_REPO:-"$root/../php_wp2cf"}
work=$(mktemp -d "${TMPDIR:-/tmp}/wp2cf-build-parity.XXXXXXXX")
mkdir -p "$work/input/content/"{pages,_data} "$work/input/public/wp-content/test"
input=${1:-"$work/input"}
if [[ $# == 0 ]]; then
  cat > "$input/content/_data/site.json" <<'JSON'
{"name":"Fixture & Co","description":"A test site","origin":"https://example.invalid","lang":"en","basePath":"/"}
JSON
  cat > "$input/content/_data/shells.json" <<'JSON'
{"theme":{"before":"<nav><ul><li class=\"nav\"><a href=\"/\">Home</a></li></ul></nav><main><h1><!--WP2CF-TITLE--></h1>","after":"</main>"}}
JSON
  cat > "$input/content/_data/fragments.json" <<'JSON'
{"css":"<link rel=\"stylesheet\" href=\"/wp-content/test/style.css\">","script":"<script>window.fixture=true</script>"}
JSON
  cat > "$input/content/pages/home.html" <<'HTML'
---
permalink: "/"
kind: "page"
title: "Xin chào & welcome"
head: ["css"]
foot: ["script"]
shell: "theme"
queryAliases: {"paged=2":"/page/2/"}
---
<p>Fixture body.</p>
HTML
  cat > "$input/content/pages/post.html" <<'HTML'
---
permalink: "/bài-viết/"
kind: "post"
title: "Fixture article"
date: "2026-06-01T13:10:00Z"
excerpt: "A & B"
modified: "2026-06-02T13:10:00Z"
seo: "<title>Article</title>"
bodyClass: "single-post"
fullBody: true
---
<article>Fixture post.</article>
HTML
  printf 'body { color: black; }\n' > "$input/public/wp-content/test/style.css"
  printf '/old / 301\n' > "$input/public/_redirects"
fi
for lang in ruby php; do
  mkdir -p "$work/$lang"
  cp -a "$input/content" "$input/public" "$work/$lang/"
done
export WP2CF_CONFIG=/dev/null PUBLIC_PREVIEW=0
"$root/bin/wp2cf" build --out "$work/ruby" --preview
"$php_repo/bin/wp2cf" build --out "$work/php" --preview
printf 'Build comparison in %s\n' "$work"
diff -ru "$work/php/dist" "$work/ruby/dist"
printf 'PASS: %s output files match byte for byte.\n' "$(find "$work/ruby/dist" -type f | wc -l)"
