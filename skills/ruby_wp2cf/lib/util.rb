# frozen_string_literal: false
# Shared helpers for the wp2cf pipeline. Ruby 3.3+, stdlib (net/http, json, zlib, digest) + Nokogiri (HTML5 parser).
# Port of lib/util.php from php_wp2cf 0.1.3; behaviour and on-disk formats are kept identical.
require 'json'
require 'net/http'
require 'openssl'
require 'uri'
require 'socket'
require 'digest'
require 'fileutils'
require 'cgi'
require 'time'
require 'nokogiri'

UA = 'Mozilla/5.0 (compatible; wp2cf-migrator/1.0)'.freeze

def logmsg(*a) = $stderr.puts('[wp2cf] ' + a.join(' '))

def fail!(m, code = 1)
  $stderr.puts m
  exit code
end

# CLI args: --key value | --key=value | --flag ; positionals in o['_']
def cli_args(argv = ARGV)
  o = { '_' => [] }
  i = 0
  while i < argv.length
    a = argv[i]
    if a.start_with?('--')
      k, v = a[2..].split('=', 2)
      if !v.nil? then o[k] = v
      elsif argv[i + 1] && !argv[i + 1].start_with?('--') then o[k] = argv[i += 1]
      else o[k] = true
      end
    else
      o['_'] << a
    end
    i += 1
  end
  o
end

# PHP truthiness for the values that occur here (nil, false, '', '0', 0, [], {})
def blank?(v) = v.nil? || v == false || v == '' || v == '0' || v == 0 || ((v.is_a?(Array) || v.is_a?(Hash)) && v.empty?)
def present?(v) = !blank?(v)

def utf8(s)
  s = s.to_s.dup
  s.force_encoding(Encoding::UTF_8)
  s.valid_encoding? ? s : s.scrub("�")
end

# byte-based substr like PHP substr(); invalid tails become U+FFFD (as json_encode(JSON_INVALID_UTF8_SUBSTITUTE) would)
def bsubstr(s, start, len) = utf8((s.to_s.b.byteslice(start, len) || '').force_encoding(Encoding::UTF_8))

