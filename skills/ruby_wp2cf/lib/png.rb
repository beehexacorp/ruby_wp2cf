# Minimal PNG reader for Chromium's non-interlaced 8-bit RGB/RGBA screenshots.
require 'zlib'

module ScreenshotPNG
  SIGNATURE = "\x89PNG\r\n\x1a\n".b.freeze
  WHITE = "\xff\xff\xff".b.freeze

  def self.paeth(a, b, c)
    p = a + b - c
    pa, pb, pc = (p - a).abs, (p - b).abs, (p - c).abs
    pa <= pb && pa <= pc ? a : pb <= pc ? b : c
  end

  def self.load(path)
    data = File.binread(path)
    raise 'not a PNG' unless data.start_with?(SIGNATURE)
    pos = 8
    zipped = ''.b
    w = h = bpp = nil
    while pos + 12 <= data.bytesize
      length, type = data.byteslice(pos, 8).unpack('Na4')
      body = data.byteslice(pos + 8, length)
      raise 'truncated PNG' if body.bytesize != length
      case type
      when 'IHDR'
        w, h, depth, color, compression, filter, interlace = body.unpack('NNCCCCC')
        raise 'unsupported screenshot PNG format' unless depth == 8 && [2, 6].include?(color) && [compression, filter, interlace] == [0, 0, 0]
        bpp = color == 2 ? 3 : 4
      when 'IDAT' then zipped << body
      when 'IEND' then break
      end
      pos += length + 12
    end
    raise 'missing PNG header' unless w && h && bpp
    raw = Zlib.inflate(zipped)
    stride = w * bpp
    raise 'invalid PNG scanlines' unless raw.bytesize == h * (stride + 1)
    prev = Array.new(stride, 0)
    rows = Array.new(h) do |y|
      start = y * (stride + 1)
      mode = raw.getbyte(start)
      line = raw.byteslice(start + 1, stride)
      if mode == 0
        prev = line.bytes
      else
        row = line.bytes
        stride.times do |i|
          left = i >= bpp ? row[i - bpp] : 0
          above = prev[i]
          corner = i >= bpp ? prev[i - bpp] : 0
          add = case mode
                when 1 then left
                when 2 then above
                when 3 then (left + above) / 2
                when 4 then paeth(left, above, corner)
                else raise 'invalid PNG filter'
                end
          row[i] = (row[i] + add) & 255
        end
        prev = row
        line = row.pack('C*')
      end
      if bpp == 3
        line
      else
        rgb = ''.b
        w.times { |x| rgb << line.byteslice(x * 4, 3) }
        rgb
      end
    end
    [w, h, rows]
  end

  def self.content_height(image)
    w, h, rows = image
    (h - 1).downto(0) do |y|
      row = rows[y]
      return y + 1 if (0...w).step(3).any? { |x| 3.times.any? { |c| row.getbyte(x * 3 + c) < 250 } }
    end
    1
  end

  def self.chunk(type, data)
    [data.bytesize].pack('N') + type + data + [Zlib.crc32(data, Zlib.crc32(type))].pack('N')
  end

  def self.compare(old, new_img, width, height, path)
    white = WHITE * width
    spacer = "\x88".b * 30
    data = ''.b
    bad = 0
    height.times do |y|
      left = old[2][y]&.byteslice(0, width * 3).to_s.b.ljust(width * 3, "\xff".b)
      right = new_img[2][y]&.byteslice(0, width * 3).to_s.b.ljust(width * 3, "\xff".b)
      left = white if left.empty?
      right = white if right.empty?
      data << 0 << left << spacer << right << spacer
      width.times do |x|
        i = x * 3
        r = left.getbyte(i)
        g = left.getbyte(i + 1)
        b = left.getbyte(i + 2)
        if (r - right.getbyte(i)).abs + (g - right.getbyte(i + 1)).abs + (b - right.getbyte(i + 2)).abs > 48
          bad += 1
          data << 255 << 0 << 0
        else
          v = 200 + (r + g + b) / 15
          data << v << v << v
        end
      end
    end
    header = [width * 3 + 20, height, 8, 2, 0, 0, 0].pack('NNCCCCC')
    File.binwrite(path, SIGNATURE + chunk('IHDR', header) + chunk('IDAT', Zlib.deflate(data)) + chunk('IEND', ''.b))
    (100.0 * bad / (width * height)).round(2)
  end
end

# PHP 7.1+ mt_srand($seed) / mt_rand($min, $max): MT19937 + PHP's unbiased range reduction, so the Ruby and PHP
# editions pick the same sample pages.
class MtRand
  def initialize(seed)
    @s = Array.new(624, 0)
    @s[0] = seed & 0xffffffff
    (1...624).each { |i| @s[i] = (1_812_433_253 * (@s[i - 1] ^ (@s[i - 1] >> 30)) + i) & 0xffffffff }
    reload
  end

  def u32
    reload if @left.zero?
    @left -= 1
    y = @s[@next]
    @next += 1
    y ^= y >> 11
    y ^= (y << 7) & 0x9d2c5680
    y ^= (y << 15) & 0xefc60000
    (y ^ (y >> 18)) & 0xffffffff
  end

  def range(lo, hi)
    umax = hi - lo
    r = u32
    return r + lo if umax == 0xffffffff
    umax += 1
    if (umax & (umax - 1)) != 0
      limit = 0xffffffff - (0xffffffff % umax) - 1
      r = u32 while r > limit
    end
    r % umax + lo
  end

  private

  def twist(m, u, v) = (m ^ (((u & 0x80000000) | (v & 0x7fffffff)) >> 1) ^ ((-(v & 1)) & 0x9908b0df)) & 0xffffffff

  def reload
    s = @s
    (0...(624 - 397)).each { |i| s[i] = twist(s[i + 397], s[i], s[i + 1]) }
    ((624 - 397)...623).each { |i| s[i] = twist(s[i - 227], s[i], s[i + 1]) }
    s[623] = twist(s[396], s[623], s[0])
    @left = 624
    @next = 0
  end
end
