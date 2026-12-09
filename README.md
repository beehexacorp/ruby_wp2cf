# wp2cf (Ruby edition)

**wp2cf** migrates a public WordPress site to static HTML on Cloudflare Workers. The Ruby edition uses Ruby 3.3+, Net::HTTP and Nokogiri. It has its own static generator, with no Rails or Astro.

Give it a URL. It keeps **every old URL**, downloads all media and theme assets, rebuilds each page as plain HTML that the original theme CSS still styles, checks URL coverage, compares the result with the live site pixel by pixel, and deploys a **noindex preview**. Going live is always a separate, deliberate step.

It is also a [Claude Code](https://claude.com/claude-code) skill, so an AI agent can run and supervise a migration.

> **Status: early (0.1.0).** Output is byte-identical to [php_wp2cf](https://github.com/beehexacorp/php_wp2cf) 0.1.3 on the test fixtures and on a saved workspace of a real Bricks site (see [Tests](#tests)). More real themes and plugins still need validation.

## Results

Sample run (3 pages) on the rich local fixture (`test/pipeline-parity.sh`, Playwright screenshots, desktop + mobile):

| Edition | URL coverage | Average visual diff | Comparisons |
| :-- | :-- | :-- | :-- |
| Ruby (this repo) | 100% (3/3) | 0.00% | 6 |
| PHP (php_wp2cf 0.1.3) | 100% (3/3) | 0.00% | 6 |

`content/`, `public/` and `dist/` are byte-identical between the two editions in full and sample mode, and so are the
`migration/*.json` reports (apart from timestamps).

## Names

| What | Name |
| :-- | :-- |
| Command line | `wp2cf` |
| Ruby distribution | Source checkout (no published gem) |
| Claude Code skill | `ruby_wp2cf` (type `/ruby_wp2cf <url>`) |
| Repository | `beehexacorp/ruby_wp2cf` |

The skill is called `ruby_wp2cf` so it does not clash with the Node/Astro skill `wp2cf`. The Ruby and PHP editions read the same config file and environment variables (`~/.config/wp2cf/env`, `WP2CF_*`).

## Why

- WordPress hosting is a recurring cost and a security chore for sites that rarely change.
- A static site on Cloudflare is fast and cheap, and has no PHP or database to patch.
- Rebuilding a theme by hand is slow and changes the look. wp2cf keeps the original HTML and CSS.

## Requirements

- Ruby 3.3+, Nokogiri (the only application gem) and Bash. `bin/wp2cf` also finds a Ruby that is not on `PATH` in `/snap/bin`, `/usr/local/bin`, rbenv or mise shims; set `WP2CF_RUBY=/path/to/ruby` to pick one.
- Node and Playwright for scrolling screenshots, or Chrome/Chromium for the non-scrolling fallback.
- Node with npx and existing Cloudflare credentials only for deployment.

### How it differs from php_wp2cf and wp2cf

- **php_wp2cf** is the reference: this edition is a line-by-line port of its scripts and writes the same files byte for byte. PHP uses curl, `Dom\HTMLDocument` (Lexbor) and GD; Ruby uses Net::HTTP, Nokogiri's HTML5 parser and a small pure-Ruby PNG reader/writer for the pixel diff.
- **wp2cf** (the original) builds with Node and Astro. Here Node is only used for Wrangler (deploy) and the Playwright screenshot helper `scripts/shot.mjs`.
- What it takes to match PHP byte for byte is in `lib/util.rb`: an HTML serializer that writes like PHP 8.4+ Dom, selectors that follow Lexbor (no `<template>` content, case-insensitive `rel`/`type` values), a `json_encode`-compatible encoder, PHP's `html_entity_decode`, `trim` and `/u` whitespace rules, and PHP's `mt_rand` for the compare sample.

### Why Nokogiri

Ruby's standard library has no HTML5 parser (REXML is XML only). Splitting pages into shell and content needs the same tree a browser — and PHP's Lexbor parser — builds from real-world, often invalid markup. Nokogiri ships gumbo, a spec-compliant HTML5 parser, plus CSS selectors. It is the only gem; HTTP, JSON, zlib (PNG) and threads come from the standard library.

## Install

```bash
gem install nokogiri
git clone https://github.com/beehexacorp/ruby_wp2cf.git
export PATH="$PWD/ruby_wp2cf/bin:$PATH"
wp2cf --version

mkdir -p ~/.claude/skills
ln -s "$PWD/ruby_wp2cf/skills/ruby_wp2cf" ~/.claude/skills/ruby_wp2cf
```

The symlink makes the skill available as `/ruby_wp2cf <url>` in Claude Code; `git pull` in the checkout updates it.

The agent instructions are in [the skill](skills/ruby_wp2cf/SKILL.md).

## Quick start

```bash
WP2CF_NO_DEPLOY=1 wp2cf migrate https://example.com ./example        # local sample
WP2CF_NO_DEPLOY=1 wp2cf migrate https://example.com ./example --full
```

A run is a **sample of 3 pages** by default, so you can look at the result before migrating everything.

## Commands

| Command | Result |
| :-- | :-- |
| `wp2cf migrate <url> [workspace] [--full]` | the whole pipeline below |
| `wp2cf survey <url> --out <ws>` | WordPress check (exit 3 and a report if the site is not WordPress), REST availability, counts, theme, plugins, sitemaps, risks |
| `wp2cf export --out <ws>` | REST API + full crawl, assets downloaded to the same paths |
| `wp2cf scaffold --out <ws>` | `wrangler.jsonc`, `_redirects`, `_headers` |
| `wp2cf build --out <ws> [--preview]` | `dist/` with pages, `sitemap.xml`, `feed.xml`, `404.html` |
| `wp2cf verify --out <ws>` | URL coverage, broken links, empty files, 25 MB limit |
| `wp2cf compare --out <ws> --target <url>` | old / new / diff PNGs and a ranked report |
| `wp2cf deploy <ws> preview\|production` | deploy with wrangler |
| `wp2cf summary <ws>` | JSON summary of a run |

## Configuration

Optional file `~/.config/wp2cf/env` (override with `WP2CF_CONFIG`, or set the variables in your shell). Leave preview zone unset and preview routes empty for workers.dev only.

| Variable | Meaning |
| :-- | :-- |
| `CLOUDFLARE_API_TOKEN`, `CLOUDFLARE_ACCOUNT_ID` | deploy credentials (or run `npx wrangler login`) |
| `WP2CF_PREVIEW_ZONE` | preview at `https://<site-slug>.<zone>` |
| `WP2CF_WORKSPACE` | workspace folder (default `$PWD/wp2cf-sites`) |
| `WP2CF_NO_DEPLOY=1`, `WP2CF_NO_COMPARE=1` | skip the deploy or the visual compare |
| `WP2CF_NO_PLAYWRIGHT=1`, `WP2CF_CHROME` | force the Chrome fallback, or pick the binary |

## How it works

Everything stays in the workspace as plain files:

- `content/`: one HTML file per URL with JSON frontmatter. Edit `content/pages/*.html`, then run `wp2cf build` again.
- `public/`: downloaded assets at their original paths, so `/wp-content/uploads/...` still resolves.
- `dist/`: the build the Worker serves.
- `migration/`: survey, crawl, verify and compare results.

Design choices:

- **HTML, not Markdown.** The original theme CSS still applies, so the site looks the same without theming.
- **Shells** (header, sidebar, footer) are found by diffing pages of one template and stored once.
- **Fragments** (stylesheets, inline styles, scripts) are deduplicated. Comment, form, captcha and stats scripts are dropped.
- **Large files** over 25 MB (the Workers limit) stay on the origin and are listed.
- **Query-string pagination** (`?paged=2`, `?query-9-page=2`) is crawled and exported as static pages.

## Limits

A static site cannot do everything WordPress did. The tool flags these instead of hiding them:

- Forms, site search and new comments need a replacement (a Worker endpoint, a form service, client-side search).
- WooCommerce cart and checkout, memberships and logins cannot be migrated.
- Listing pages (blog, category, tag, pagination) are snapshots.
- Pages reachable only through JavaScript (infinite scroll, `admin-ajax`), or with no link, sitemap entry or REST record, are missed.
- Without the REST API only the crawl is used, so dates and categories are missing.

100% URL coverage only covers URLs the crawler found. Compare REST counts, listings and sitemaps with the live site before calling a full run done.

## Tests

All tests run on loopback fixtures served by Python 3 and never deploy. Set `PHP_WP2CF_REPO` if the PHP checkout is not at `../php_wp2cf`.

| Test | What it checks |
| :-- | :-- |
| `test/pipeline-parity.sh` | full and sample migrations of both editions on the rich fixture (`test/fixture.py --rich`: Vietnamese percent-encoded URLs, entities, nbsp, inline SVG with xlink, `<template>`, `<noscript>`, srcset, relative images, forms, `?paged=2` / `?query-9-page=2` links, a Vietnamese page with a pagination alias); diffs `content/`, `public/`, `dist/` and prints the results table. `WP2CF_NO_COMPARE=1` skips screenshots. |
| `test/export-parity.sh <workspace>` | re-runs export `--no-crawl`, scaffold and build of both editions on copies of a saved workspace (raw HTML kept in `migration/raw`), so live-site drift is excluded. Fully offline: all HTTP goes to a closed local proxy port (REST lookups and asset downloads fail the same way in both editions) and the saved `public/` is reused; it never contacts the site the workspace came from. |
| `test/build-parity.sh [workspace]` | builds identical input with both editions (small fixture by default). |
| `test/sample-parity.sh` | both sample migrations with the visual compare, then build parity. |
| `test/full-smoke.sh` | full crawl, nested CSS assets, query pagination and non-WordPress rejection (exit 3). |

Last results: pipeline parity identical in full (12 content / 10 public / 21 dist files) and sample mode (7 / 9 / 15);
export parity on a saved sample workspace of a real Bricks site identical (7 content / 163 public / 169 dist files).

## Responsible use

Only migrate sites you own or are authorised to migrate. Be gentle with small hosts (`--concurrency 2`).

## Contributing

Issues and pull requests are welcome. Say which site type you tested on (theme, page builder, plugins) and attach the relevant part of `migration/verify.json` or `migration/compare/report.json`. Do not include private site data.

## Credits and licence

Built by [Beehexa](https://www.beehexa.com/). The Node/Astro edition is wp2cf. Questions: hello@beehexa.com.

[MIT](LICENSE)

## Read more on beehexa.com

- [We Moved a 216-Page WordPress Site to Static: Full Results](https://www.beehexa.com/blog/wordpress-to-static-benchmark/), the benchmark behind the numbers
- [Convert WordPress to a Static Site: 4 Methods Compared](https://www.beehexa.com/blog/wordpress-to-static-site/)
- [How to Migrate a WordPress Site to a New Host, or to a Static Site](https://www.beehexa.com/blog/migrate-wordpress-site/)
- [About this edition and the other wp2cf editions](https://www.beehexa.com/resources/open-source/ruby_wp2cf/)
