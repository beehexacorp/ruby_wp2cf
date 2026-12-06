require_relative '../lib/util'
require_relative '../lib/png'
require 'open3'
require 'tmpdir'

def executable(name)
  return nil if blank?(name)
  return name if File.file?(name) && File.executable?(name)
  ENV.fetch('PATH', '').split(File::PATH_SEPARATOR).map { |d| File.join(d, name) }.find { |f| File.file?(f) && File.executable?(f) }
end

a = cli_args
fail!('usage: compare --out <ws> --target <url>', 2) unless present?(a['target'])
ws = workspace(File.expand_path(a['out'] || '.'))
out = "#{ws['root']}/migration/compare"
rotate_output(out)
FileUtils.mkdir_p(out)
report = []
Dir.mktmpdir('wp2cf-ruby-compare') do |tmp|
  script = File.join(__dir__, 'shot.mjs')
  probe = "#{tmp}/probe.json"
  write_file(probe, '[]')
  node = executable('node')
  playwright = node && blank?(ENV['WP2CF_NO_PLAYWRIGHT']) && system(node, script, probe, out: File::NULL, err: File::NULL)
  chrome = [ENV['WP2CF_CHROME'], 'chromium', 'chromium-browser', 'google-chrome', 'google-chrome-stable', 'chrome'].filter_map { |c| executable(c) }.first ||
           Dir.glob(File.expand_path('~/.cache/ms-playwright/chromium-*/chrome-linux*/chrome')).first
  unless playwright || chrome
    reason = 'no usable Playwright or Chrome/Chromium browser'
    fix = 'Install Playwright and its Chromium browser, or set WP2CF_CHROME to a Chrome executable.'
    write_json("#{out}/report.json", [{ skipped: true, reason: reason, fix: fix }])
    fail!("compare skipped: #{reason}. #{fix}", 2)
  end
  logmsg("screenshots via #{playwright ? 'Playwright' : 'Chrome CLI (no scrolling)'}")
  survey = read_json(ws['survey']) || fail!('run survey first')
  index = migration_json(ws, 'index', [])
  base = read_json("#{ws['data']}/site.json", {})['basePath'] || '/'
  paths = if present?(a['paths'])
            a['paths'].split(',')
          else
            seed = [base, *index.uniq { |row| row['kind'] }.map { |row| row['permalink'] }].uniq
            seed + (index.map { |row| row['permalink'] } - seed).sample([a.fetch('n', 12).to_i - seed.size, 0].max, random: Random.new(7))
          end
  aliases = migration_json(ws, 'crawl')['queries']
  aliases = {} unless aliases.is_a?(Hash)
  h = [a.fetch('height', 3000).to_i, 1].max
  mobile = 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148 Safari/604.1'
  pairs = [['desktop', 1366, nil], ['mobile', 390, mobile]].flat_map do |vp, w, ua|
    paths.map do |p|
      old_path, q = aliases.fetch(p, p).split('?', 2)
      urls = [survey['origin'].sub(%r{/+\z}, '') + enc_path(old_path) + (q ? "?#{q}" : ''),
              a['target'].sub(%r{/+\z}, '') + enc_path(p)]
      jobs = urls.each_with_index.map do |url, i|
        { 'url' => url, 'width' => w, 'height' => 900, 'ua' => ua, 'out' => "#{tmp}/#{hash36(vp + p)}-#{i}.png" }
      end
      [vp, w, p, jobs]
    end
  end
  all = pairs.flat_map(&:last)
  done = {}
  if playwright
    jobs_file = "#{tmp}/jobs.json"
    write_file(jobs_file, JSON.generate(all))
    stdout, status = Open3.capture2(node, script, jobs_file)
    parsed = status.success? ? JSON.parse(stdout) : []
    done = parsed.to_h { |r| [r['out'], r['ok']] }
  else
    all.each do |job|
      args = ['--headless=new', '--no-sandbox', '--disable-gpu', '--hide-scrollbars', '--force-device-scale-factor=1',
              "--window-size=#{job['width']},#{h}", "--virtual-time-budget=#{ENV.fetch('WP2CF_WAIT_MS', '15000')}",
              '--run-all-compositor-stages-before-draw', "--screenshot=#{job['out']}"]
      args << "--user-agent=#{job['ua']}" if job['ua']
      pid = Process.spawn(chrome, *args, job['url'], out: File::NULL, err: File::NULL)
      begin
        Timeout.timeout(90) { Process.wait(pid) }
      rescue Timeout::Error
        Process.kill('KILL', pid) rescue nil
        Process.wait(pid) rescue nil
      end
      done[job['out']] = File.size?(job['out'])
    end
  end
  pairs.each do |vp, w, p, jobs|
    old, new_img = jobs.map { |j| j['out'] }
    row = { path: p, viewport: vp, old: done[old] ? 'ok' : 'screenshot failed', new: done[new_img] ? 'ok' : 'screenshot failed' }
    if done[old] && done[new_img]
      begin
        x, y = [old, new_img].map { |f| ScreenshotPNG.load(f) }
        ha, hb = [x, y].map { |im| playwright ? im[1] : ScreenshotPNG.content_height(im) }
        file = "#{p == '/' ? 'home' : slugify(p)}-#{vp}.png"
        pct = ScreenshotPNG.compare(x, y, w, [[ha, hb].max, playwright ? 5000 : h].min, "#{out}/#{file}")
        row.merge!(diffPct: pct, heightOld: ha, heightNew: hb, image: "migration/compare/#{file}")
      rescue StandardError => e
        row[:error] = e.message
      end
    end
    report << row
    logmsg("compare #{vp} #{p} → #{row.key?(:diffPct) ? "#{row[:diffPct]}%" : row[:error] || 'screenshot failed'}")
  end
end
report.sort_by! { |r| -r.fetch(:diffPct, 999) }
write_json("#{out}/report.json", report)
ok = report.filter_map { |r| r[:diffPct] }
puts json_pretty(samples: report.size, avgDiffPct: ok.empty? ? nil : (ok.sum / ok.size.to_f).round(2), worst: report.first(6))
