# frozen_string_literal: false
# Step 1 — survey a public WordPress site. Usage: ruby survey.rb <url> --out <workspace>
# Writes migration/survey.json: REST availability, counts, post types, permalinks, theme/plugins, sitemaps, risks.
require_relative '../lib/util'

a = cli_args
input = a['_'][0]
fail!('usage: survey.rb <url> --out <dir>', 2) if !input || blank?(a['out'])
ws = workspace(a['out'])

home = http_get(input.start_with?('http') ? input : "https://#{input}", 'tries' => 2)
fail!("homepage unreachable: #{home['error']}") if home['status'] == 0
fail!("homepage HTTP #{home['status']}") unless home['ok']
u = parse_url(home['url'])
origin = "#{u['scheme']}://#{u['host']}#{u['port'] ? ":#{u['port']}" : ''}" # after redirects
hosts = site_hosts(origin)
html = utf8(home['body'])
doc = dom(html)

api_link = qs(doc, 'link[rel="https://api.w.org/"]')&.[]('href')
rest = nil
rest_root = nil
[api_link, "#{origin}/wp-json/", "#{origin}/?rest_route=/"].compact.reject(&:empty?).each do |c|
  d, = http_json(c)
  if d.is_a?(Hash) && d.key?('namespaces')
    rest = c
    rest_root = d
    break
  end
rescue StandardError
  next
