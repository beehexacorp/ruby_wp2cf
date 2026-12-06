require_relative '../lib/util'
require_relative '../lib/assets'
require 'pathname'

a = cli_args
ws = workspace(File.expand_path(a['out'] || '.'))
dist = "#{ws['root']}/dist"
fail!('run build first') unless File.directory?(dist)
files = list_files(dist)
survey = read_json(ws['survey'], {})
crawl = migration_json(ws, 'crawl')
assets = migration_json(ws, 'assets')
redirects = File.file?("#{dist}/_redirects") ? File.readlines("#{dist}/_redirects").reject { |l| l.start_with?('#') }.filter_map { |l| l.split.first }.map { |p| rawurldecode(p) } : []
norm = ->(p) { Pathname.new(p).cleanpath.to_s }
served = lambda do |path|
  p = norm.call(path.split(/[?#]/, 2).first)
  n = p.sub(%r{/+\z}, '')
  files.key?(p) || files.key?("#{n}/index.html") || files.key?("#{n}.html") ||
    redirects.any? { |r| r == p || (r.end_with?('*') && p.start_with?(r[0...-1])) }
end
gone = Array(crawl['failures']).filter_map { |p, status| p if [404, 410].include?(status) }.uniq
pages = crawl['pages'] || {}
queries = crawl['queries'].is_a?(Hash) ? crawl['queries'] : {}
base = read_json("#{ws['data']}/site.json", {})['basePath'] || '/'
sample = present?(crawl['sample'])
old = if sample
        Array(crawl['sample']['targets'])
      else
        (pages.respond_to?(:keys) ? pages.keys : []).reject { |p| queries.key?(p) }
          .concat(Array(survey['sitemapPaths']) - gone).select { |p| p.start_with?(base) }
      end.uniq
missing = old.reject { |p| served.call(p) }
cache = {}
alias_target = lambda do |b, key|
  paths = ["#{b.sub(%r{/+\z}, '')}/index.html", "#{b.sub(%r{/+\z}, '')}.html"]
  cache[b] ||= begin
    f = paths.find { |p| files.key?(p) }
    html = f ? utf8(File.binread(dist + f)) : ''
    payload = html[/<script id="wp2cf-query-alias">.*?\}\)\((\{.*?\})\)<\/script>/m, 1]
    payload ? JSON.parse(payload) : {}
  rescue JSON::ParserError
    {}
  end
  target = cache[b][key]
  target && served.call(target)
end
unless sample
  qs = (queries.values + Array(crawl['redirects']).map(&:first).select { |p| p.include?('?') }).uniq
  qs.each do |from|
    old << from
    missing << from unless alias_target.call(*from.split('?', 2))
  end
end
broken = Hash.new { |h, k| h[k] = [] }
query_links = Hash.new { |h, k| h[k] = [] }
record = ->(map, t, f) { map[t] << f if map[t].size < 3 }
origin = (survey['origin'] || 'https://example.invalid').sub(%r{/+\z}, '')
files.each_key do |f|
  if f.end_with?('.html')
    html = utf8(File.binread(dist + f))
    html.scan(/<a\s[^>]*?href=["']([^"']*\?[^"']*)["']/).each do |href,|
      q = query_path(href, origin + f.sub(/index\.html\z/, ''), survey['hosts'] || [])
      record.call(query_links, q['from'], f) if q && !alias_target.call(q['base'], q['key'])
    end
    html.scan(%r{(?:href|src|data-src|poster)=["'](/(?!/)[^"'#?\s]*)|srcset=["']([^"']+)["']|url\(["']?(/(?!/)[^'")?#]+)}).each do |v, set, css|
      targets = set ? set.split(',').filter_map { |s| s.split.first }.grep(%r{\A/(?!/)}) : [v || css]
      targets.each do |t|
        t = rawurldecode(html_entity_decode(t))
        record.call(broken, t, f) unless t.empty? || served.call(t)
      end
    end
  elsif f.end_with?('.css')
    utf8(File.binread(dist + f)).scan(/url\(\s*['"]?([^'")]+)['"]?\s*\)/).each do |u,|
      u = u.strip
      next if u.match?(%r{\A(?:data:|(?:https?:)?//|#)}) || u.empty?
      t = norm.call(u.start_with?('/') ? u : "#{File.dirname(f)}/#{u}").split(/[?#]/, 2).first
      record.call(broken, t, f) unless served.call(t)
    end
  end
end
missing.uniq!
empty = files.filter_map { |p, size| p if size.zero? && p.match?(ASSET_EXT) }
big = files.filter_map { |p, size| p if size > 25 * 1024 * 1024 }
sample_rows = ->(h, n) { h.first(n).map { |p, on| { target: p, on: on } } }
truncated = crawl['truncated'] || 0
ok_limit = files.size <= 20_000
result = {
  oldUrls: old.size, oldUrlsServed: old.size - missing.size,
  coverage: old.empty? ? 0 : (100.0 * (old.size - missing.size) / old.size).round(2),
  missingOld: missing.first(200), goneOnOld: gone.first(100), crawlTruncated: truncated,
  brokenInternal: broken.size, queryLinks: query_links.size, queryLinksSample: sample_rows.call(query_links, 50),
  brokenSample: sample_rows.call(broken, 100), emptyFiles: empty.first(100), distFiles: files.size,
  fileLimitOk: ok_limit, filesOver25MB: big,
  assetsLeftOnOrigin: Array(assets['problems']).filter_map { |p| p['path'] if p['status'] == 'too-large' },
  pagesWithForms: migration_json(ws, 'index', []).count { |i| present?(i['forms']) },
  redirects: redirects.size
}
write_json("#{ws['root']}/migration/verify.json", result)
puts json_pretty(result.merge(missingOld: missing.first(20), brokenSample: sample_rows.call(broken, 20)))
exit(missing.empty? && !old.empty? && query_links.empty? && (!present?(a['strict-links']) || broken.empty?) &&
     empty.empty? && truncated.zero? && big.empty? && ok_limit ? 0 : 1)
