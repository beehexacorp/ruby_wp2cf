require_relative '../lib/util'
ENV['TZ'] = 'UTC' # PHP CLI default timezone: strtotime()/gmdate() of dates without an offset
require 'date'

EMPTY_SHELL = { 'before' => '', 'after' => '' }.freeze
ALIAS_JS = %q|<script id="wp2cf-query-alias">(function(m){var q=location.search.slice(1).split('&').filter(function(x){return /^(query-\d+-page\|paged\|page\|page_id\|p\|cat\|tag\|author\|m\|year\|monthnum\|day\|cpage\|e-page-[\w-]+\|product-page)=[\w-]+$/.test(x)}).sort().join('&');if(q&&m[q])location.replace(m[q]+location.hash)})(|

def render_page(item, site, shells, default_shell, fragments, preview)
  shell = if present?(item['fullBody']) then EMPTY_SHELL
          elsif present?(item['shell']) && shells.key?(item['shell'].to_s) && !shells[item['shell'].to_s].nil? then shells[item['shell'].to_s]
          else default_shell
          end
  title = esc_html(item['title'])
  fill = ->(html) do
    html.gsub(/(<li[^>]*class=")([^"]*)("[^>]*>\s*<a[^>]*href="#{Regexp.escape(item.fetch('permalink'))}")/) do
      a, b, c = Regexp.last_match.captures
      a + b + ' current-menu-item current_page_item' + c.sub('<a', '<a aria-current="page"')
    end.gsub('<!--WP2CF-TITLE-->') { title }
  end
  frag = ->(key) { Array(item[key]).map { |id| fragments[id.to_s] || '' }.join("\n") }
  alias_tag = ''
  if present?(item['queryAliases'])
    json = php_json(item['queryAliases'], unicode: false) # json_encode(JSON_UNESCAPED_SLASHES): non-ASCII as \uXXXX
    alias_tag = "#{ALIAS_JS}#{json})</script>\n"
  end
  seo = present?(item['seo']) ? item['seo'] : "<title>#{esc_html(item['title'] || site['name'])}</title>"
  <<~HTML
    <!doctype html>
    <html lang="#{esc_html(item['lang'] || site['lang'] || 'en').gsub('"', '&quot;')}">
    <head>
    <meta charset="utf-8" />
    #{alias_tag}#{preview ? %Q(<meta name="robots" content="noindex, nofollow" />\n) : ''}#{seo}
    #{frag.call('head')}
    </head>
    <body class="#{esc_html(item['bodyClass']).gsub('"', '&quot;')}">
    #{fill.call(shell['before'])}#{item['body']}#{fill.call(shell['after'])}
    #{frag.call('foot')}
    </body>
    </html>
  HTML
end

a = cli_args
ws = workspace(realpath_or(a['out'] || '.'))
preview = present?(a['preview']) || ENV['PUBLIC_PREVIEW'] == '1'
dist = "#{ws['root']}/dist"
site = read_json("#{ws['data']}/site.json") || fail!('no content/_data/site.json — run export first')
shells = read_json("#{ws['data']}/shells.json", {})
shells = {} unless shells.is_a?(Hash)
fragments = read_json("#{ws['data']}/fragments.json", {})
fragments = {} unless fragments.is_a?(Hash)
items = list_files("#{ws['content']}/pages").keys.filter_map do |file|
  next unless file.end_with?('.html')
  fm, body = parse_frontmatter(utf8(File.binread("#{ws['content']}/pages#{file}")))
  next if blank?(fm['permalink'])
  fm.key?('body') ? fm : fm.merge('body' => body.sub(/\n+\z/, '')) # PHP: $fm + ['body' => …]
end.each_with_index.sort_by { |i, n| [i['permalink'].to_s.b, n] }.map(&:first)
counts = items.filter_map { |i| i['shell'] if present?(i['shell']) }.tally
default_shell = counts.empty? ? EMPTY_SHELL : (shells[counts.max_by { |_, count| count }.first.to_s] || EMPTY_SHELL)
rrmdir(dist)
FileUtils.mkdir_p(dist)
copy_tree(ws['public'], dist)
items.each do |item|
  d = item['permalink'].to_s.gsub(%r{\A/+|/+\z}, '')
  write_file("#{dist}/#{d == '' ? '' : "#{d}/"}index.html", render_page(item, site, shells, default_shell, fragments, preview))
end
home = items.find { |i| i['permalink'] == site['basePath'] } || items.first || {}
title = "404 – #{site['name']}"
fallback = {
  'permalink' => '/404/', 'title' => title, 'bodyClass' => 'error404',
  'head' => home['head'], 'foot' => home['foot'], 'lang' => home['lang'],
  'seo' => %Q(<title>#{esc_html(title)}</title><meta name="robots" content="noindex">),
  'body' => %Q(<section class="error-404 not-found" style="padding:4rem 1rem;text-align:center"><h1 class="page-title">404</h1><p>Page not found.</p><p><a href="#{esc_html(site['basePath']).gsub('"', '&quot;')}">← #{esc_html(site['name'])}</a></p></section>)
}
write_file("#{dist}/404.html", render_page(fallback, site, shells, EMPTY_SHELL, fragments, preview))
origin = site.fetch('origin').sub(%r{/+\z}, '')
urls = items.filter_map do |i|
  p = i['permalink']
  next if i['seo'].to_s.match?(/<meta[^>]+name=["']robots["'][^>]+noindex/i) || present?(i['queryOf']) || p.match?(%r{/page/\d+/?\z})
  lm = i['modified'].nil? ? i['date'] : i['modified']
  "<url><loc>#{esc_html(origin + enc_path(p))}</loc>#{present?(lm) ? "<lastmod>#{bsubstr(lm.to_s, 0, 10)}</lastmod>" : ''}</url>"
end
write_file("#{dist}/sitemap.xml", %Q(<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n#{urls.join("\n")}\n</urlset>\n))
posts = items.each_with_index.select { |i, _| i['kind'] == 'post' && present?(i['date']) }
posts.sort! { |(a, ai), (b, bi)| (b['date'] <=> a['date']).nonzero? || ai <=> bi }
entries = posts.first(20).map do |i, _|
  l = origin + enc_path(i['permalink'])
  date = (Time.parse(i['date']) rescue Time.at(0)).utc.strftime('%a, %d %b %Y %H:%M:%S GMT')
  "<item><title>#{esc_html(i['title'])}</title><link>#{l}</link><guid>#{l}</guid><pubDate>#{date}</pubDate><description>#{esc_html(i['excerpt'])}</description></item>"
end
write_file("#{dist}/feed.xml", %Q(<?xml version="1.0" encoding="UTF-8"?>\n<rss version="2.0"><channel><title>#{esc_html(site['name'])}</title><link>#{esc_html(origin + site['basePath'])}</link><description>#{esc_html(site['description'])}</description>\n#{entries.join("\n")}\n</channel></rss>\n))
File.open("#{dist}/_headers", 'ab') { |f| f.write("\n/*\n  X-Robots-Tag: noindex, nofollow\n") } if preview
logmsg("built #{items.size} pages → #{dist}#{' (preview, noindex)' if preview}")
puts php_json({ pages: items.size, dist: dist, preview: preview }, slashes: false, unicode: false)