end
# Reject non-WordPress before the sitemap or any export.
headers = home['headers']
generator = qs(doc, 'meta[name=generator]')&.[]('content').to_s
same_site = ->(part) do
  html.scan(/(?:src|href)=["']([^"']*#{Regexp.escape(part)}[^"']*)["']/i)
      .any? { |link,| site_path(link, origin, hosts) }
end
signals = [
  ['WordPress REST API (wp/v2) answers', 'strong', Array(rest_root&.dig('namespaces')).include?('wp/v2')],
  ['<meta name="generator"> says WordPress', 'strong', generator.match?(/\AWordPress\b/i)],
  ['REST discovery link (rel="https://api.w.org/") in HTML or Link header', 'strong', !!api_link || headers['link'].to_s.include?('api.w.org')],
  ['/wp-content/ assets served from this site', 'medium', same_site.call('/wp-content/')],
  ['/wp-includes/ assets served from this site', 'medium', same_site.call('/wp-includes/')],
  ['RSD / xmlrpc.php link or X-Pingback header', 'medium', html.match?(/xmlrpc\.php/i) || headers.key?('x-pingback')],
  ['WordPress emoji / block library scripts', 'medium', html.match?(/wp-emoji-release|wp-block-library|wpemojiSettings/)]
].map { |name, weight, found| { 'signal' => name, 'weight' => weight, 'found' => found } }
found = signals.select { |signal| signal['found'] }
wordpress = found.any? { |signal| signal['weight'] == 'strong' } || found.size >= 2
hints = {
  'Shopify' => /cdn\.shopify\.com|Shopify\.theme/, 'Wix' => /static\.wixstatic\.com|wix-code/,
  'Squarespace' => /static1\.squarespace\.com|Squarespace/, 'Webflow' => /data-wf-site|webflow\.js|assets\.website-files\.com/,
  'Drupal' => %r{/sites/default/files/|Drupal\.settings|drupal\.js}, 'Joomla' => %r{/media/jui/|/media/system/js/|content="Joomla},
  'Ghost' => /ghost-(?:url|portal)|content="Ghost/, 'Next.js' => %r{__NEXT_DATA__|/_next/static/}, 'Nuxt' => %r{__NUXT__|/_nuxt/},
  'Gatsby' => /___gatsby/, 'Astro' => %r{/_astro/}, 'Hugo' => /content="Hugo/, 'Jekyll' => /content="Jekyll/,
  'Magento' => %r{/static/version\d+/frontend/|mage/cookies|"Magento_\w+/js/},
  'PrestaShop' => /var prestashop\b|\/modules\/ps_\w+\//, 'HubSpot CMS' => %r{/_hcms/|hubspotusercontent|hs-sites\.com},
  'Framer' => /framerusercontent\.com/
}.filter_map { |platform, re| platform if html.match?(re) }
hints.unshift("generator: #{generator}") unless generator.empty? || generator.match?(/\AWordPress\b/i)
check = {
  'isWordPress' => wordpress, 'rule' => 'WordPress if at least 1 strong signal or 2 medium signals',
  'signals' => signals, 'otherPlatformHints' => hints.uniq, 'server' => headers['server'],
  'poweredBy' => headers['x-powered-by'], 'finalUrl' => home['url'], 'status' => home['status']
}
unless wordpress
  write_json(ws['survey'], { 'input' => input, 'homeUrl' => home['url'], 'origin' => origin,
                             'surveyedAt' => Time.now.utc.strftime('%Y-%m-%dT%H:%M:%S+00:00'), 'isWordPress' => false, 'wordpressCheck' => check })
  line = ->(s) { format('  [%s] %-6s %s', s['found'] ? 'x' : ' ', s['weight'], s['signal']) }
  $stderr.puts([
    '', "wp2cf: #{origin} is NOT a WordPress site — nothing was migrated.", '',
    "  URL checked : #{home['url']} (HTTP #{home['status']})",
    "  Rule        : #{check['rule']}", '  Signals     :',
    *signals.map(&line),
    "  Looks like  : #{hints.empty? ? 'no known platform marker' : hints.uniq.join(', ')}",
    "  Server      : #{check['server'] || '-'}#{present?(check['poweredBy']) ? " / #{check['poweredBy']}" : ''}",
    "  Report      : #{ws['survey']}", '',
    'wp2cf only migrates WordPress sites. If this is WordPress behind a proxy or with these markers removed,',
    'check that the homepage HTML or /wp-json/ is reachable without login.', ''
  ].join("\n"))
  puts php_json({ 'isWordPress' => false, 'wordpressCheck' => check }, pretty: true, unicode: false)
  exit 3
end
logmsg("WordPress detected: #{found.map { |signal| signal['signal'] }.join('; ')}")

rest_url = lambda do |route, q = ''|
  return nil unless rest
  return "#{origin}/?rest_route=#{route}#{q != '' ? "&#{q}" : ''}" if rest.include?('rest_route=')
  rest.sub(%r{/+\z}, '') + route + (q != '' ? "?#{q}" : '')
end
total = lambda do |route|
  r = http_get(rest_url.(route, 'per_page=1'), 'accept' => 'application/json')
  next({ 'error' => r['status'] }) unless r['ok']
  r['headers'].key?('x-wp-total') ? r['headers']['x-wp-total'].to_i : -1
end

counts = {}
types = []
skip_types = %w[attachment wp_block wp_template wp_template_part wp_navigation wp_font_family wp_font_face wp_global_styles nav_menu_item]
if rest
  begin
    d, = http_json(rest_url.('/wp/v2/types'))
    (d.is_a?(Hash) ? d.values : Array(d)).each do |t|
      next if skip_types.include?(t['slug'])
      types << { 'slug' => t['slug'], 'rest_base' => t['rest_base'], 'name' => t['name'], 'hierarchical' => t['hierarchical'].nil? ? false : t['hierarchical'], 'viewable' => t['viewable'].nil? ? true : t['viewable'] }
    end
  rescue StandardError
    types = [{ 'slug' => 'post', 'rest_base' => 'posts' }, { 'slug' => 'page', 'rest_base' => 'pages' }]
  end
  types.each { |t| counts[t['rest_base']] = total.("/wp/v2/#{t['rest_base']}") }
  %w[categories tags users media comments].each { |r| counts[r] = total.("/wp/v2/#{r}") }
end

# Sitemaps (recursive)
sitemap_urls = {}
sitemap_queries = {}
sitemap_files = {}
seen_sm = {}
sitemap_source = nil
robots = http_get("#{origin}/robots.txt", 'tries' => 2)
sm_roots = utf8(robots['body']).scan(/^sitemap:\s*(\S+)/i).flatten + ["#{origin}/wp-sitemap.xml", "#{origin}/sitemap_index.xml", "#{origin}/sitemap.xml"]
walk = lambda do |url, depth = 0|
  return if seen_sm.key?(url) || depth > 3
  seen_sm[url] = true
  r = http_get(url, 'tries' => 2)
  body = utf8(r['body'])
  return if !r['ok'] || !body.match?(/<(urlset|sitemapindex)/)
  sitemap_source ||= url
  sitemap_files[url] = true
  locs = body.scan(%r{<loc>\s*(?:<!\[CDATA\[)?\s*([^<\]]+?)\s*(?:\]\]>)?\s*</loc>}).flatten.map { |l| l.gsub('&amp;', '&') }
  if body.include?('<sitemapindex')
    locs.each { |l| walk.(l, depth + 1) }
  else
    locs.each do |l|
      if (q = query_path(l, origin, hosts)) then sitemap_queries[q['from']] = true
      elsif (p = site_path(l, origin, hosts)) then sitemap_urls[p] = true
      end
    end
  end
end
sm_roots.each { |s| walk.(s) } # robots.txt may list only one sub-sitemap; wp-sitemap.xml / Yoast's index has the rest

# Theme + plugin fingerprints
uniq = ->(re) { html.scan(re).flatten.uniq }
theme = uniq.(%r{/wp-content/themes/([^/'"]+)/})
plugins = uniq.(%r{/wp-content/plugins/([^/'"]+)/})
body_class = qs(doc, 'body')&.[]('class') || ''
front_page_id = (mm = body_class.match(/\bpage-id-(\d+)\b/)) ? mm[1].to_i : nil

sample_post = nil
if rest
  begin
    d, = http_json(rest_url.('/wp/v2/posts', 'per_page=1&_fields=link'))
    sample_post = d.is_a?(Array) && d[0] ? d[0]['link'] : nil
  rescue StandardError
    nil
  end
end

risks = []
risks << 'REST API disabled/blocked → fallback: crawl sitemap HTML (less metadata).' unless rest
has = ->(p) { plugins.any? { |x| x.include?(p) } }
risks << 'WooCommerce: cart/checkout/account cannot run on a static site. Catalog pages can be migrated; selling needs another platform.' if has.('woocommerce') || types.any? { |t| t['slug'] == 'product' }
[['contact-form-7', 'Contact Form 7'], %w[wpforms WPForms], ['gravityforms', 'Gravity Forms'], ['ninja-forms', 'Ninja Forms'], ['fluentform', 'Fluent Forms'], ['elementor-pro', 'Elementor Pro forms']].each do |p, n|
  risks << "#{n}: forms need a replacement endpoint (Worker / form service)." if has.(p)
end
qsa(doc, 'form').each do |f|
  unless "#{f['role']}#{f['class']}#{f['action']}".match?(/search/i)
    risks << 'Homepage has a non-search <form> → needs a replacement.'
    break
  end
end
risks << 'Site search (?s=) will not work statically → replaced by client-side search or removed.' if qsa(doc, 'form[role=search], form.search-form, input[name=s]').any?
risks << 'Multilingual plugin detected → verify language URL prefixes and hreflang.' if has.('wpml') || has.('polylang') || has.('translatepress')
risks << 'Elementor: per-page CSS + frontend JS are carried over; check sliders/popups/animations visually.' if has.('elementor')
risks << 'Slider plugin: JS-driven, check visually.' if has.('revslider') || has.('LayerSlider')
risks << "#{counts['comments']} public comments: kept as static HTML; new comments disabled." if counts['comments'].is_a?(Integer) && counts['comments'] > 0
risks << 'Very large media library: Workers static assets max ~20k files per version — may need R2 for uploads.' if counts['media'].is_a?(Integer) && counts['media'] > 15_000

sitemap_urls = sitemap_urls.sort.to_h
sitemap_queries = sitemap_queries.sort.to_h
seo_plugin = (rest_root && rest_root['namespaces'] || []).find { |n| n.match?(/yoast|rankmath|aioseo|seopress/i) }
name = rest_root && !rest_root['name'].nil? ? rest_root['name'] : (present?(v = qs(doc, 'meta[property="og:site_name"]')&.[]('content')) ? v : php_trim(text_content(qs(doc, 'title'))))
survey = {
  'input' => input, 'homeUrl' => home['url'], 'origin' => origin, 'hosts' => hosts, 'surveyedAt' => Time.now.utc.strftime('%Y-%m-%dT%H:%M:%S+00:00'),
  'name' => name,
  'description' => rest_root && !rest_root['description'].nil? ? rest_root['description'] : '',
  'lang' => present?(l = qs(doc, 'html')&.[]('lang')) ? l : 'en',
  'generator' => qs(doc, 'meta[name=generator]')&.[]('content'),
  'isWordPress' => true, 'wordpressCheck' => check,
  'rest' => rest, 'namespaces' => rest_root ? (rest_root['namespaces'] || []) : [],
  'seoPlugin' => seo_plugin,
  'types' => types, 'counts' => counts,
  'frontPage' => front_page_id ? { 'type' => 'page', 'id' => front_page_id } : { 'type' => 'posts' },
  'samplePost' => sample_post, 'permalinkHint' => sample_post ? url_path(sample_post) : nil,
  'theme' => theme, 'plugins' => plugins,
  'sitemap' => { 'source' => sitemap_source, 'sources' => sitemap_files.keys, 'count' => sitemap_urls.size },
  'sitemapPaths' => sitemap_urls.keys, 'sitemapQueries' => sitemap_queries.keys,
  'risks' => risks
}
write_json(ws['survey'], survey)
logmsg("surveyed #{origin}: REST #{rest ? 'yes' : 'NO'}, #{php_json(counts, slashes: false, unicode: false)}, sitemap #{sitemap_urls.size} URLs, theme #{theme.join(',')}")
puts php_json(survey.merge('sitemapPaths' => "(#{sitemap_urls.size} paths)"), pretty: true, unicode: false)
