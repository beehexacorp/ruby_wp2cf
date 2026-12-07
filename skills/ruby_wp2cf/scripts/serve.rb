# Loopback-only static server for the local screenshot comparison.
require_relative '../lib/util'

dist, port_file = ARGV
def safe_path?(path) = path.start_with?('/') && !path.match?(/[\\\x00-\x1f\x7f]/) && (path.split('/') & %w[. ..]).empty?
server = TCPServer.new('127.0.0.1', 0)
write_file(port_file, server.addr[1].to_s)
types = { '.html' => 'text/html; charset=utf-8', '.css' => 'text/css', '.js' => 'text/javascript', '.mjs' => 'text/javascript',
          '.svg' => 'image/svg+xml', '.xml' => 'application/xml', '.json' => 'application/json', '.png' => 'image/png',
          '.jpg' => 'image/jpeg', '.jpeg' => 'image/jpeg', '.webp' => 'image/webp', '.woff2' => 'font/woff2' }
loop do
  socket = server.accept
  Thread.new(socket) do |s|
    line = s.gets
    method, target = line.to_s.split(' ', 3)
    next unless %w[GET HEAD].include?(method) && target
    while (line = s.gets) && line != "\r\n" && line != "\n"; end
    p = rawurldecode(target.split('?', 2).first)
    file = if safe_path?(p)
             candidate = File.join(dist, p)
             File.directory?(candidate) ? File.join(candidate, 'index.html') : candidate
           end
    exists = file && File.file?(file) && File.realpath(file).start_with?(File.realpath(dist) + '/')
    file = "#{dist}/404.html" unless exists
    mime = types.fetch(File.extname(file), 'application/octet-stream')
    s.write("HTTP/1.1 #{exists ? '200 OK' : '404 Not Found'}\r\nContent-Type: #{mime}\r\nContent-Length: #{File.size(file)}\r\nConnection: close\r\n\r\n")
    IO.copy_stream(file, s) if method == 'GET'
  rescue IOError, SystemCallError
    nil
  ensure
    s.close
  end
end
