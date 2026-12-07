# frozen_string_literal: false
# Step 2 — export. Usage: ruby export.rb --out <workspace> [--sample] [--max-pages 5000] [--concurrency 6] [--no-crawl]
# --sample: only 3 pages (homepage, one content page, one listing page) — a quick demo of the migrated site.
# REST metadata + crawl of every public URL. Each URL becomes content/pages/<path>.html = frontmatter (metadata,
# SEO head, shell + fragment ids) + the page's main content HTML. Theme chrome (header/sidebar/footer) is
# deduplicated into content/_data/shells.json, CSS/JS into fragments.json. Same-site assets go to public/.
require_relative '../lib/util'
require_relative '../lib/assets'

a = cli_args
fail!('usage: export.rb --out <dir>', 2) if blank?(a['out'])
ws = workspace(realpath_or(a['out']))
survey = read_json(ws['survey'])
fail!('run survey.rb first') unless survey
fail!("not a WordPress site (see #{ws['survey']}) — wp2cf only migrates WordPress", 3) if survey['isWordPress'] == false
MAX = (a['max-pages'] || 5000).to_i
CONC = (a['concurrency'] || 6).to_i
fail!('--max-pages and --concurrency must be at least 1', 2) if MAX < 1 || CONC < 1
SAMPLE = present?(a['sample'])
origin = survey['origin']
hosts = survey['hosts']
input_url = survey['input'].start_with?('http') ? survey['input'] : "https://#{survey['input']}"
# example.com/blog redirecting to /blog/: the crawl root is /blog/, not / (only this case; a homepage that
# redirects elsewhere, e.g. / → /en/, keeps the root of the URL as typed)
typed_path = present?(tp = url_path(input_url)) ? tp : '/'
input_url = survey['homeUrl'] if !typed_path.end_with?('/') && url_path(survey['homeUrl'].to_s) == "#{typed_path}/"
base_path = (present?(bp = url_path(input_url)) ? bp : '/').sub(%r{[^/]*\z}, '')
base_path = '/' if base_path == ''
assets = Assets.new(origin, hosts, ws['public'], 8, base_path)

# ---------- 1. REST metadata ----------
rest_url = lambda do |route, q = ''|
  return nil unless survey['rest']
  return "#{origin}/?rest_route=#{route}#{q != '' ? "&#{q}" : ''}" if survey['rest'].include?('rest_route=')
  survey['rest'].sub(%r{/+\z}, '') + route + (q != '' ? "?#{q}" : '')
end
rest_all = lambda do |route, fields = nil|
  out = []
  (1...1000).each do |page|
    begin
      d, h = http_json(rest_url.(route, "per_page=100&page=#{page}" + (fields ? "&_fields=#{fields}" : '')))
    rescue StandardError => e
      code = e.respond_to?(:code) ? e.code : 0
      logmsg("REST #{route}: #{e.message}") unless code == 400 || page > 1
      break
    end
    d = d.is_a?(Hash) ? d.values : Array(d)
    out.concat(d)
    pages = (h['x-wp-totalpages'] || 1).to_i
    break if page >= pages || d.empty?
  end
  out
end
rest_one = lambda do |route, q = ''|
  d = http_json(rest_url.(route, q))[0]
  d.nil? ? [] : (d.is_a?(Hash) ? (d.empty? ? [] : d) : d)
rescue StandardError
  []
end
as_list = ->(x) { x.is_a?(Hash) ? x.values : Array(x) }

meta = {} # path => REST record
terms = { 'categories' => [], 'tags' => [], 'authors' => [] }
media_by_id = {}
item_fields = 'id,type,date,date_gmt,modified,modified_gmt,slug,status,link,title,excerpt,author,featured_media,categories,tags,parent,menu_order,template,comment_status'
add_meta = lambda do |items, rest_base|
  as_list.(items).each do |it|
    next unless it.is_a?(Hash) && present?(it['link'])
    p = site_path(it['link'], origin, hosts)
    meta[p] = it.key?('rest_base') ? it : it.merge('rest_base' => rest_base) if present?(p)
  end
end
add_media = lambda do |list|
  as_list.(list).each do |m|
    media_by_id[m['id']] = { 'src' => site_path(m['source_url'], origin, hosts) || m['source_url'], 'alt' => m['alt_text'] || '' }
    assets.collect(json_enc(m), origin)
  end
