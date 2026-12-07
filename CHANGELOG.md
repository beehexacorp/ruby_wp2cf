# Changelog

## Unreleased

- `test/export-parity.sh` is fully offline: all HTTP goes to a closed local proxy port and the saved `public/` is reused, so it never contacts the site the workspace came from.
- HTTP reads `http_proxy` / `https_proxy` / `all_proxy` / `no_proxy` like curl; through a proxy the target host is no longer resolved locally (no DNS lookup).

## 0.1.0 (early)

- First Ruby edition, covering survey and WordPress detection, REST and crawl export, Worker scaffolding, static build, URL verification, visual comparison and the Wrangler deployment command.
- Shared CLI, workspace formats and configuration with the PHP edition.
- Added reproducible sample comparison, byte-level build parity and full-crawl tests.
- Byte-identical output with php_wp2cf 0.1.3: Lexbor-like selectors (no `<template>` content, case-insensitive `rel`/`type`), PHP `json_encode` layout, `html_entity_decode`, `trim` and Unicode `\s` rules, `decoded_path`, crawl root from the redirected home URL, alias detection with image/link refs, file-name collisions, a direct port of verify, compare sampling with PHP `mt_rand(7)` and stable sorts.
- Output folders are replaced like PHP does (no `*.previous-*` copies).
- `bin/wp2cf` finds Ruby outside `PATH` (snap, rbenv, mise) or uses `WP2CF_RUBY`.
- New tests: `pipeline-parity.sh` (rich fixture, full + sample) and `export-parity.sh` (saved workspace, offline re-export).
