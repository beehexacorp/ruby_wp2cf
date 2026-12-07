require_relative '../lib/util'

ws = workspace((File.realpath(ARGV[0] || ".") rescue "."))
s = migration_json(ws, 'survey')
e = migration_json(ws, 'export')
v = migration_json(ws, 'verify')
c = migration_json(ws, 'compare/report', [])
d = c.select { |x| x.key?('diffPct') }
visual = if !d.empty?
           { avgDiffPct: (d.sum { |x| x['diffPct'] } / d.size.to_f).round(2),
             worst: d.first(5).map { |x| "#{x['viewport']} #{x['path']} #{x['diffPct']}%" } }
         elsif c.first&.dig('skipped')
           "skipped: #{c.first['reason']}"
         else
           c.empty? ? 'skipped' : 'no screenshots succeeded (see migration/compare/report.json)'
         end
puts json_pretty(workspace: ws['root'], mode: present?(e['sample']) ? 'sample (3 pages)' : 'full',
                 preview: present?(ARGV[1]) ? ARGV[1] : nil, origin: s['origin'], risks: s['risks'], export: e,
                 coverage: v['coverage'], missingOld: Array(v['missingOld']).size, brokenInternal: v['brokenInternal'],
                 assetsLeftOnOrigin: Array(v['assetsLeftOnOrigin']).size, pagesWithForms: v['pagesWithForms'], visual: visual)