end
if survey['rest'] && !SAMPLE
  survey['types'].each do |t|
    n = survey['counts'][t['rest_base']]
    next if !n.is_a?(Integer) || n <= 0
    items = rest_all.("/wp/v2/#{t['rest_base']}", item_fields)
    logmsg("REST #{t['rest_base']}: #{items.size}")
    add_meta.(items, t['rest_base'])
  end
  terms['categories'] = rest_all.('/wp/v2/categories', 'id,name,slug,description,parent,count,link')
  terms['tags'] = rest_all.('/wp/v2/tags', 'id,name,slug,description,count,link')
  terms['authors'] = rest_all.('/wp/v2/users', 'id,name,slug,description,link')
  add_media.(rest_all.('/wp/v2/media', 'id,source_url,alt_text,media_details')) # every generated size, so srcset/lightbox links keep working
  logmsg("#{terms['categories'].size} categories, #{terms['tags'].size} tags, #{terms['authors'].size} authors, #{media_by_id.size} media")
elsif survey['rest']
  add_meta.(rest_one.('/wp/v2/posts', "per_page=2&_fields=#{item_fields}"), 'posts')
  add_meta.(as_list.(rest_one.('/wp/v2/pages', "per_page=5&_fields=#{item_fields}")).reject { |x| site_path(x['link'], origin, hosts) == base_path }.first(2), 'pages') if meta.empty?
  terms['categories'] = as_list.(rest_one.('/wp/v2/categories', 'per_page=100&orderby=count&order=desc&_fields=id,name,slug,description,parent,count,link')).select { |c| (c['count'] || 0) > 0 }
  ids = lambda do |k|
    v = {}
    meta.each_value { |m| (m[k].is_a?(Array) ? m[k] : (m[k].nil? ? [] : [m[k]])).each { |x| v[x] = true if present?(x) } }
    v.keys.join(',')
  end
  terms['tags'] = as_list.(rest_one.('/wp/v2/tags', "include=#{ids.('tags')}&_fields=id,name,slug,description,count,link")) if ids.('tags') != ''
  terms['authors'] = as_list.(rest_one.('/wp/v2/users', "include=#{ids.('author')}&_fields=id,name,slug,description,link")) if ids.('author') != ''
  add_media.(rest_one.('/wp/v2/media', "include=#{ids.('featured_media')}&_fields=id,source_url,alt_text,media_details")) if ids.('featured_media') != ''
end

