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

# PHP trim(): only " \t\n\r\0\x0B" (Ruby's strip also removes \f)
PHP_WS = " \t\n\r\0\v".freeze
def php_trim(s, chars = PHP_WS)
  s = s.to_s
  re = Regexp.escape(chars)
  s.sub(/\A[#{re}]+/, '').sub(/[#{re}]+\z/, '')
end

def php_rtrim(s, chars = PHP_WS) = s.to_s.sub(/[#{Regexp.escape(chars)}]+\z/, '')

# PCRE with /u (UTF + UCP): \s = \h, \v and Unicode Z (Ruby's \s is ASCII only)
U_SPACE = "[\\t\\n\\v\\f\\r \\u0085\\u00a0\\u1680\\u180e\\u2000-\\u200a\\u2028\\u2029\\u202f\\u205f\\u3000]"
U_SPACES = Regexp.new("#{U_SPACE}+")

# PHP float → string as json_encode / echo write it with serialize_precision -1 (shortest repr, %.17G-style layout)
def php_float(f)
  return f.to_s if f.nan? || f.infinite?
  return (1 / f).negative? ? '-0' : '0' if f.zero?
  m = format('%.17e', f) # only for the sign; digits come from Ruby's shortest round-trip repr
  r = f.abs.to_s # "123.45", "1.0e+20", "1.5e-07"
  mant, exp = r.split('e')
  ip, fp = mant.split('.')
  digits = (ip + (fp || '')).sub(/\A0+/, '')
  lead = ip.sub(/\A0+/, '').length
  decpt = (exp ? exp.to_i : 0) + (lead.zero? ? -(fp.to_s[/\A0*/].length) : lead)
  digits = digits.sub(/0+\z/, '')
  digits = '0' if digits.empty?
  neg = m.start_with?('-') ? '-' : ''
  if decpt.negative? ? decpt < -3 : decpt > 17
    e = decpt - 1
    "#{neg}#{digits[0]}.#{digits.length > 1 ? digits[1..] : '0'}e#{e.negative? ? '-' : '+'}#{e.abs}"
  elsif decpt <= 0
    "#{neg}0.#{'0' * -decpt}#{digits}"
  elsif digits.length <= decpt
    "#{neg}#{digits}#{'0' * (decpt - digits.length)}"
  else
    "#{neg}#{digits[0, decpt]}.#{digits[decpt..]}"
  end
end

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

# Proxy from the environment the way curl reads it (http_proxy, https_proxy, all_proxy, no_proxy). Not Net::HTTP's
# own :ENV lookup, which resolves the target host first to skip loopback addresses.
def env_proxy(uri)
  v = uri.scheme == 'https' ? (ENV['https_proxy'] || ENV['HTTPS_PROXY']) : ENV['http_proxy']
  v = ENV['all_proxy'] || ENV['ALL_PROXY'] if v.nil? || v.empty?
  return nil if v.nil? || v.empty?
  no = ENV['no_proxy'] || ENV['NO_PROXY']
  return nil if no && !no.empty? && (no.strip == '*' || !URI::Generic.use_proxy?(uri.hostname, uri.hostname, uri.port, no))
  URI.parse(v.include?('://') ? v : "http://#{v}")
end

def http_request(url, accept: nil)
  cur = url
  redirects = 0
  loop do
    uri = http_uri(cur)
    raise 'unsupported scheme' unless uri.is_a?(URI::HTTP)
    proxy = env_proxy(uri)
    if proxy
      # Like curl: through a proxy the proxy resolves the host, so no local DNS lookup is made.
      http = Net::HTTP.new(uri.host, uri.port, proxy.hostname, proxy.port, proxy.user, proxy.password)
    else
      http = Net::HTTP.new(uri.host, uri.port, nil)
      http.ipaddr = Addrinfo.getaddrinfo(uri.host, nil, Socket::AF_INET, :STREAM).first&.ip_address or raise "no IPv4 address for #{uri.host}"
    end
    http.use_ssl = uri.scheme == 'https'
    http.open_timeout = 20
    http.read_timeout = 120
    http.ssl_timeout = 20
    req = Net::HTTP::Get.new(uri)
    req['User-Agent'] = UA
    req['Accept'] = accept || '*/*'
    res = http.start { |h| h.request(req) }
    headers = {}
    res.to_hash.each { |k, v| headers[k.downcase] = Array(v).last.to_s.strip } # curl keeps the last of repeated headers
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
    final = uri.to_s
    final = final.sub(%r{\A([a-z][a-z0-9+.-]*://[^/?#]*)(?=[?#]|\z)}i, '\\1/') # curl's effective URL has a path
    return { 'status' => res.code.to_i, 'url' => final, 'body' => (res.body || '').b, 'headers' => headers, 'error' => '' }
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

# ---------- JSON (byte-compatible with PHP json_encode) ----------
# Defaults = JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE (U+2028/2029 are still escaped, as PHP does).
# unicode: false → non-ASCII as lowercase \uXXXX; slashes: false → "\/". Empty maps are written as [] (PHP arrays),
# maps with keys "0".."n-1" as lists, integral floats without ".0" (serialize_precision -1).
JSON_ESC = { '"' => '\\"', '\\' => '\\\\', '/' => '\\/', "\b" => '\\b', "\f" => '\\f', "\n" => '\\n', "\r" => '\\r', "\t" => '\\t' }.freeze

def php_json_str(s, slashes: true, unicode: true)
  re = if unicode then slashes ? /["\\\x00-\x1f  ]/ : %r{["\\/\x00-\x1f  ]}
       else slashes ? /["\\\x00-\x1f]|[^\x00-\x7f]/ : %r{["\\/\x00-\x1f]|[^\x00-\x7f]}
       end
  body = utf8(s).gsub(re) do |c|
    JSON_ESC[c] || c.encode(Encoding::UTF_16BE).unpack('n*').map { |u| format('\\u%04x', u) }.join
  end
  "\"#{body}\""
end

def php_list_keys?(h) = h.each_key.with_index.all? { |k, i| k.to_s == i.to_s }

def php_json(v, pretty: false, slashes: true, unicode: true, level: 0)
  rec = ->(x) { php_json(x, pretty: pretty, slashes: slashes, unicode: unicode, level: level + 1) }
  case v
  when nil then 'null'
  when true then 'true'
  when false then 'false'
  when Integer then v.to_s
  when Float then php_float(v)
  when String, Symbol then php_json_str(v.to_s, slashes: slashes, unicode: unicode)
  when Hash
    return '[]' if v.empty?
    return php_json(v.values, pretty: pretty, slashes: slashes, unicode: unicode, level: level) if php_list_keys?(v)
    items = v.map { |k, x| "#{php_json_str(k.to_s, slashes: slashes, unicode: unicode)}:#{pretty ? ' ' : ''}#{rec.(x)}" }
    pretty ? "{\n#{items.map { |i| '    ' * (level + 1) + i }.join(",\n")}\n#{'    ' * level}}" : "{#{items.join(',')}}"
  when Array
    return '[]' if v.empty?
    items = v.map { |x| rec.(x) }
    pretty ? "[\n#{items.map { |i| '    ' * (level + 1) + i }.join(",\n")}\n#{'    ' * level}]" : "[#{items.join(',')}]"
  else php_json_str(v.to_s, slashes: slashes, unicode: unicode)
  end
end

def json_enc(v) = php_json(v)
def json_pretty(v) = php_json(v, pretty: true)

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

# PHP html_entity_decode($s) (ENT_QUOTES | ENT_SUBSTITUTE | ENT_HTML401): only `&name;` (HTML 4.01 names, so not
# &apos;) and `&#n;` / `&#xh;` with the semicolon; code points HTML 4.01 does not allow stay encoded.
HTML4_ENTITIES = Nokogiri::HTML4::EntityLookup.new
def html4_cp_allowed?(c)
  (c >= 0x20 && c <= 0x7E) || c == 0x0A || c == 0x09 || c == 0x0D || (c >= 0xA0 && c <= 0xD7FF) ||
    (c >= 0xE000 && c <= 0x10FFFF && (c & 0xFFFF) < 0xFFFE && (c < 0xFDD0 || c > 0xFDEF))
end

def html_entity_decode(s)
  return s unless s.include?('&')
  s.gsub(/&(?:#([0-9]+)|#[xX]([0-9a-fA-F]+)|([A-Za-z0-9]+));/) do
    m = Regexp.last_match
    if m[3]
      e = m[3] == 'apos' ? nil : HTML4_ENTITIES[m[3]]
      e ? [e.value].pack('U') : m[0]
    else
      digits = m[1] || m[2]
      c = digits.length > 8 && digits.sub(/\A0+/, '').length > 8 ? 0x110000 : digits.to_i(m[1] ? 10 : 16)
      html4_cp_allowed?(c) ? [c].pack('U') : m[0]
    end
  end
end

def site_hosts(origin)
  h = url_host(origin).to_s.sub(/\Awww\./, '')
  [h, "www.#{h}"]
end

# Resolve u against base like new URL(u, base). Returns parsed parts or nil.
def resolve_url(u, base)
  u = php_trim(html_entity_decode(u.to_s))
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
  decoded_path(p['path'])
end

# Percent-decode a URL path and remove dot segments again, so an encoded "%2E%2E%2F" cannot climb out of the
# site root (the path is used for file names). nil for paths with NUL bytes.
def decoded_path(path)
  d = rawurldecode(path)
  return nil if d.include?("\0")
  segs = []
  d.split('/', -1).each do |x|
    if x == '..' then segs.pop if segs.size > 1
    elsif x != '.' then segs << x
    end
  end
  d = segs.join('/')
  d == '' || d[0] != '/' ? '/' + d.sub(%r{\A/+}, '') : d
end

CONTENT_QUERY = /\A(query-\d+-page|paged|page|page_id|p|cat|tag|author|m|year|monthnum|day|cpage|e-page-[\w-]+|product-page)\n?\z/ # PCRE $ also matches before a final \n

# Static path for a same-site URL whose query string selects content, else nil:
# /blogs/?query-9-page=2 → {from=>'/blogs/?query-9-page=2', to=>'/blogs/query-9-page/2/', base=>'/blogs/', key=>'query-9-page=2'}
def query_path(u, base, hosts)
  p = resolve_url(u, base)
  return nil if !p || !hosts.include?(p['host']) || blank?(p['query'])
  pairs = parse_str_pairs(p['query'])
  kept = pairs.select { |k, v| k.match?(CONTENT_QUERY) && v.match?(/\A[\w-]+\n?\z/) }
  return nil if kept.empty?
  kept = kept.each_with_index.sort_by { |(k, _), i| [k.b, i] }.map(&:first)
  base_path = decoded_path(p['path'])
  return nil if base_path.nil?
  key = kept.map { |k, v| "#{k}=#{v}" }.join('&')
  dir = base_path.end_with?('/') ? base_path : "#{base_path}/"
  to = dir + kept.map { |k, v| k.match?(/\A(paged|page)\n?\z/) ? "page/#{v}/" : "#{k}/#{v}/" }.join
  { 'from' => "#{base_path}?#{key}", 'to' => to, 'base' => base_path, 'key' => key }
end

def parse_str_pairs(q)
  q.split('&').reject(&:empty?).map { |part| kv = part.split('=', 2); [urldecode(kv[0]), urldecode(kv[1] || '')] }
end

# Rewrite absolute same-site URLs to root-relative: https://site.com/a -> /a ; https:\/\/site.com\/a -> \/a
def relativize(s, hosts)
  hosts.each do |h|
    esc = Regexp.escape(h)
    s = s.gsub(%r{https?:\\/\\/#{esc}(?:\\/|(?=["'\s?#)<,]|\n?\z))}) { '\\/' }
    s = s.gsub(%r{(?<![\w.\-])(?:https?:)?//#{esc}(?:/|(?=["'\s?#)<,]|\n?\z))}) { '/' }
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

def strtolower(s) = s.to_s.tr('A-Z', 'a-z') # ASCII only, like PHP 8 strtolower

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

# Selectors behave like PHP's Dom (Lexbor): values of the attributes HTML lists as case-insensitive (rel, type,
# hreflang, …) match ignoring ASCII case, class and id too in quirks mode, and querySelector does not look
# inside <template> content.
CI_ATTRS = %w[accept accept-charset align alink axis bgcolor charset checked clear codetype color compact declare defer dir
              direction disabled enctype face frame hreflang http-equiv lang language link media method multiple nohref
              noresize noshade nowrap readonly rel rev rules scope scrolling selected shape target text type valign
              valuetype vlink].freeze
UPPER = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ'.freeze
LOWER = 'abcdefghijklmnopqrstuvwxyz'.freeze
XPATH_CACHE = {}

def ci_xpath(attr_expr, value) = "translate(#{attr_expr},'#{UPPER}','#{LOWER}')#{value.downcase}"

def css_to_xpath(sel, prefix, quirks)
  XPATH_CACHE[[sel, prefix, quirks]] ||= begin
    visitor = Nokogiri::CSS::XPathVisitor.new(builtins: Nokogiri::CSS::XPathVisitor::BuiltinsConfig::NEVER, doctype: :html5, prefix: prefix)
    Nokogiri::CSS.xpath_for(sel, visitor: visitor).map do |x|
      x = x.gsub(/@([\w-]+)='([^']*)'/) do
        m = Regexp.last_match
        CI_ATTRS.include?(m[1]) || (quirks && m[1] == 'id') ? "translate(@#{m[1]},'#{UPPER}','#{LOWER}')='#{m[2].downcase}'" : m[0]
      end
      x = x.gsub(/(contains|starts-with)\(@([\w-]+),'([^']*)'\)/) do
        m = Regexp.last_match
        CI_ATTRS.include?(m[2]) ? "#{m[1]}(translate(@#{m[2]},'#{UPPER}','#{LOWER}'),'#{m[3].downcase}')" : m[0]
      end
      x = x.gsub(/contains\(concat\(' ',normalize-space\(@class\),' '\),'([^']*)'\)/) { "contains(translate(concat(' ',normalize-space(@class),' '),'#{UPPER}','#{LOWER}'),'#{Regexp.last_match(1).downcase}')" } if quirks
      x
    end.join(' | ')
  end
end

def quirks?(n)
  d = n.document
  d.respond_to?(:quirks_mode) && d.quirks_mode.to_i == 1
end

def in_template?(el, root)
  cur = el.parent
  while cur && !cur.document?
    return true if cur.name == 'template' && cur.element? && cur.namespace.nil?
    break if cur == root
    cur = cur.parent
  end
  false
end

def qsa(root, sel)
  root.xpath(css_to_xpath(sel, './/', quirks?(root))).reject { |el| in_template?(el, root) }
rescue StandardError
  []
end

def qs(root, sel) = qsa(root, sel).first

# Element.matches(): does el itself match? Simple selectors (no combinators) are tested on el alone.
def matches?(el, sel)
  return false unless el&.element?
  simple = sel.gsub(/\[[^\]]*\]|"[^"]*"|'[^']*'|\([^)]*\)/, '').split(',').none? { |x| x.strip.match?(/[\s>+~]/) }
  if simple
    el.xpath(css_to_xpath(sel, 'self::', quirks?(el))).any?
  else
    el.document.xpath(css_to_xpath(sel, '//', quirks?(el))).include?(el)
  end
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

def template?(n) = n.element? && n.name == 'template' && n.namespace.nil?

# element children (a <template>'s content is not a child in PHP's DOM)
def kids(e) = template?(e) ? [] : e.element_children.to_a

def body_of(doc) = doc.at_xpath('/html/body')
def head_of(doc) = doc.at_xpath('/html/head')

# textContent: text of all descendant text nodes, except inside <template> content (and comments)
def text_content(n)
  return '' unless n
  return n.content.to_s if n.text? || n.cdata?
  return '' if n.comment? || template?(n)
  buf = +''
  n.children.each { |c| buf << text_content(c) }
  buf
end

def esc_html(s) = s.to_s.gsub('&', '&amp;').gsub('<', '&lt;').gsub('>', '&gt;')
def text_of(html) = php_trim(text_content(body_of(dom("<body>#{html}"))).gsub(U_SPACES, ' '))

# PHP rrmdir(): remove an output tree before writing a new one
def rrmdir(path) = FileUtils.rm_rf(path)

def migration_json(ws, name, fallback = {})
  read_json("#{ws['root']}/migration/#{name}.json", fallback)
end