# ---------- HTTP ----------
def http_uri(url)
  u = url.b.gsub(/[^\x21-\x7E]|[<>"{}|\\^`\[\]]/n) { |c| format('%%%02X', c.ord) }
  # keep IPv6 hosts / ports intact: only path+query were escaped above in practice
  URI.parse(u.force_encoding(Encoding::UTF_8))
end

def http_request(url, accept: nil)
  cur = url
  redirects = 0
  loop do
    uri = http_uri(cur)
    raise 'unsupported scheme' unless uri.is_a?(URI::HTTP)
    ip = Addrinfo.getaddrinfo(uri.host, nil, Socket::AF_INET, :STREAM).first&.ip_address or raise "no IPv4 address for #{uri.host}"
    http = Net::HTTP.new(uri.host, uri.port)
    http.ipaddr = ip
    http.use_ssl = uri.scheme == 'https'
    http.open_timeout = 20
    http.read_timeout = 120
    http.ssl_timeout = 20
    req = Net::HTTP::Get.new(uri)
    req['User-Agent'] = UA
    req['Accept'] = accept || '*/*'
    res = http.start { |h| h.request(req) }
    headers = {}
    res.each_header { |k, v| headers[k.downcase] = v }
    if res.is_a?(Net::HTTPRedirection) && res['location'] && redirects < 8
      redirects += 1
      loc = res['location']
      nxt = begin
        URI.join(uri.to_s, http_uri(loc).to_s).to_s
      rescue StandardError
        p = resolve_url(loc, cur)
        p ? unparse_url(p) : (raise "bad redirect #{loc}")
      end
      cur = nxt
      next
    end
    return { 'status' => res.code.to_i, 'url' => uri.to_s, 'body' => (res.body || '').b, 'headers' => headers, 'error' => '' }
  end
end

def unparse_url(p)
  "#{p['scheme']}://#{p['host']}#{p['port'] ? ":#{p['port']}" : ''}#{p['path']}#{p['query'] ? "?#{p['query']}" : ''}#{p['fragment'] ? "##{p['fragment']}" : ''}"
end

# One response: {'ok','status','url' (final),'body','headers'(lowercase),'error'}
def http_one(url, o = {})
  r = begin
    http_request(url, accept: o['accept'])
  rescue StandardError, Timeout::Error => e
    { 'status' => 0, 'url' => url, 'body' => '', 'headers' => {}, 'error' => e.message.to_s[0, 200] }
  end
  s = r['status']
  # a 200 with an empty body (some origins do this under concurrent load) is a failed fetch, not an empty file
  if s >= 200 && s < 300 && s != 204 && r['body'] == '' && r['headers']['content-length'] != '0'
    r['status'] = 0
    r['error'] = 'empty body'
  end
  r['ok'] = r['status'] >= 200 && r['status'] < 300
  r
end

def http_get(url, o = {})
  tries = o['tries'] || 4
  last = { 'ok' => false, 'status' => 0, 'url' => url, 'body' => '', 'headers' => {}, 'error' => '' }
  tries.times do |i|
    r = http_one(url, o)
    if r['status'] == 429 || r['status'] >= 500 || r['status'] == 0
      last = r
      sleep(1.5 * ((i + 1)**2) / (r['status'] == 0 ? 2 : 1))
      next
    end
    return r
  end
  last
end

# Fetch many URLs concurrently (threads). urls: Hash key => url (or Array). Returns a Hash in input order.
def http_multi(urls, limit = 6, o = {})
  urls = urls.each_with_index.to_h { |u, i| [i, u] } if urls.is_a?(Array)
  q = Queue.new
  urls.each_key { |k| q << k }
  out = {}
  mutex = Mutex.new
  threads = Array.new([[limit, urls.size].min, 1].max) do
    Thread.new do
      loop do
        k = begin
          q.pop(true)
        rescue ThreadError
          break
        end
        r = http_one(urls[k], o)
        mutex.synchronize { out[k] = r }
      end
    end
  end
  threads.each(&:join)
  urls.keys.to_h { |k| [k, out[k]] }
end

# Retrying concurrent fetch: failed (429/5xx/network) URLs are retried up to tries times.
def http_many(urls, limit = 6, tries = 3, o = {})
  res = http_multi(urls, limit, o)
  (1...tries).each do |t|
    retry_keys = res.select { |_, r| r['status'] == 0 || r['status'] == 429 || r['status'] >= 500 }.keys
    break if retry_keys.empty?
    sleep(t * 2)
    again = http_multi(urls.slice(*retry_keys), [1, limit / 2].max, o)
    again.each { |k, r| res[k] = r }
  end
  res
end

class HttpError < StandardError
  attr_reader :code
  def initialize(msg, code) = (super(msg); @code = code)
end

# GET JSON; some hosts prepend garbage (BOM, PHP notices). Returns [data, headers] or raises HttpError.
def http_json(url)
  r = http_get(url, 'accept' => 'application/json')
  raise HttpError.new("HTTP #{r['status']} #{url}", r['status']) unless r['ok']
  t = utf8(r['body'])
  i = t =~ /[\[{]/
  t = t[i..] if i && i > 0
  begin
    [JSON.parse(t), r['headers']]
  rescue JSON::ParserError
    raise HttpError.new("bad JSON #{url}", 0) unless t.strip == 'null'
    [nil, r['headers']]
  end
end

# ---------- JSON (byte-compatible with PHP json_encode(JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE)) ----------
def php_json_value(v)
  case v
  when Hash then v.empty? ? [] : v.to_h { |k, x| [k.to_s, php_json_value(x)] }
  when Array then v.map { |x| php_json_value(x) }
  when String then utf8(v)
  else v
  end
end

def php_json_fix(s) = s.gsub("\u2028", '\u2028').gsub("\u2029", '\u2029')
def json_enc(v) = php_json_fix(JSON.generate(php_json_value(v)))
def json_pretty(v)
  format_json = lambda do |value, level|
    indent = '    ' * level
    next_indent = indent + '    '
    case value
    when Hash
      next '[]' if value.empty?
      inner = value.map { |key, child| "#{next_indent}#{json_enc(key.to_s)}: #{format_json.call(child, level + 1)}" }
      "{\n#{inner.join(",\n")}\n#{indent}}"
    when Array
      next '[]' if value.empty?
      inner = value.map { |child| next_indent + format_json.call(child, level + 1) }
      "[\n#{inner.join(",\n")}\n#{indent}]"
    else json_enc(value)
    end
  end
  format_json.call(v, 0)
end

# ---------- files ----------
def read_json(p, fallback = nil)
  return fallback unless File.file?(p)
  d = begin
    JSON.parse(utf8(File.binread(p)))
  rescue JSON::ParserError
    nil
  end
  d.nil? ? fallback : d
end

def write_file(p, v)
  FileUtils.mkdir_p(File.dirname(p))
  File.binwrite(p, v)
end

def write_json(p, v) = write_file(p, json_pretty(v) + "\n")

# All files below dir: relative path ('/a/b') => size, sorted
def list_files(dir)
  return {} unless File.directory?(dir)
  o = {}
  Dir.glob('**/*', File::FNM_DOTMATCH, base: dir).each do |rel|
    next if rel.end_with?('/.', '/..') || rel == '.' || rel == '..'
    f = File.join(dir, rel)
    o["/#{rel}"] = File.size(f) if File.file?(f)
  end
  o.sort.to_h
end

def copy_tree(src, dst)
  list_files(src).each_key do |rel|
    FileUtils.mkdir_p(File.dirname(dst + rel))
    FileUtils.cp(src + rel, dst + rel)
  end
end

# Frontmatter: `key: <json>` lines (JSON ⊂ YAML) — trivially parseable, still human-editable.
def frontmatter(obj, body)
  lines = obj.reject { |_, v| v.nil? }.map { |k, v| "#{k}: #{json_enc(v)}" }
  "---\n#{lines.join("\n")}\n---\n#{body}\n"
end

def parse_frontmatter(raw)
  m = raw.match(/\A---\r?\n(.*?)\r?\n---\r?\n?/m) or return [{}, raw]
  fm = {}
  m[1].split(/\r?\n/).each do |line|
    mm = line.match(/\A([A-Za-z0-9_]+):\s*(.*)\z/) or next
    fm[mm[1]] = begin
      JSON.parse(mm[2])
    rescue JSON::ParserError
      nil
    end
  end
  [fm, raw[m[0].length..]]
end

# ---------- URLs ----------
# PHP parse_url() equivalent (lenient, regex based). Keys: scheme host port user path query fragment.
def parse_url(u)
  m = u.match(%r{\A(?:([A-Za-z][A-Za-z0-9+.\-]*):)?(?://(?:([^@/?#]*)@)?(\[[^\]]*\]|[^:/?#]*)(?::(\d*))?)?([^?#]*)(?:\?([^#]*))?(?:#(.*))?\z}m)
  return nil unless m
  p = {}
  p['scheme'] = m[1] if m[1]
  if m[3]
    p['host'] = m[3]
    p['port'] = m[4].to_i if m[4] && m[4] != ''
    p['user'] = m[2] if m[2]
  end
  p['path'] = m[5] if m[5] && m[5] != ''
  p['query'] = m[6] if m[6]
  p['fragment'] = m[7] if m[7]
  p
end

def url_host(u) = parse_url(u)&.dig('host')
def url_path(u) = parse_url(u)&.dig('path')

def html_entity_decode(s)
  return s unless s.include?('&')
  CGI.unescapeHTML(s)
end

def site_hosts(origin)
  h = url_host(origin).to_s.sub(/\Awww\./, '')
  [h, "www.#{h}"]
end

# Resolve u against base like new URL(u, base). Returns parsed parts or nil.
def resolve_url(u, base)
  u = html_entity_decode(u.to_s).strip
  return nil if u == '' || u.match?(/\A(mailto|tel|javascript|data|sms):/i)
  u = "#{parse_url(base)&.dig('scheme') || 'https'}:#{u}" if u.start_with?('//')
  b = parse_url(base)
  return nil unless b && b['host']
  unless u.match?(%r{\A[a-z][a-z0-9+.\-]*://}i)
    origin = "#{b['scheme'] || 'https'}://#{b['host']}#{b['port'] ? ":#{b['port']}" : ''}"
    u = if u.start_with?('/') then origin + u
        elsif u.start_with?('?') then origin + (b['path'] || '/') + u
        elsif u.start_with?('#') then origin + (b['path'] || '/') + (b['query'] ? "?#{b['query']}" : '') + u
        else origin + (b['path'] || '/').sub(%r{[^/]*\z}, '') + u
        end
  end
  p = parse_url(u)
  return nil if !p || !p['host'] || !%w[http https].include?((p['scheme'] || '').downcase)
  segs = []
  (p['path'] || '/').split('/', -1).each { |s| s == '..' ? segs.pop : (segs << s unless s == '.') }
  path = segs.join('/')
  path = '/' + path.sub(%r{\A/+}, '') if path == '' || path[0] != '/'
  p['path'] = path
  p['host'] = p['host'].downcase
  p
end

def rawurldecode(s) = utf8(s.to_s.b.gsub(/%([0-9A-Fa-f]{2})/n) { Regexp.last_match(1).hex.chr })
def urldecode(s) = rawurldecode(s.to_s.tr('+', ' '))
def rawurlencode(s) = s.to_s.b.gsub(/[^A-Za-z0-9\-_.~]/n) { |c| format('%%%02X', c.ord) }.force_encoding(Encoding::UTF_8)
def enc_path(p) = p.split('/', -1).map { |x| rawurlencode(x) }.join('/')

# Path of a URL if it belongs to the site, else nil. Keeps trailing slash, drops query/hash.
def site_path(u, base, hosts)
  p = resolve_url(u, base)
  return nil if !p || !hosts.include?(p['host'])
  rawurldecode(p['path'])
end

CONTENT_QUERY = /\A(query-\d+-page|paged|page|page_id|p|cat|tag|author|m|year|monthnum|day|cpage|e-page-[\w-]+|product-page)\z/

# Static path for a same-site URL whose query string selects content, else nil:
# /blogs/?query-9-page=2 → {from=>'/blogs/?query-9-page=2', to=>'/blogs/query-9-page/2/', base=>'/blogs/', key=>'query-9-page=2'}
def query_path(u, base, hosts)
  p = resolve_url(u, base)
  return nil if !p || !hosts.include?(p['host']) || blank?(p['query'])
  pairs = parse_str_pairs(p['query'])
  kept = pairs.select { |k, v| k.match?(CONTENT_QUERY) && v.match?(/\A[\w-]+\z/) }
  return nil if kept.empty?
  kept = kept.each_with_index.sort_by { |(k, _), i| [k.b, i] }.map(&:first)
  base_path = rawurldecode(p['path'])
  key = kept.map { |k, v| "#{k}=#{v}" }.join('&')
  dir = base_path.end_with?('/') ? base_path : "#{base_path}/"
  to = dir + kept.map { |k, v| k.match?(/\A(paged|page)\z/) ? "page/#{v}/" : "#{k}/#{v}/" }.join
  { 'from' => "#{base_path}?#{key}", 'to' => to, 'base' => base_path, 'key' => key }
end

def parse_str_pairs(q)
  q.split('&').reject(&:empty?).map { |part| kv = part.split('=', 2); [urldecode(kv[0]), urldecode(kv[1] || '')] }
end

# Rewrite absolute same-site URLs to root-relative: https://site.com/a -> /a ; https:\/\/site.com\/a -> \/a
def relativize(s, hosts)
  hosts.each do |h|
    esc = Regexp.escape(h)
    s = s.gsub(%r{https?:\\/\\/#{esc}(?:\\/|(?=["'\s?#)<,]|\z))}) { '\\/' }
    s = s.gsub(%r{(?<![\w.\-])(?:https?:)?//#{esc}(?:/|(?=["'\s?#)<,]|\z))}) { '/' }
  end
  s
end

def slugify(s)
  s = s.to_s.downcase.gsub('đ', 'd')
  s = s.unicode_normalize(:nfd).gsub(/\p{Mn}/, '')
  s = s.gsub(/[^a-z0-9]+/, '-').gsub(/\A-+|-+\z/, '')
  s = s[0, 80]
  s == '' ? 'item' : s
end

def hash36(s) = Digest::SHA1.hexdigest(s.to_s.b)[0, 12].to_i(16).to_s(36)

def workspace(dir)
  {
    'root' => dir, 'survey' => "#{dir}/migration/survey.json", 'raw' => "#{dir}/migration/raw",
    'report' => "#{dir}/migration/report.md", 'content' => "#{dir}/content", 'data' => "#{dir}/content/_data", 'public' => "#{dir}/public"
  }
end

def realpath_or(p)
  File.realpath(p)
rescue StandardError
  p
end

# ---------- DOM (Nokogiri HTML5 parser + an HTML5 serializer matching PHP's Dom\HTMLDocument output) ----------
def dom(html) = Nokogiri::HTML5.parse(utf8(html), max_errors: 0, max_tree_depth: -1, max_attributes: -1)

VOID_EL = %w[area base basefont bgsound br col embed frame hr img input keygen link meta param source track wbr].freeze
RAW_TEXT_EL = %w[style script xmp iframe noembed noframes plaintext].freeze

def esc_text(s) = s.gsub('&', '&amp;').gsub(" ", '&nbsp;').gsub('<', '&lt;').gsub('>', '&gt;')
def esc_attr(s) = s.gsub('&', '&amp;').gsub(" ", '&nbsp;').gsub('"', '&quot;')

def attr_qname(a)
  pre = a.namespace&.prefix
  return a.name if pre.nil? || pre == ''
  pre == 'xmlns' && a.name == 'xmlns' ? 'xmlns' : "#{pre}:#{a.name}"
end

def ser_node(n, buf)
  case n.type
  when Nokogiri::XML::Node::ELEMENT_NODE
    name = n.name
    buf << '<' << name
    n.attribute_nodes.each { |a| buf << ' ' << attr_qname(a) << '="' << esc_attr(a.value) << '"' }
    buf << '>'
    return if VOID_EL.include?(name)
    raw = RAW_TEXT_EL.include?(name)
    n.children.each do |c|
      if raw && c.text? then buf << c.content
      else ser_node(c, buf)
      end
    end
    buf << '</' << name << '>'
  when Nokogiri::XML::Node::TEXT_NODE, Nokogiri::XML::Node::CDATA_SECTION_NODE
    buf << esc_text(n.content)
  when Nokogiri::XML::Node::COMMENT_NODE
    buf << '<!--' << n.content << '-->'
  when Nokogiri::XML::Node::DTD_NODE
    buf << '<!DOCTYPE ' << n.name.to_s << '>'
  when Nokogiri::XML::Node::PI_NODE
    buf << '<?' << n.name << ' ' << n.content << '>'
  when Nokogiri::XML::Node::DOCUMENT_NODE, Nokogiri::XML::Node::HTML_DOCUMENT_NODE, Nokogiri::XML::Node::DOCUMENT_FRAG_NODE
    n.children.each { |c| ser_node(c, buf) }
  end
end

def outer(n)
  buf = +''
  ser_node(n, buf)
  buf
end

def inner(n)
  buf = +''
  raw = n.element? && RAW_TEXT_EL.include?(n.name)
  n.children.each { |c| raw && c.text? ? buf << c.content : ser_node(c, buf) }
  buf
end

def qsa(root, sel)
  root.css(sel).to_a
rescue StandardError
  []
end

def qs(root, sel)
  root.at_css(sel)
rescue StandardError
  nil
end

def matches?(el, sel)
  el.matches?(sel)
rescue StandardError
  false
end

def closest(el, sel)
  cur = el
  while cur&.element?
    return cur if matches?(cur, sel)
    cur = cur.parent
  end
  nil
end

def body_of(doc) = doc.at_xpath('/html/body') || doc.at('body')
def head_of(doc) = doc.at_xpath('/html/head') || doc.at('head')
def text_content(n) = n ? n.content.to_s : ''
def esc_html(s) = s.to_s.gsub('&', '&amp;').gsub('<', '&lt;').gsub('>', '&gt;')
def text_of(html) = text_content(body_of(dom("<body>#{html}"))).gsub(/\s+/, ' ').strip

# Paths from URLs/frontmatter must stay within their output tree.
def safe_path?(path)
  path.is_a?(String) && path.start_with?('/') && !path.match?(/[\\\x00-\x1f\x7f]/) &&
    (path.split('/') & %w[. ..]).empty?
end

def output_path(root, path)
  fail!("unsafe output path: #{path.inspect}") unless safe_path?(path)
  current = root
  fail!("symlink output directory: #{current}") if File.symlink?(current)
  path.split('/').reject(&:empty?).each do |segment|
    current = File.join(current, segment)
    fail!("symlink output path: #{current}") if File.symlink?(current)
  end
  current
end

# Keep the previous generation, without mixing stale files into a new build.
def rotate_output(path)
  return unless File.exist?(path) || File.symlink?(path)
  require 'securerandom'
  File.rename(path, "#{path}.previous-#{SecureRandom.hex(6)}")
end

def migration_json(ws, name, fallback = {})
  read_json("#{ws['root']}/migration/#{name}.json", fallback)
end