# ---------- 2. Crawl (raw HTML kept in migration/raw → rerun later steps with --no-crawl) ----------
crawl_file = "#{ws['root']}/migration/crawl.json"
crawl = present?(a['no-crawl']) ? read_json(crawl_file) : nil
if blank?(crawl)
  skip_re = %r{\A/(wp-admin|wp-login\.php|wp-json|xmlrpc\.php|wp-cron\.php|wp-signup\.php|wp-activate\.php|cgi-bin)|/(feed|trackback)/?\z|/amp/?\z}
  queue = []
  seen = {}
  truncated = 0
  queries = {}
  enqueue = lambda do |p|
    return if blank?(p) || seen.key?(p)
    return if !p.start_with?(base_path) || p.match?(skip_re) || assets.asset?(p)
    if seen.size >= MAX
      truncated += 1
      return
    end
    seen[p] = true
    queue << p
  end
  # query-string URLs that select content (?query-9-page=2, ?paged=2, ?page_id=5 …): crawled at their original
  # URL, stored under a static path (queries: static path => old URL)
  enqueue_query = lambda do |q|
    return if q.nil? || seen.key?(q['to']) || !q['base'].start_with?(base_path) || q['base'].match?(skip_re)
    queries[q['to']] = q['from']
    enqueue.(q['to'])
  end
  crawl = { 'pages' => {}, 'queries' => {}, 'aliases' => {}, 'redirects' => [], 'failures' => [] }
  if SAMPLE
    # targets = homepage + one content page + one listing page; references = one more page of the same
    # templates, fetched only so the theme shell can be found by diffing (they are not exported)
    listing = ->(p) { p.match?(%r{/(category|tag|author)/|/page/\d+/?\z}) }
    content = meta.keys.reject { |p| p == base_path }
    from_sitemap = (survey['sitemapPaths'] || []).select { |p| p != base_path && p.start_with?(base_path) }
    content_picks = (content.empty? ? from_sitemap.reject { |p| listing.(p) } : content).first(2)
    cat_links = terms['categories'].map { |c| site_path(c['link'], origin, hosts) }.select { |x| present?(x) }
    listing_picks = (cat_links.empty? ? from_sitemap.select { |p| listing.(p) } : cat_links).first(2)
    listing_picks << "#{base_path}page/2/" if listing_picks.empty? && !content.empty?
    crawl['sample'] = { 'targets' => [base_path, content_picks[0], listing_picks[0]].select { |x| present?(x) },
                        'references' => [content_picks[1], listing_picks[1]].select { |x| present?(x) } }
    refs_txt = crawl['sample']['references'].join(' , ')
    logmsg("sample: #{crawl['sample']['targets'].join(' , ')} (refs: #{refs_txt == '' ? 'none' : refs_txt})")
    (crawl['sample']['targets'] + crawl['sample']['references']).each { |p| enqueue.(p) }
  else
    enqueue.(base_path)
    meta.each_key { |p| enqueue.(p) }
    (survey['sitemapPaths'] || []).each { |p| enqueue.(p) }
    (survey['sitemapQueries'] || []).each { |u| enqueue_query.(query_path(u, origin, hosts)) }
    (terms['categories'] + terms['tags'] + terms['authors']).each { |t| enqueue.(site_path(t['link'], origin, hosts)) }
  end
  FileUtils.mkdir_p(ws['raw'])
  done = 0
  until queue.empty?
    batch = queue
    queue = []
    batch.each_slice(60) do |chunk|
      urls = {}
      chunk.each do |p|
        old = queries[p] || p
        urls[p] = origin + enc_path(old.split('?')[0] || '') + (old.include?('?') ? '?' + old.split('?', 2)[1] : '')
      end
      res = http_many(urls, CONC, 3)
      chunk.each do |p|
        r = res[p]
        old = queries[p] || p
        url = urls[p]
        if r['status'] == 0
          crawl['failures'] << [old, 'error']
          next
        end
        final_path = site_path(r['url'], origin, hosts)
        final_q = query_path(r['url'], origin, hosts)
        final_old = final_q ? final_q['from'] : final_path
        if final_old != old # e.g. ?p=12 → /hello-world/ on a site with pretty permalinks
          crawl['redirects'] << [old, present?(final_old) ? final_old : r['url'], 301]
          final_q ? enqueue_query.(final_q) : enqueue.(final_path)
          next
        end
        unless r['ok']
          crawl['failures'] << [old, r['status']]
          next
        end
        next unless (r['headers']['content-type'] || '').include?('text/html')
        html = r['body']
        file = "#{hash36(p)}.html"
        File.binwrite("#{ws['raw']}/#{file}", html)
        crawl['pages'][p] = file
        unless SAMPLE
          utf8(html).scan(/(?:href|src)=["']([^"'#]+)[^"']*["']/).flatten.each do |raw| # links + iframes (WP post embeds)
            raw = raw.gsub('&amp;', '&')
            if !raw.include?('?') then enqueue.(site_path(raw, url, hosts))
            elsif (q = query_path(raw, url, hosts)) then enqueue_query.(q)
            else enqueue.(site_path(raw, url, hosts))
            end
          end
        end
        done += 1
        logmsg("crawled #{done}, queued #{queue.size}, seen #{seen.size}") if (done % 50).zero?
      end
    end
  end
  # a query the old site ignored (same main content as its base page) is not a page of its own: keep it as an
  # alias of the base page — a static host serves the base page for it anyway
  main_text = lambda do |file|
    d = dom(File.binread("#{ws['raw']}/#{file}"))
    qsa(d, 'script, style, noscript, form').each(&:unlink)
    # text plus image/link/embed targets (query strings dropped), so a page 2 with other images but the same
    # captions is not mistaken for page 1
    refs = []
    qsa(d, 'img[src], img[data-src], source[srcset], a[href], iframe[src], video[src]').each do |n|
      %w[src data-src srcset href].each { |k| refs << n[k].gsub(/\?[^\s,]*/, '') if n.key?(k) }
    end
    refs = refs.each_with_index.sort_by { |r, i| [r.b, i] }.map(&:first).uniq
    php_trim(text_content(body_of(d)).gsub(U_SPACES, ' ')) + "\n" + refs.join("\n")
  end
  queries.to_a.each do |to, from|
    b = from.split('?')[0]
    next unless crawl['pages'].key?(to)
    if crawl['pages'].key?(b) && main_text.(crawl['pages'][to]) == main_text.(crawl['pages'][b])
      crawl['aliases'][from] = b
      crawl['pages'].delete(to)
      queries.delete(to)
    end
  end
  queries.keys.each { |to| queries.delete(to) unless crawl['pages'].key?(to) }
  crawl['queries'] = queries
  crawl['truncated'] = truncated
  logmsg("WARNING: crawl stopped at --max-pages #{MAX}: #{truncated} more URLs were found and NOT exported — rerun with a higher --max-pages") if truncated > 0
  write_json(crawl_file, crawl)
end
# JSON written by PHP has [] for empty maps
%w[pages queries aliases].each { |k| crawl[k] = {} if crawl[k].is_a?(Array) }
page_paths = crawl['pages'].keys
logmsg("crawl: #{page_paths.size} pages (#{(crawl['queries'] || {}).size} from query URLs), #{crawl['redirects'].size} redirects, #{crawl['failures'].size} failures")

# ---------- 3. Split every page into: head/foot fragments, theme shell, editable content ----------
shells = {}
fragments = {}
DROP_SCRIPT = /wp-emoji|emoji-release|comment-reply|contact-form-7|wpcf7|recaptcha|grecaptcha|hcaptcha|turnstile|admin-bar|stats\.wp\.com|akismet|wpforms|gravityforms|gform|ninja-forms|fluentform|wp-api-fetch|wp\.apiFetch\.nonce|wpApiSettings|speculationrules|jetpack-stats|_stq\b/i
NAV_STATE = /\b(current-menu-item|current_page_item|current-menu-ancestor|current-menu-parent|current_page_parent|current_page_ancestor|current-cat|current-post-ancestor)\b/
SEO_SEL = 'head title, head meta[name=description], head meta[name=robots], head meta[name^="twitter:"], head meta[property^="og:"], head meta[property^="article:"], head link[rel=canonical], head link[rel=alternate][hreflang], head link[rel=prev], head link[rel=next], script[type="application/ld+json"]'.freeze
HEAD_KEEP = 'link[rel=stylesheet], link[rel=preload], link[rel=preconnect], link[rel=dns-prefetch], link[rel=icon], link[rel="shortcut icon"], link[rel=apple-touch-icon], link[rel=modulepreload], style, script, noscript, meta[name=viewport], meta[name=theme-color], meta[name="google-site-verification"], meta[name="facebook-domain-verification"]'.freeze
STRIP_SEL = '#wpadminbar, link[rel=EditURI], link[rel=wlwmanifest], link[rel=pingback], link[rel=shortlink], link[rel="https://api.w.org/"], link[rel=profile], meta[name=generator], link[type="application/json+oembed"], link[type="text/xml+oembed"], link[rel=alternate][type="application/rss+xml"], link[rel=alternate][type="application/atom+xml"]'.freeze

# query-string URLs → where they live on the static site (own page, base page, or redirect target)
query_old = crawl['queries'] || {}
query_target = {}
query_old.each { |to, from| query_target[from] = to }
(crawl['aliases'] || {}).each { |from, b| query_target[from] = b }
crawl['redirects'].each { |from, to, _| query_target[from] = to if from.include?('?') && to.to_s.start_with?('/') }
resolve_query = lambda do |from|
  t = query_target[from]
  t = query_target[t] if t && t.include?('?')
  t && !t.include?('?') ? t : nil
end
# Keep the same parse as the PHP edition: each <noscript> is swapped for an inert <template> placeholder before
# parsing and restored when writing (PHP's parser runs with scripting off, where a <noscript><img> in <head> ends the
# head early). Nokogiri/gumbo also parses with scripting off, so the trick is needed here for the same reason.
noscripts = {}
hide_noscript = lambda do |html|
  html.gsub(%r{(<script\b.*?</script>)|(<noscript\b[^>]*>.*?</noscript>)}mi) do
    m = Regexp.last_match
    next m[1] if m[1]
    id = hash36(m[2])
    noscripts[id] = m[2]
    %(<template data-wp2cf-ns="#{id}"></template>)
  end
end
restore_noscript = lambda do |html|
  # the PHP DOM writes the SVG attribute xml:space back as plain `space`; put the prefix back (kept for parity)
  html = html.gsub(/(<(?:svg|text|tspan|style|script|pre)\b[^>]*?)\sspace="(preserve|default)"/i) { "#{Regexp.last_match(1)} xml:space=\"#{Regexp.last_match(2)}\"" } if html.include?(' space="')
  return html unless html.include?('data-wp2cf-ns=')
  html.gsub(%r{<template data-wp2cf-ns="([a-z0-9]+)"></template>}) { noscripts[Regexp.last_match(1)] || '' }
end
read_raw = ->(p) { hide_noscript.(utf8(File.binread("#{ws['raw']}/#{crawl['pages'][p]}"))) }

frag = lambda do |html, page_url|
  h = php_trim(relativize(restore_noscript.(html), hosts))
  next nil if h == ''
  id = hash36(h)
  fragments[id] ||= h
  assets.collect(h)
  id
end

# Parse + clean one page; pull SEO tags and CSS/JS out of the DOM. Deterministic (same input → same DOM).
prepare = lambda do |p|
  doc = dom(read_raw.(p))
  qsa(doc, STRIP_SEL).each(&:unlink)
  forms = []
  qsa(doc, 'form').each do |f|
    kind = matches?(f, '.search-form, [role=search]') || qsa(f, 'input[name=s]').any? ? 'search' : (matches?(f, '.comment-form, #commentform') ? 'comment' : 'form')
    if kind == 'comment'
      (closest(f, '#respond, .comment-respond') || f).unlink
      next
    end
    qsa(f, 'input[type=hidden]').each(&:unlink) if kind != 'search' # nonces/post ids: useless statically, break dedupe
    label = [f['id'], f['class'], f['action']].find { |x| present?(x) } || ''
    forms << "#{kind}:#{bsubstr(label, 0, 60)}"
    f['data-wp2cf-form'] = kind
  end
  # links like ?query-9-page=2 would serve the base page on a static host → point them at the exported page
  page_url = origin + enc_path((query_old[p] || p).split('?')[0] || '')
  qsa(doc, 'a[href*="?"]').each do |el|
    href = el['href']
    q = query_path(href.gsub('&amp;', '&'), page_url, hosts)
    t = q ? resolve_query.(q['from']) : nil
    next unless t
    r = resolve_url(href, page_url)
    el['href'] = t + (r && r['fragment'] ? "##{r['fragment']}" : '')
  end
  qsa(doc, '[data-nonce], [data-wp-nonce]').each { |n| n.remove_attribute('data-nonce'); n.remove_attribute('data-wp-nonce') }
  seo = qsa(doc, SEO_SEL).map { |e| outer(e) }.join("\n")
  title = php_trim(text_content(qs(doc, 'head title')))
  qsa(doc, SEO_SEL).each(&:unlink)
  # drop by src (external) or by id + opening code (inline) — never by a word buried in a config object
  # (e.g. a theme's settings JSON mentioning "recaptcha" must survive, the theme JS needs it)
  keep = lambda do |el|
    if el.name == 'script'
      src = el['src']
      probe = present?(src) ? src : "#{el['id']} #{bsubstr(el.content, 0, 300)}"
      next nil if probe.match?(DROP_SCRIPT)
    end
    frag.(outer(el), page_url)
  end
  head = []
  if (hd = head_of(doc))
    hd.element_children.each { |c| (id = keep.(c)) && head << id if matches?(c, HEAD_KEEP) }
  end
  # scripts/styles in <body> become foot fragments (order kept); removed from the DOM so shells stay clean
  foot = []
  qsa(doc, 'body script, body style, body link[rel=stylesheet]').each do |el|
    next if matches?(el, 'script[type="application/ld+json"]')
    id = keep.(el)
    foot << id if id
    el.unlink
  end
  m = meta[p]
  page_title = m ? text_of((m['title'].is_a?(Hash) ? m['title']['rendered'] : nil) || '') : ''
  page_title = php_trim(text_content(qs(doc, 'h1'))) if blank?(page_title)
  body = body_of(doc)
  lang = doc.root && doc.root['lang']
  { 'doc' => doc, 'seo' => seo, 'title' => title, 'head' => head, 'foot' => foot, 'forms' => forms, 'pageTitle' => page_title,
    'bodyClass' => php_trim((body && body['class'] || '').gsub(/\s+/, ' ')), 'lang' => present?(lang) ? lang : nil }
end

# Remove page-specific noise so the same theme chrome hashes the same on every page.
normalize = lambda do |html, title|
  out = relativize(html, hosts)
  out = out.gsub(NAV_STATE, '')
  out = out.gsub(/\s+aria-current="page"/, '')
  out = out.gsub(/class="([^"]*)"/) { %(class="#{php_trim(Regexp.last_match(1).gsub(/\s+/, ' '))}") }
  out = out.gsub(/\b(postid|page-id|post|term|category-id|tag-id|author-id)-\d+\b/) { "#{Regexp.last_match(1)}-0" }
  if title && title.length > 3
    vs = [title, esc_html(title), esc_html(title).gsub('"', '&quot;'), title.gsub("'", '&#8217;').gsub('–', '&#8211;'), esc_html(title).gsub("'", '&#8217;').gsub('–', '&#8211;')].uniq
    vs.each { |v| out = out.gsub(">#{v}<", '><!--WP2CF-TITLE--><') }
  end
  out
end

def own_text(e) = template?(e) ? '' : php_trim(e.children.select { |n| n.type == Nokogiri::XML::Node::TEXT_NODE }.map(&:content).join.gsub(/\s+/, ' '))
def attrs_json(e) = json_enc(e.attribute_nodes.to_h { |at| [attr_qname(at), at.value] })

# Element signature used to align children across pages: tag#id.firstClass (numbers normalized).
def sig(e)
  cls = php_trim(e['class'] || '').split(/\s+/, -1)[0] || ''
  "#{e.name}##{(e['id'] || '').gsub(/\d+/, '0')}.#{cls.gsub(/\d+/, '0')}"
end

# Path step = [signature, nth child with that signature] — robust to extra/missing siblings.
def step(e)
  s = sig(e)
  n = 0
  kids(e.parent).each do |c|
    break if c == e
    n += 1 if sig(c) == s
  end
  [s, n]
end

# LCS alignment of two child lists by signature → matched index pairs.
def align_kids(ca, cb)
  aa = ca.map { |x| sig(x) }
  bb = cb.map { |x| sig(x) }
  na = aa.size
  nb = bb.size
  l = Array.new(na + 1) { Array.new(nb + 1, 0) }
  (na - 1).downto(0) do |i|
    (nb - 1).downto(0) do |j|
      l[i][j] = aa[i] == bb[j] ? l[i + 1][j + 1] + 1 : [l[i + 1][j], l[i][j + 1]].max
    end
  end
  pairs = []
  i = j = 0
  while i < na && j < nb
    if aa[i] == bb[j]
      pairs << [i, j]
      i += 1
      j += 1
    elsif l[i + 1][j] >= l[i][j + 1] then i += 1
    else j += 1
    end
  end
  pairs
end

# Paths (from <body>, in signature steps) where two pages differ. Unmatched extra siblings are ignored (they
# just produce a shell variant); a node with no alignable children counts as one difference.
diff_paths = nil
diff_paths = lambda do |aa, a, bb, b, pth, out|
  html = ->(e) { e.name == 'body' ? inner(e) : outer(e) }
  return if normalize.(html.(a), aa['pageTitle']) == normalize.(html.(b), bb['pageTitle'])
  top = pth.empty? # <body>: its class is stored per page, so don't let it count as a difference
  if !top && (own_text(a) != own_text(b) || normalize.(attrs_json(a), aa['pageTitle']) != normalize.(attrs_json(b), bb['pageTitle']))
    out << pth
    return
  end
  ca = kids(a)
  cb = kids(b)
  pairs = align_kids(ca, cb)
  if pairs.empty?
    out << pth
    return
  end
  if !top && pairs.size < [ca.size, cb.size].max / 2.0 # most children unmatched: page-specific
    out << pth
    return
  end
  pairs.each { |i, j| diff_paths.(aa, ca[i], bb, cb[j], pth + [step(ca[i])], out) }
end
lca = lambda do |paths|
  acc = paths[0]
  paths[1..].each do |p|
    i = 0
    i += 1 while i < acc.size && i < p.size && acc[i] == p[i]
    acc = acc[0, i]
  end
  acc
end
main_fallback = lambda do |d|
  ['main', '[role=main]', '#main', '#primary', '.site-main', '#content', '.content-area'].each do |sel|
    el = qs(d, sel)
    return el if el && !closest(el, 'header, footer, nav')
  end
  body_of(d)
end
node_at = lambda do |d, pth|
  cur = body_of(d)
  pth.each do |s, n|
    cur = kids(cur).select { |x| sig(x) == s }[n]
    return nil unless cur
  end
  cur
end

# group pages by template, find the content root of each template by diffing 3 spread-out samples
TEMPLATE_CLASS = /\A(home|blog|archive|category|tag|author|date|search|single|page|attachment|error404|single-[a-z-]+|page-template[\w-]*|post-type-archive[\w-]*|[\w-]*sidebar[\w-]*|elementor-template[\w-]*|elementor-page|wp-custom-logo|wp-embed-responsive)\z/
template_key = ->(cls) { cls.split(' ').select { |x| x.match?(TEMPLATE_CLASS) }.sort.join(' ') }
groups = {}
page_paths.each do |p|
  m = read_raw.(p).match(/<body[^>]*class=["']([^"']*)["']/)
  (groups[template_key.(php_trim((m ? m[1] : '').gsub(/\s+/, ' ')))] ||= []) << p
end
root_path = {}
groups.each do |k, ps|
  if ps.size < 2
    root_path[k] = nil
    next
  end
  picks = [ps[0], ps[ps.size / 2], ps[-1]].uniq
  ss = picks.map { |x| prepare.(x) }
  diffs = []
  (1...ss.size).each { |i| diff_paths.(ss[0], body_of(ss[0]['doc']), ss[i], body_of(ss[i]['doc']), [], diffs) }
  root_path[k] = diffs.empty? ? nil : lca.(diffs)
end

refs = ((crawl['sample'] || {})['references'] || []).to_h { |x| [x, true] }
url_of = ->(p) { origin + enc_path((query_old[p] || p).split('?', 2).first) }
pages = {}
groups.each do |k, ps|
  ps.each do |p|
    next if refs.key?(p) # sample references only helped find the shell
    pp_ = prepare.(p)
    doc = pp_['doc']
    rp = root_path[k]
    node = present?(rp) ? node_at.(doc, rp) : nil
    node ||= main_fallback.(doc)
    shell_id = nil
    if node == body_of(doc)
      body = inner(body_of(doc))
    else
      body = outer(node)
      node.replace(Nokogiri::XML::Comment.new(doc, 'WP2CF-CONTENT'))
      parts = normalize.(inner(body_of(doc)), pp_['pageTitle']).split('<!--WP2CF-CONTENT-->', 2)
      before = parts[0] || ''
      after = parts[1] || ''
      shell_id = hash36(before + after)
      unless shells.key?(shell_id)
        shells[shell_id] = { 'before' => before, 'after' => after, 'sample' => p }
        assets.collect(before + after, url_of.call(p))
      end
    end
    body = relativize(body, hosts)
    assets.collect(body, url_of.call(p))
    pp_.delete('doc')
    pages[p] = pp_.merge('body' => body, 'shellId' => shell_id)
  end
end

# ---------- 4. Write content ----------
rrmdir("#{ws['content']}/pages")
# sample: links to pages that were not migrated go to the live site, so the demo has no dead links
migrated = {}
pages.each_key { |p| migrated[p.sub(%r{/+\z}, '').then { |x| x == '' ? '/' : x }] = true }
to_origin = lambda do |html|
  next html if blank?(crawl['sample'])
  html.gsub(%r{(href=["'])(/(?!/)[^"'#?]*)}) do
    m = Regexp.last_match
    d = rawurldecode(m[2])
    key = d.sub(%r{/+\z}, '')
    key = '/' if key == ''
    assets.asset?(d) || migrated.key?(key) ? m[0] : m[1] + origin + m[2]
  end
end
shells.each_value do |sh|
  sh['before'] = to_origin.(restore_noscript.(sh['before']))
  sh['after'] = to_origin.(restore_noscript.(sh['after']))
end
pages.each_value do |c|
  c['body'] = to_origin.(restore_noscript.(c['body']))
  c['seo'] = restore_noscript.(c['seo'])
end
shells.each_value { |sh| assets.collect(sh['before'] + sh['after'], url_of.call(sh['sample'] || '/')) } # noscript contents (e.g. <img> fallbacks) were hidden while collecting
pages.each { |p, c| assets.collect(c['body'], url_of.call(p)) }
cat_by_id = terms['categories'].to_h { |c| [c['id'], c['slug']] }
tag_by_id = terms['tags'].to_h { |c| [c['id'], c['slug']] }
user_by_id = terms['authors'].to_h { |c| [c['id'], c['slug']] }
# one file per page; build reads the permalink from the frontmatter, so a colliding name (/ and /index/, /a and /a/)
# just gets a suffix instead of overwriting the other page
used_files = {}
file_for = lambda do |p|
  name = p.gsub(%r{\A/+|/+\z}, '')
  name = 'index' if blank?(name)
  try = name
  n = 2
  while used_files.key?(strtolower(try))
    try = "#{name}~#{n}"
    n += 1
  end
  used_files[strtolower(try)] = true
  "#{ws['content']}/pages/#{try}.html"
end
kind_of = lambda do |cls|
  h = ->(w) { cls.match?(/\b#{w}\b/) }
  if h.('single-post') then 'post'
  elsif h.('page') && !h.('archive') && !h.('blog') then 'page'
  elsif h.('category') then 'category'
  elsif h.('tag') then 'tag'
  elsif h.('author') then 'author'
  elsif h.('date') then 'date'
  elsif h.('home') || h.('blog') then 'home'
  elsif h.('archive') then 'archive'
  elsif h.('single') then 'single'
  else 'other'
  end
end
# per base page: old query string -> new location (build.rb sends visitors of the old URL there)
aliases_by_base = {}
query_target.each_key do |from|
  b, key = from.split('?', 2)
  key ||= ''
  t = resolve_query.(from)
  (aliases_by_base[b] ||= {})[key] = t if t && t != b
end
nz = ->(v) { blank?(v) ? nil : v }
index = []
pages.each do |p, c|
  m = meta[p]
  fm = {
    'permalink' => p,
    'kind' => m ? m['type'] : kind_of.(c['bodyClass']),
    'title' => present?(c['pageTitle']) ? c['pageTitle'] : c['title'],
    'id' => m && m['id'],
    'date' => m && present?(m['date_gmt']) ? "#{m['date_gmt']}Z" : nil,
    'modified' => m && present?(m['modified_gmt']) ? "#{m['modified_gmt']}Z" : nil,
    'author' => m && present?(m['author']) ? user_by_id[m['author']] : nil,
    'categories' => m && present?(m['categories']) ? m['categories'].map { |i| cat_by_id[i] }.select { |x| present?(x) } : nil,
    'tags' => m && present?(m['tags']) ? m['tags'].map { |i| tag_by_id[i] }.select { |x| present?(x) } : nil,
    'excerpt' => m && present?(m['excerpt']) ? text_of((m['excerpt'].is_a?(Hash) ? m['excerpt']['rendered'] : nil) || '')[0, 400] : nil,
    'featuredImage' => m && present?(m['featured_media']) ? media_by_id.dig(m['featured_media'], 'src') : nil,
    'parent' => nz.(m && m['parent']),
    'menuOrder' => nz.(m && m['menu_order']),
    'forms' => nz.(c['forms']),
    'queryOf' => query_old[p], # this page was /base/?query on the old site
    'queryAliases' => aliases_by_base[p],
    'lang' => c['lang'],
    'bodyClass' => c['bodyClass'],
    'shell' => c['shellId'],
    'fullBody' => c['shellId'].nil? ? true : nil,
    'head' => c['head'], 'foot' => c['foot'],
    'seo' => nz.(c['seo']) # raw: absolute URLs stay valid after DNS cutover
  }
  write_file(file_for.(p), frontmatter(fm, c['body']))
  index << { 'permalink' => p, 'kind' => fm['kind'], 'title' => fm['title'], 'date' => fm['date'], 'forms' => c['forms'].size, 'shell' => fm['shell'] }
end
write_json("#{ws['data']}/shells.json", shells)
write_json("#{ws['data']}/fragments.json", fragments)
write_json("#{ws['data']}/taxonomies.json", terms)
write_json("#{ws['data']}/site.json", { 'name' => survey['name'], 'description' => survey['description'], 'origin' => origin, 'lang' => survey['lang'], 'basePath' => base_path, 'exportedAt' => Time.now.utc.strftime('%Y-%m-%dT%H:%M:%S+00:00') })
index = index.each_with_index.sort_by { |x, i| [x['permalink'].b, i] }.map(&:first)
write_json("#{ws['root']}/migration/index.json", index)
write_json("#{ws['root']}/migration/redirects.json", crawl['redirects'])
write_json("#{ws['root']}/migration/failures.json", crawl['failures'])

# ---------- 5. Assets ----------
logmsg("downloading assets (#{assets.queue.size} queued)…")
assets.flush
write_json("#{ws['root']}/migration/assets.json", { 'summary' => assets.summary, 'problems' => assets.problems })
kinds = {}
index.each { |i| kinds[i['kind']] = (kinds[i['kind']] || 0) + 1 }
result = {
  'pages' => pages.size, 'kinds' => kinds, 'templates' => groups.size,
  'shells' => shells.size, 'fragments' => fragments.size,
  'redirects' => crawl['redirects'].size, 'failures' => crawl['failures'].size,
  'queryPages' => query_old.keys.count { |p| pages.key?(p) },
  'crawlTruncated' => crawl['truncated'] || 0,
  'restItemsNotCrawled' => present?(crawl['sample']) ? 0 : meta.keys.count { |p| !pages.key?(p) },
  'sample' => crawl.dig('sample', 'targets'),
  'assets' => assets.summary, 'pagesWithForms' => index.count { |i| i['forms'] > 0 }
}
write_json("#{ws['root']}/migration/export.json", result)
puts php_json(result, pretty: true, unicode: false)
