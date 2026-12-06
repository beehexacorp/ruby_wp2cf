# wp2cf (Ruby edition)

**wp2cf** migrates a public WordPress site to static HTML on Cloudflare Workers. The Ruby edition uses Ruby 3.3+, Net::HTTP and Nokogiri. It has its own static generator, with no Rails or Astro.

Give it a URL. It keeps **every old URL**, downloads all media and theme assets, rebuilds each page as plain HTML that the original theme CSS still styles, checks URL coverage, compares the result with the live site pixel by pixel, and deploys a **noindex preview**. Going live is always a separate, deliberate step.

It is also a [Claude Code](https://claude.com/claude-code) skill, so an AI agent can run and supervise a migration.

> **Status: early (0.1.0).** Local fixtures cover sample and full migrations. Real themes and plugins still need validation.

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

- Ruby 3.3+, Nokogiri (the only application gem) and Bash.
- Node and Playwright for scrolling screenshots, or Chrome/Chromium for the non-scrolling fallback.
- Node with npx and existing Cloudflare credentials only for deployment.

[php_wp2cf](https://github.com/beehexacorp/php_wp2cf) uses PHP and GD. Ruby uses Net::HTTP, Nokogiri's HTML5 parser and a Ruby PNG pixel diff. Both use their own static generator and compatible pipeline formats. The original [wp2cf](https://github.com/beehexacorp/wp2cf) uses Node and Astro to build. Here Node is only used for Wrangler and the Playwright screenshot helper.

## Install

```bash
gem install nokogiri
git clone https://github.com/beehexacorp/ruby_wp2cf.git
export PATH="$PWD/ruby_wp2cf/bin:$PATH"
wp2cf --version

mkdir -p ~/.claude/skills
ln -s "$PWD/ruby_wp2cf/skills/ruby_wp2cf" ~/.claude/skills/ruby_wp2cf
```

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

`test/build-parity.sh [exported-workspace]` builds identical input with Ruby and PHP and reports any differences in the entire output tree. It uses a small fixture when no workspace is given. Set `PHP_WP2CF_REPO` if the PHP checkout is not at `../php_wp2cf`.

`test/sample-parity.sh` compares both sample migrations on a loopback fixture without deployment. `test/full-smoke.sh` covers full crawl, nested assets, query pagination and non-WordPress rejection. These tests use Python 3 to serve the fixture.

Rebuilds and re-exports keep the replaced output directories as `*.previous-*` siblings rather than deleting them. The exact shell split can differ across HTML parsers even when rendered output agrees.

## Responsible use

Only migrate sites you own or are authorised to migrate. Be gentle with small hosts (`--concurrency 2`).

## Contributing

Issues and pull requests are welcome. Say which site type you tested on (theme, page builder, plugins) and attach the relevant part of `migration/verify.json` or `migration/compare/report.json`. Do not include private site data.

## Credits and licence

Built by [Beehexa](https://www.beehexa.com/). The Node/Astro edition is wp2cf. Questions: hello@beehexa.com.

[MIT](LICENSE)
