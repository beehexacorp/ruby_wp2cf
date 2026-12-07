# Step 5 — verify the build (dist/) against the old site. Usage: ruby verify.rb --out <workspace> [--strict-links]
# Checks: every crawled URL + every old-sitemap URL is served (file or redirect), internal links/assets resolve,
# Workers static-asset limits. Writes migration/verify.json; exit 1 if any old URL would 404.
# --strict-links: broken internal links/assets also fail (deploy.sh uses it for production).
require_relative '../lib/util'

ASSET_EXT_RE = /\.(jpe?g|png|gif|webp|avif|svg|ico|css|js|mjs|woff2?|ttf|otf|eot|mp4|webm|pdf)\n?\z/i
a = cli_args
ws = workspace(realpath_or(a['out'] || '.'))
dist = "#{ws['root']}/dist"
fail!('no dist/ — run build.rb first', 2) unless File.directory?(dist)
survey = read_json(ws['survey'], {})
survey = {} unless survey.is_a?(Hash)
crawl = read_json("#{ws['root']}/migration/crawl.json", { 'pages' => {} })
as_map = ->(x) { x.is_a?(Hash) ? x : {} } # PHP writes an empty map as []
crawl_pages = as_map.(crawl['pages'])
crawl_queries = as_map.(crawl['queries'])
assets_json = read_json("#{ws['root']}/migration/assets.json", { 'problems' => [] })
files = list_files(dist)

redirects = []
if File.file?("#{dist}/_redirects")
  File.binread("#{dist}/_redirects").force_encoding(Encoding::UTF_8).split("\n", -1).each do |l|
    parts = php_trim(l).split(/\s+/, -1)
    redirects << [rawurldecode(parts[0]), parts[1]] if (parts[0] || '') != '' && !parts[0].start_with?('#') && !parts[1].nil?
  end
end
redirected = lambda do |p|
  redirects.any? { |f, _| f == p || f == php_rtrim(p, '/') || (f.end_with?('*') && p.start_with?(f[0...-1])) }
end
norm_path = lambda do |p|
  segs = []
  p.split('/', -1).each do |s|
    if s == '..' then segs.pop
    elsif s != '.' then segs << s
    end
  end
  segs.join('/')
