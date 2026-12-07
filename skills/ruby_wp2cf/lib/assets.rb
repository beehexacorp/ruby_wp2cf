# frozen_string_literal: false
# Downloads same-site static assets into public/ at the SAME path, so every old URL keeps working.
# CSS is parsed for url()/@import and fetched recursively; absolute site URLs inside CSS are relativized.
# Port of lib/assets.php (php_wp2cf 0.1.3).

ASSET_EXT = /\.(jpe?g|png|gif|webp|avif|svg|ico|bmp|tiff?|css|js|mjs|json|map|woff2?|ttf|otf|eot|mp4|webm|ogg|mp3|wav|m4a|pdf|docx?|xlsx?|pptx?|zip|rar|7z|csv|txt|xml|gz)\n?\z/i
MAX_FILE = 25 * 1024 * 1024 # Workers static assets per-file limit

class Assets
  attr_accessor :seen, :queue

  def initialize(origin, hosts, public_dir, concurrency = 8, base_path = '/')
    @origin = origin
    @hosts = hosts
    @public_dir = public_dir
    @concurrency = concurrency
    @base_path = base_path
    @seen = {}  # path => 'ok' | 'pending' | 'missing:404' | 'too-large' | 'error'
    @queue = {} # path => true
  end

  def asset?(p)
    !p.nil? && p != '' && p.match?(ASSET_EXT) && !p.start_with?('/wp-admin') && !p.start_with?('/wp-json') &&
      (p.start_with?(@base_path) || p.match?(%r{\A/(wp-content|wp-includes)/})) # subdirectory installs: stay inside the site
  end

  # Scan an HTML/CSS/JSON string for same-site asset URLs and queue them.
  def collect(str, base = nil)
    return if blank?(str)
    base ||= @origin
    s = str.gsub('\/', '/')
    s.scan(%r{(?:https?:)?//[^\s"'()<>,]+|(?<=["'(\s,=])/(?!/)[^\s"'()<>,]+}) do
      u = Regexp.last_match(0).gsub('&amp;', '&').sub(/[.;]+\z/, '')
      p = site_path(u, base, @hosts)
      @queue[p] = true if asset?(p) && !@seen.key?(p)
    end
    s.scan(/\b(?:src|href|data-src|data-lazy-src|poster)=["']([^"'\s]+)["']|\bsrcset=["']([^"']+)["']/i) do |one, set|
      candidates = present?(set) ? set.split(',').map { |entry| php_trim(entry).split(/\s+/)[0].to_s } : [one.to_s]
      candidates.each do |u|
        u = u.gsub('&amp;', '&')
        next if u == '' || u.match?(%r{\A(?:[/#?\{]|[a-z][a-z0-9+.-]*:)}i)
        p = site_path(u, base, @hosts)
        @queue[p] = true if asset?(p) && !@seen.key?(p)
      end
    end
  end

  def flush
    until @queue.empty?
      batch = @queue.keys
      @queue = {}
      todo = {}
      batch.each do |p|
        next if @seen.key?(p)
        dest = @public_dir + p
        if File.file?(dest) && File.size(dest) > 0 && !p.end_with?('.css')
          @seen[p] = 'ok'
          next
        end
        @seen[p] = 'pending'
        todo[p] = @origin.sub(%r{/+\z}, '') + enc_path(p)
      end
      todo.each_slice(40) do |slice|
        chunk = slice.to_h
        http_many(chunk, @concurrency, 3).each { |p, r| store(p, chunk[p], r) }
      end
    end
  end

  def collect_css(css, base)
    css.scan(/url\(\s*(['"]?)([^'")]+)\1\s*\)|@import\s+(['"])([^'"]+)\3/) do
      m = Regexp.last_match
      u = php_trim(present?(m[2]) ? m[2] : m[4].to_s)
      next if u == '' || u.start_with?('data:')
      p = site_path(u, base, @hosts)
      @queue[p] = true if asset?(p) && !@seen.key?(p)
    end
  end

  def summary
    s = {}
    @seen.each_value { |v| k = v.split(':')[0]; s[k] = (s[k] || 0) + 1 }
    s
  end

  def problems = @seen.reject { |_, v| v == 'ok' }.map { |p, v| { 'path' => p, 'status' => v } }

  private

  def store(p, url, r)
    unless r['ok']
      @seen[p] = r['status'] != 0 ? "missing:#{r['status']}" : 'error'
      logmsg('asset error', p, r['error']) if r['status'] == 0
      return
    end
    if r['body'].bytesize > MAX_FILE
      @seen[p] = 'too-large'
      logmsg('too large (>25MB), left on origin:', p)
      return
    end
    dest = @public_dir + p
    body = r['body']
    if p.end_with?('.css')
      css = body.dup.force_encoding(Encoding::UTF_8)
      css = body.b unless css.valid_encoding? # keep the original bytes (PHP writes them untouched)
      collect_css(css, url)
      body = relativize(css, @hosts)
    end
    begin
      FileUtils.mkdir_p(File.dirname(dest))
      File.binwrite(dest, body)
    rescue SystemCallError
      @seen[p] = 'error'
      logmsg('asset not written', p, '(a file and a folder share this path, or the disk is full)')
      return
    end
    @seen[p] = 'ok'
  end
end