end
served = lambda do |p|
  clean = norm_path.(p.split(/[?#]/, -1)[0] || '')
  next 'file' if files.key?(clean)
  no_slash = php_rtrim(clean, '/')
  next 'page' if files.key?("#{no_slash}/index.html") || files.key?("#{no_slash}.html") || (clean == '/' && files.key?('/index.html'))
  next 'redirect' if redirected.(clean)
  nil
end

missing_old = []
base_path = read_json("#{ws['data']}/site.json", {})['basePath'] || '/'
hosts = survey['hosts'] || []
origin = survey['origin'] || 'https://example.invalid'
# pages that were already gone on the old site (listed in its sitemap, but 404/410 when crawled)
gone_on_old = {}
Array(crawl['failures']).each { |p, s| gone_on_old[p] = true if s == 404 || s == 410 }
# sample runs only promise their 3 target pages
old_paths = if present?(crawl['sample'])
              Array(crawl['sample']['targets']).select { |p| crawl_pages.key?(p) }
            else
              (crawl_pages.keys.reject { |p| crawl_queries.key?(p) } + Array(survey['sitemapPaths']).reject { |p| gone_on_old.key?(p) })
                .select { |p| p.start_with?(base_path) }.uniq
            end
old_set = old_paths.to_h { |p| [p, true] }
old_paths.each { |p| missing_old << p unless served.(p) }

# old query URLs (/blogs/?query-9-page=2, /?p=12): a static host serves the base page for them, so they are covered
# only if the base page carries the alias script and the target exists
html_of = lambda do |p|
  n = php_rtrim(p, '/')
  ["#{n}/index.html", "#{n}.html", p == '/' ? '/index.html' : nil].each { |f| return utf8(File.binread(dist + f)) if f && files.key?(f) }
  ''
end
alias_cache = {}
aliases = lambda do |b|
  alias_cache[b] ||= begin
    m = html_of.(b).match(%r{<script id="wp2cf-query-alias">[\s\S]*?\}\)\((\{[\s\S]*?\})\)</script>})
    o = m ? (JSON.parse(m[1]) rescue nil) : nil
    present?(o) && o.is_a?(Hash) ? o : {}
  end
end
old_queries = present?(crawl['sample']) ? [] : crawl_queries.values + Array(crawl['redirects']).map { |r| r[0] }.select { |f| f.to_s.include?('?') }
old_queries.uniq.each do |from|
  old_set[from] = true
  b, key = from.split('?', 2)
  t = aliases.(b)[key || '']
  missing_old << from if blank?(t) || !served.(t.to_s)
end

# internal links / assets in built HTML
broken = {}
query_links = {}
record = ->(map, t, f) { (map[t] ||= []) << f if (map[t] || []).size < 3 }
files.each_key do |f|
  next unless f.end_with?('.html')
  html = utf8(File.binread(dist + f))
  page_url = php_rtrim(origin, '/') + f.sub(/index\.html\z/, '')
  html.scan(/<a\s[^>]*?href=["']([^"']*\?[^"']*)["']/) do |href,|
    q = query_path(href.gsub('&amp;', '&'), page_url, hosts)
    next if !q || (present?(al = aliases.(q['base'])[q['key']]) && served.(al.to_s))
    record.(query_links, q['from'], f)
  end
  html.scan(%r{(?:href|src|data-src|poster)=["'](/(?!/)[^"'#?\s]*)|srcset=["']([^"']+)["']|url\((?:['"]?)(/(?!/)[^'")?#]+)}) do |m1, m2, m3|
    targets = if present?(m2)
                m2.split(',', -1).map { |s| php_trim(s).split(/\s+/, -1)[0].to_s }.select { |s| s.start_with?('/') && !s.start_with?('//') }
              else
                [present?(m1) ? m1 : m3.to_s]
              end
    targets.each do |t|
      t = rawurldecode(t.gsub('&amp;', '&'))
      next if t == '' || served.(t)
      record.(broken, t, f)
    end
  end
end
# CSS url() references
files.each_key do |f|
  next unless f.end_with?('.css')
  css = File.binread(dist + f).force_encoding(Encoding::UTF_8)
  css = css.b unless css.valid_encoding?
  css.scan(/url\(\s*['"]?([^'")]+)['"]?\s*\)/) do |u,|
    u = php_trim(u)
    next if u.start_with?('data:') || u.match?(%r{\A(https?:)?//}) || u.start_with?('#')
    t = norm_path.(u.start_with?('/') ? u : "#{File.dirname(f)}/#{u}").split(/[?#]/, -1)[0] || ''
    t = utf8(t)
    record.(broken, t, f) unless served.(t)
  end
end
empty = files.filter_map { |f, s| f if s.zero? && f.match?(ASSET_EXT_RE) } # a 0-byte image/CSS/JS is a failed download
big = files.filter_map { |f, s| f if s > 25 * 1024 * 1024 }
index = read_json("#{ws['root']}/migration/index.json", [])
forms_pages = (index.is_a?(Array) ? index : []).count { |i| present?(i['forms']) }
missing_old = missing_old.uniq
rows = ->(h, n) { h.first(n).map { |t, on| { 'target' => t, 'on' => on } } }
result = {
  'oldUrls' => old_set.size, 'oldUrlsServed' => old_set.size - missing_old.size,
  'coverage' => old_set.empty? ? 0 : (100.0 * (old_set.size - missing_old.size) / old_set.size).round(2),
  'missingOld' => missing_old.first(200), 'goneOnOld' => gone_on_old.keys.first(100),
  'crawlTruncated' => crawl['truncated'] || 0,
  'brokenInternal' => broken.size, 'queryLinks' => query_links.size,
  'queryLinksSample' => rows.(query_links, 50),
  'brokenSample' => rows.(broken, 100),
  'emptyFiles' => empty.first(100), 'distFiles' => files.size, 'fileLimitOk' => files.size <= 20_000, 'filesOver25MB' => big,
  'assetsLeftOnOrigin' => Array(assets_json['problems']).select { |p| p['status'] == 'too-large' }.map { |p| p['path'] },
  'pagesWithForms' => forms_pages, 'redirects' => redirects.size
}
write_json("#{ws['root']}/migration/verify.json", result)
puts php_json(result.merge('missingOld' => result['missingOld'].first(20), 'brokenSample' => result['brokenSample'].first(20)), pretty: true, unicode: false)
fails = !missing_old.empty? || !query_links.empty? || (present?(a['strict-links']) && !broken.empty?) || !empty.empty? ||
        present?(crawl['truncated']) || !big.empty? || !result['fileLimitOk']
exit(fails ? 1 : 0)
